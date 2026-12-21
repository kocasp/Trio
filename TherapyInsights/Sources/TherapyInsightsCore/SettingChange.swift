import Foundation

public enum InsightsSetting: String, Codable, CaseIterable, Sendable {
    case basal
    case insulinSensitivity
    case carbRatio
    case target
}

/// A proposed new schedule for one setting, from the basal advisor or the AI model.
/// Values are always basal U/h, sensitivity mg/dL per U, carb ratio g per U, target mg/dL.
public struct ProposedChange: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        /// "HH:MM", on the hour or half hour
        public var start: String
        public var value: Double

        public init(start: String, value: Double) {
            self.start = start
            self.value = value
        }
    }

    public enum Source: String, Codable, Sendable {
        case advisor
        case ai
    }

    public var setting: InsightsSetting
    public var reason: String?
    /// The complete schedule for the whole day
    public var schedule: [Entry]
    public var source: Source?

    public init(setting: InsightsSetting, reason: String?, schedule: [Entry], source: Source?) {
        self.setting = setting
        self.reason = reason
        self.schedule = schedule
        self.source = source
    }
}

/// The hard limits a change must stay within; nothing outside them can be applied.
public struct SafetyLimits: Equatable, Sendable {
    /// Largest change of any value at any time of day, relative to the current value
    public var maximumRelativeChange = 0.2
    public var carbRatio: ClosedRange<Double> = 1 ... 50
    public var insulinSensitivity: ClosedRange<Double> = 9 ... 540
    public var target: ClosedRange<Double> = 72 ... 180
    public var basal: ClosedRange<Double> = 0.025 ... 30
    public var maximumSegments = 48

    public init() {}
}

public enum ReviewProblem: Equatable, Sendable {
    case malformed
    case outsideLimits(value: Double)
    case aboveMaximumBasal(value: Double, maximum: Double)
    case tooManyEntries(maximum: Int)
    case changeTooLarge(minute: Int, percent: Int)
    case noChange
    /// More insulin was proposed too soon after the last change to see what that one did
    case tooSoon(hours: Int)
    /// More insulin was proposed from too few days of data
    case notEnoughData(days: Int, needed: Int)
}

/// One proposed change checked against the live settings: ready to apply when `problem` is nil.
public struct ChangeReview: Equatable, Sendable {
    public struct Row: Equatable, Sendable {
        public var minute: Int
        public var current: Double
        public var proposed: Double
        public var isChanged: Bool { abs(current - proposed) > 0.0005 }
        /// Relative change, e.g. -0.1 for 10% lower
        public var relativeChange: Double { current > 0 ? (proposed - current) / current : 0 }
    }

    public let change: ProposedChange
    public let rows: [Row]
    public private(set) var problem: ReviewProblem?
    /// The schedule to save, after rounding to what the pump and Trio accept
    public private(set) var newSchedule: InsightsSchedule<Double>?

    public var canApply: Bool { problem == nil && newSchedule != nil }

    /// Whether any time of day would get more insulin: a higher basal, or a lower sensitivity, carb ratio or target.
    public var increasesInsulin: Bool {
        rows.contains { $0.isChanged && (change.setting == .basal ? $0.proposed > $0.current : $0.proposed < $0.current) }
    }

    /// The extra rules for a change the AI model proposed. More insulin needs enough data and time to see the effect of
    /// the last change, so small steps cannot add up in one conversation; less insulin is always allowed.
    public func gatedForAI(daysWithData: Int, lastChange: Date?, now: Date, neededDays: Int = 7, waitHours: Int = 72) -> ChangeReview {
        guard problem == nil, increasesInsulin else { return self }
        var copy = self
        if daysWithData < neededDays {
            copy.problem = .notEnoughData(days: daysWithData, needed: neededDays)
        } else if let lastChange, now.timeIntervalSince(lastChange) < Double(waitHours) * 3600 {
            copy.problem = .tooSoon(hours: waitHours)
        } else {
            return self
        }
        copy.newSchedule = nil
        return copy
    }

    /// Consecutive rows with the same current and proposed values as one block of the day.
    public struct Block: Equatable, Sendable {
        public var row: Row
        /// Minutes after midnight; 1440 at the end of the day
        public var endMinute: Int
    }

    public var blocks: [Block] {
        var blocks: [Block] = []
        for row in rows {
            if let last = blocks.last, last.row.current == row.current, last.row.proposed == row.proposed { continue }
            if !blocks.isEmpty { blocks[blocks.count - 1].endMinute = row.minute }
            blocks.append(Block(row: row, endMinute: 1440))
        }
        return blocks
    }

    public init(
        change: ProposedChange,
        settings: TherapySnapshot,
        pump: PumpConstraints = PumpConstraints(),
        limits: SafetyLimits = SafetyLimits()
    ) {
        self.change = change
        let current = settings.schedule(for: change.setting)

        guard let proposed = Self.parse(change, rounding: { Self.round($0, setting: change.setting, pump: pump) }) else {
            rows = []
            problem = .malformed
            newSchedule = nil
            return
        }

        let rows = InsightsSchedule.boundaries(current, proposed).map {
            Row(minute: $0, current: current.value(atMinute: $0), proposed: proposed.value(atMinute: $0))
        }
        self.rows = rows
        problem = Self.check(proposed, rows: rows, setting: change.setting, settings: settings, pump: pump, limits: limits)
        newSchedule = problem == nil ? proposed.coalesced() : nil
    }

    private static func parse(_ change: ProposedChange, rounding: (Double) -> Double) -> InsightsSchedule<Double>? {
        var entries: [InsightsSchedule<Double>.Entry] = []
        for entry in change.schedule {
            let parts = entry.start.split(separator: ":").compactMap { Int($0) }
            guard parts.count == 2, (0 ..< 24).contains(parts[0]), [0, 30].contains(parts[1]),
                  entry.value.isFinite, entry.value > 0
            else { return nil }
            entries.append(.init(minute: parts[0] * 60 + parts[1], value: rounding(entry.value)))
        }
        return InsightsSchedule(entries)
    }

    static func round(_ value: Double, setting: InsightsSetting, pump: PumpConstraints) -> Double {
        switch setting {
        case .basal:
            if let rates = pump.supportedBasalRates?.filter({ $0 > 0 }), !rates.isEmpty {
                return rates.min { abs($0 - value) < abs($1 - value) }!
            }
            return InsightsMath.round(value, 3)
        case .carbRatio: return InsightsMath.round(value, 1)
        case .insulinSensitivity, .target: return InsightsMath.round(value, 0)
        }
    }

    private static func check(
        _ proposed: InsightsSchedule<Double>,
        rows: [Row],
        setting: InsightsSetting,
        settings: TherapySnapshot,
        pump: PumpConstraints,
        limits: SafetyLimits
    ) -> ReviewProblem? {
        let bounds: ClosedRange<Double>
        switch setting {
        case .basal: bounds = limits.basal
        case .insulinSensitivity: bounds = limits.insulinSensitivity
        case .carbRatio: bounds = limits.carbRatio
        case .target: bounds = limits.target
        }
        if let value = proposed.entries.map(\.value).first(where: { !bounds.contains($0) }) {
            return .outsideLimits(value: value)
        }
        if setting == .basal {
            if let maximum = settings.maximumBasal, let value = proposed.entries.map(\.value).first(where: { $0 > maximum + 0.000001 }) {
                return .aboveMaximumBasal(value: value, maximum: maximum)
            }
        }
        let maximumEntries = min(limits.maximumSegments, setting == .basal ? pump.maximumBasalScheduleEntries ?? .max : .max)
        if proposed.coalesced().entries.count > maximumEntries {
            return .tooManyEntries(maximum: maximumEntries)
        }
        if let row = rows.first(where: { abs($0.relativeChange) > limits.maximumRelativeChange + 0.005 }) {
            return .changeTooLarge(minute: row.minute, percent: Int((limits.maximumRelativeChange * 100).rounded()))
        }
        if !rows.contains(where: \.isChanged) {
            return .noChange
        }
        return nil
    }
}

public extension TherapySnapshot {
    func schedule(for setting: InsightsSetting) -> InsightsSchedule<Double> {
        switch setting {
        case .basal: return basal
        case .insulinSensitivity: return insulinSensitivity
        case .carbRatio: return carbRatio
        case .target: return target
        }
    }

    /// The settings with a reviewed change applied, to check what the next change would be compared with.
    func applying(_ setting: InsightsSetting, _ schedule: InsightsSchedule<Double>) -> TherapySnapshot {
        var copy = self
        switch setting {
        case .basal: copy.basal = schedule
        case .insulinSensitivity: copy.insulinSensitivity = schedule
        case .carbRatio: copy.carbRatio = schedule
        case .target: copy.target = schedule
        }
        return copy
    }
}
