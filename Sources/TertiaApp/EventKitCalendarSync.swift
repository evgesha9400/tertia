import CoreLocation
import EventKit
import Foundation
import TertiaCore

public struct EventKitCalendarSync: BookingCalendarSyncing, Sendable {
    public static let live = EventKitCalendarSync()

    public static var isAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    public init() {}

    public func accessState() -> CalendarAccessState {
        guard Self.isAppBundle else { return .unavailable }
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: return .authorized
        case .notDetermined: return .notDetermined
        case .denied, .restricted, .writeOnly: return .denied
        @unknown default: return .denied
        }
    }

    public func requestAccess() async -> CalendarAccessState {
        let current = accessState()
        guard current == .notDetermined else { return current }
        _ = try? await EKEventStore().requestFullAccessToEvents()
        return accessState()
    }

    public func availableCalendars() -> [CalendarOption] {
        guard accessState() == .authorized else { return [] }
        let store = EKEventStore()
        let defaultId = store.defaultCalendarForNewEvents?.calendarIdentifier
        return store.calendars(for: .event)
            .filter(\.allowsContentModifications)
            .map { cal in
                CalendarOption(id: cal.calendarIdentifier, title: cal.title, sourceTitle: cal.source?.title ?? "Local", isDefault: cal.calendarIdentifier == defaultId)
            }
            .sorted { ($0.sourceTitle.localizedCaseInsensitiveCompare($1.sourceTitle) == .orderedSame) ? ($0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending) : ($0.sourceTitle.localizedCaseInsensitiveCompare($1.sourceTitle) == .orderedAscending) }
    }

    public func syncBookedClass(_ payload: CalendarBookingPayload, ownerKey: String, calendarIdentifier: String?,
                                requestPermission: Bool, store: SharedStateStore) async -> CalendarSyncResult {
        let auth = requestPermission ? await requestAccess() : accessState()
        switch auth {
        case .authorized: break
        case .notDetermined: return .permissionPending
        case .denied: return .permissionDenied
        case .unavailable: return .unavailable("Calendar sync requires running inside Tertia.app.")
        }

        let ek = EKEventStore()
        guard let targetCal = resolveCalendar(in: ek, preferredId: calendarIdentifier) else {
            return .failed("No writable calendar available.")
        }
        let existing = findEvent(in: ek, classId: payload.classId, ownerKey: ownerKey, windowStart: payload.startAt.addingTimeInterval(-900), windowEnd: payload.endAt.addingTimeInterval(900), store: store)
        let event = existing ?? EKEvent(eventStore: ek)
        event.calendar = targetCal
        event.title = payload.eventTitle
        event.startDate = payload.startAt
        event.endDate = payload.endAt
        event.timeZone = LondonCalendar.timeZone
        event.location = payload.location
        if let lat = payload.latitude, let lng = payload.longitude {
            let loc = EKStructuredLocation(title: payload.location)
            loc.geoLocation = CLLocation(latitude: lat, longitude: lng)
            event.structuredLocation = loc
        }
        event.notes = payload.notes
        event.url = payload.url
        event.availability = .busy

        do {
            try ek.save(event, span: .thisEvent, commit: true)
            let record = CalendarEventRecord(ownerKey: ownerKey, classId: payload.classId, clubId: payload.clubId, clubName: payload.clubName,
                                             title: payload.title, trainer: payload.trainer, startAt: payload.startAt, endAt: payload.endAt,
                                             eventIdentifier: event.eventIdentifier, externalIdentifier: event.calendarItemExternalIdentifier,
                                             calendarIdentifier: targetCal.calendarIdentifier)
            try? store.upsertCalendarEventRecord(record)
            return existing == nil ? .added(calendarTitle: targetCal.title) : .updated(calendarTitle: targetCal.title)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    public func removeCancelledClass(classId: Int, ownerKey: String, startAt: Date?,
                                     requestPermission: Bool, store: SharedStateStore) async -> CalendarSyncResult {
        let record = store.loadCalendarEventRecords(ownerKey: ownerKey).first { $0.classId == classId }
        let auth = requestPermission ? await requestAccess() : accessState()
        switch auth {
        case .authorized: break
        case .notDetermined: return record == nil ? .notFound : .permissionPending
        case .denied: return record == nil ? .notFound : .permissionDenied
        case .unavailable: return record == nil ? .notFound : .unavailable("Calendar sync requires running inside Tertia.app.")
        }

        let ek = EKEventStore()
        var matches: [String: EKEvent] = [:]
        if let id = record?.eventIdentifier, let byId = ek.event(withIdentifier: id) {
            matches[byId.eventIdentifier] = byId
        }
        if let ext = record?.externalIdentifier {
            for case let item as EKEvent in ek.calendarItems(withExternalIdentifier: ext) { matches[item.eventIdentifier] = item }
        }
        if let anchor = startAt ?? record?.startAt {
            let marker = CalendarBookingPayload.marker(for: classId)
            let pred = ek.predicateForEvents(withStart: anchor.addingTimeInterval(-1800), end: anchor.addingTimeInterval(7200), calendars: nil)
            for ev in ek.events(matching: pred) where ev.notes?.contains(marker) == true { matches[ev.eventIdentifier] = ev }
        }

        do {
            for ev in matches.values { try ek.remove(ev, span: .thisEvent, commit: false) }
            if !matches.isEmpty { try ek.commit() }
            _ = try? store.removeCalendarEventRecord(classId: classId, ownerKey: ownerKey)
            return matches.isEmpty ? .notFound : .removed(count: matches.count)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func resolveCalendar(in ek: EKEventStore, preferredId: String?) -> EKCalendar? {
        if let preferredId, let match = ek.calendar(withIdentifier: preferredId), match.allowsContentModifications { return match }
        if let def = ek.defaultCalendarForNewEvents, def.allowsContentModifications { return def }
        return ek.calendars(for: .event).first(where: \.allowsContentModifications)
    }

    private func findEvent(in ek: EKEventStore, classId: Int, ownerKey: String, windowStart: Date, windowEnd: Date, store: SharedStateStore) -> EKEvent? {
        if let record = store.loadCalendarEventRecords(ownerKey: ownerKey).first(where: { $0.classId == classId }) {
            if let byId = ek.event(withIdentifier: record.eventIdentifier) { return byId }
            if let ext = record.externalIdentifier, let byExt = ek.calendarItems(withExternalIdentifier: ext).compactMap({ $0 as? EKEvent }).first { return byExt }
        }
        let marker = CalendarBookingPayload.marker(for: classId)
        let pred = ek.predicateForEvents(withStart: windowStart, end: windowEnd, calendars: nil)
        return ek.events(matching: pred).first { $0.notes?.contains(marker) == true }
    }
}
