import XCTest
@testable import SidePulseCore

final class DarkHoursTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Stockholm")!
        return calendar
    }()

    private func hours(_ start: Int, _ end: Int, _ days: Set<Int> = Set(0..<7)) -> DarkHours {
        var hours = DarkHours()
        hours.enabled = true
        hours.startMinute = start
        hours.endMinute = end
        hours.weekdays = days
        return hours
    }

    private func date(_ text: String) throws -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return try XCTUnwrap(formatter.date(from: text))
    }

    /// The Python project's vectors: only Sunday is selected, and 2026-11-22 is a Sunday.
    func testScheduleUsesLocalTimeAndItsStartDay() throws {
        for (start, end, local, active) in [
            (0, 390, "2026-11-22 00:00", true), (0, 390, "2026-11-22 06:29", true), (0, 390, "2026-11-22 06:30", false),
            (1380, 390, "2026-11-22 06:00", false), (1380, 390, "2026-11-22 23:00", true),
            (1380, 390, "2026-11-23 06:29", true), (1380, 390, "2026-11-23 06:30", false),
            (600, 600, "2026-11-22 09:59", false), (600, 600, "2026-11-23 09:59", true), (600, 600, "2026-11-23 10:00", false),
        ] {
            var schedule = hours(start, end, [6])
            let now = try date(local)
            XCTAssertEqual(schedule.isActive(at: now, calendar: calendar), active, "\(start)-\(end) \(local)")
            schedule.weekdays = []
            XCTAssertFalse(schedule.isActive(at: now, calendar: calendar))
            schedule.weekdays = [6]
            schedule.enabled = false
            XCTAssertFalse(schedule.isActive(at: now, calendar: calendar))
        }
    }

    func testAlertsCanBeLetThrough() throws {
        var schedule = hours(0, 0)
        let now = try date("2026-11-22 12:00")
        XCTAssertTrue(schedule.isDark(for: .waitingForInput, at: now, calendar: calendar))
        schedule.allowWaiting = true
        XCTAssertFalse(schedule.isDark(for: .waitingForInput, at: now, calendar: calendar))
        XCTAssertTrue(schedule.isDark(for: .blockedError, at: now, calendar: calendar))
        schedule.allowError = true
        XCTAssertFalse(schedule.isDark(for: .blockedError, at: now, calendar: calendar))
        XCTAssertTrue(schedule.isDark(for: .working, at: now, calendar: calendar))
    }

    func testSettingsRoundTripAndInvalidValues() throws {
        XCTAssertEqual(SidePulseSettings.fromJSON(.object([:])).darkHours, DarkHours())
        var settings = SidePulseSettings()
        settings.darkHours = hours(1400, 371, [4, 6])
        settings.darkHours.allowWaiting = true
        settings.darkHours.allowError = true
        XCTAssertEqual(SidePulseSettings.fromJSON(settings.toJSON()).darkHours, settings.darkHours)

        let damaged = try JSONValue.parse(#"{"dark_hours":{"enabled":"yes","end_minute":1440,"weekdays":[true,-1,2,7]}}"#)
        var expected = DarkHours()
        expected.weekdays = [2]
        XCTAssertEqual(SidePulseSettings.fromJSON(damaged).darkHours, expected)
    }

    func testPickerTimesAndWeekOrder() {
        for minute in [0, 390, 1439] {
            XCTAssertEqual(DarkHoursPresentation.minute(of: DarkHoursPresentation.date(minute: minute)), minute)
        }
        XCTAssertEqual(DarkHoursPresentation.minute(of: Date(timeIntervalSinceReferenceDate: -60)), 1439)
        calendar.locale = Locale(identifier: "en_US")
        calendar.firstWeekday = 2
        XCTAssertEqual(DarkHoursPresentation.weekdays(calendar: calendar).map(\.index), [0, 1, 2, 3, 4, 5, 6])
        XCTAssertEqual(DarkHoursPresentation.weekdays(calendar: calendar).first?.label, "Mon")
        calendar.firstWeekday = 1
        XCTAssertEqual(DarkHoursPresentation.weekdays(calendar: calendar).map(\.index), [6, 0, 1, 2, 3, 4, 5])
    }

    func testStatusText() throws {
        let now = try date("2026-11-22 05:00")
        XCTAssertNil(DarkHoursPresentation.status(DarkHours(), now: now, calendar: calendar))
        XCTAssertEqual(DarkHoursPresentation.status(hours(0, 390), now: now, calendar: calendar), "Dark Hours are active now.")
        XCTAssertEqual(DarkHoursPresentation.status(hours(400, 500), now: now, calendar: calendar), "Dark Hours are not active now.")
        XCTAssertEqual(DarkHoursPresentation.status(hours(0, 390, []), now: now, calendar: calendar),
                       "No days are selected, so the LEDs never turn off.")
    }
}
