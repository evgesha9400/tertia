import Foundation

public struct CalendarOption: Equatable, Identifiable, Sendable {
    public let id, title, sourceTitle: String
    public let isDefault: Bool

    public init(id: String, title: String, sourceTitle: String, isDefault: Bool) {
        self.id = id; self.title = title; self.sourceTitle = sourceTitle; self.isDefault = isDefault
    }
}

public enum CalendarAccessState: Equatable, Sendable {
    case authorized, notDetermined, denied, unavailable
}

public enum CalendarSyncResult: Equatable, Sendable {
    case added(calendarTitle: String)
    case updated(calendarTitle: String)
    case removed(count: Int)
    case notFound
    case disabled
    case permissionPending
    case permissionDenied
    case unavailable(String)
    case failed(String)
}

public struct CalendarEventRecord: Codable, Equatable, Sendable {
    public let ownerKey, clubName, title, trainer, eventIdentifier, calendarIdentifier: String
    public let externalIdentifier: String?
    public let classId, clubId: Int
    public let startAt, endAt, createdAt: Date

    public init(ownerKey: String, classId: Int, clubId: Int, clubName: String, title: String, trainer: String,
                startAt: Date, endAt: Date, eventIdentifier: String, externalIdentifier: String?,
                calendarIdentifier: String, createdAt: Date = Date()) {
        self.ownerKey = ownerKey; self.classId = classId; self.clubId = clubId; self.clubName = clubName
        self.title = title; self.trainer = trainer; self.startAt = startAt; self.endAt = endAt
        self.eventIdentifier = eventIdentifier; self.externalIdentifier = externalIdentifier
        self.calendarIdentifier = calendarIdentifier; self.createdAt = createdAt
    }
}

public struct CalendarBookingPayload: Equatable, Sendable {
    public let classId, clubId, durationMinutes: Int
    public let clubName, title, trainer, location, eventTitle, notes, marker: String
    public let startAt, endAt: Date
    public let latitude, longitude: Double?
    public let url: URL?

    public static func marker(for classId: Int) -> String { "Tertia Booking: \(classId)" }

    public static func make(session: ClassSession, clubId: Int, clubName: String) -> CalendarBookingPayload? {
        guard case .exact(let startAt) = LondonCalendar.resolveLondonWallTime(dateIso: session.date, hhmm: session.startTime) else {
            return nil
        }
        let endAt: Date
        let duration: Int
        if session.durationMinutes > 0 {
            duration = session.durationMinutes
            endAt = startAt.addingTimeInterval(TimeInterval(duration * 60))
        } else if case .exact(let parsedEnd) = LondonCalendar.resolveLondonWallTime(dateIso: session.date, hhmm: session.endTime), parsedEnd > startAt {
            endAt = parsedEnd
            duration = max(1, Int(round(parsedEnd.timeIntervalSince(startAt) / 60)))
        } else {
            duration = 60
            endAt = startAt.addingTimeInterval(3600)
        }
        let resolvedClub = clubName.trimmingCharacters(in: .whitespacesAndNewlines)
        return build(
            classId: session.id,
            clubId: clubId,
            clubName: resolvedClub.isEmpty ? session.clubName : resolvedClub,
            title: session.title,
            trainer: session.trainer,
            startAt: startAt,
            endAt: endAt,
            durationMinutes: duration
        )
    }

    public static func make(booking: MemberBooking, clubId: Int?, session: ClassSession?) -> CalendarBookingPayload? {
        if let session {
            let fallbackClub = session.clubName.isEmpty ? booking.clubName : session.clubName
            return make(session: session, clubId: clubId ?? 0, clubName: fallbackClub)
        }
        guard case .exact(let startAt) = LondonCalendar.parseBookingStart(booking.startDate) else { return nil }
        return build(
            classId: booking.id,
            clubId: clubId ?? 0,
            clubName: booking.clubName,
            title: booking.title,
            trainer: booking.trainerName,
            startAt: startAt,
            endAt: startAt.addingTimeInterval(3600),
            durationMinutes: 60
        )
    }

    private static func build(classId: Int, clubId: Int, clubName: String, title: String, trainer: String,
                              startAt: Date, endAt: Date, durationMinutes: Int) -> CalendarBookingPayload {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTrainer = trainer.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanClub = clubName.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = cleanTrainer.isEmpty ? cleanTitle : "\(cleanTitle) with \(cleanTrainer)"
        let clubLabel = cleanClub.isEmpty ? "Third Space" : cleanClub
        let freeCancelCutoff = LondonCalendar.formatWeekdayTime(startAt.addingTimeInterval(-3 * 3600))
        let markerText = marker(for: classId)

        var lines = [
            "You've been booked into \(summary) at \(clubLabel).",
            "",
            "Club: Third Space \(clubLabel)",
        ]
        if !cleanTrainer.isEmpty { lines.append("Instructor: \(cleanTrainer)") }
        lines.append(contentsOf: [
            "Duration: \(durationMinutes) min",
            "Free cancel until \(freeCancelCutoff)",
            "Arrive 5 minutes before start.",
            "",
            markerText,
        ])

        let coords = ClubLocations.lookup(clubId: clubId > 0 ? clubId : nil, clubName: cleanClub)
        return CalendarBookingPayload(
            classId: classId, clubId: clubId, durationMinutes: durationMinutes,
            clubName: cleanClub, title: cleanTitle, trainer: cleanTrainer,
            location: ClubLocations.formattedLocation(clubId: clubId > 0 ? clubId : nil, clubName: cleanClub),
            eventTitle: summary, notes: lines.joined(separator: "\n"), marker: markerText,
            startAt: startAt, endAt: endAt, latitude: coords?.latitude, longitude: coords?.longitude,
            url: clubId > 0 ? URL(string: "https://www.thirdspace.london/timetable/?location_id=\(clubId)") : nil
        )
    }
}

public protocol BookingCalendarSyncing: Sendable {
    func accessState() -> CalendarAccessState
    func requestAccess() async -> CalendarAccessState
    func availableCalendars() -> [CalendarOption]
    func syncBookedClass(_ payload: CalendarBookingPayload, ownerKey: String, calendarIdentifier: String?,
                         requestPermission: Bool, store: SharedStateStore) async -> CalendarSyncResult
    func removeCancelledClass(classId: Int, ownerKey: String, startAt: Date?,
                              requestPermission: Bool, store: SharedStateStore) async -> CalendarSyncResult
}
