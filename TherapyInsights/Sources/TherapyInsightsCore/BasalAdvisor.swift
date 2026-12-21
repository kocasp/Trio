import Foundation

/// Proposes basal changes by hour of day from recurring lows and highs, without any AI.
///
/// How it decides, for each hour B of the basal schedule:
/// - Basal acts with a delay, so basal at hour B is judged by glucose in hours B+1 and B+2 (`effectLagHours`).
/// - Only glucose that meals and manual boluses do not explain counts ("clean": not from 30 min before to 4 h after
///   carbs ≥ 5 g or a manual bolus ≥ 0.3 U). Highs after meals point at the carb ratio, not basal.
/// - Each day gives one sample per hour B when at least one effect hour has enough clean CGM readings. The sample is
///   "low" when an effect hour has at least two readings below 70 mg/dL (10 min), and "high" when every effect hour
///   with data has a median above 180 mg/dL.
/// - "Loop delivery" is the insulin the loop gave (running basal + SMBs) over what the schedule would have given, in
///   the clean slots of hours B and B+1. Below 100% the loop has been holding back; above it, it has been adding.
/// - Lower: lows on ≥ 15% of days (≥ 30%: a bigger step), or lows on ≥ 5% of days while the loop delivers ≤ 60%.
/// - Raise: highs on ≥ 30% of days while the loop already delivers ≥ 120%, and no lows of any kind (meal-related
///   included) in hours B…B+4, while the extra insulin still acts, on ≥ 5% of days. A lower always wins over a raise.
/// - Nothing is proposed before `minimumDays` days have at least 70% CGM coverage.
/// - Steps are 10% (15% for strong evidence), never above the max basal rate; the result still goes through
///   `ChangeReview`, which enforces the hard limits.
public enum BasalAdvisor {
    public struct Configuration: Equatable, Sendable {
        public var minimumDays = 7
        /// Clean readings an hour needs to count (12 is complete 5-minute CGM)
        public var minimumReadingsPerHour = 8
        public var effectLagHours = [1, 2]
        public var lowMgdL = 70.0
        public var highMgdL = 180.0
        public var lowerShare = 0.15
        public var strongLowerShare = 0.30
        public var lowerShareWhenLoopHoldsBack = 0.05
        public var loopHoldsBackRatio = 0.6
        public var raiseShare = 0.30
        public var strongRaiseShare = 0.50
        public var loopAddsRatio = 1.2
        public var strongLoopAddsRatio = 1.5
        public var raiseBlockedByLowShare = 0.05
        public var step = 0.10
        public var strongStep = 0.15

        public init() {}
    }

    /// The evidence for one block of hours with the same proposed change.
    public struct Finding: Equatable, Sendable {
        /// Basal hours start..<end (end may be 24)
        public var startHour: Int
        public var endHour: Int
        /// e.g. -0.1 for 10% lower
        public var relativeChange: Double
        /// Days that had data for these hours (the smallest count across the block)
        public var days: Int
        /// Most days with a low / a high in one hour of the block
        public var lowDays: Int
        public var highDays: Int
        /// Loop delivery relative to schedule, percent, averaged over the block
        public var loopDeliveryPercent: Double?
        /// Hours whose glucose was judged: start+lag ..< end+lag
        public var glucoseStartHour: Int
        public var glucoseEndHour: Int
    }

    public struct Advice: Equatable, Sendable {
        public var findings: [Finding]
        /// The whole-day schedule to propose; nil when nothing should change
        public var change: ProposedChange?
        public var daysAnalyzed: Int
        public var enoughData: Bool
    }

    struct HourStats: Equatable {
        var days = 0
        var lowDays = 0
        var highDays = 0
        var anyLowDays = 0
        var deliveredUnits = 0.0
        var scheduledUnits = 0.0
        var loopRatio: Double? { scheduledUnits > 0 ? deliveredUnits / scheduledUnits : nil }
    }

    public static func advise(
        history: TherapyHistory,
        configuration c: Configuration = Configuration()
    ) -> Advice {
        let t = InsightsTimeline(history: history)
        let stats = hourStats(t, c)
        let daysAnalyzed = daysWithData(t)
        guard daysAnalyzed >= c.minimumDays else {
            return Advice(findings: [], change: nil, daysAnalyzed: daysAnalyzed, enoughData: false)
        }

        let settings = history.settings
        var multipliers = (0 ..< 24).map { relativeChange(stats[$0], c) }

        // Never propose a rate above the max basal: shrink the raise to what fits, or drop it
        if let maximum = settings.maximumBasal {
            for hour in 0 ..< 24 where multipliers[hour] > 0 {
                let highest = [0, 30].map { settings.basal.value(atMinute: hour * 60 + $0) }.max()!
                let room = maximum / highest - 1
                multipliers[hour] = room >= 0.05 ? min(multipliers[hour], (room * 100).rounded(.down) / 100) : 0
            }
        }

        let findings = group(multipliers, stats: stats, lag: c.effectLagHours)
        guard !findings.isEmpty else {
            return Advice(findings: [], change: nil, daysAnalyzed: daysAnalyzed, enoughData: true)
        }

        let schedule = stride(from: 0, to: 1440, by: 30).map { minute in
            ProposedChange.Entry(
                start: insightsTimeString(minute: minute),
                value: settings.basal.value(atMinute: minute) * (1 + multipliers[minute / 60])
            )
        }
        let change = ProposedChange(setting: .basal, reason: reason(findings), schedule: schedule, source: .advisor)
        return Advice(findings: findings, change: change, daysAnalyzed: daysAnalyzed, enoughData: true)
    }

    /// Calendar days with at least 70% of the 288 five-minute CGM readings.
    public static func daysWithData(_ history: TherapyHistory) -> Int { daysWithData(InsightsTimeline(history: history)) }

    static func daysWithData(_ t: InsightsTimeline) -> Int {
        Dictionary(grouping: t.glucose) { t.calendar.startOfDay(for: $0.date) }.values.filter { $0.count >= 202 }.count
    }

    static func relativeChange(_ s: HourStats, _ c: Configuration) -> Double {
        guard s.days >= c.minimumDays else { return 0 }
        let days = Double(s.days)
        let lowShare = Double(s.lowDays) / days
        let highShare = Double(s.highDays) / days
        let anyLowShare = Double(s.anyLowDays) / days

        if lowShare >= c.strongLowerShare { return -c.strongStep }
        if lowShare >= c.lowerShare { return -c.step }
        if let ratio = s.loopRatio, ratio <= c.loopHoldsBackRatio, lowShare >= c.lowerShareWhenLoopHoldsBack { return -c.step }

        if highShare >= c.raiseShare, let ratio = s.loopRatio, ratio >= c.loopAddsRatio, anyLowShare < c.raiseBlockedByLowShare {
            return highShare >= c.strongRaiseShare && ratio >= c.strongLoopAddsRatio ? c.strongStep : c.step
        }
        return 0
    }

    /// Per basal hour of day, the evidence collected over all days.
    static func hourStats(_ t: InsightsTimeline, _ c: Configuration) -> [HourStats] {
        let affected = t.mealAffectedSlots()
        let firstDay = t.calendar.startOfDay(for: t.history.start)

        struct Cell {
            var clean: [Double] = []
            var all: [Double] = []
        }

        // Absolute hours since the first midnight, so lags cross midnight into the next day
        func absoluteHour(_ date: Date) -> Int { Int(date.timeIntervalSince(firstDay) / 3600) }
        let hourCount = absoluteHour(t.history.end) + 1
        guard hourCount > 0 else { return Array(repeating: HourStats(), count: 24) }

        // Hour of day of each absolute hour, from the calendar so days with a clock change stay aligned
        let hourOfDay = (0 ..< hourCount).map { t.calendar.component(.hour, from: firstDay.addingTimeInterval(Double($0) * 3600)) }

        var cells = [Cell](repeating: Cell(), count: hourCount)
        for reading in t.glucose {
            let hour = absoluteHour(reading.date)
            guard cells.indices.contains(hour) else { continue }
            cells[hour].all.append(reading.mgdL)
            if let slot = t.slotIndex(for: reading.date), !affected[slot] {
                cells[hour].clean.append(reading.mgdL)
            }
        }

        var delivered = [Double](repeating: 0, count: hourCount)
        var scheduled = [Double](repeating: 0, count: hourCount)
        let slotHours = InsightsTimeline.slot.insightsHours
        for (index, start) in t.slotStarts.enumerated() where !affected[index] {
            let hour = absoluteHour(start)
            guard delivered.indices.contains(hour) else { continue }
            delivered[hour] += t.deliveredBasal[index] * slotHours
            scheduled[hour] += t.scheduledBasal[index] * slotHours
        }
        for bolus in t.boluses where bolus.automatic {
            if let slot = t.slotIndex(for: bolus.date), !affected[slot] {
                let hour = absoluteHour(bolus.date)
                if delivered.indices.contains(hour) { delivered[hour] += bolus.units }
            }
        }

        func isLow(_ values: [Double]) -> Bool { values.filter { $0 < c.lowMgdL }.count >= 2 }

        var stats = [HourStats](repeating: HourStats(), count: 24)
        for basalHour in 0 ..< hourCount {
            let effect = c.effectLagHours.map { basalHour + $0 }.filter { cells.indices.contains($0) }
            let judged = effect.filter { cells[$0].clean.count >= c.minimumReadingsPerHour }
            guard !judged.isEmpty else { continue }

            var s = stats[hourOfDay[basalHour]]
            s.days += 1
            if judged.contains(where: { isLow(cells[$0].clean) }) { s.lowDays += 1 }
            if judged.allSatisfy({ (InsightsMath.median(cells[$0].clean) ?? 0) > c.highMgdL }) { s.highDays += 1 }
            let guardHours = (basalHour ... basalHour + 4).filter { cells.indices.contains($0) }
            if guardHours.contains(where: { isLow(cells[$0].all) }) { s.anyLowDays += 1 }
            for hour in [basalHour, basalHour + 1] where delivered.indices.contains(hour) {
                s.deliveredUnits += delivered[hour]
                s.scheduledUnits += scheduled[hour]
            }
            stats[hourOfDay[basalHour]] = s
        }
        return stats
    }

    static func group(_ multipliers: [Double], stats: [HourStats], lag: [Int]) -> [Finding] {
        var findings: [Finding] = []
        var hour = 0
        while hour < 24 {
            let change = multipliers[hour]
            guard change != 0 else { hour += 1; continue }
            var end = hour + 1
            while end < 24, multipliers[end] == change { end += 1 }
            let block = stats[hour ..< end]
            let ratios = block.compactMap(\.loopRatio)
            findings.append(Finding(
                startHour: hour,
                endHour: end,
                relativeChange: change,
                days: block.map(\.days).min() ?? 0,
                lowDays: block.map(\.lowDays).max() ?? 0,
                highDays: block.map(\.highDays).max() ?? 0,
                loopDeliveryPercent: InsightsMath.mean(ratios).map { ($0 * 100).rounded() },
                glucoseStartHour: (hour + (lag.min() ?? 0)) % 24,
                glucoseEndHour: (end + (lag.max() ?? 0) - 1) % 24 + 1
            ))
            hour = end
        }
        return findings
    }

    /// A plain summary for the AI model and the change log; the app shows its own localized text from the findings.
    static func reason(_ findings: [Finding]) -> String {
        findings.map { f in
            let direction = f.relativeChange < 0 ? "lower" : "raise"
            let percent = Int((abs(f.relativeChange) * 100).rounded())
            let evidence = f.relativeChange < 0
                ? "lows on \(f.lowDays) of \(f.days) days"
                : "highs on \(f.highDays) of \(f.days) days"
            let loop = f.loopDeliveryPercent.map { ", loop delivered \(Int($0))% of schedule" } ?? ""
            return "\(insightsTimeString(minute: f.startHour * 60))–\(insightsTimeString(minute: (f.endHour % 24) * 60)) \(direction) \(percent)% (\(evidence) at \(insightsTimeString(minute: f.glucoseStartHour * 60))–\(insightsTimeString(minute: (f.glucoseEndHour % 24) * 60))\(loop))"
        }.joined(separator: "; ")
    }
}
