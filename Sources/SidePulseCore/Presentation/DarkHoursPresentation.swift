import Foundation

public enum DarkHoursPresentation {
    public static let title = "Dark Hours"
    public static let help = "Turns the LEDs of Agent Status devices off on a schedule. The menu bar and Keep Awake carry on."
    public static let overnightHelp = "A schedule that ends the next day counts for the day it starts. "
        + "Equal times last 24 hours."
    public static let previewsPaused = "Previews are paused during Dark Hours."

    /// In the calendar's week order, with the index `DarkHours.weekdays` uses.
    public static func weekdays(calendar: Calendar = .current) -> [(index: Int, label: String)] {
        (0..<7).map { offset in
            let symbol = (calendar.firstWeekday - 1 + offset) % 7
            return ((symbol + 6) % 7, calendar.shortStandaloneWeekdaySymbols[symbol])
        }
    }

    /// The pickers edit a wall-clock time on a fixed day, because a real day can skip or repeat an hour.
    public static func date(minute: Int) -> Date {
        Date(timeIntervalSinceReferenceDate: TimeInterval(minute * 60))
    }

    public static func minute(of date: Date) -> Int {
        let minutes = Int((date.timeIntervalSinceReferenceDate / 60).rounded(.down)) % DarkHours.minutesPerDay
        return minutes < 0 ? minutes + DarkHours.minutesPerDay : minutes
    }

    public static let pickerTimeZone = TimeZone.gmt

    /// What the schedule does right now; nil when it is off.
    public static func status(_ hours: DarkHours, now: Date, calendar: Calendar = .current) -> String? {
        guard hours.enabled else { return nil }
        guard !hours.weekdays.isEmpty else { return "No days are selected, so the LEDs never turn off." }
        return hours.isActive(at: now, calendar: calendar) ? "Dark Hours are active now." : "Dark Hours are not active now."
    }
}
