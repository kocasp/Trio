import Foundation

// All glucose values in this module are mg/dL, insulin in U, basal in U/h, carbs in g.
// The app converts to and from the person's display unit at the edges.

public struct InsightsGlucoseReading: Equatable, Sendable {
    public var date: Date
    public var mgdL: Double

    public init(date: Date, mgdL: Double) {
        self.date = date
        self.mgdL = mgdL
    }
}

public struct InsightsCarbEntry: Equatable, Sendable {
    public var date: Date
    public var grams: Double

    public init(date: Date, grams: Double) {
        self.date = date
        self.grams = grams
    }
}

/// Insulin delivery as recorded in the pump history.
public enum InsulinEvent: Equatable, Sendable {
    /// `automatic` is true for SMBs and other boluses the loop gave on its own.
    case bolus(date: Date, units: Double, automatic: Bool)
    case tempBasal(start: Date, end: Date, unitsPerHour: Double)
    case suspend(start: Date, end: Date)

    var start: Date {
        switch self {
        case let .bolus(date, _, _): return date
        case let .tempBasal(start, _, _): return start
        case let .suspend(start, _): return start
        }
    }
}

public enum GlucoseUnit: String, Codable, Sendable {
    case mgdL = "mg/dL"
    case mmolL = "mmol/L"

    public static let mgdLPerMmolL = 18.0182

    public func fromMgdL(_ value: Double) -> Double {
        self == .mgdL ? value : value / Self.mgdLPerMmolL
    }

    public func toMgdL(_ value: Double) -> Double {
        self == .mgdL ? value : value * Self.mgdLPerMmolL
    }
}

/// A value that repeats every day, changing at given minutes after midnight.
public struct InsightsSchedule<Value: Equatable & Sendable>: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        /// Minutes after midnight, 0..<1440
        public var minute: Int
        public var value: Value

        public init(minute: Int, value: Value) {
            self.minute = minute
            self.value = value
        }
    }

    public private(set) var entries: [Entry]

    /// Nil unless the first entry starts at midnight and the start times increase.
    public init?(_ entries: [Entry]) {
        guard let first = entries.first, first.minute == 0,
              zip(entries, entries.dropFirst()).allSatisfy({ $0.minute < $1.minute }),
              entries.last!.minute < 1440
        else {
            return nil
        }
        self.entries = entries
    }

    public func value(atMinute minute: Int) -> Value {
        let minute = ((minute % 1440) + 1440) % 1440
        return entries.last(where: { $0.minute <= minute })!.value
    }

    public func value(at date: Date, calendar: Calendar) -> Value {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return value(atMinute: (parts.hour ?? 0) * 60 + (parts.minute ?? 0))
    }

    /// The same schedule with adjacent equal values merged.
    public func coalesced() -> InsightsSchedule<Value> {
        var merged: [Entry] = []
        for entry in entries where merged.last?.value != entry.value {
            merged.append(entry)
        }
        return InsightsSchedule(merged)!
    }

    /// Every boundary of either schedule, so two schedules can be compared time by time.
    public static func boundaries(_ a: InsightsSchedule, _ b: InsightsSchedule) -> [Int] {
        Array(Set(a.entries.map(\.minute) + b.entries.map(\.minute))).sorted()
    }
}

/// The therapy settings the analysis reads and a proposal can change.
public struct TherapySnapshot: Equatable, Sendable {
    public var basal: InsightsSchedule<Double>
    /// mg/dL per U
    public var insulinSensitivity: InsightsSchedule<Double>
    /// g per U
    public var carbRatio: InsightsSchedule<Double>
    /// mg/dL; Trio has one target per time of day
    public var target: InsightsSchedule<Double>
    public var maximumBasal: Double?
    public var maximumBolus: Double?
    public var displayUnit: GlucoseUnit
    /// The insulin model: how long a dose acts and when it peaks
    public var insulinActionHours = 6.0
    public var insulinPeakMinutes = 75.0

    public init(
        basal: InsightsSchedule<Double>,
        insulinSensitivity: InsightsSchedule<Double>,
        carbRatio: InsightsSchedule<Double>,
        target: InsightsSchedule<Double>,
        maximumBasal: Double?,
        maximumBolus: Double?,
        displayUnit: GlucoseUnit
    ) {
        self.basal = basal
        self.insulinSensitivity = insulinSensitivity
        self.carbRatio = carbRatio
        self.target = target
        self.maximumBasal = maximumBasal
        self.maximumBolus = maximumBolus
        self.displayUnit = displayUnit
    }
}

/// What the connected pump accepts.
public struct PumpConstraints: Equatable, Sendable {
    public var supportedBasalRates: [Double]?
    public var maximumBasalScheduleEntries: Int?

    public init(supportedBasalRates: [Double]? = nil, maximumBasalScheduleEntries: Int? = nil) {
        self.supportedBasalRates = supportedBasalRates
        self.maximumBasalScheduleEntries = maximumBasalScheduleEntries
    }
}

/// The raw history an analysis runs on.
public struct TherapyHistory: Sendable {
    public var start: Date
    public var end: Date
    public var glucose: [InsightsGlucoseReading]
    public var insulin: [InsulinEvent]
    public var carbs: [InsightsCarbEntry]
    public var settings: TherapySnapshot
    public var calendar: Calendar

    public init(
        start: Date,
        end: Date,
        glucose: [InsightsGlucoseReading],
        insulin: [InsulinEvent],
        carbs: [InsightsCarbEntry],
        settings: TherapySnapshot,
        calendar: Calendar = .current
    ) {
        self.start = start
        self.end = end
        self.glucose = glucose
        self.insulin = insulin
        self.carbs = carbs
        self.settings = settings
        self.calendar = calendar
    }
}

extension TimeInterval {
    static func insightsMinutes(_ value: Double) -> TimeInterval { value * 60 }
    static func insightsHours(_ value: Double) -> TimeInterval { value * 3600 }
    static func insightsDays(_ value: Double) -> TimeInterval { value * 86400 }
    var insightsHours: Double { self / 3600 }
}

/// Small statistics helpers. Free functions rather than extensions on Array, so nothing in the app module that
/// compiles these files can make a call ambiguous.
enum InsightsMath {
    static func round(_ value: Double, _ places: Int) -> Double {
        let multiplier = pow(10, Double(places))
        return (value * multiplier).rounded() / multiplier
    }

    static func mean(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    /// Linearly interpolated percentile of a sorted array
    static func percentile(_ sorted: [Double], _ fraction: Double) -> Double? {
        guard !sorted.isEmpty else { return nil }
        let position = fraction * Double(sorted.count - 1)
        let lower = Int(position.rounded(.down))
        let upper = Swift.min(lower + 1, sorted.count - 1)
        return sorted[lower] + (sorted[upper] - sorted[lower]) * (position - Double(lower))
    }

    static func median(_ values: [Double]) -> Double? {
        percentile(values.sorted(), 0.5)
    }

    static func percent<T>(_ values: [T], where predicate: (T) -> Bool) -> Double {
        guard !values.isEmpty else { return 0 }
        return round(Double(values.filter(predicate).count) / Double(values.count) * 100, 1)
    }
}
