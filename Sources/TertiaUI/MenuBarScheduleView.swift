import AppKit
import Foundation
import SwiftUI
import TertiaCore

@MainActor
public final class ScheduleViewModel: ObservableObject {
    @Published public var preferences: TertiaPreferences = TertiaPreferences()
    @Published public var selectedDate: String = LondonCalendar.londonTodayIso() { didSet { selectedDateBox.value = selectedDate } }
    @Published public var snapshot: TimetableSnapshot?
    @Published public var memberSession: MemberSession?
    @Published public var bookings: BookingsSnapshot?
    @Published public var isLoading = false
    @Published public var errorMessage: String?
    @Published public var themeOverride: ColorScheme? = .dark
    @Published public var isClubMenuOpen = false
    @Published public var isAccountOpen = false
    @Published public var isRemindersOpen = false
    @Published public var reminders: [ClassReminder] = []
    @Published public var openReminderClassKey: String?
    @Published public var customReminderHours = "0"
    @Published public var customReminderMinutes = "30"
    @Published public var emailInput = ""
    @Published public var passwordInput = ""
    @Published public var isAuthBusy = false
    @Published public var busyClassId: Int?
    @Published public var confirmLateCancelId: Int?
    @Published public var bannerMessage: String?
    @Published public var bannerIsError = false
    @Published public var notificationsDenied = false
    @Published public var bannerShowsNotificationSettings = false
    @Published public var cliInstallStatus: CLIInstallStatus = .notInstalled
    @Published public var availableCalendars: [CalendarOption] = []
    @Published public var calendarAccessState: CalendarAccessState = .notDetermined
    @Published public var bannerShowsCalendarSettings = false
    @Published public var dateScrollOffset: CGFloat = 0
    /// Fixed clock for previews and tests; `nil` means booking checks use the time of the click.
    public var nowOverride: Date?

    public static let noClubsMessage = "No timetable clubs available on this membership."
    public static let staleIntentMessage = "Booking state changed. Review the updated button."
    public static let lateConfirmMessage = "3h or less before start: tap confirm for late cancel."

    private let client: PublicTimetableClient
    private let bookingClient: MobileBookingClient
    private let store: SharedStateStore
    private let keychain: KeychainStore
    private let reminderScheduler: (any ReminderScheduler)?
    private let openNotificationSettingsHandler: (@MainActor () -> Void)?
    private let cliInstaller: CLIInstaller
    private let calendarSync: (any BookingCalendarSyncing)?
    private let openCalendarSettingsHandler: (@MainActor () -> Void)?
    private let onStateChanged: (@Sendable () -> Void)?
    /// Bumped by every `load`; only the newest load may write `snapshot`, `errorMessage`, or `isLoading`.
    private var loadGeneration: UInt64 = 0
    /// Bumped by sign-in, sign-out, every class action, and any observed account change; a bookings refresh that
    /// started under an older generation never overwrites `bookings`.
    private var bookingsGeneration: UInt64 = 0
    /// Account that armed `confirmLateCancelId`; a confirmation never carries over to another account.
    private var confirmLateCancelOwnerKey: String?
    /// Active booking entries of the class when the confirmation was armed; a confirmation never carries over to another
    /// booking under the same class ID (a replaced class, start, or club).
    private var confirmLateCancelEntries: [MemberBooking]?
    /// `selectedDate`, readable off the main actor, so a class action waiting on `.mutation.lock` sees a day switch made
    /// meanwhile and is refused before anything is sent.
    private let selectedDateBox = DateBox(LondonCalendar.londonTodayIso())
    /// Set when `syncFromDisk` arrives during sign-in or a class action; flushed as soon as that operation ends.
    private var hasPendingDiskSync = false
    private var clubCatalog = Club.defaultClubs
    private var signedOutCatalog = Club.defaultClubs
    /// Why the last club realignment could not be saved; `signIn` reports it instead of a plain success banner.
    private var alignmentSaveError: Error?
    /// Widget-copy failure of the last club realignment; `signIn` reports it instead of a plain success banner.
    private var alignmentMirrorError: Error?
    /// Set only when `reloadLocalState` failed because an unreadable/ACL-rejected stored credential exists on disk.
    private var bannerClearsUnreadableCredential = false

    public var usesKeychain: Bool { keychain.usesKeychain }

    public init(store: SharedStateStore = SharedStateStore(), keychain: KeychainStore? = nil, client: PublicTimetableClient? = nil,
                bookingClient: MobileBookingClient = MobileBookingClient(), reminderScheduler: (any ReminderScheduler)? = nil,
                onStateChanged: (@Sendable () -> Void)? = nil, openNotificationSettings: (@MainActor () -> Void)? = nil,
                cliInstaller: CLIInstaller = .live, calendarSync: (any BookingCalendarSyncing)? = nil,
                openCalendarSettings: (@MainActor () -> Void)? = nil) {
        self.store = store
        self.keychain = keychain ?? KeychainStore.defaultForStore(store)
        self.client = client ?? PublicTimetableClient(store: store)
        self.bookingClient = bookingClient
        self.reminderScheduler = reminderScheduler
        self.openNotificationSettingsHandler = openNotificationSettings
        self.cliInstaller = cliInstaller
        self.calendarSync = calendarSync
        self.openCalendarSettingsHandler = openCalendarSettings
        self.onStateChanged = onStateChanged
        reloadLocalState(autoLoad: false)
        refreshCLIStatus()
        refreshCalendarState()
    }

    /// Sign-in and class actions own the account state while they run; a public timetable load does not.
    private var isAccountBusy: Bool { isAuthBusy || busyClassId != nil }

    /// Reloads disk state now, or right after a running sign-in or class action. A running public load never defers
    /// it: when the reload changes the club or account, that load's late result is discarded.
    public func syncFromDisk() {
        guard !isAccountBusy else { hasPendingDiskSync = true; return }
        hasPendingDiskSync = false
        reloadLocalState()
    }

    /// Menu appearance: reloads disk state without scheduling a timetable load of its own, because the view runs exactly
    /// one `load(forceRefresh: false)` right after (one public request on a cold cache, never two).
    public func handleAppear() {
        refreshCLIStatus()
        refreshCalendarState()
        guard !isAccountBusy else { hasPendingDiskSync = true; return }
        hasPendingDiskSync = false
        reloadLocalState(autoLoad: false)
    }

    private func flushPendingDiskSync() {
        guard hasPendingDiskSync, !isAccountBusy else { return }
        hasPendingDiskSync = false
        reloadLocalState()
    }

    /// Discards every in-flight public load: its result can no longer write `snapshot`, `errorMessage`, or `isLoading`.
    private func invalidateLoads() { loadGeneration &+= 1; isLoading = false }

    /// Re-reads preferences, the Keychain session, its bookings, and caches with zero private calls, all from one locked
    /// read (`alignPreferencesToCurrentAccount`, which also realigns the club to that account), so an account switch
    /// mid-reload never shows one account's name with another's bookings. Any account change (including one made by the
    /// CLI) resets inputs, confirmations, and banners belonging to the previous account. An unreadable state shows the
    /// menu signed out with an error. When the club changed or the shown date is not cached, the stale error is cleared
    /// and the public timetable loads (`autoLoad`, cache-aware).
    private func reloadLocalState(autoLoad: Bool = true) {
        let todayIso = LondonCalendar.londonTodayIso()
        if selectedDate < todayIso { selectedDate = todayIso }
        reminders = store.loadReminders(now: nowOverride ?? Date())
        let previousClubId = preferences.clubId
        let result = Result { try store.alignPreferencesToCurrentAccount(keychain: keychain) }
        let state = try? result.get()
        let saved = state?.session
        let accountChanged = (saved?.ownerKey, saved?.token) != (memberSession?.ownerKey, memberSession?.token)
        if accountChanged {
            clearLateConfirm(); passwordInput = ""; emailInput = saved?.email ?? ""; bannerMessage = nil
            bookingsGeneration &+= 1
        }
        memberSession = saved
        bookings = state?.bookings
        switch result {
        case .success(let read):
            bannerClearsUnreadableCredential = false
            // The locked read's catalog: the 17 public clubs when signed out, the public catalog when signed in.
            if read.session == nil { signedOutCatalog = read.catalog } else { clubCatalog = read.catalog }
            if let warning = read.warning { showBanner(warning.localizedDescription, isError: true) }
            alignmentSaveError = nil; alignmentMirrorError = nil
            adoptAlignment((read.preferences, read.alignment, read.mirrorError))
            // `adoptAlignment` already loaded a changed club's snapshot; an unchanged club is re-read here (once).
            if read.alignment != .noneEntitled, preferences.clubId == previousClubId { snapshot = store.loadSnapshot(clubId: preferences.clubId) }
            // Upgrades legacy account files and repairs the widget mirror (or clears it when signed out), offline.
            persist("sync local account files") { if let mirrorError = try store.reconcileAccountMirror(for: read.session, keychain: keychain) { showMirrorWarning(mirrorError) } }
        case .failure(let error):
            // Unreadable Keychain item or account files: keep them on disk, stay signed out in the UI, and tell the user.
            // The menu shows the signed-out 17-club picker, so a saved extra club displays as Canary Wharf (39) in memory
            // only; the unreadable account's preferences stay untouched on disk.
            refreshClubCatalogs()
            var shown = store.loadPreferences()
            if !Club.defaultClubs.contains(where: { $0.id == shown.clubId }) {
                let fallback = signedOutCatalog.first { $0.id == 39 } ?? Club(id: 39, name: "Canary Wharf", shortCode: "CANARY")
                shown.clubId = fallback.id; shown.clubName = fallback.name; shown.clubShortCode = fallback.shortCode
            }
            preferences = shown
            snapshot = store.loadSnapshot(clubId: preferences.clubId)
            if let kcError = error as? KeychainError {
                let detail = kcError.localizedDescription.hasSuffix(".") ? String(kcError.localizedDescription.dropLast()) : kcError.localizedDescription
                showBanner(kcError.isACLRejection || kcError == .invalidData ? kcError.localizedDescription : "Saved sign-in unreadable (\(detail)). Sign in again.", isError: true)
                bannerClearsUnreadableCredential = kcError.isACLRejection || kcError == .invalidData
            } else {
                showBanner("Could not read the saved account state: \(error.localizedDescription)", isError: true)
            }
        }
        let clubChanged = preferences.clubId != previousClubId
        if accountChanged || clubChanged { invalidateLoads() }
        guard autoLoad, !hasNoEntitledClubs, clubChanged || snapshot?.hasCachedDay(effectiveSelectedDate()) != true else { return }
        errorMessage = nil
        Task { await load(forceRefresh: false) }
    }

    private func refreshClubCatalogs() { clubCatalog = store.publicClubCatalog(); signedOutCatalog = store.signedOutClubCatalog() }

    /// All 17 clubs when signed out; the account's timetable clubs when signed in.
    public var availableClubs: [Club] { memberSession.map { $0.entitledClubs(from: clubCatalog) } ?? signedOutCatalog }

    private var hasNoEntitledClubs: Bool { memberSession != nil && availableClubs.isEmpty }

    /// `false` while signed in with a selected club outside the account's timetable clubs (a failed realignment save).
    private var isSelectedClubAllowed: Bool { memberSession == nil || availableClubs.contains { $0.id == preferences.clubId } }

    /// Booking actions need a session, known bookings, and an entitled club.
    public var canUseBookingActions: Bool { memberSession != nil && bookings != nil && !hasNoEntitledClubs }

    /// Whether the late confirmation armed for `classId` still belongs to this account and to the same booking entries.
    public func isConfirmingLateCancel(_ classId: Int) -> Bool {
        confirmLateCancelId == classId && confirmLateCancelOwnerKey == memberSession?.ownerKey
            && confirmLateCancelEntries != nil && bookings?.activeEntries(classId: classId) == confirmLateCancelEntries
    }

    /// The date the menu shows: `selectedDate`, or London today once midnight has passed it.
    public func effectiveSelectedDate(now: Date = Date()) -> String { max(selectedDate, LondonCalendar.londonTodayIso(now: now)) }

    /// After London midnight in an open menu, moves the selection to today and reloads the public timetable (cache-aware,
    /// zero private API calls). Does nothing while the selection is today or later.
    public func rolloverMidnightIfNeeded(now: Date = Date()) async {
        let todayIso = LondonCalendar.londonTodayIso(now: now)
        guard selectedDate < todayIso else { return }
        selectedDate = todayIso; clearLateConfirm()
        await load(forceRefresh: false)
    }

    /// The stored timetables of the account's clubs, read once per render pass (`nil` when signed out), so every card
    /// of one pass resolves class IDs against one state.
    public func entitledTimetableIndex() -> SharedStateStore.EntitledTimetableIndex? {
        memberSession != nil ? store.loadEntitledTimetables(clubIds: Set(availableClubs.map(\.id))) : nil
    }

    /// `[row.id: start]` for the rows of `rows` this member's booking matches (`matchedRowStarts`), so a booking at one
    /// club or day never keeps a same-ID row of another club or day on screen.
    private func matchedStarts(_ rows: [ClassSession], index: SharedStateStore.EntitledTimetableIndex?) -> [Int: Date] {
        guard let bookings else { return [:] }
        let index = index ?? entitledTimetableIndex()
        return bookings.matchedRowStarts(for: rows, clubId: preferences.clubId, clubName: preferences.clubName) { index?.lookup($0) ?? .missing }
    }

    /// Rows of the shown date; a booked row stays until its booking's own start, whatever its public wall time says.
    public func filteredClasses(index: SharedStateStore.EntitledTimetableIndex? = nil, now: Date = Date()) -> [ClassSession] {
        guard let snapshot, snapshot.clubId == preferences.clubId, isSelectedClubAllowed else { return [] }
        let day = effectiveSelectedDate(now: now), rows = snapshot.classes(for: day)
        return LondonCalendar.filterSessions(rows, period: preferences.period, search: preferences.searchQuery, selectedDate: day,
                                             now: now, activeBookingStarts: matchedStarts(rows, index: index))
    }

    /// Redraw instants of the shown date (`LondonCalendar.upcomingBoundaryDates` with the row-matched booking starts and
    /// active reminder fire instants).
    public func upcomingBoundaryDates(index: SharedStateStore.EntitledTimetableIndex? = nil, now: Date = Date()) -> [Date] {
        let rows = snapshot?.classes(for: effectiveSelectedDate(now: now)) ?? []
        return LondonCalendar.upcomingBoundaryDates(for: rows, now: now, activeBookingStarts: matchedStarts(rows, index: index), additionalDates: reminders.map(\.fireAt))
    }

    /// What a class card shows for `session`: whether this row is the booked class (`matchesDisplayedRow`, so a same-ID
    /// class at another club or on another day is never badged), whether a booked row may still be cancelled, and
    /// whether its badge is a button right now. Both use the cross-club lookup and `BookingAuthorization` rules that
    /// `handleClassAction` runs, so an ambiguous or untrusted class never offers a BOOK or CANCEL button. A BOOK button,
    /// or a CANCEL button relying on the public row (an undated booking), also needs the stored row to still be this
    /// drawn row (club, date, start, title), so a card drawn from an older loaded timetable never acts.
    public func cardInputs(for session: ClassSession, index: SharedStateStore.EntitledTimetableIndex? = nil,
                           now: Date = Date()) -> (isBooked: Bool, canCancelBooked: Bool, canAct: Bool) {
        let index = index ?? entitledTimetableIndex()
        let lookup = index?.lookup(session.id) ?? .missing
        let isBooked = bookings?.matchesDisplayedRow(session, clubId: preferences.clubId, clubName: preferences.clubName, lookup: lookup) == true
        let locked = isAuthBusy || (busyClassId != nil && busyClassId != session.id)
        let enabled = canUseBookingActions && !locked
        var storedRowIsDrawn: Bool {
            guard case .unique(let stored, let clubId) = lookup else { return false }
            return clubId == preferences.clubId && stored.date == session.date && stored.startTime == session.startTime && stored.title == session.title
        }
        guard !isBooked else {
            let canCancel = BookingAuthorization.canCancel(classId: session.id, bookings: bookings, now: now) {
                try store.fallbackPublicTarget(lookup, classId: session.id)
            }
            let undated = bookings?.activeStart(classId: session.id) == .empty
            return (true, canCancel, enabled && canCancel && (!undated || storedRowIsDrawn))
        }
        let canBook = enabled && storedRowIsDrawn && (try? BookingAuthorization.authorizeBooking(classId: session.id, lookup: lookup, bookings: bookings, now: now,
                                                                                                 expectedClubId: preferences.clubId)) != nil
        return (false, false, canBook)
    }

    /// The action of the badge drawn for `session` at `now` (`nil` when the badge is not a button). It captures, at draw
    /// time, what the badge shows (book, cancel, or the late confirmation), the session token, the club, the row's date,
    /// start, and title, and (for a cancellation) the booking's active entries, so a later call is refused (zero private
    /// requests) once any of them changed. `inputs` reuses the card's own `cardInputs` result.
    public func classAction(for session: ClassSession, index: SharedStateStore.EntitledTimetableIndex? = nil,
                            inputs: (isBooked: Bool, canCancelBooked: Bool, canAct: Bool)? = nil, now: Date = Date()) -> (@MainActor () async -> Void)? {
        let inputs = inputs ?? cardInputs(for: session, index: index, now: now)
        guard inputs.canAct else { return nil }
        let intentCancel = inputs.isBooked, token = memberSession?.token ?? "", owner = memberSession?.ownerKey, clubId = preferences.clubId
        let confirming = isConfirmingLateCancel(session.id)
        let expectedBookings = intentCancel ? bookings?.activeEntries(classId: session.id) ?? [] : nil
        return { [weak self] in
            await self?.handleClassAction(classId: session.id, expectedCancel: intentCancel, expectedToken: token, expectedClubId: clubId, title: session.title,
                                          startTime: session.startTime, expectedDate: session.date, expectedConfirmedLate: confirming,
                                          expectedBookings: expectedBookings, expectedOwnerKey: owner)
        }
    }

    /// The badge the menu draws for `session` at `now` (used by previews and tests).
    public func badge(for session: ClassSession, index: SharedStateStore.EntitledTimetableIndex? = nil, now: Date = Date()) -> CompactClassCard.Badge {
        let inputs = cardInputs(for: session, index: index, now: now)
        return CompactClassCard.badge(status: LondonCalendar.bookingWindowStatus(for: session, now: now), isBooked: inputs.isBooked, canCancelBooked: inputs.canCancelBooked,
                                      confirmingLateCancel: isConfirmingLateCancel(session.id), isBusy: busyClassId == session.id, hasAction: inputs.canAct)
    }

    /// `false` when the shown date was never fetched for the selected club (as opposed to a fetched day with no classes).
    public func isShownDayCached(now: Date = Date()) -> Bool {
        snapshot?.clubId == preferences.clubId && snapshot?.hasCachedDay(effectiveSelectedDate(now: now)) == true
    }

    /// Text of an empty class list: the shown date was never fetched, a period or search filter hides classes still to
    /// come, every class of the day has started, or the fetched day has no classes at all.
    public func emptyScheduleMessage(index: SharedStateStore.EntitledTimetableIndex? = nil, now: Date = Date()) -> String {
        guard isShownDayCached(now: now) else { return "Schedule not loaded for this date." }
        let day = effectiveSelectedDate(now: now), allDayRows = snapshot?.classes(for: day) ?? []
        let hasFilter = preferences.period != .all || !preferences.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let unfilteredRemaining = LondonCalendar.filterSessions(allDayRows, period: .all, search: "", selectedDate: day, now: now,
                                                                activeBookingStarts: matchedStarts(allDayRows, index: index))
        if hasFilter && !unfilteredRemaining.isEmpty { return "No classes match this filter." }
        return allDayRows.isEmpty ? "No classes scheduled for this date." : "No more classes today."
    }

    /// Footer status: never claims a sync time the shown date does not have.
    public func footerStatusText(count: Int, now: Date = Date()) -> String {
        if isLoading { return "\(count) CLASSES · SYNCING..." }
        guard let synced = snapshot?.syncedAt(for: effectiveSelectedDate(now: now)) else { return "\(count) CLASSES · NOT SYNCED" }
        return "\(count) CLASSES · SYNCED \(LondonCalendar.formatSyncTime(synced))"
    }

    /// Timetable always loads from the public website (`bypassPublicCache` or `forceRefresh` skip the cache). Only
    /// `forceRefresh` (the header Refresh button) also syncs bookings: that private sync starts after the public fetch,
    /// and only while the Keychain still holds the account that was signed in when the load began. A public failure never
    /// skips it, a sign-out or account switch during the fetch cancels it (zero private requests), and its failure never
    /// discards a fresh timetable. A member without timetable clubs gets a public club discovery fetch on a cache bypass.
    public func load(forceRefresh: Bool = false, bypassPublicCache: Bool = false) async {
        let bypass = forceRefresh || bypassPublicCache
        if bypass && isLoading { return }
        loadGeneration &+= 1
        let generation = loadGeneration
        let clubId = preferences.clubId, date = effectiveSelectedDate(), startMember = memberSession
        isLoading = true
        if bypass { bannerMessage = nil }
        defer {
            if generation == loadGeneration { isLoading = false }
            flushPendingDiskSync()
        }
        if hasNoEntitledClubs {
            if bypass, await discoverEntitledClub(generation: generation) {
                await load(forceRefresh: false)
            } else if generation == loadGeneration {
                snapshot = nil; errorMessage = Self.noClubsMessage
            }
        } else {
            errorMessage = nil
            do {
                let fresh = try await client.fetchSchedule(clubId: clubId, date: date, forceRefresh: bypass)
                refreshClubCatalogs()
                if generation == loadGeneration, fresh.clubId == preferences.clubId {
                    snapshot = fresh
                    if preferences.clubName != fresh.clubName || preferences.clubShortCode != fresh.clubShortCode {
                        updatePrefs { if $0.clubId == fresh.clubId { $0.clubName = fresh.clubName; $0.clubShortCode = fresh.clubShortCode } }
                    }
                }
            } catch {
                if generation == loadGeneration {
                    errorMessage = error.localizedDescription
                    if snapshot != nil { showBanner(error.localizedDescription, isError: true) }
                }
            }
        }
        if forceRefresh, let member = startMember, isShown(member) {
            if let live = try? keychain.readSession(), live.token == member.token, live.ownerKey == member.ownerKey { await syncBookings(for: member) } else { reloadLocalState() }
        }
        onStateChanged?()
    }

    /// The `Retry` button of an unavailable schedule: the public timetable only, bypassing its cache (zero private calls;
    /// bookings sync only from the header Refresh button).
    public func retryPublicSchedule() async { await load(forceRefresh: false, bypassPublicCache: true) }

    /// One public page (`public-clubs.json` refresh) for a member without known timetable clubs; selects a newly
    /// entitled club. Returns whether the selected club is now one of the account's timetable clubs.
    private func discoverEntitledClub(generation: UInt64) async -> Bool {
        do { _ = try await client.fetchSchedule(clubId: Club.defaultClubs.first?.id ?? 39, date: LondonCalendar.londonTodayIso(), forceRefresh: true) }
        catch {
            // A newer load or account change superseded this discovery: its failure is no longer news.
            if generation == loadGeneration { showBanner("Could not refresh the public club list: \(error.localizedDescription)", isError: true) }
            return false
        }
        guard generation == loadGeneration else { return false }
        refreshClubCatalogs()
        guard memberSession != nil, !hasNoEntitledClubs else { return false }
        applyClubAlignment()
        return isSelectedClubAllowed
    }

    /// Assigns the result only if no account change or class action happened while the request was in flight; errors
    /// from such a stale request are dropped unless the token itself was rejected. Returns (and shows) a failed
    /// widget-mirror write of the assigned bookings.
    @discardableResult
    private func syncBookings(for member: MemberSession) async -> Error? {
        let generation = bookingsGeneration
        do {
            let synced = try await bookingClient.syncBookings(for: member, store: store, keychain: keychain)
            guard generation == bookingsGeneration, isShown(member) else { return nil }
            bookings = synced.snapshot
            if let mirrorError = synced.mirrorError { showMirrorWarning(mirrorError) }
            return synced.mirrorError
        } catch {
            if generation != bookingsGeneration, !BookingClientError.isUnauthorized(error) { return nil }
            handleBookingError(error, for: member)
            return nil
        }
    }

    public func signIn() async {
        guard !isAuthBusy, busyClassId == nil else { return }
        let email = emailInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty, !passwordInput.isEmpty else {
            showBanner("Enter your Third Space email and password.", isError: true); return
        }
        isAuthBusy = true
        defer { isAuthBusy = false; flushPendingDiskSync() }
        bannerMessage = nil
        let session: MemberSession, committed: (cacheError: Error?, warning: KeychainError?)
        // Keychain warnings of the begin and commit reads; every banner this sign-in shows names them.
        var warnings: [KeychainError] = []
        do {
            let started = try store.beginLogin(keychain: keychain)
            if let warning = started.warning { warnings.append(warning) }
            session = try await bookingClient.login(email: email, password: passwordInput)
            committed = try store.commitLogin(session, attempt: started.attempt, keychain: keychain)
            if let warning = committed.warning, !warnings.contains(warning) { warnings.append(warning) }
        } catch {
            if (error as? BookingClientError) == .sessionSuperseded { // a sign-out or another sign-in completed meanwhile: show it
                reloadLocalState(); showBanner(error.localizedDescription, warnings: warnings, isError: false); return
            }
            if case .previousSessionLost? = error as? KeychainError { showSignedOut() } // the old credential is gone: show signed out
            showBanner(error.localizedDescription, warnings: warnings, isError: true); return
        }
        bookingsGeneration &+= 1
        memberSession = session; bookings = nil; passwordInput = ""; clearLateConfirm()
        let needsLoad = applyClubAlignment()
        let alignmentError = alignmentSaveError, alignmentMirror = alignmentMirrorError
        onStateChanged?()
        let syncMirror = await syncBookings(for: session)
        let cacheProblem = committed.cacheError.map { "clearing the previous account's cached bookings failed: \($0.localizedDescription)" }
        /// A failed sync (its banner is already shown) or a takeover by another account still names the commit's problems.
        func appendCommitProblems() {
            guard cacheProblem != nil || !warnings.isEmpty else { return }
            showBanner([bannerMessage, cacheProblem.map { "Signed in, but \($0)" }].compactMap { $0 }.joined(separator: " "), warnings: warnings, isError: true)
        }
        guard isShown(session) else { appendCommitProblems(); return }
        if needsLoad { await load(forceRefresh: false) }
        isAccountOpen = false
        if bookings != nil {
            let problems = ([cacheProblem] + warnings.map(\.localizedDescription) + [alignmentError.map { "saving this account's club failed: \($0.localizedDescription)" },
                            (alignmentMirror ?? syncMirror).map { "updating the widget copy failed: \($0.localizedDescription)" }]).compactMap { $0 }
            if problems.isEmpty { showBanner("Signed in as \(session.firstName)", isError: false) }
            else { showBanner("Signed in as \(session.firstName), but \(problems.joined(separator: "; "))", isError: true) }
        } else { appendCommitProblems() }
        onStateChanged?()
    }

    /// Deletes the Keychain credential first (only while it is still this menu's account); once that succeeds the UI is
    /// signed out even if cache cleanup fails. When another process already signed out or switched accounts, nothing
    /// is removed and the menu reloads that state.
    public func signOut() {
        guard !isAuthBusy, busyClassId == nil else { return }
        guard let member = memberSession else { reloadLocalState(); return }
        let result: (didClear: Bool, cacheError: Error?, warning: KeychainError?)
        do { result = try store.clearSession(expectedSession: member, keychain: keychain) } catch {
            showBanner("Could not sign out: \(error.localizedDescription)", isError: true); return
        }
        let warnings = result.warning.map { [$0] } ?? []
        guard result.didClear else {
            reloadLocalState()
            showBanner("The account was already changed by another Tertia process; nothing was removed.", warnings: warnings, isError: false)
            return
        }
        isAccountOpen = false
        showSignedOut()
        if let cacheError = result.cacheError { showBanner("Signed out, but clearing cached bookings failed: \(cacheError.localizedDescription)", warnings: warnings, isError: true) }
        else { showBanner(warnings.isEmpty ? (usesKeychain ? "Signed out. Keychain token cleared." : "Signed out. Local session cleared.") : "Signed out.", warnings: warnings, isError: false) }
    }

    /// Shows the signed-out state right after this menu's credential was removed (sign-out, a cleared expiry, or a lost
    /// previous credential during sign-in): drops the session, its bookings, and both form fields, then adopts the
    /// store's realigned signed-out club, the 17-club catalog, and that club's snapshot (one locked read) before other
    /// surfaces are notified, and loads the club when it changed.
    private func showSignedOut() {
        memberSession = nil; bookings = nil; emailInput = ""; passwordInput = ""; clearLateConfirm()
        bookingsGeneration &+= 1
        let needsLoad = applyClubAlignment()
        onStateChanged?()
        if needsLoad { Task { await load(forceRefresh: false) } }
    }

    /// Runs the action the clicked button showed. `expectedCancel`, `expectedToken`, and `expectedClubId` are captured
    /// when the button is drawn; if the account, the booked state, the selected club, or the selected day
    /// (`expectedDate`, checked again under `.mutation.lock`, so a day switch while the action waits is refused too)
    /// changed since, the click is refused with zero private requests and the menu reloads. A Cancel button also captures
    /// the booking's active entries (`expectedBookings`): once they differ (a replaced class under the same ID), before
    /// or under the lock, the click is refused the same way. The row's
    /// `expectedDate`, `startTime`, and `title` are captured too: a booking whose row was rescheduled or retitled since,
    /// a cancellation whose booking no longer belongs to the drawn row (`matchesDisplayedRow`), or one whose undated
    /// booking relies on a public row that moved, is refused the same way, before the lock (loaded state) and again
    /// under it (stored state). A first tap on a cancellation 3h or less before start only arms the late confirmation;
    /// `expectedConfirmedLate` is whether the clicked button was the drawn `LATE (<=3H) · CONFIRM?` one, so only a click
    /// on that button can send a late cancellation (a second call of the original Cancel callback is refused with zero
    /// private requests and leaves the confirmation armed). Every other check runs inside `mutateAndSync` after
    /// `.mutation.lock` is held, on live disk state: the Keychain session, its valid bookings, the saved club (still
    /// `expectedClubId`, for book and cancel alike), and the class found by the shared cross-club lookup over its
    /// entitled clubs (a booking must be unique and in the saved club; a cancellation consults it only when the active
    /// booking carries no start of its own).
    public func handleClassAction(classId: Int, expectedCancel: Bool, expectedToken: String, expectedClubId: Int, title: String, startTime: String,
                                  expectedDate: String, expectedConfirmedLate: Bool = false, expectedBookings: [MemberBooking]? = nil,
                                  expectedOwnerKey: String? = nil) async {
        guard busyClassId == nil, !isAuthBusy else { return }
        let confirmedLate = isConfirmingLateCancel(classId)
        guard confirmedLate == expectedConfirmedLate else {
            showBanner(confirmedLate ? Self.lateConfirmMessage : Self.staleIntentMessage, isError: !confirmedLate); return
        }
        let fixedNow = nowOverride, staleMessage = Self.staleIntentMessage, dateBox = selectedDateBox
        let shownRow: @Sendable (ClassSession) -> Bool = { $0.startTime == startTime && $0.title == title && $0.date == expectedDate }
        /// Whether `bookings` still holds the active entries the clicked Cancel was drawn for (`nil`: nothing captured).
        let sameEntries: @Sendable (BookingsSnapshot?) -> Bool = { bookings in
            expectedBookings.map { !$0.isEmpty && bookings?.activeEntries(classId: classId) == $0 } ?? true
        }
        /// The public row an undated booking's cancellation is judged by must still be the drawn row in the drawn club.
        let fallbackRow: @Sendable (SharedStateStore.EntitledClassLookup, [Int: String]) throws -> BookingAuthorization.PublicTarget? = { lookup, clubNames in
            guard let target = try BookingAuthorization.publicTarget(lookup, classId: classId, clubNames: clubNames) else { return nil }
            guard target.clubId == expectedClubId, shownRow(target.session) else { throw BookingDenied(staleMessage) }
            return target
        }
        /// Whether `bookings` still books the drawn row of the clicked club (cancellations only).
        let drawnRowBooked: @Sendable (BookingsSnapshot?, SharedStateStore.EntitledClassLookup, String, ClassSession?) -> Bool = { bookings, lookup, clubName, loaded in
            var candidates = [loaded]
            if case .unique(let row, _) = lookup { candidates.append(row) }
            let row = candidates.compactMap { $0 }.first { $0.id == classId && shownRow($0) } ?? ClassSession(
                id: classId, date: expectedDate, startTime: startTime,
                endTime: "", durationMinutes: 0, title: title, trainer: "", clubName: clubName)
            return bookings?.matchesDisplayedRow(row, clubId: expectedClubId, clubName: clubName, lookup: lookup) == true
        }
        let entryLookup = memberSession != nil ? store.lookupEntitledClass(classId, clubIds: Set(availableClubs.map(\.id))) : .missing
        let stillDrawn = expectedCancel ? drawnRowBooked(bookings, entryLookup, preferences.clubName, liveClassRow(classId))
                                        : bookings?.bookedIds.contains(classId) != true && liveClassRow(classId).map(shownRow) != false
        guard (memberSession?.token ?? "") == expectedToken, expectedOwnerKey.map({ $0 == memberSession?.ownerKey }) ?? true, preferences.clubId == expectedClubId, stillDrawn, sameEntries(bookings),
              effectiveSelectedDate(now: fixedNow ?? Date()) == expectedDate else {
            reloadLocalState()
            showBanner(Self.staleIntentMessage, isError: true); return
        }
        guard let member = memberSession else { isAccountOpen = true; return }
        let bookedTitle = expectedCancel ? bookings?.activeTitle(classId: classId) : nil
        if expectedCancel {
            do {
                let decision = try BookingAuthorization.authorizeCancellation(classId: classId, bookings: bookings, confirmedLate: confirmedLate, now: fixedNow ?? Date()) {
                    try fallbackRow(entryLookup, store.clubNamesById())
                }
                if decision == .needsLateConfirmation {
                    confirmLateCancelId = classId; confirmLateCancelOwnerKey = member.ownerKey; confirmLateCancelEntries = bookings?.activeEntries(classId: classId)
                    showBanner(Self.lateConfirmMessage, isError: false); return
                }
            } catch let denied as BookingDenied where denied.message == Self.staleIntentMessage {
                reloadLocalState(); showBanner(Self.staleIntentMessage, isError: true); return
            } catch { showBanner(error.localizedDescription, isError: true); return }
        }
        let bookedRow = expectedCancel ? nil : liveClassRow(classId)
        let bookedClubId = preferences.clubId, bookedClubName = preferences.clubName
        let cancelStart: Date? = if expectedCancel {
            if case .resolved(.exact(let d))? = bookings?.activeStart(classId: classId) { d }
            else if let r = liveClassRow(classId), case .exact(let d) = LondonCalendar.resolveLondonWallTime(dateIso: r.date, hhmm: r.startTime) { d }
            else { nil }
        } else { nil }
        clearLateConfirm()
        busyClassId = classId
        bookingsGeneration &+= 1
        defer { busyClassId = nil; flushPendingDiskSync() }
        do {
            let outcome = try await bookingClient.mutateAndSync(classId: classId, isCancel: expectedCancel, session: member, store: store, keychain: keychain) { live, liveBookings, store in
                guard (liveBookings?.bookedIds.contains(classId) == true) == expectedCancel, sameEntries(liveBookings),
                      max(dateBox.value, LondonCalendar.londonTodayIso(now: fixedNow ?? Date())) == expectedDate else { throw BookingDenied(staleMessage) }
                let livePrefs = try store.readPreferences()
                guard livePrefs.clubId == expectedClubId else { throw BookingDenied(staleMessage) }
                let lookup = store.lookupEntitledClass(classId, clubIds: Set(live.entitledClubs(from: store.publicClubCatalog()).map(\.id)))
                guard !expectedCancel else {
                    guard drawnRowBooked(liveBookings, lookup, livePrefs.clubName, nil) else { throw BookingDenied(staleMessage) }
                    // `authorize` consults the public row only for an undated booking; that row must still be the drawn one.
                    let clubNames = store.clubNamesById()
                    if liveBookings?.activeStart(classId: classId) == .empty { _ = try fallbackRow(lookup, clubNames) }
                    return try BookingAuthorization.authorize(classId: classId, isCancel: true, bookings: liveBookings, confirmedLate: confirmedLate,
                                                              now: fixedNow ?? Date(), clubNames: clubNames) { lookup }
                }
                // One lookup: an ambiguous ID is refused by `authorizeBooking`; a unique row must still be the drawn one in the saved club.
                if case .unique(let row, let clubId) = lookup { guard clubId == expectedClubId, shownRow(row) else { throw BookingDenied(staleMessage) } }
                return try BookingAuthorization.authorize(classId: classId, isCancel: false, bookings: liveBookings, confirmedLate: confirmedLate,
                                                          now: fixedNow ?? Date()) { lookup }
            }
            guard isShown(member) else { return }
            let done = expectedCancel ? "Cancelled \(bookedTitle ?? title)" : "Booked \(title) at \(startTime)"
            let baseMessage: String
            let baseIsError: Bool
            switch outcome {
            case .synced(let snap, let mirrorError):
                bookings = snap
                if let mirrorError {
                    baseMessage = "\(done), but updating the widget copy failed: \(mirrorError.localizedDescription)"
                    baseIsError = true
                } else {
                    baseMessage = done
                    baseIsError = false
                }
            case .acceptedRefreshFailed(let error, let followUp):
                let detail: String
                switch followUp {
                case .sessionExpired(let expiry): expireLocally(member, outcome: expiry); detail = expiry.summary
                case .cacheCleanup(let cleanup):
                    if cleanup == .superseded { reloadLocalState() } // load the replacement account's session and cache
                    else { bookings = nil } // actions stay disabled until a Refresh succeeds
                    detail = cleanup.summary
                }
                baseMessage = "\(done), but refreshing bookings failed: \(error.localizedDescription) \(detail)".trimmingCharacters(in: .whitespaces)
                baseIsError = true
            }
            let cal = await syncCalendarAfterClassAction(
                expectedCancel: expectedCancel, classId: classId, member: member,
                bookedRow: bookedRow, bookedClubId: bookedClubId, bookedClubName: bookedClubName, cancelStart: cancelStart
            )
            showBanner("\(baseMessage)\(cal.suffix ?? "")", isError: baseIsError)
            if cal.promptSettings { bannerShowsCalendarSettings = true }
            onStateChanged?()
        } catch let denied as BookingDenied where denied.message == Self.staleIntentMessage {
            reloadLocalState(); showBanner(Self.staleIntentMessage, isError: true)
        } catch {
            // A failure after dispatch (lost reply) left the cache invalid on disk: drop the stale bookings now so an
            // already-open menu disables its BOOK and CANCEL buttons, and tell the other surfaces.
            if isShown(member) {
                let onDisk = store.loadBookings(for: member)
                if onDisk != bookings { bookings = onDisk; onStateChanged?() }
            }
            handleBookingError(error, for: member)
        }
    }

    /// The one row with `classId` across the loaded timetable of the selected club (`nil` when missing, ambiguous, or
    /// the loaded snapshot belongs to another club).
    private func liveClassRow(_ classId: Int) -> ClassSession? {
        guard let snapshot, snapshot.clubId == preferences.clubId else { return nil }
        return snapshot.session(id: classId)
    }

    /// Saves the club only if the account in the Keychain may use it (checked and saved in one locked step); a Keychain
    /// warning of that read is shown with any widget-copy failure.
    public func selectClub(_ club: Club) {
        savePrefs {
            guard let selected = try store.selectEntitledClub(clubId: club.id, keychain: keychain) else {
                throw BookingDenied("\(club.name) is not available to the signed-in account.")
            }
            return (try store.readPreferences(), selected.mirrorError, selected.warning)
        }
    }

    public func selectPeriod(_ period: SchedulePeriod) { updatePrefs { $0.period = period } }
    public func updateSearch(_ query: String) { updatePrefs { $0.searchQuery = query } }

    /// Date pills are locked while a class action or sign-in runs, so the shown day never changes under a pending action.
    public var isDaySwitchLocked: Bool { isAccountBusy }

    public func selectDate(_ dateIso: String) {
        isClubMenuOpen = false; openReminderClassKey = nil; clearLateConfirm(); selectedDate = dateIso
        Task { await load(forceRefresh: false) }
    }

    public func toggleTheme() { themeOverride = (themeOverride == .light) ? .dark : .light }

    // MARK: Reminders

    public func reminders(for session: ClassSession, now: Date = Date()) -> [ClassReminder] {
        let key = ClassReminder.classKey(clubId: preferences.clubId, date: session.date, classId: session.id)
        return reminders.filter { $0.classKey == key && $0.fireAt > now }.sorted { $0.leadMinutes < $1.leadMinutes }
    }

    public func upcomingReminders(now: Date = Date()) -> [ClassReminder] {
        reminders.filter { $0.fireAt > now }
    }

    public func isReminderPickerOpen(for session: ClassSession) -> Bool {
        openReminderClassKey == ClassReminder.classKey(clubId: preferences.clubId, date: session.date, classId: session.id)
    }

    public func canScheduleReminder(for session: ClassSession, now: Date = Date()) -> Bool {
        guard case .exact(let start) = LondonCalendar.resolveLondonWallTime(dateIso: session.date, hhmm: session.startTime) else { return false }
        return start.timeIntervalSince(now) > TimeInterval(ClassReminder.minLeadMinutes * 60)
    }

    public func toggleReminderPicker(for session: ClassSession) {
        let key = ClassReminder.classKey(clubId: preferences.clubId, date: session.date, classId: session.id)
        openReminderClassKey = (openReminderClassKey == key) ? nil : key
        customReminderHours = "0"; customReminderMinutes = "30"
    }

    public func togglePresetReminder(for session: ClassSession, leadMinutes: Int, now: Date? = nil) async {
        let clock = now ?? nowOverride ?? Date()
        if let existing = reminders(for: session, now: clock).first(where: { $0.leadMinutes == leadMinutes }) {
            await removeReminder(id: existing.id, now: clock)
            return
        }
        await saveNewReminder(session: session, leadMinutes: leadMinutes, now: clock)
    }

    public func addCustomReminder(for session: ClassSession, now: Date? = nil) async {
        let clock = now ?? nowOverride ?? Date()
        do {
            let lead = try ClassReminder.leadMinutes(hoursText: customReminderHours, minutesText: customReminderMinutes)
            await saveNewReminder(session: session, leadMinutes: lead, now: clock)
        } catch {
            showBanner(error.localizedDescription, isError: true)
        }
    }

    private func saveNewReminder(session: ClassSession, leadMinutes: Int, now: Date) async {
        do {
            let reminder = try ClassReminder.make(session: session, clubId: preferences.clubId, clubName: preferences.clubName, leadMinutes: leadMinutes, now: now)
            let saved = try store.addReminder(reminder, now: now)
            reminders = saved.reminders
            onStateChanged?()
            await reconcileReminders(requestPermission: true, now: now, announceAdded: reminder)
        } catch {
            showBanner(error.localizedDescription, isError: true)
        }
    }

    public func removeReminder(id: String, now: Date? = nil) async {
        let clock = now ?? nowOverride ?? Date()
        do {
            reminders = try store.removeReminder(id: id, now: clock).reminders
            onStateChanged?()
            await reconcileReminders(requestPermission: false, now: clock)
        } catch {
            showBanner("Could not remove reminder: \(error.localizedDescription)", isError: true)
        }
    }

    public func clearReminders(for session: ClassSession, now: Date? = nil) async {
        let clock = now ?? nowOverride ?? Date()
        do {
            reminders = try store.removeReminders(classId: session.id, clubId: preferences.clubId, date: session.date, now: clock).reminders
            onStateChanged?()
            await reconcileReminders(requestPermission: false, now: clock)
        } catch {
            showBanner("Could not clear reminders: \(error.localizedDescription)", isError: true)
        }
    }

    public func reconcileReminders(requestPermission: Bool, now: Date? = nil) async {
        await reconcileReminders(requestPermission: requestPermission, now: now, announceAdded: nil)
    }

    private func reconcileReminders(requestPermission: Bool, now: Date? = nil, announceAdded: ClassReminder? = nil) async {
        let clock = now ?? nowOverride ?? Date()
        if let pruned = try? store.pruneExpiredReminders(now: clock) { reminders = pruned }
        guard let reminderScheduler else {
            if let r = announceAdded { showBanner("Reminder set: \(r.title) (\(ClassReminder.formatLeadTime(minutes: r.leadMinutes)) before).", isError: false) }
            return
        }
        let status = await reminderScheduler.sync(reminders: reminders, requestPermission: requestPermission, now: clock)
        switch status {
        case .scheduled:
            notificationsDenied = false
            if bannerShowsNotificationSettings {
                bannerShowsNotificationSettings = false
                bannerMessage = nil
            }
            if let r = announceAdded { showBanner("Reminder set: \(r.title) (\(ClassReminder.formatLeadTime(minutes: r.leadMinutes)) before).", isError: false) }
        case .permissionDenied:
            notificationsDenied = true
            if requestPermission {
                showBanner("Reminder saved locally. Enable Notifications for Tertia in System Settings.", isError: true)
                bannerShowsNotificationSettings = true
            }
        case .permissionPending:
            notificationsDenied = false
            if requestPermission {
                showBanner("Reminder saved locally. Approve Notifications for Tertia to receive alerts.", isError: true)
                bannerShowsNotificationSettings = true
            }
        case .unavailable(let reason):
            notificationsDenied = false
            if announceAdded != nil {
                showBanner("Reminder saved locally (\(reason)).", isError: false)
            }
        }
    }

    public func openReminderTarget(clubId: Int, date: String) {
        isRemindersOpen = false
        guard let club = availableClubs.first(where: { $0.id == clubId }) else {
            showBanner("Switch accounts or sign out to view club \(clubId).", isError: true)
            return
        }
        openReminderClassKey = nil
        clearLateConfirm()
        selectedDate = max(date, LondonCalendar.londonTodayIso(now: nowOverride ?? Date()))
        if preferences.clubId != club.id {
            selectClub(club)
        } else {
            Task { await load(forceRefresh: false) }
        }
    }

    /// Persists through the cross-process `updatePreferences` first and adopts the committed result; a failed save keeps
    /// the current preferences, skips `onStateChanged`, and shows an error, while a failed widget-mirror write keeps the
    /// committed change and shows a warning. A club change discards in-flight loads, swaps in that club's cached
    /// snapshot (or none), and loads it, never showing the old club's rows.
    private func updatePrefs(_ mutate: (inout TertiaPreferences) -> Void) { savePrefs { let saved = try store.updatePreferences(mutate); return (saved.preferences, saved.mirrorError, nil) } }

    private func savePrefs(_ save: () throws -> (preferences: TertiaPreferences, mirrorError: Error?, warning: KeychainError?)) {
        isClubMenuOpen = false
        let previousClubId = preferences.clubId
        do {
            let saved = try save()
            preferences = saved.preferences
            let warnings = saved.warning.map { [$0] } ?? []
            if let mirrorError = saved.mirrorError { showBanner("Saved, but updating the widget copy failed: \(mirrorError.localizedDescription)", warnings: warnings, isError: true) }
            else if !warnings.isEmpty { showBanner("Saved.", warnings: warnings, isError: true) }
        } catch {
            showBanner("Could not save preferences: \(error.localizedDescription)", isError: true); return
        }
        if preferences.clubId != previousClubId {
            invalidateLoads()
            snapshot = store.loadSnapshot(clubId: preferences.clubId)
            errorMessage = nil; openReminderClassKey = nil; clearLateConfirm()
            Task { await load(forceRefresh: false) }
        }
        onStateChanged?()
    }

    /// Ignores errors (including 401) from a session that is no longer the signed-in one. A request refused because the
    /// Keychain account changed reloads that account instead of reporting a failure.
    private func handleBookingError(_ error: Error, for session: MemberSession) {
        guard isShown(session) else { return }
        if (error as? BookingClientError) == .sessionSuperseded {
            reloadLocalState(); showBanner(error.localizedDescription, isError: false); return
        }
        let expiry = BookingClientError.isUnauthorized(error) ? expireLocally(session) : nil
        showBanner([error.localizedDescription, expiry?.summary].compactMap { $0 }.joined(separator: " "), isError: true)
    }

    /// Applies an expiry of `session` (running it unless `outcome` already reports it): `.cleared` signs the UI out and
    /// notifies other surfaces, `.superseded` reloads the newer account, and `.failed` keeps the still-stored session
    /// visible with unknown bookings. The caller's banner carries `summary`, which names any cache error and Keychain
    /// warning of every outcome.
    @discardableResult
    private func expireLocally(_ session: MemberSession, outcome: SessionExpiryOutcome? = nil) -> SessionExpiryOutcome {
        let expiry = outcome ?? store.expireSession(for: session, keychain: keychain)
        switch expiry {
        case .cleared:
            isAccountOpen = true
            showSignedOut()
        case .superseded:
            reloadLocalState()
        case .failed:
            bookings = nil; clearLateConfirm()
            bookingsGeneration &+= 1
            // The rejected token's cached bookings were invalidated on disk despite the failed delete: refresh the widget.
            if expiry.didMutateDisk { onStateChanged?() }
        }
        return expiry
    }

    /// Whether `session` is the account this menu shows (token and owner: a replaced owner reusing a token is another account).
    private func isShown(_ session: MemberSession) -> Bool { memberSession?.token == session.token && memberSession?.ownerKey == session.ownerKey }

    private func clearLateConfirm() { confirmLateCancelId = nil; confirmLateCancelOwnerKey = nil; confirmLateCancelEntries = nil }

    /// `--self-test-mainactor` check: `model` uses the throwaway store folder and a `club.tertia.macos.selftest.*`
    /// Keychain service, never the user's real ones.
    public static func verifySelfTestIsolation(model: ScheduleViewModel, expectedStoreDirectory: URL) -> Bool {
        model.store.primaryDirectoryURL.standardizedFileURL == expectedStoreDirectory.standardizedFileURL
            && model.keychain.service.hasPrefix("club.tertia.macos.selftest.") && model.keychain.service != KeychainStore().service
    }

    public static let notificationsPaneURL = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!

    public static func notificationSettingsURL(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> URL {
        let id = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedId = (id?.isEmpty == false) ? id! : "club.tertia.macos"
        var comps = URLComponents(url: notificationsPaneURL, resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "id", value: resolvedId)]
        return comps.url ?? notificationsPaneURL
    }

    public func openNotificationSettingsScreen() {
        if let openNotificationSettingsHandler {
            openNotificationSettingsHandler()
            return
        }
        let primary = Self.notificationSettingsURL()
        if !NSWorkspace.shared.open(primary) {
            _ = NSWorkspace.shared.open(Self.notificationsPaneURL)
        }
    }

    public func refreshCLIStatus() { cliInstallStatus = cliInstaller.status() }

    public func installCLI() {
        do {
            let res = try cliInstaller.install()
            refreshCLIStatus()
            showBanner("\(res.replaced ? "Updated" : "Installed") 'tertia' at \(CLIInstaller.displayPath(res.linkURL)).", isError: false)
        } catch {
            refreshCLIStatus()
            showBanner(error.localizedDescription, isError: true)
        }
    }

    public func uninstallCLI() {
        do {
            let removed = try cliInstaller.uninstall()
            refreshCLIStatus()
            if removed.isEmpty {
                showBanner("Command-line tool is not installed.", isError: false)
            } else {
                let paths = removed.map { CLIInstaller.displayPath($0) }.joined(separator: ", ")
                showBanner("Removed 'tertia' from \(paths).", isError: false)
            }
        } catch {
            refreshCLIStatus()
            showBanner(error.localizedDescription, isError: true)
        }
    }

    public static let calendarSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")!

    public func openCalendarSettingsScreen() {
        if let openCalendarSettingsHandler {
            openCalendarSettingsHandler()
            return
        }
        _ = NSWorkspace.shared.open(Self.calendarSettingsURL)
    }

    public func refreshCalendarState() {
        guard let calendarSync else {
            calendarAccessState = .unavailable
            availableCalendars = []
            return
        }
        let state = calendarSync.accessState()
        calendarAccessState = state
        availableCalendars = state == .authorized ? calendarSync.availableCalendars() : []
        if state == .authorized && bannerShowsCalendarSettings {
            bannerShowsCalendarSettings = false
            bannerMessage = nil
        }
    }

    public func setCalendarSyncEnabled(_ enabled: Bool) {
        updatePrefs { $0.calendarSyncEnabled = enabled }
        refreshCalendarState()
    }

    public func selectCalendar(identifier: String?) {
        updatePrefs { $0.calendarIdentifier = identifier }
    }

    public func connectCalendarAccess() async {
        guard let calendarSync else { return }
        let state = await calendarSync.requestAccess()
        refreshCalendarState()
        if state == .denied {
            showBanner("Calendar access is denied. Enable Calendars for Tertia in System Settings.", isError: true)
            bannerShowsCalendarSettings = true
        }
    }

    private func syncCalendarAfterClassAction(expectedCancel: Bool, classId: Int, member: MemberSession,
                                              bookedRow: ClassSession?, bookedClubId: Int, bookedClubName: String,
                                              cancelStart: Date?) async -> (suffix: String?, promptSettings: Bool) {
        guard let calendarSync, let ownerKey = member.ownerKey else { return (nil, false) }
        if expectedCancel {
            let result = await calendarSync.removeCancelledClass(classId: classId, ownerKey: ownerKey, startAt: cancelStart, requestPermission: false, store: store)
            refreshCalendarState()
            if case .removed(let n) = result, n > 0 { return (" · Removed from Calendar", false) }
            return (nil, false)
        }
        guard preferences.calendarSyncEnabled else { return (nil, false) }
        let syncedRow = bookings?.bookings.first { $0.id == classId }
        let payload: CalendarBookingPayload? = if let bookedRow {
            CalendarBookingPayload.make(session: bookedRow, clubId: bookedClubId, clubName: bookedClubName)
        } else if let syncedRow {
            CalendarBookingPayload.make(booking: syncedRow, clubId: bookedClubId, session: nil)
        } else { nil }
        guard let payload else { return (nil, false) }
        let result = await calendarSync.syncBookedClass(payload, ownerKey: ownerKey, calendarIdentifier: preferences.calendarIdentifier, requestPermission: true, store: store)
        refreshCalendarState()
        switch result {
        case .added, .updated: return (" · Added to Calendar", false)
        case .permissionDenied: return (" · Enable Calendars in System Settings.", true)
        default: return (nil, false)
        }
    }

    private func showBanner(_ message: String, isError: Bool) {
        bannerClearsUnreadableCredential = false
        bannerShowsNotificationSettings = false
        bannerShowsCalendarSettings = false
        bannerMessage = message
        bannerIsError = isError
    }

    public func dismissBanner() {
        let shouldClear = bannerClearsUnreadableCredential
        bannerClearsUnreadableCredential = false
        bannerShowsNotificationSettings = false
        bannerShowsCalendarSettings = false
        bannerMessage = nil
        clearLateConfirm()
        guard shouldClear, !isAccountBusy else { return }
        do {
            let result = try store.clearSession(expectedSession: nil, keychain: keychain)
            onStateChanged?()
            if let cacheError = result.cacheError {
                showBanner("Cleared stale sign-in, but clearing cached bookings failed: \(cacheError.localizedDescription)", warnings: result.warning.map { [$0] } ?? [], isError: true)
            } else if let warning = result.warning {
                showBanner(warning.localizedDescription, isError: true)
            }
        } catch {
            showBanner("Could not clear stale sign-in: \(error.localizedDescription)", isError: true)
        }
    }

    /// `message` followed by every Keychain warning (never hidden by another error); any warning makes it an error banner.
    private func showBanner(_ message: String, warnings: [KeychainError], isError: Bool) {
        showBanner(([message] + warnings.map(\.localizedDescription)).joined(separator: " "), isError: isError || !warnings.isEmpty)
    }

    private func showMirrorWarning(_ error: Error) {
        showBanner("Saved, but updating the widget copy failed: \(error.localizedDescription)", isError: true)
    }

    private func persist(_ action: String, _ body: () throws -> Void) {
        do { try body() } catch { showBanner("Could not \(action): \(error.localizedDescription)", isError: true) }
    }

    /// Realigns the saved club to the account in the Keychain under the store lock (`alignPreferencesToCurrentAccount`:
    /// a member's timetable clubs, or the 17 public clubs when signed out), so it never overwrites a newer valid CLI
    /// choice, and recomputes the no-clubs error. Entering the no-clubs state or changing club discards in-flight
    /// loads. Returns whether the timetable must be loaded again (club changed, or the account left the no-clubs state).
    @discardableResult
    private func applyClubAlignment() -> Bool {
        alignmentSaveError = nil; alignmentMirrorError = nil
        let aligned: (preferences: TertiaPreferences, alignment: ClubAlignment, mirrorError: Error?)
        do {
            let read = try store.alignPreferencesToCurrentAccount(keychain: keychain)
            // Another process switched accounts in between: the next reload aligns for that account.
            guard (read.session?.token, read.session?.ownerKey) == (memberSession?.token, memberSession?.ownerKey) else { return false }
            // The same locked read's catalog: the 17 public clubs when signed out, the public catalog when signed in.
            if read.session == nil { signedOutCatalog = read.catalog } else { clubCatalog = read.catalog }
            aligned = (read.preferences, read.alignment, read.mirrorError)
        } catch {
            alignmentSaveError = error
            showBanner("Could not save preferences: \(error.localizedDescription)", isError: true); return false
        }
        return adoptAlignment(aligned)
    }

    /// Adopts a realigned club read for the shown account: preferences, the no-clubs error, and (when the club changed)
    /// that club's snapshot, discarding in-flight loads. Returns whether the timetable must be loaded again.
    @discardableResult
    private func adoptAlignment(_ aligned: (preferences: TertiaPreferences, alignment: ClubAlignment, mirrorError: Error?)) -> Bool {
        let wasNoneEntitled = errorMessage == Self.noClubsMessage
        let previousClubId = preferences.clubId
        preferences = aligned.preferences
        if let mirrorError = aligned.mirrorError { alignmentMirrorError = mirrorError; showMirrorWarning(mirrorError) }
        if aligned.alignment == .noneEntitled {
            if snapshot != nil || !wasNoneEntitled { invalidateLoads() }
            snapshot = nil; errorMessage = Self.noClubsMessage
            return false
        }
        if wasNoneEntitled { errorMessage = nil }
        guard preferences.clubId != previousClubId else { return wasNoneEntitled }
        invalidateLoads()
        snapshot = store.loadSnapshot(clubId: preferences.clubId)
        return true
    }
}

private struct DateStripOffsetKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// A lock-guarded string shared with the `@Sendable` authorization that runs under `.mutation.lock`.
private final class DateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String
    init(_ value: String) { stored = value }
    var value: String {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
}

public struct MenuBarScheduleView: View {
    @ObservedObject public var model: ScheduleViewModel
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.openURL) private var openURL
    public let onQuit: (() -> Void)?
    public let staticPreview: Bool
    public let previewNow: Date?

    /// `staticPreview` only freezes the clock at `previewNow` and skips appearance and notification side effects; every
    /// control is the shipped one (see `controlSummary`).
    public init(model: ScheduleViewModel, onQuit: (() -> Void)? = nil, staticPreview: Bool = false, previewNow: Date? = nil) {
        self.model = model; self.onQuit = onQuit; self.staticPreview = staticPreview; self.previewNow = previewNow
    }

    /// The controls this menu draws: date pills in the strip, rows in the club picker, and whether the header has Quit.
    public var controlSummary: (datePills: Int, clubRows: Int, hasQuit: Bool) {
        (LondonCalendar.dateStrip(days: Self.dateStripDays, now: previewNow ?? Date()).count, model.availableClubs.count, onQuit != nil)
    }

    /// A live menu redraws itself at every local badge or visibility boundary (no timers, no network) and, once London
    /// midnight passes while it is open, moves to today and reloads the public timetable (zero private calls); a static
    /// preview renders once at `previewNow`.
    public var body: some View {
        // One read of the account's stored timetables per render pass, shared by the redraw boundaries, the list, the
        // empty state, and every card.
        let index = model.entitledTimetableIndex()
        return Group {
            if staticPreview {
                content(now: previewNow ?? Date(), index: index)
            } else {
                TimelineView(.explicit(model.upcomingBoundaryDates(index: index))) { context in
                    content(now: context.date, index: index)
                        .task(id: LondonCalendar.londonTodayIso(now: context.date)) { await model.rolloverMidnightIfNeeded(now: context.date) }
                }
            }
        }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name(SharedStateStore.stateChangedNotification)).receive(on: RunLoop.main)) { _ in
            if !staticPreview { model.syncFromDisk() }
        }
        .onAppear {
            // Every appearance reloads disk state, re-checks notifications, and runs one cache-aware public load.
            guard !staticPreview else { return }
            model.handleAppear()
            Task { await model.reconcileReminders(requestPermission: false) }
            Task { await model.load(forceRefresh: false) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard !staticPreview else { return }
            model.refreshCLIStatus()
            model.refreshCalendarState()
            Task { await model.reconcileReminders(requestPermission: false) }
        }
    }

    private func content(now: Date, index: SharedStateStore.EntitledTimetableIndex?) -> some View {
        let activeScheme = model.themeOverride ?? systemScheme
        let palette = TertiaPalette.resolve(activeScheme)
        let items = model.filteredClasses(index: index, now: now)

        return ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                headerBar(palette: palette, activeScheme: activeScheme, now: now)
                Divider().overlay(palette.border)
                if model.isAccountOpen { accountSection(palette: palette); Divider().overlay(palette.border) }
                if let banner = model.bannerMessage { bannerBar(text: banner, palette: palette); Divider().overlay(palette.border) }
                controlsSection(palette: palette, now: now)
                Divider().overlay(palette.border)
                scheduleBody(items: items, index: index, palette: palette, now: now)
                Divider().overlay(palette.border)
                footerBar(count: items.count, palette: palette, now: now)
            }

            if model.isClubMenuOpen {
                Color.black.opacity(0.001).ignoresSafeArea()
                    .onTapGesture { withAnimation(.easeOut(duration: 0.12)) { model.isClubMenuOpen = false } }

                ClubDropdownPanel(
                    clubs: model.availableClubs,
                    selectedClubId: model.preferences.clubId,
                    palette: palette,
                    frozen: staticPreview,
                    onSelect: { club in withAnimation(.easeOut(duration: 0.12)) { model.selectClub(club) } }
                )
                .padding(.top, 46)
                .padding(.leading, 42)
                .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .topLeading)))
            }
        }
        .frame(width: Self.popoverWidth, height: Self.popoverHeight)
        .tertiaSurface(fill: palette.canvas, border: staticPreview ? palette.border : .clear, radius: staticPreview ? TertiaMetrics.containerRadius : 0)
        .environment(\.colorScheme, activeScheme)
    }

    private func headerBar(palette: TertiaPalette, activeScheme: ColorScheme, now: Date) -> some View {
        let reminderCount = model.upcomingReminders(now: now).count
        return HStack(spacing: 8) {
            HStack(spacing: 8) {
                TertiaBrandMark(size: 20, color: palette.ink)
                Button {
                    withAnimation(.easeOut(duration: 0.14)) { model.isAccountOpen = false; model.isRemindersOpen = false; model.isClubMenuOpen.toggle() }
                } label: {
                    HStack(spacing: 5) {
                        Text(model.preferences.clubName).font(.system(size: 13.5, weight: .semibold)).lineLimit(1)
                        Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                            .rotationEffect(.degrees(model.isClubMenuOpen ? 180 : 0)).foregroundStyle(palette.muted)
                    }
                    .foregroundStyle(palette.ink).padding(.horizontal, 10).frame(height: 28)
                    .tertiaSurface(fill: palette.pillSurface, border: model.isClubMenuOpen ? palette.ink.opacity(0.35) : palette.border, radius: 7)
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain).help("Select club")
            }
            Spacer(minLength: 8)
            HStack(spacing: 5) {
                Button {
                    withAnimation(.easeOut(duration: 0.14)) { model.isAccountOpen.toggle(); model.isRemindersOpen = false; model.isClubMenuOpen = false }
                } label: {
                    if let session = model.memberSession {
                        Text(session.initials)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.ink)
                            .frame(width: 28, height: 28)
                            .tertiaSurface(fill: palette.pillSurface, border: model.isAccountOpen ? palette.ink.opacity(0.35) : palette.border, radius: 7)
                            .overlay(alignment: .topTrailing) {
                                Circle().fill(palette.openStatus).frame(width: 7, height: 7)
                                    .overlay(Circle().stroke(palette.canvas, lineWidth: 1.5))
                                    .offset(x: 2, y: -2)
                            }
                    } else {
                        Text("Sign in")
                            .font(.system(size: 12, weight: .medium)).lineLimit(1)
                            .foregroundStyle(model.isAccountOpen ? palette.ink : palette.muted)
                            .padding(.horizontal, 10).frame(height: 28)
                            .tertiaSurface(fill: palette.pillSurface, border: model.isAccountOpen ? palette.ink.opacity(0.35) : .clear, radius: 7)
                    }
                }
                .buttonStyle(.plain)
                .help(model.memberSession.map { "\($0.name) (\($0.email))" } ?? "Sign in to Third Space")
                .layoutPriority(1)

                Button {
                    withAnimation(.easeOut(duration: 0.14)) { model.isRemindersOpen.toggle(); model.isAccountOpen = false; model.isClubMenuOpen = false }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: reminderCount > 0 || model.isRemindersOpen ? "bell.fill" : "bell")
                            .font(.system(size: 12.5, weight: .medium))
                        if reminderCount > 0 {
                            Text("\(reminderCount)").font(.system(size: 11.5, weight: .semibold, design: .monospaced)).monospacedDigit()
                        }
                    }
                    .foregroundStyle(model.isRemindersOpen ? palette.ink : (reminderCount > 0 ? palette.warningStatus : palette.muted))
                    .padding(.horizontal, reminderCount > 0 ? 9 : 0)
                    .frame(minWidth: 28).frame(height: 28)
                    .tertiaSurface(
                        fill: reminderCount > 0 ? palette.warningStatus.opacity(0.12) : palette.pillSurface,
                        border: model.isRemindersOpen ? palette.ink.opacity(0.35) : (reminderCount > 0 ? palette.warningStatus.opacity(0.4) : .clear),
                        radius: 7
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain).help("Class reminders")

                iconButton("arrow.clockwise", help: "Refresh schedule and bookings", palette: palette) { Task { await model.load(forceRefresh: true) } }
                    .disabled(model.isLoading).opacity(model.isLoading ? 0.45 : 1.0)
                settingsMenuButton(palette: palette, activeScheme: activeScheme)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    @ViewBuilder
    private func settingsMenuButton(palette: TertiaPalette, activeScheme: ColorScheme) -> some View {
        let icon = Image(systemName: "gearshape").font(.system(size: 13, weight: .medium)).frame(width: 28, height: 28)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(palette.pillSurface))
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .foregroundStyle(palette.muted)
        if staticPreview {
            icon
        } else {
            let installLabel = model.cliInstallStatus.isInstalled && !model.cliInstallStatus.isCurrent
                ? "Update 'tertia' in PATH" : "Install 'tertia' in PATH"
            Menu {
                Button { model.toggleTheme() } label: {
                    Label(activeScheme == .dark ? "Switch to Light Mode" : "Switch to Dark Mode", systemImage: activeScheme == .dark ? "sun.max" : "moon")
                }
                Button {
                    if let url = URL(string: "https://www.thirdspace.london/timetable/?location_id=\(model.preferences.clubId)") { openURL(url) }
                } label: {
                    Label("Open on thirdspace.london", systemImage: "arrow.up.right.square")
                }

                Divider()

                Button {
                    model.setCalendarSyncEnabled(!model.preferences.calendarSyncEnabled)
                } label: {
                    if model.preferences.calendarSyncEnabled {
                        Label("Add Bookings to Calendar", systemImage: "checkmark")
                    } else {
                        Text("Add Bookings to Calendar")
                    }
                }

                if model.preferences.calendarSyncEnabled {
                    if model.calendarAccessState == .authorized {
                        Menu("Calendar") {
                            Button {
                                model.selectCalendar(identifier: nil)
                            } label: {
                                if model.preferences.calendarIdentifier == nil {
                                    Label("System Default", systemImage: "checkmark")
                                } else {
                                    Text("System Default")
                                }
                            }
                            if !model.availableCalendars.isEmpty { Divider() }
                            ForEach(model.availableCalendars) { cal in
                                Button {
                                    model.selectCalendar(identifier: cal.id)
                                } label: {
                                    let text = "\(cal.title) (\(cal.sourceTitle))"
                                    if model.preferences.calendarIdentifier == cal.id {
                                        Label(text, systemImage: "checkmark")
                                    } else {
                                        Text(text)
                                    }
                                }
                            }
                        }
                    } else if model.calendarAccessState == .notDetermined {
                        Button("Connect Calendar...") { Task { await model.connectCalendarAccess() } }
                    } else if model.calendarAccessState == .denied {
                        Button("Open Calendar Settings...") { model.openCalendarSettingsScreen() }
                    }
                }

                Divider()

                Button {
                    model.installCLI()
                } label: {
                    if model.cliInstallStatus.isCurrent {
                        Label(installLabel, systemImage: "checkmark")
                    } else {
                        Text(installLabel)
                    }
                }
                .disabled(model.cliInstallStatus.isCurrent)

                Button(role: .destructive) {
                    model.uninstallCLI()
                } label: {
                    Text("Remove 'tertia' from PATH")
                }
                .disabled(!model.cliInstallStatus.isInstalled)

                if let onQuit {
                    Divider()
                    Button("Quit Tertia", action: onQuit)
                }
            } label: {
                icon
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().help("Settings")
        }
    }

    private func iconButton(_ icon: String, help: String, palette: TertiaPalette, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 13, weight: .medium)).frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(palette.pillSurface))
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain).foregroundStyle(palette.muted).help(help)
    }

    @ViewBuilder
    private func accountSection(palette: TertiaPalette) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            if let session = model.memberSession {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.name).font(.system(size: 13.5, weight: .medium)).foregroundStyle(palette.ink)
                        Text(session.email).font(.system(size: 12)).foregroundStyle(palette.muted)
                    }
                    Spacer()
                    Button("Sign out") { model.signOut() }
                        .disabled(model.isAuthBusy || model.busyClassId != nil)
                        .buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(palette.ink)
                        .padding(.horizontal, 11).padding(.vertical, 6)
                        .tertiaSurface(fill: palette.card, border: palette.border, radius: TertiaMetrics.pillRadius)
                }
            } else {
                HStack(spacing: 7) {
                    TextField("Third Space email", text: $model.emailInput)
                        .textFieldStyle(.plain).focusEffectDisabled().font(.system(size: 13)).foregroundStyle(palette.ink)
                        .padding(.horizontal, 9).padding(.vertical, 7)
                        .tertiaSurface(fill: palette.card, border: palette.border, radius: TertiaMetrics.pillRadius)

                    SecureField("Password", text: $model.passwordInput)
                        .textFieldStyle(.plain).focusEffectDisabled().font(.system(size: 13)).foregroundStyle(palette.ink)
                        .onSubmit { Task { await model.signIn() } }
                        .padding(.horizontal, 9).padding(.vertical, 7)
                        .tertiaSurface(fill: palette.card, border: palette.border, radius: TertiaMetrics.pillRadius)
                }
                HStack {
                    Spacer()
                    Button { Task { await model.signIn() } } label: {
                        Text(model.isAuthBusy ? "Signing in..." : "Sign In")
                            .font(.system(size: 12, weight: .semibold)).foregroundStyle(palette.pillSelectedText)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(palette.pillSelected))
                    }
                    .buttonStyle(.plain).disabled(model.isAuthBusy || model.busyClassId != nil)
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10).background(palette.pillSurface)
    }

    private func bannerBar(text: String, palette: TertiaPalette) -> some View {
        let accent = model.bannerIsError || model.confirmLateCancelId.map(model.isConfirmingLateCancel) == true ? palette.warningStatus : palette.openStatus
        return HStack(alignment: .top, spacing: 7) {
            Circle().fill(accent).frame(width: 7, height: 7).padding(.top, 5)
            Text(text).font(.system(size: 12)).foregroundStyle(palette.ink).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if model.bannerShowsNotificationSettings || model.bannerShowsCalendarSettings {
                Button {
                    if model.bannerShowsCalendarSettings { model.openCalendarSettingsScreen() }
                    else { model.openNotificationSettingsScreen() }
                } label: {
                    Text("Open Settings")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(accent)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .tertiaSurface(fill: accent.opacity(0.14), border: accent.opacity(0.4), radius: 6)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
            }
            Button { model.dismissBanner() } label: {
                Image(systemName: "xmark").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(palette.faint).padding(.top, 2)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14).padding(.vertical, 7).background(accent.opacity(0.08))
    }

    private func controlsSection(palette: TertiaPalette, now: Date) -> some View {
        return VStack(alignment: .leading, spacing: 9) {
            if model.isRemindersOpen {
                RemindersOverviewPanel(model: model, palette: palette, now: now)
            }

            dateStripSection(palette: palette, now: now)

            HStack(spacing: 6) {
                HStack(spacing: 3) {
                    ForEach(SchedulePeriod.allCases, id: \.self) { period in
                        let active = model.preferences.period == period
                        Button { model.selectPeriod(period) } label: {
                            Text(period.shortLabel).font(.system(size: 12, weight: .medium)).padding(.horizontal, 9).padding(.vertical, 5)
                                .foregroundStyle(active ? palette.pillSelectedText : palette.muted)
                                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(active ? palette.pillSelected : .clear))
                        }.buttonStyle(.plain)
                    }
                }
                .padding(3).background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(palette.pillSurface))

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 11.5)).foregroundStyle(palette.faint)
                    if staticPreview { // a frozen field: the same text and font, without an editor or a blinking cursor
                        Text(model.preferences.searchQuery.isEmpty ? "Class or coach" : model.preferences.searchQuery).font(.system(size: 13))
                            .foregroundStyle(model.preferences.searchQuery.isEmpty ? palette.faint : palette.ink).frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        TextField("Class or coach", text: Binding(get: { model.preferences.searchQuery }, set: { model.updateSearch($0) }))
                            .textFieldStyle(.plain).focusEffectDisabled().font(.system(size: 13)).foregroundStyle(palette.ink)
                    }
                    if !model.preferences.searchQuery.isEmpty {
                        Button { model.updateSearch("") } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(palette.faint) }
                            .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 9).padding(.vertical, 6).tertiaSurface(fill: palette.pillSurface, border: palette.border, radius: 9)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private func dateStripSection(palette: TertiaPalette, now: Date) -> some View {
        let days = LondonCalendar.dateStrip(days: Self.dateStripDays, now: now)
        let viewportWidth = Self.popoverWidth - 28
        let strideWidth: CGFloat = 56
        let contentWidth = CGFloat(days.count) * 50 + CGFloat(max(0, days.count - 1)) * 6
        let maxOffset = max(0, contentWidth - viewportWidth)
        let offset = staticPreview ? 0 : min(max(model.dateScrollOffset, 0), maxOffset)
        let canLeft = !staticPreview && offset > 4
        let canRight = staticPreview ? days.count > 7 : offset < maxOffset - 4
        let selectedIso = model.effectiveSelectedDate(now: now)

        func stripContent(trackOffset: Bool) -> some View {
            HStack(spacing: 6) {
                ForEach(Array(days.enumerated()), id: \.offset) { idx, day in
                    Button { model.selectDate(day.iso) } label: {
                        dayPill(day: day, selected: day.iso == selectedIso, palette: palette)
                    }
                    .buttonStyle(.plain).disabled(model.isDaySwitchLocked).id(idx)
                }
            }
            .background {
                if trackOffset {
                    GeometryReader { geo in
                        Color.clear.preference(key: DateStripOffsetKey.self, value: -geo.frame(in: .named("dateStrip")).minX)
                    }
                }
            }
        }

        return Group {
            if staticPreview {
                PreviewableScroll(axis: .horizontal, frozen: true) { stripContent(trackOffset: false) }
                    .frame(height: 48)
                    .overlay(alignment: .trailing) {
                        if canRight {
                            dateStripEdgeFade(leading: false, palette: palette)
                            Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(palette.ink.opacity(0.85))
                                .frame(width: 26, height: 48)
                        }
                    }
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        stripContent(trackOffset: true)
                    }
                    .coordinateSpace(name: "dateStrip")
                    .frame(height: 48)
                    .onPreferenceChange(DateStripOffsetKey.self) { val in
                        let clamped = min(max(val, 0), maxOffset)
                        if abs(clamped - model.dateScrollOffset) > 1 { model.dateScrollOffset = clamped }
                    }
                    .onChange(of: selectedIso) { _, nextIso in
                        guard let targetIdx = days.firstIndex(where: { $0.iso == nextIso }) else { return }
                        let pillLeft = CGFloat(targetIdx) * strideWidth
                        if pillLeft < offset || pillLeft + 50 > offset + viewportWidth {
                            withAnimation(.easeOut(duration: 0.22)) { proxy.scrollTo(targetIdx, anchor: .center) }
                        }
                    }
                    .overlay(alignment: .leading) {
                        if canLeft {
                            dateStripEdgeFade(leading: true, palette: palette)
                            Button {
                                let target = max(0, Int(ceil(offset / strideWidth)) - 3)
                                withAnimation(.easeOut(duration: 0.22)) { proxy.scrollTo(target, anchor: .leading) }
                            } label: {
                                Image(systemName: "chevron.left").font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(palette.ink.opacity(0.85))
                                    .frame(width: 26, height: 48).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).help("Earlier days")
                        }
                    }
                    .overlay(alignment: .trailing) {
                        if canRight {
                            dateStripEdgeFade(leading: false, palette: palette)
                            Button {
                                let rightEdgeIdx = Int(floor((offset + viewportWidth) / strideWidth))
                                let target = min(days.count - 1, rightEdgeIdx + 2)
                                withAnimation(.easeOut(duration: 0.22)) { proxy.scrollTo(target, anchor: .trailing) }
                            } label: {
                                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(palette.ink.opacity(0.85))
                                    .frame(width: 26, height: 48).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).help("Later days")
                        }
                    }
                }
            }
        }
    }

    private func dateStripEdgeFade(leading: Bool, palette: TertiaPalette) -> some View {
        let colors = leading
            ? [palette.canvas.opacity(0.95), palette.canvas.opacity(0.72), palette.canvas.opacity(0)]
            : [palette.canvas.opacity(0), palette.canvas.opacity(0.72), palette.canvas.opacity(0.95)]
        return LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
            .frame(width: 36, height: 48)
            .allowsHitTesting(false)
    }

    public static let popoverWidth: CGFloat = 436
    public static let popoverHeight: CGFloat = 620
    /// Days in the date strip, shipped menu and README previews alike.
    public static let dateStripDays = 10

    private func dayPill(day: DateEntry, selected: Bool, palette: TertiaPalette) -> some View {
        VStack(spacing: 1) {
            Text(day.weekday).font(.system(size: 10, weight: .medium, design: .monospaced)).tracking(0.8)
            Text(day.dayNumber).font(.system(size: 14, weight: .semibold, design: .monospaced)).monospacedDigit()
        }
        .frame(width: 50, height: 48)
        .foregroundStyle(selected ? palette.pillSelectedText : palette.muted)
        .tertiaSurface(fill: selected ? palette.pillSelected : palette.pillSurface, border: selected ? palette.pillSelected : palette.border, radius: 9)
    }

    @ViewBuilder
    private func scheduleBody(items: [ClassSession], index: SharedStateStore.EntitledTimetableIndex?, palette: TertiaPalette, now: Date) -> some View {
        if model.isLoading && items.isEmpty {
            VStack(spacing: 8) {
                Spacer(); ProgressView()
                Text("Loading public timetable...").font(.system(size: 13)).foregroundStyle(palette.muted)
                Spacer()
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = model.errorMessage, items.isEmpty {
            emptyState(title: "Schedule unavailable", detail: error, button: "Retry", palette: palette) { await model.retryPublicSchedule() }
        } else if items.isEmpty && !model.isShownDayCached(now: now) {
            emptyState(title: model.emptyScheduleMessage(index: index, now: now), detail: nil, button: "Load Schedule", palette: palette) { await model.load(forceRefresh: false) }
        } else if items.isEmpty {
            VStack { Spacer(); Text(model.emptyScheduleMessage(index: index, now: now)).font(.system(size: 14.5, design: .serif)).foregroundStyle(palette.muted); Spacer() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            PreviewableScroll(axis: .vertical, frozen: staticPreview) {
                LazyVStack(spacing: 7) { ForEach(items) { classCard(session: $0, index: index, palette: palette, now: now) } }
                    .padding(.horizontal, 14).padding(.vertical, 10)
            }
        }
    }

    private func emptyState(title: String, detail: String?, button: String, palette: TertiaPalette, action: @escaping @MainActor () async -> Void) -> some View {
        VStack(spacing: 10) {
            Spacer()
            Text(title).font(.system(size: 15.5, design: .serif)).foregroundStyle(palette.ink)
            if let detail { Text(detail).font(.system(size: 12.5)).foregroundStyle(palette.muted).multilineTextAlignment(.center) }
            Button { Task { await action() } } label: {
                Text(button).font(.system(size: 12.5, weight: .medium, design: .monospaced)).tracking(1.0)
                    .foregroundStyle(palette.ink).padding(.horizontal, 15).padding(.vertical, 7)
                    .tertiaSurface(fill: palette.pillSurface, border: palette.border, radius: TertiaMetrics.pillRadius)
            }.buttonStyle(.plain)
            Spacer()
        }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Actions need a session, known bookings, and an entitled club, and lock while another class or the account is busy.
    /// The button captures what it shows (book, cancel, or the late confirmation), the session token, and the club, so a
    /// click is refused if any of them changed. Cancel eligibility follows `BookingAuthorization.canCancel`, the same
    /// rule the action runs.
    @ViewBuilder
    private func classCard(session: ClassSession, index: SharedStateStore.EntitledTimetableIndex?, palette: TertiaPalette, now: Date) -> some View {
        let inputs = model.cardInputs(for: session, index: index, now: now)
        let action = model.classAction(for: session, index: index, inputs: inputs, now: now)
        let classReminders = model.reminders(for: session, now: now)
        let pickerOpen = model.isReminderPickerOpen(for: session)
        let showBell = !classReminders.isEmpty || model.canScheduleReminder(for: session, now: now)
        VStack(spacing: 4) {
            CompactClassCard(
                session: session, palette: palette, now: now, dense: false, expanded: true,
                isBooked: inputs.isBooked, isBusy: model.busyClassId == session.id,
                confirmingLateCancel: model.isConfirmingLateCancel(session.id), canCancelBooked: inputs.canCancelBooked,
                activeReminderLabels: classReminders.map { ClassReminder.formatLeadTime(minutes: $0.leadMinutes) },
                isReminderPickerOpen: pickerOpen,
                onToggleReminderPicker: showBell ? { withAnimation(.easeOut(duration: 0.12)) { model.toggleReminderPicker(for: session) } } : nil,
                onAction: action.map { action in { () -> Void in _ = Task { await action() } } }
            )
            if pickerOpen {
                ClassReminderDrawer(model: model, session: session, palette: palette, now: now, staticPreview: staticPreview)
            }
        }
    }

    private func footerBar(count: Int, palette: TertiaPalette, now: Date) -> some View {
        let statusText = model.footerStatusText(count: count, now: now)
        return HStack {
            Text(model.preferences.clubName.uppercased()).font(.system(size: 10.5, weight: .medium, design: .monospaced)).tracking(1.3).foregroundStyle(palette.faint)
            Spacer()
            Text(statusText).font(.system(size: 10.5, weight: .medium, design: .monospaced)).tracking(1.1).foregroundStyle(palette.faint)
        }
        .padding(.horizontal, 14).padding(.vertical, 8).background(palette.pillSurface)
    }
}

/// A scroll view in the live menu. A static preview (`ImageRenderer` cannot draw an AppKit scroll view) draws the same
/// content at scroll offset 0, clipped to the same viewport, so README screenshots show the shipped geometry.
struct PreviewableScroll<Content: View>: View {
    let axis: Axis.Set
    let frozen: Bool
    @ViewBuilder let content: Content

    var body: some View {
        if frozen {
            Color.clear.overlay(alignment: axis == .horizontal ? .leading : .top) {
                content.fixedSize(horizontal: axis == .horizontal, vertical: axis == .vertical)
            }
            .clipped()
        } else {
            ScrollView(axis, showsIndicators: false) { content }
        }
    }
}

struct ClubDropdownPanel: View {
    let clubs: [Club]
    let selectedClubId: Int
    let palette: TertiaPalette
    var frozen = false
    let onSelect: (Club) -> Void

    var body: some View {
        let content = VStack(spacing: 2) {
            ForEach(clubs) { club in
                let isSelected = club.id == selectedClubId
                Button { onSelect(club) } label: {
                    HStack(spacing: 8) {
                        Text(club.name).font(.system(size: 13.5, weight: isSelected ? .semibold : .regular)).foregroundStyle(palette.ink).lineLimit(1)
                        Spacer(minLength: 8)
                        if isSelected {
                            Image(systemName: "checkmark").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(palette.ink)
                        } else if !club.shortCode.isEmpty {
                            Text(club.shortCode).font(.system(size: 10, weight: .medium, design: .monospaced)).tracking(0.8).foregroundStyle(palette.faint)
                        }
                    }
                    .padding(.horizontal, 11).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(isSelected ? palette.pillSurface : .clear))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }.padding(6)

        PreviewableScroll(axis: .vertical, frozen: frozen) { content }.frame(width: 248, height: Self.height(clubCount: clubs.count))
        .tertiaSurface(fill: palette.card, border: palette.border, radius: TertiaMetrics.cardRadius)
        .shadow(color: .black.opacity(0.28), radius: 14, x: 0, y: 6)
    }

    /// The panel shows every club, scrolling past 9 rows.
    static func height(clubCount: Int) -> CGFloat { min(CGFloat(clubCount) * 34 + 12, 318) }
}
