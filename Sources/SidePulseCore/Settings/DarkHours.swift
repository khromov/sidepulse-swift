import Foundation

/// A daily window in local time during which Agent Status devices stay dark.
public struct DarkHours: Sendable, Equatable {
    public static let minutesPerDay = 1440

    public var enabled = false
    public var startMinute = 0
    public var endMinute = 390
    /// The days a window starts on, 0 for Monday as in Python.
    public var weekdays = Set(0..<7)
    public var allowWaiting = false
    public var allowError = false

    public init() {}

    /// An overnight window belongs to the day it starts on, and equal times span 24 hours.
    public func isActive(at date: Date, calendar: Calendar = .current) -> Bool {
        guard enabled else { return false }
        let parts = calendar.dateComponents([.hour, .minute, .weekday], from: date)
        guard let hour = parts.hour, let minutes = parts.minute, let weekday = parts.weekday else { return false }
        let minute = hour * 60 + minutes
        // Calendar counts from Sunday = 1.
        let day = (weekday + 5) % 7
        if startMinute < endMinute { return weekdays.contains(day) && minute >= startMinute && minute < endMinute }
        if minute >= startMinute { return weekdays.contains(day) }
        return minute < endMinute && weekdays.contains((day + 6) % 7)
    }

    public func allowsAlert(_ mode: AgentMode) -> Bool {
        allowWaiting && mode == .waitingForInput || allowError && mode == .blockedError
    }

    /// Whether `mode` keeps the LEDs dark at `date`.
    public func isDark(for mode: AgentMode, at date: Date, calendar: Calendar = .current) -> Bool {
        isActive(at: date, calendar: calendar) && !allowsAlert(mode)
    }

    // MARK: JSON

    init(json: JSONObject) {
        func minute(_ key: String, _ fallback: Int) -> Int {
            json[key]?.intValue.flatMap { (0..<Self.minutesPerDay).contains($0) ? $0 : nil } ?? fallback
        }
        enabled = json["enabled"]?.boolValue ?? enabled
        startMinute = minute("start_minute", startMinute)
        endMinute = minute("end_minute", endMinute)
        if let days = json["weekdays"]?.arrayValue { weekdays = Set(days.compactMap(\.intValue)).intersection(0..<7) }
        allowWaiting = json["allow_waiting"]?.boolValue ?? allowWaiting
        allowError = json["allow_error"]?.boolValue ?? allowError
    }

    func toJSON() -> JSONValue {
        .object([
            "allow_error": .bool(allowError),
            "allow_waiting": .bool(allowWaiting),
            "enabled": .bool(enabled),
            "end_minute": JSONValue(endMinute),
            "start_minute": JSONValue(startMinute),
            "weekdays": .array(weekdays.sorted().map { JSONValue($0) }),
        ])
    }
}
