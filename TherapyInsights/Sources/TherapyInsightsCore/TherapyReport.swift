import Foundation

/// A compact, de-identified summary of glucose, insulin and carb history: what the AI model reads.
/// Glucose in mg/dL, insulin in U, carbs in g.
public struct TherapyReport: Codable, Equatable, Sendable {
    public struct Period: Codable, Equatable, Sendable {
        public var start: Date
        public var end: Date
        public var days: Double
        public var cgmCoveragePercent: Double
    }

    public struct GlucoseSummary: Codable, Equatable, Sendable {
        public var readings: Int
        public var meanMgdL: Double
        public var standardDeviationMgdL: Double
        public var coefficientOfVariationPercent: Double
        public var glucoseManagementIndicatorPercent: Double
        public var percentBelow54: Double
        public var percentBelow70: Double
        public var percentInRange70To180: Double
        public var percentAbove180: Double
        public var percentAbove250: Double
        /// Runs of at least 15 minutes below 70 mg/dL
        public var hypoglycemiaEvents: Int
    }

    public struct HourlyProfile: Codable, Equatable, Sendable {
        public var hour: Int
        public var medianMgdL: Double?
        public var p10MgdL: Double?
        public var p90MgdL: Double?
        public var percentBelow70: Double?
        public var percentAbove180: Double?
        public var scheduledBasalUnitsPerHour: Double?
        /// Basal actually running, including the loop's temp basals and suspensions
        public var deliveredBasalUnitsPerHour: Double?
        /// SMBs and other automatic boluses, per day
        public var automaticBolusUnitsPerHour: Double?
    }

    public struct InsulinSummary: Codable, Equatable, Sendable {
        public var averageTotalDailyDose: Double
        public var averageDailyDeliveredBasal: Double
        public var averageDailyScheduledBasal: Double
        public var averageDailyManualBolus: Double
        public var averageDailyAutomaticBolus: Double
        public var averageDailyCarbsGrams: Double
    }

    public struct MealBlock: Codable, Equatable, Sendable {
        public var name: String
        public var meals: Int
        public var medianCarbsGrams: Double?
        public var medianScheduledCarbRatio: Double?
        public var medianStartMgdL: Double?
        public var medianPeakRiseMgdL: Double?
        public var medianChangeAfter3hMgdL: Double?
        public var percentFollowedByLowWithin4h: Double?
    }

    public struct CorrectionSummary: Codable, Equatable, Sendable {
        /// Manual boluses ≥ 0.5 U, glucose ≥ 150 mg/dL, no carbs from 1 h before to 4 h after
        public var episodes: Int
        /// Glucose drop over 4 h divided by net insulin (boluses + basal above schedule) in that window
        public var medianObservedSensitivityMgdLPerUnit: Double?
        public var medianScheduledSensitivityMgdLPerUnit: Double?
    }

    public struct OvernightSummary: Codable, Equatable, Sendable {
        /// Nights without carbs or manual boluses from 21:00 to 06:00
        public var nights: Int
        /// Glucose at 06:00 minus glucose at 00:00
        public var medianDriftMgdL: Double?
        /// Insulin the loop delivered (basal + automatic boluses) relative to scheduled basal, 00:00–06:00
        public var medianDeliveredToScheduledBasalPercent: Double?
    }

    public struct ScheduleEntry: Codable, Equatable, Sendable {
        public var start: String
        public var value: Double
    }

    public struct Settings: Codable, Equatable, Sendable {
        public var displayGlucoseUnit: String
        public var basalRateUnitsPerHour: [ScheduleEntry]
        public var insulinSensitivityMgdLPerUnit: [ScheduleEntry]
        public var carbRatioGramsPerUnit: [ScheduleEntry]
        public var targetMgdL: [ScheduleEntry]
        public var maximumBasalRateUnitsPerHour: Double?
        public var maximumBolusUnits: Double?
    }

    public var period: Period
    public var glucose: GlucoseSummary?
    public var hourly: [HourlyProfile]
    public var insulin: InsulinSummary
    public var meals: [MealBlock]
    public var corrections: CorrectionSummary
    public var overnight: OvernightSummary
    public var settings: Settings

    public func jsonString() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }
}

public func insightsTimeString(minute: Int) -> String {
    String(format: "%02d:%02d", minute / 60, minute % 60)
}

// MARK: - Computation

public extension TherapyReport {
    init(history: TherapyHistory) {
        self.init(timeline: InsightsTimeline(history: history))
    }
}

extension TherapyReport {
    init(timeline t: InsightsTimeline) {
        self.init(
            period: Self.period(t),
            glucose: Self.glucoseSummary(t),
            hourly: Self.hourlyProfiles(t),
            insulin: Self.insulinSummary(t),
            meals: Self.mealBlocks(t),
            corrections: Self.correctionSummary(t),
            overnight: Self.overnightSummary(t),
            settings: Self.settings(t.history.settings)
        )
    }

    private static func period(_ t: InsightsTimeline) -> Period {
        let expected = t.history.end.timeIntervalSince(t.history.start) / InsightsTimeline.slot
        return Period(
            start: t.history.start,
            end: t.history.end,
            days: InsightsMath.round(t.days, 1),
            cgmCoveragePercent: expected > 0 ? InsightsMath.round(min(100, Double(t.glucose.count) / expected * 100), 1) : 0
        )
    }

    private static func glucoseSummary(_ t: InsightsTimeline) -> GlucoseSummary? {
        let values: [Double] = t.glucose.map { $0.mgdL }
        guard let mean = InsightsMath.mean(values) else { return nil }
        let sd = (values.reduce(0) { $0 + pow($1 - mean, 2) } / Double(values.count)).squareRoot()
        return GlucoseSummary(
            readings: values.count,
            meanMgdL: InsightsMath.round(mean, 0),
            standardDeviationMgdL: InsightsMath.round(sd, 0),
            coefficientOfVariationPercent: InsightsMath.round((sd / mean * 100), 1),
            glucoseManagementIndicatorPercent: InsightsMath.round((3.31 + 0.02392 * mean), 1),
            percentBelow54: InsightsMath.percent(values) { $0 < 54 },
            percentBelow70: InsightsMath.percent(values) { $0 < 70 },
            percentInRange70To180: InsightsMath.percent(values) { $0 >= 70 && $0 <= 180 },
            percentAbove180: InsightsMath.percent(values) { $0 > 180 },
            percentAbove250: InsightsMath.percent(values) { $0 > 250 },
            hypoglycemiaEvents: hypoglycemiaEvents(t.glucose)
        )
    }

    static func hypoglycemiaEvents(_ glucose: [InsightsGlucoseReading]) -> Int {
        var events = 0
        var runStart: Date?
        var previous: Date?
        var counted = false
        for reading in glucose {
            if let previous, reading.date.timeIntervalSince(previous) > .insightsMinutes(15) { runStart = nil }
            if reading.mgdL < 70 {
                if runStart == nil { runStart = reading.date; counted = false }
                if let start = runStart, !counted, reading.date.timeIntervalSince(start) >= .insightsMinutes(15) {
                    events += 1
                    counted = true
                }
            } else {
                runStart = nil
            }
            previous = reading.date
        }
        return events
    }

    private static func hourlyProfiles(_ t: InsightsTimeline) -> [HourlyProfile] {
        var glucoseByHour = [[Double]](repeating: [], count: 24)
        for reading in t.glucose { glucoseByHour[t.calendar.component(.hour, from: reading.date)].append(reading.mgdL) }

        var scheduledByHour = [[Double]](repeating: [], count: 24)
        var deliveredByHour = [[Double]](repeating: [], count: 24)
        for (index, start) in t.slotStarts.enumerated() {
            let hour = t.calendar.component(.hour, from: start)
            scheduledByHour[hour].append(t.scheduledBasal[index])
            deliveredByHour[hour].append(t.deliveredBasal[index])
        }

        var automaticByHour = [Double](repeating: 0, count: 24)
        for bolus in t.boluses where bolus.automatic { automaticByHour[t.calendar.component(.hour, from: bolus.date)] += bolus.units }

        return (0 ..< 24).map { hour in
            let values = glucoseByHour[hour].sorted()
            return HourlyProfile(
                hour: hour,
                medianMgdL: InsightsMath.percentile(values, 0.5).map { InsightsMath.round($0, 0) },
                p10MgdL: InsightsMath.percentile(values, 0.1).map { InsightsMath.round($0, 0) },
                p90MgdL: InsightsMath.percentile(values, 0.9).map { InsightsMath.round($0, 0) },
                percentBelow70: values.isEmpty ? nil : InsightsMath.percent(values) { $0 < 70 },
                percentAbove180: values.isEmpty ? nil : InsightsMath.percent(values) { $0 > 180 },
                scheduledBasalUnitsPerHour: InsightsMath.mean(scheduledByHour[hour]).map { InsightsMath.round($0, 2) },
                deliveredBasalUnitsPerHour: InsightsMath.mean(deliveredByHour[hour]).map { InsightsMath.round($0, 2) },
                automaticBolusUnitsPerHour: InsightsMath.round((automaticByHour[hour] / t.days), 2)
            )
        }
    }

    private static func insulinSummary(_ t: InsightsTimeline) -> InsulinSummary {
        let hours = InsightsTimeline.slot.insightsHours
        let delivered = t.deliveredBasal.reduce(0) { $0 + $1 * hours }
        let scheduled = t.scheduledBasal.reduce(0) { $0 + $1 * hours }
        let manual = t.boluses.filter { !$0.automatic }.reduce(0) { $0 + $1.units }
        let automatic = t.boluses.filter(\.automatic).reduce(0) { $0 + $1.units }
        let grams = t.carbs.reduce(0) { $0 + $1.grams }
        return InsulinSummary(
            averageTotalDailyDose: InsightsMath.round(((delivered + manual + automatic) / t.days), 1),
            averageDailyDeliveredBasal: InsightsMath.round((delivered / t.days), 1),
            averageDailyScheduledBasal: InsightsMath.round((scheduled / t.days), 1),
            averageDailyManualBolus: InsightsMath.round((manual / t.days), 1),
            averageDailyAutomaticBolus: InsightsMath.round((automatic / t.days), 1),
            averageDailyCarbsGrams: InsightsMath.round((grams / t.days), 0)
        )
    }

    static let mealBlockNames = ["breakfast (04-10)", "lunch (10-15)", "dinner (15-21)", "late (21-04)"]

    static func mealBlockName(hour: Int) -> String {
        switch hour {
        case 4 ..< 10: return mealBlockNames[0]
        case 10 ..< 15: return mealBlockNames[1]
        case 15 ..< 21: return mealBlockNames[2]
        default: return mealBlockNames[3]
        }
    }

    private static func mealBlocks(_ t: InsightsTimeline) -> [MealBlock] {
        struct Meal {
            var grams: Double
            var carbRatio: Double
            var start: Double?
            var peakRise: Double?
            var changeAfter3h: Double?
            var lowWithin4h: Bool
        }

        var byBlock: [String: [Meal]] = [:]
        var previousMeal: Date?
        for entry in t.carbs where entry.grams >= 10 {
            defer { previousMeal = entry.date }
            // Entries shortly after another meal are part of it
            if let previousMeal, entry.date.timeIntervalSince(previousMeal) < .insightsHours(1) { continue }
            let grams = t.carbs(from: entry.date, to: entry.date.addingTimeInterval(.insightsHours(1) - 1)).reduce(0) { $0 + $1.grams }
            let start = t.glucose(near: entry.date)
            let window = t.glucose(from: entry.date, to: entry.date.addingTimeInterval(.insightsHours(3)))
            let after3h = t.glucose(near: entry.date.addingTimeInterval(.insightsHours(3)))
            let meal = Meal(
                grams: grams,
                carbRatio: t.history.settings.carbRatio.value(at: entry.date, calendar: t.calendar),
                start: start,
                peakRise: start.flatMap { s in window.max().map { $0 - s } },
                changeAfter3h: start.flatMap { s in after3h.map { $0 - s } },
                lowWithin4h: t.glucose(from: entry.date, to: entry.date.addingTimeInterval(.insightsHours(4))).contains { $0 < 70 }
            )
            byBlock[mealBlockName(hour: t.calendar.component(.hour, from: entry.date)), default: []].append(meal)
        }

        return mealBlockNames.compactMap { name in
            guard let meals = byBlock[name], !meals.isEmpty else { return nil }
            return MealBlock(
                name: name,
                meals: meals.count,
                medianCarbsGrams: InsightsMath.median(meals.map(\.grams)).map { InsightsMath.round($0, 0) },
                medianScheduledCarbRatio: InsightsMath.median(meals.map(\.carbRatio)).map { InsightsMath.round($0, 1) },
                medianStartMgdL: InsightsMath.median(meals.compactMap(\.start)).map { InsightsMath.round($0, 0) },
                medianPeakRiseMgdL: InsightsMath.median(meals.compactMap(\.peakRise)).map { InsightsMath.round($0, 0) },
                medianChangeAfter3hMgdL: InsightsMath.median(meals.compactMap(\.changeAfter3h)).map { InsightsMath.round($0, 0) },
                percentFollowedByLowWithin4h: InsightsMath.percent(meals.map(\.lowWithin4h)) { $0 }
            )
        }
    }

    private static func correctionSummary(_ t: InsightsTimeline) -> CorrectionSummary {
        var observed: [Double] = []
        var scheduled: [Double] = []
        for bolus in t.boluses where !bolus.automatic && bolus.units >= 0.5 {
            let end = bolus.date.addingTimeInterval(.insightsHours(4))
            guard end <= t.history.end,
                  t.carbs(from: bolus.date.addingTimeInterval(.insightsHours(-1)), to: end).isEmpty,
                  let startGlucose = t.glucose(near: bolus.date), startGlucose >= 150,
                  let endGlucose = t.glucose(near: end)
            else { continue }
            let bolusTotal = t.boluses.filter { $0.date >= bolus.date && $0.date < end }.reduce(0) { $0 + $1.units }
            let net = bolusTotal + t.basalDeviationUnits(from: bolus.date, to: end)
            guard net >= 0.5 else { continue }
            observed.append((startGlucose - endGlucose) / net)
            scheduled.append(t.history.settings.insulinSensitivity.value(at: bolus.date, calendar: t.calendar))
        }
        return CorrectionSummary(
            episodes: observed.count,
            medianObservedSensitivityMgdLPerUnit: InsightsMath.median(observed).map { InsightsMath.round($0, 0) },
            medianScheduledSensitivityMgdLPerUnit: InsightsMath.median(scheduled).map { InsightsMath.round($0, 0) }
        )
    }

    private static func overnightSummary(_ t: InsightsTimeline) -> OvernightSummary {
        var drifts: [Double] = []
        var deliveredPercents: [Double] = []
        let hours = InsightsTimeline.slot.insightsHours
        var day = t.calendar.startOfDay(for: t.history.start)
        while day < t.history.end {
            defer { day = t.calendar.date(byAdding: .day, value: 1, to: day) ?? t.history.end }
            guard let morning = t.calendar.date(byAdding: .hour, value: 6, to: day), morning <= t.history.end,
                  let evening = t.calendar.date(byAdding: .hour, value: -3, to: day), evening >= t.history.start,
                  t.carbs(from: evening, to: morning).isEmpty,
                  t.manualBoluses(from: evening, to: morning).isEmpty,
                  let midnight = t.glucose(near: day),
                  let sixAM = t.glucose(near: morning)
            else { continue }
            drifts.append(sixAM - midnight)
            let indices = t.slotIndices(from: day, to: morning)
            let scheduledUnits = indices.reduce(0) { $0 + t.scheduledBasal[$1] * hours }
            let deliveredUnits = indices.reduce(0) { $0 + t.deliveredBasal[$1] * hours }
            let automatic = t.boluses.filter { $0.automatic && $0.date >= day && $0.date < morning }.reduce(0) { $0 + $1.units }
            if scheduledUnits > 0 { deliveredPercents.append((deliveredUnits + automatic) / scheduledUnits * 100) }
        }
        return OvernightSummary(
            nights: drifts.count,
            medianDriftMgdL: InsightsMath.median(drifts).map { InsightsMath.round($0, 0) },
            medianDeliveredToScheduledBasalPercent: InsightsMath.median(deliveredPercents).map { InsightsMath.round($0, 0) }
        )
    }

    private static func settings(_ s: TherapySnapshot) -> Settings {
        func entries(_ schedule: InsightsSchedule<Double>, digits: Int) -> [ScheduleEntry] {
            schedule.entries.map { ScheduleEntry(start: insightsTimeString(minute: $0.minute), value: InsightsMath.round($0.value, digits)) }
        }
        return Settings(
            displayGlucoseUnit: s.displayUnit.rawValue,
            basalRateUnitsPerHour: entries(s.basal, digits: 3),
            insulinSensitivityMgdLPerUnit: entries(s.insulinSensitivity, digits: 1),
            carbRatioGramsPerUnit: entries(s.carbRatio, digits: 1),
            targetMgdL: entries(s.target, digits: 0),
            maximumBasalRateUnitsPerHour: s.maximumBasal,
            maximumBolusUnits: s.maximumBolus
        )
    }
}
