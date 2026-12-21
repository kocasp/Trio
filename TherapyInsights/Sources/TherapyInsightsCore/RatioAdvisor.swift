import Foundation

/// Proposes changes to insulin sensitivity (ISF) and carb ratios, without any AI.
///
/// Both compare what glucose did with the insulin that acted meanwhile. "Net" insulin is everything above or below the
/// scheduled basal (boluses, SMBs, temp basals, suspensions); how much of it acted in a window follows from the
/// exponential insulin model, so insulin given before the window and insulin still active after it are counted right.
///
/// - Sensitivity: 3-hour windows starting at 150 mg/dL or more, with no carbs from 5 hours before to the end and at
///   least 0.5 U of net insulin acting. Observed ISF = glucose drop / net insulin that acted.
/// - Carb ratio, per part of the day: meals of 15 g or more with no other carbs from 4 hours before to 4 hours after.
///   Insulin the meal needed = net insulin that acted + what it would take to undo the glucose change, so the insulin
///   the loop added or held back is included. Observed ratio = carbs / insulin needed.
/// - A change needs at least 6 windows or meals on 5 different days, a median at least 20% (ISF) or 15% (carb ratio)
///   off, and three quarters of them pointing the same way. Repeated lows are enough on their own for less insulin.
/// - More insulin is proposed only when basal needs no change and lows are rare; less insulin always is. A carb ratio
///   also waits for the sensitivity it is judged with.
/// - One step is 10%, and `ChangeReview` still enforces the hard limits.
public enum RatioAdvisor {
    public struct Configuration: Equatable, Sendable {
        public var minimumDaysWithData = 7
        public var minimumEpisodes = 6
        public var minimumEpisodeDays = 5
        public var lowMgdL = 70.0
        public var step = 0.10

        public var correctionStartMgdL = 150.0
        public var correctionHours = 3.0
        public var correctionCarbFreeHours = 5.0
        public var minimumNetUnits = 0.5
        public var sensitivityDeviation = 0.20
        public var correctionLowShare = 0.20

        public var minimumMealGrams = 15.0
        public var mealHours = 4.0
        public var carbRatioDeviation = 0.15
        public var mealLowShare = 0.25

        /// More insulin is not proposed when lows follow at least this share of windows or meals
        public var increaseBlockedByLowShare = 0.10
        /// ... or when at least this share of all readings is low
        public var increaseBlockedByTimeBelow70 = 0.04

        public init() {}
    }

    public struct Finding: Equatable, Sendable {
        public var setting: InsightsSetting
        /// Hours start..<end this applies to; end is smaller than start when it crosses midnight, 0–24 for the whole day
        public var startHour: Int
        public var endHour: Int
        /// Change of the setting's value, e.g. +0.1 for a 10% higher number (less insulin)
        public var relativeChange: Double
        /// Correction windows or meals used
        public var episodes: Int
        public var lowEpisodes: Int
        /// Medians, in the setting's own unit; the observed one is nil when it could not be measured
        public var observed: Double?
        public var scheduled: Double

        public var increasesInsulin: Bool { relativeChange < 0 }
    }

    public struct Advice: Equatable, Sendable {
        public var sensitivity: ProposedChange?
        public var carbRatio: ProposedChange?
        public var findings: [Finding]
        /// Usable correction windows and meals found, whether or not they led to a change
        public var correctionEpisodes: Int
        public var mealEpisodes: Int
        public var enoughData: Bool
    }

    struct Episode: Equatable {
        var day: Date
        /// Observed value relative to the setting: above 1 means insulin works better than the setting says
        var ratio: Double
        var scheduled: Double
        var low: Bool
    }

    static let mealBlocks: [(start: Int, end: Int)] = [(4, 10), (10, 15), (15, 21), (21, 4)]

    /// - Parameters:
    ///   - basalNeedsChange: the basal advisor proposes something, so highs may come from basal
    ///   - analyzesSensitivity: false when Dynamic ISF replaces the sensitivity setting
    public static func advise(
        history: TherapyHistory,
        basalNeedsChange: Bool,
        analyzesSensitivity: Bool = true,
        configuration c: Configuration = Configuration()
    ) -> Advice {
        let t = InsightsTimeline(history: history)
        guard BasalAdvisor.daysWithData(t) >= c.minimumDaysWithData else {
            return Advice(sensitivity: nil, carbRatio: nil, findings: [], correctionEpisodes: 0, mealEpisodes: 0, enoughData: false)
        }
        let insulin = NetInsulin(t)
        let timeLow = t.glucose.isEmpty ? 0 : Double(t.glucose.filter { $0.mgdL < c.lowMgdL }.count) / Double(t.glucose.count)
        let mayIncrease = !basalNeedsChange && timeLow < c.increaseBlockedByTimeBelow70
        let settings = history.settings

        let corrections = correctionEpisodes(t, insulin, c)
        var sensitivityFinding: Finding?
        if analyzesSensitivity {
            let change = relativeChange(corrections, deviation: c.sensitivityDeviation, lowShare: c.correctionLowShare, mayIncrease: mayIncrease, c)
            if change != 0 {
                sensitivityFinding = finding(.insulinSensitivity, start: 0, end: 24, change: change, corrections)
            }
        }

        let meals = mealEpisodes(t, insulin, c)
        var ratioFindings: [Finding] = []
        for block in mealBlocks {
            let episodes = meals.filter { contains(block, hour: $0.hour) }.map(\.episode)
            let change = relativeChange(
                episodes, deviation: c.carbRatioDeviation, lowShare: c.mealLowShare,
                mayIncrease: mayIncrease && sensitivityFinding == nil, c
            )
            if change != 0 {
                ratioFindings.append(finding(.carbRatio, start: block.start, end: block.end, change: change, episodes))
            }
        }

        return Advice(
            sensitivity: sensitivityFinding.map { proposal(.insulinSensitivity, [$0], settings) },
            carbRatio: ratioFindings.isEmpty ? nil : proposal(.carbRatio, ratioFindings, settings),
            findings: [sensitivityFinding].compactMap { $0 } + ratioFindings,
            correctionEpisodes: corrections.count,
            mealEpisodes: meals.count,
            enoughData: true
        )
    }

    // MARK: Episodes

    static func correctionEpisodes(_ t: InsightsTimeline, _ insulin: NetInsulin, _ c: Configuration) -> [Episode] {
        var episodes: [Episode] = []
        var next = t.history.start.addingTimeInterval(.insightsHours(NetInsulin.lookbackHours))
        for reading in t.glucose where reading.date >= next && reading.mgdL >= c.correctionStartMgdL {
            let start = reading.date
            let end = start.addingTimeInterval(.insightsHours(c.correctionHours))
            guard end <= t.history.end else { break }
            guard t.carbs(from: start.addingTimeInterval(-.insightsHours(c.correctionCarbFreeHours)), to: end).isEmpty,
                  let endGlucose = t.glucose(near: end)
            else { continue }
            let units = insulin.acted(from: start, to: end)
            guard units >= c.minimumNetUnits else { continue }
            let scheduled = t.history.settings.insulinSensitivity.value(at: start, calendar: t.calendar)
            episodes.append(Episode(
                day: t.calendar.startOfDay(for: start),
                ratio: (reading.mgdL - endGlucose) / units / scheduled,
                scheduled: scheduled,
                low: isLow(t.glucose(from: start, to: end), c)
            ))
            next = end
        }
        return episodes
    }

    static func mealEpisodes(_ t: InsightsTimeline, _ insulin: NetInsulin, _ c: Configuration) -> [(hour: Int, episode: Episode)] {
        let earliest = t.history.start.addingTimeInterval(.insightsHours(NetInsulin.lookbackHours))
        return t.carbs.compactMap { entry in
            let start = entry.date
            let end = start.addingTimeInterval(.insightsHours(c.mealHours))
            guard start >= earliest, end <= t.history.end,
                  // Only the first entry of a meal, with nothing eaten shortly before
                  t.carbs(from: start.addingTimeInterval(-.insightsHours(c.mealHours)), to: start.addingTimeInterval(-1)).isEmpty,
                  t.carbs(from: start.addingTimeInterval(.insightsHours(1)), to: end).reduce(0, { $0 + $1.grams }) < 5,
                  let startGlucose = t.glucose(near: start), let endGlucose = t.glucose(near: end)
            else { return nil }
            let grams = t.carbs(from: start, to: end).reduce(0) { $0 + $1.grams }
            guard grams >= c.minimumMealGrams else { return nil }

            let sensitivity = t.history.settings.insulinSensitivity.value(at: start, calendar: t.calendar)
            let scheduled = t.history.settings.carbRatio.value(at: start, calendar: t.calendar)
            let needed = insulin.acted(from: start, to: end) + (endGlucose - startGlucose) / sensitivity
            // A meal that needed almost nothing says "less insulin", not an infinite ratio
            let observed = needed > 0 ? min(grams / needed, scheduled * 3) : scheduled * 3
            return (t.calendar.component(.hour, from: start), Episode(
                day: t.calendar.startOfDay(for: start),
                ratio: observed / scheduled,
                scheduled: scheduled,
                low: isLow(t.glucose(from: start.addingTimeInterval(.insightsHours(1)), to: end), c)
            ))
        }
    }

    private static func isLow(_ values: [Double], _ c: Configuration) -> Bool { values.filter { $0 < c.lowMgdL }.count >= 2 }

    static func contains(_ block: (start: Int, end: Int), hour: Int) -> Bool {
        block.start < block.end ? (block.start ..< block.end).contains(hour) : hour >= block.start || hour < block.end
    }

    // MARK: Decision

    static func relativeChange(_ episodes: [Episode], deviation: Double, lowShare: Double, mayIncrease: Bool, _ c: Configuration) -> Double {
        guard episodes.count >= c.minimumEpisodes, Set(episodes.map(\.day)).count >= c.minimumEpisodeDays else { return 0 }
        let ratios = episodes.map(\.ratio).sorted()
        let median = InsightsMath.percentile(ratios, 0.5)!
        let lows = Double(episodes.filter(\.low).count) / Double(episodes.count)

        if lows >= lowShare, median >= 1 - deviation { return c.step }
        if median >= 1 + deviation, InsightsMath.percentile(ratios, 0.25)! >= 1 { return c.step }
        if mayIncrease, median <= 1 - deviation, InsightsMath.percentile(ratios, 0.75)! <= 1, lows < c.increaseBlockedByLowShare { return -c.step }
        return 0
    }

    private static func finding(_ setting: InsightsSetting, start: Int, end: Int, change: Double, _ episodes: [Episode]) -> Finding {
        let scheduled = InsightsMath.median(episodes.map(\.scheduled)) ?? 0
        let ratio = InsightsMath.median(episodes.map(\.ratio)) ?? 1
        return Finding(
            setting: setting, startHour: start, endHour: end, relativeChange: change,
            episodes: episodes.count, lowEpisodes: episodes.filter(\.low).count,
            observed: ratio > 0 ? InsightsMath.round(scheduled * ratio, 1) : nil,
            scheduled: InsightsMath.round(scheduled, 1)
        )
    }

    private static func proposal(_ setting: InsightsSetting, _ findings: [Finding], _ settings: TherapySnapshot) -> ProposedChange {
        let current = settings.schedule(for: setting)
        let schedule = stride(from: 0, to: 1440, by: 30).map { minute in
            let change = findings.first { contains(($0.startHour, $0.endHour), hour: minute / 60) }?.relativeChange ?? 0
            return ProposedChange.Entry(start: insightsTimeString(minute: minute), value: current.value(atMinute: minute) * (1 + change))
        }
        return ProposedChange(setting: setting, reason: reason(findings), schedule: schedule, source: .advisor)
    }

    /// A plain summary for the AI model; the app shows its own localized text from the findings.
    static func reason(_ findings: [Finding]) -> String {
        findings.map { f in
            let hours = "\(insightsTimeString(minute: f.startHour * 60))–\(insightsTimeString(minute: (f.endHour % 24) * 60))"
            let kind = f.setting == .carbRatio ? "meals" : "corrections"
            let observed = f.observed.map { ", observed \($0) vs set \(f.scheduled)" } ?? ""
            return "\(hours) \(f.setting.rawValue) \(f.relativeChange > 0 ? "+" : "")\(Int((f.relativeChange * 100).rounded()))% (\(f.episodes) \(kind), \(f.lowEpisodes) with lows\(observed))"
        }.joined(separator: "; ")
    }
}

/// Insulin above or below the scheduled basal, and how much of it acts in a window.
struct NetInsulin {
    static let lookbackHours = 6.0

    private let timeline: InsightsTimeline
    private let net: [Double]
    private let model: InsulinModel

    init(_ t: InsightsTimeline) {
        timeline = t
        let hours = InsightsTimeline.slot.insightsHours
        var net = zip(t.deliveredBasal, t.scheduledBasal).map { ($0 - $1) * hours }
        for bolus in t.boluses {
            if let slot = t.slotIndex(for: bolus.date) { net[slot] += bolus.units }
        }
        self.net = net
        model = InsulinModel(actionHours: t.history.settings.insulinActionHours, peakMinutes: t.history.settings.insulinPeakMinutes)
    }

    /// Net units whose effect falls between `start` and `end`.
    func acted(from start: Date, to end: Date) -> Double {
        timeline.slotIndices(from: start.addingTimeInterval(-.insightsHours(Self.lookbackHours)), to: end).reduce(0) { sum, slot in
            guard net[slot] != 0 else { return sum }
            let given = timeline.slotStarts[slot].addingTimeInterval(InsightsTimeline.slot / 2)
            return sum + net[slot] * (model.actedFraction(after: end.timeIntervalSince(given)) - model.actedFraction(after: start.timeIntervalSince(given)))
        }
    }
}

/// The exponential insulin model oref and Loop use.
struct InsulinModel {
    private let end: Double
    private let tau: Double
    private let a: Double
    private let s: Double

    init(actionHours: Double, peakMinutes: Double) {
        end = min(max(actionHours, 5), 10) * 60
        let peak = min(max(peakMinutes, 35), 120)
        tau = peak * (1 - peak / end) / (1 - 2 * peak / end)
        a = 2 * tau / end
        s = 1 / (1 - a + (1 + a) * exp(-end / tau))
    }

    /// Share of a dose's effect that has happened, 0...1.
    func actedFraction(after interval: TimeInterval) -> Double {
        let t = interval / 60
        if t <= 0 { return 0 }
        if t >= end { return 1 }
        let remaining = 1 - s * (1 - a) * ((pow(t, 2) / (tau * end * (1 - a)) - t / tau - 1) * exp(-t / tau) + 1)
        return min(1, max(0, 1 - remaining))
    }
}
