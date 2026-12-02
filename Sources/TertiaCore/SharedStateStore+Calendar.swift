import Foundation

extension SharedStateStore {
    private static let calendarEventsFile = "calendar-events.json"
    private static let calendarEventsLock = ".calendar-events.lock"

    /// Reads tracked calendar event links from primary `calendar-events.json` (never mirrored to the widget).
    public func loadCalendarEventRecords(ownerKey: String? = nil, now: Date? = nil) -> [CalendarEventRecord] {
        (try? withFileLock(Self.calendarEventsLock) {
            let list = read([CalendarEventRecord].self, Self.calendarEventsFile) ?? []
            return list.filter { record in
                let matchesOwner = ownerKey == nil || record.ownerKey == ownerKey
                let matchesWindow = now == nil || record.endAt >= now!
                return matchesOwner && matchesWindow
            }
        }) ?? []
    }

    /// Saves or updates a booked-class calendar record under `.calendar-events.lock`, pruning entries older than 24h.
    public func upsertCalendarEventRecord(_ record: CalendarEventRecord, now: Date = Date()) throws {
        let cutoff = now.addingTimeInterval(-86_400)
        try withFileLock(Self.calendarEventsLock) {
            var current = (try readStrict([CalendarEventRecord].self, Self.calendarEventsFile) ?? [])
                .filter { $0.endAt >= cutoff && !($0.ownerKey == record.ownerKey && $0.classId == record.classId) }
            current.append(record)
            try writePrimaryFile(current, Self.calendarEventsFile)
        }
    }

    /// Removes and returns the stored calendar record matching `(ownerKey, classId)`.
    @discardableResult
    public func removeCalendarEventRecord(classId: Int, ownerKey: String, now: Date = Date()) throws -> CalendarEventRecord? {
        let cutoff = now.addingTimeInterval(-86_400)
        return try withFileLock(Self.calendarEventsLock) {
            let current = try readStrict([CalendarEventRecord].self, Self.calendarEventsFile) ?? []
            var removed: CalendarEventRecord?
            var kept: [CalendarEventRecord] = []
            for entry in current {
                if entry.ownerKey == ownerKey && entry.classId == classId {
                    removed = entry
                } else if entry.endAt >= cutoff {
                    kept.append(entry)
                }
            }
            if kept != current { try writePrimaryFile(kept, Self.calendarEventsFile) }
            return removed
        }
    }
}
