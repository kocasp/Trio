import Foundation

/// The history cut into 5-minute slots, with lookups shared by the report and the basal advisor.
struct InsightsTimeline {
    static let slot: TimeInterval = .insightsMinutes(5)

    let history: TherapyHistory
    let glucose: [InsightsGlucoseReading]
    let boluses: [(date: Date, units: Double, automatic: Bool)]
    let carbs: [InsightsCarbEntry]
    let slotStarts: [Date]
    /// Scheduled basal at each slot's midpoint
    let scheduledBasal: [Double]
    /// Basal actually running at each slot's midpoint: temp basal, 0 when suspended, otherwise scheduled
    let deliveredBasal: [Double]

    var calendar: Calendar { history.calendar }
    var days: Double { max(history.end.timeIntervalSince(history.start) / .insightsDays(1), 1.0 / 24) }

    init(history: TherapyHistory) {
        self.history = history
        let range = history.start ... history.end
        glucose = history.glucose.filter { range.contains($0.date) && $0.mgdL > 0 }.sorted { $0.date < $1.date }
        boluses = history.insulin.compactMap { event -> (Date, Double, Bool)? in
            guard case let .bolus(date, units, automatic) = event, range.contains(date), units > 0 else { return nil }
            return (date, units, automatic)
        }.sorted { $0.0 < $1.0 }
        carbs = history.carbs.filter { range.contains($0.date) && $0.grams > 0 }.sorted { $0.date < $1.date }

        var starts: [Date] = []
        var date = history.start
        while date < history.end {
            starts.append(date)
            date = date.addingTimeInterval(Self.slot)
        }
        slotStarts = starts

        let schedule = history.settings.basal
        let calendar = history.calendar
        let scheduled = starts.map { schedule.value(at: $0.addingTimeInterval(Self.slot / 2), calendar: calendar) }
        scheduledBasal = scheduled
        deliveredBasal = Self.deliveredBasal(slotStarts: starts, events: history.insulin, scheduled: scheduled)
    }

    /// The most recently started temp basal or suspend covering each slot's midpoint wins.
    private static func deliveredBasal(slotStarts: [Date], events: [InsulinEvent], scheduled: [Double]) -> [Double] {
        struct Basal { let start: Date; let end: Date; let rate: Double }
        let basals: [Basal] = events.compactMap {
            switch $0 {
            case let .tempBasal(start, end, rate) where end > start: return Basal(start: start, end: end, rate: max(0, rate))
            case let .suspend(start, end) where end > start: return Basal(start: start, end: end, rate: 0)
            default: return nil
            }
        }.sorted { $0.start < $1.start }

        var next = 0
        var active: [Basal] = []
        return slotStarts.enumerated().map { index, slotStart in
            let midpoint = slotStart.addingTimeInterval(slot / 2)
            while next < basals.count, basals[next].start <= midpoint {
                active.append(basals[next])
                next += 1
            }
            active.removeAll { $0.end <= midpoint }
            return active.last?.rate ?? scheduled[index]
        }
    }

    // MARK: Lookups

    func slotIndex(for date: Date) -> Int? {
        let index = Int((date.timeIntervalSince(history.start) / Self.slot).rounded(.down))
        return slotStarts.indices.contains(index) ? index : nil
    }

    func slotIndices(from start: Date, to end: Date) -> Range<Int> {
        let lower = max(0, Int((start.timeIntervalSince(history.start) / Self.slot).rounded(.down)))
        let upper = min(slotStarts.count, Int((end.timeIntervalSince(history.start) / Self.slot).rounded(.down)))
        return lower ..< max(lower, upper)
    }

    func glucose(near date: Date, tolerance: TimeInterval = .insightsMinutes(10)) -> Double? {
        var low = 0, high = glucose.count
        while low < high {
            let mid = (low + high) / 2
            if glucose[mid].date < date { low = mid + 1 } else { high = mid }
        }
        let best = [low - 1, low].filter { glucose.indices.contains($0) }
            .min { abs(glucose[$0].date.timeIntervalSince(date)) < abs(glucose[$1].date.timeIntervalSince(date)) }
        guard let best, abs(glucose[best].date.timeIntervalSince(date)) <= tolerance else { return nil }
        return glucose[best].mgdL
    }

    func glucose(from start: Date, to end: Date) -> [Double] {
        glucose.filter { $0.date >= start && $0.date <= end }.map(\.mgdL)
    }

    func carbs(from start: Date, to end: Date) -> [InsightsCarbEntry] {
        carbs.filter { $0.date >= start && $0.date <= end }
    }

    func manualBoluses(from start: Date, to end: Date) -> [(date: Date, units: Double, automatic: Bool)] {
        boluses.filter { !$0.automatic && $0.date >= start && $0.date <= end }
    }

    /// Units delivered as basal minus units scheduled over the window
    func basalDeviationUnits(from start: Date, to end: Date) -> Double {
        slotIndices(from: start, to: end).reduce(0) { $0 + (deliveredBasal[$1] - scheduledBasal[$1]) * Self.slot.insightsHours }
    }

    /// Slots within `after` of a meal or a manual bolus (and `before` ahead of one, for pre-boluses): glucose there
    /// says more about carb ratio and boluses than about basal.
    func mealAffectedSlots(before: TimeInterval = .insightsMinutes(30), after: TimeInterval = .insightsHours(4)) -> [Bool] {
        var affected = [Bool](repeating: false, count: slotStarts.count)
        let events = carbs.filter { $0.grams >= 5 }.map(\.date) + boluses.filter { !$0.automatic && $0.units >= 0.3 }.map(\.date)
        for date in events {
            for index in slotIndices(from: date.addingTimeInterval(-before), to: date.addingTimeInterval(after)) {
                affected[index] = true
            }
        }
        return affected
    }
}
