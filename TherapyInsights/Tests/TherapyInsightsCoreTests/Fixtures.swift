import Foundation
@testable import TherapyInsightsCore

enum Fixture {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Warsaw")!
        return calendar
    }()

    static let firstDay = calendar.date(from: DateComponents(year: 2026, month: 11, day: 1))!

    static func date(day: Int, hour: Int, minute: Int = 0) -> Date {
        calendar.date(byAdding: DateComponents(day: day, hour: hour, minute: minute), to: firstDay)!
    }

    static func schedule(_ value: Double) -> InsightsSchedule<Double> {
        InsightsSchedule([.init(minute: 0, value: value)])!
    }

    static func settings(basal: InsightsSchedule<Double> = schedule(1.0), maximumBasal: Double? = 3) -> TherapySnapshot {
        TherapySnapshot(
            basal: basal,
            insulinSensitivity: schedule(50),
            carbRatio: schedule(10),
            target: schedule(100),
            maximumBasal: maximumBasal,
            maximumBolus: 10,
            displayUnit: .mgdL
        )
    }

    /// `days` days of 5-minute CGM; `glucose(day, minuteOfDay)` gives each value (nil leaves a gap).
    static func history(
        days: Int,
        settings: TherapySnapshot = settings(),
        glucose: (Int, Int) -> Double?,
        insulin: [InsulinEvent] = [],
        carbs: [InsightsCarbEntry] = []
    ) -> TherapyHistory {
        var readings: [InsightsGlucoseReading] = []
        for day in 0 ..< days {
            for minute in stride(from: 0, to: 1440, by: 5) {
                if let value = glucose(day, minute) {
                    readings.append(InsightsGlucoseReading(date: date(day: day, hour: 0, minute: minute), mgdL: value))
                }
            }
        }
        return TherapyHistory(
            start: firstDay,
            end: date(day: days, hour: 0),
            glucose: readings,
            insulin: insulin,
            carbs: carbs,
            settings: settings,
            calendar: calendar
        )
    }

    /// Daily temp basals from `fromHour` to `toHour` at `rate`.
    static func tempBasals(days: Int, onDays: (Int) -> Bool = { _ in true }, fromHour: Int, toHour: Int, rate: Double) -> [InsulinEvent] {
        (0 ..< days).filter(onDays).map {
            .tempBasal(start: date(day: $0, hour: fromHour), end: date(day: $0, hour: toHour), unitsPerHour: rate)
        }
    }
}
