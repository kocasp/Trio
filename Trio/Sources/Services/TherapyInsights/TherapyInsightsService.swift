import CoreData
import Foundation
import LoopKit
import Swinject

/// Reads the history Therapy Insights analyzes and applies a reviewed change the person confirmed.
protocol TherapyInsightsService: AnyObject {
    /// The last `days` days of glucose, pump history and carbs with the settings that are active now.
    func loadHistory(days: Int) async throws -> TherapyInsightsSnapshot
    /// Saves `review`'s schedule as the live settings, through the same path as Trio's own editors: the basal schedule
    /// goes to the pump first, and the save is refused when the active profile changed since `snapshot` was read.
    func apply(_ review: ChangeReview, to snapshot: TherapyInsightsSnapshot) async throws -> TherapyInsightsSnapshot
}

/// The history and the exact profile it was read with, so a confirmed change applies only to those settings.
struct TherapyInsightsSnapshot: @unchecked Sendable {
    let history: TherapyHistory
    let profile: TrioTherapyProfile
    let pump: PumpConstraints
}

enum TherapyInsightsServiceError: LocalizedError, Equatable {
    case notReady
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .notReady:
            return String(localized: "This change cannot be applied as proposed. Analyze again.")
        case let .invalid(reason):
            return reason
        }
    }
}

final class BaseTherapyInsightsService: TherapyInsightsService, Injectable {
    @Injected() private var therapyProfileManager: TherapyProfileManager!
    @Injected() private var settingsManager: SettingsManager!
    @Injected() private var deviceManager: DeviceDataManager!
    @Injected() private var storage: FileStorage!
    private let resolver: Resolver

    init(resolver: Resolver) {
        self.resolver = resolver
        injectServices(resolver)
    }

    // MARK: Reading

    func loadHistory(days: Int) async throws -> TherapyInsightsSnapshot {
        let end = Date()
        let start = end.addingTimeInterval(-Double(days) * 86400)

        async let glucose = fetchGlucose(from: start, to: end)
        async let pumpEvents = fetchPumpHistory(from: start.addingTimeInterval(-6 * 3600), to: end)
        async let carbs = fetchCarbs(from: start, to: end)

        let profile = therapyProfileManager.activeProfile()
        let pumpSettings = await storage.retrieveAsync(OpenAPS.Settings.settings, as: PumpSettings.self)
        let units = settingsManager.settings.units
        let pumpManager = deviceManager.pumpManager

        var settings = try Self.snapshot(of: profile, pumpSettings: pumpSettings, units: units)
        settings.insulinPeakMinutes = Self.insulinPeakMinutes(settingsManager.preferences)
        let pump = PumpConstraints(
            supportedBasalRates: pumpManager.map { BasalProfileEditor.Provider.editorRates($0.supportedBasalRates).map(\.doubleValue) },
            maximumBasalScheduleEntries: pumpManager?.maximumBasalScheduleEntryCount
        )

        let history = TherapyHistory(
            start: start,
            end: end,
            glucose: try await glucose,
            insulin: Self.insulinEvents(from: try await pumpEvents, until: end),
            carbs: try await carbs,
            settings: settings
        )
        return TherapyInsightsSnapshot(history: history, profile: profile, pump: pump)
    }

    static func snapshot(of profile: TrioTherapyProfile, pumpSettings: PumpSettings?, units: GlucoseUnits) throws -> TherapySnapshot {
        func schedule(_ entries: [(Int, Decimal)]) throws -> InsightsSchedule<Double> {
            guard let schedule = InsightsSchedule(entries.map { .init(minute: $0.0 / 60, value: $0.1.doubleValue) }) else {
                throw TherapyInsightsServiceError.invalid(String(localized: "The therapy settings are incomplete."))
            }
            return schedule
        }
        var snapshot = TherapySnapshot(
            basal: try schedule(profile.basal.map { ($0.seconds, $0.value) }),
            insulinSensitivity: try schedule(profile.sensitivity.map { ($0.seconds, $0.value) }),
            carbRatio: try schedule(profile.carbRatio.map { ($0.seconds, $0.value) }),
            target: try schedule(profile.target.map { ($0.seconds, $0.low) }),
            maximumBasal: pumpSettings.map(\.maxBasal.doubleValue),
            maximumBolus: pumpSettings.map(\.maxBolus.doubleValue),
            displayUnit: units == .mmolL ? .mmolL : .mgdL
        )
        if let pumpSettings { snapshot.insulinActionHours = pumpSettings.insulinActionCurve.doubleValue }
        return snapshot
    }

    /// When a dose peaks, as oref reads it from the preferences.
    static func insulinPeakMinutes(_ preferences: Preferences) -> Double {
        if preferences.useCustomPeakTime { return preferences.insulinPeakTime.doubleValue }
        return preferences.curve == .ultraRapid ? 55 : 75
    }

    private func fetchGlucose(from start: Date, to end: Date) async throws -> [InsightsGlucoseReading] {
        let context = CoreDataStack.shared.newTaskContext()
        context.name = "TherapyInsights.fetchGlucose"
        let results = try await CoreDataStack.shared.fetchEntitiesAsync(
            ofType: GlucoseStored.self,
            onContext: context,
            predicate: NSPredicate(format: "date >= %@ AND date <= %@ AND isManual == NO", start as NSDate, end as NSDate),
            key: "date",
            ascending: true,
            batchSize: 500
        )
        return await context.perform {
            (results as? [GlucoseStored] ?? []).compactMap { row in
                guard let date = row.date, row.glucose > 0 else { return nil }
                return InsightsGlucoseReading(date: date, mgdL: Double(row.glucose))
            }
        }
    }

    private func fetchCarbs(from start: Date, to end: Date) async throws -> [InsightsCarbEntry] {
        let context = CoreDataStack.shared.newTaskContext()
        context.name = "TherapyInsights.fetchCarbs"
        let results = try await CoreDataStack.shared.fetchEntitiesAsync(
            ofType: CarbEntryStored.self,
            onContext: context,
            predicate: NSPredicate(format: "date >= %@ AND date <= %@", start as NSDate, end as NSDate),
            key: "date",
            ascending: true,
            batchSize: 200
        )
        return await context.perform {
            (results as? [CarbEntryStored] ?? []).compactMap { row in
                guard let date = row.date, row.carbs > 0 else { return nil }
                return InsightsCarbEntry(date: date, grams: row.carbs)
            }
        }
    }

    /// One pump history row as the analysis needs it.
    struct PumpRow: Equatable {
        enum Kind: Equatable {
            case bolus(units: Double, automatic: Bool)
            /// `isScheduled` rows record the pump returning to the schedule; they end the previous temp basal
            case tempBasal(rate: Double, end: Date?, isScheduled: Bool)
            case suspend
            case resume
        }

        let date: Date
        let kind: Kind
    }

    private func fetchPumpHistory(from start: Date, to end: Date) async throws -> [PumpRow] {
        let context = CoreDataStack.shared.newTaskContext()
        context.name = "TherapyInsights.fetchPumpHistory"
        let results = try await CoreDataStack.shared.fetchEntitiesAsync(
            ofType: PumpEventStored.self,
            onContext: context,
            predicate: NSPredicate(format: "timestamp >= %@ AND timestamp <= %@", start as NSDate, end as NSDate),
            key: "timestamp",
            ascending: true,
            batchSize: 500,
            relationshipKeyPathsForPrefetching: ["bolus", "tempBasal"]
        )
        return await context.perform {
            (results as? [PumpEventStored] ?? []).compactMap { row -> PumpRow? in
                guard let date = row.timestamp else { return nil }
                // Every kind of bolus (SMB, meal, correction, external insulin) has a bolus row
                if let bolus = row.bolus {
                    guard let amount = bolus.amount?.doubleValue, amount > 0 else { return nil }
                    return PumpRow(date: date, kind: .bolus(units: amount, automatic: bolus.isSMB))
                }
                switch row.type {
                case PumpEventStored.EventType.tempBasal.rawValue:
                    guard let temp = row.tempBasal, let rate = temp.rate?.doubleValue else { return nil }
                    let end = temp.endDate ?? date.addingTimeInterval(Double(temp.duration) * 60)
                    return PumpRow(date: temp.startDate ?? date, kind: .tempBasal(rate: rate, end: end, isScheduled: temp.isScheduledBasal))
                case PumpEventStored.EventType.pumpSuspend.rawValue:
                    return PumpRow(date: date, kind: .suspend)
                case PumpEventStored.EventType.pumpResume.rawValue:
                    return PumpRow(date: date, kind: .resume)
                default:
                    return nil
                }
            }
        }
    }

    /// Temp basals end at their own end or when the next basal event starts, whichever is first (a cancel or a return to
    /// the schedule is recorded as its own row); a suspend lasts until the next resume or basal row.
    static func insulinEvents(from rows: [PumpRow], until end: Date) -> [InsulinEvent] {
        let rows = rows.sorted { $0.date < $1.date }
        let basalRows = rows.filter { if case .bolus = $0.kind { return false } else { return true } }

        var events: [InsulinEvent] = rows.compactMap {
            if case let .bolus(units, automatic) = $0.kind { return .bolus(date: $0.date, units: units, automatic: automatic) }
            return nil
        }

        for (index, row) in basalRows.enumerated() {
            let next = basalRows[(index + 1)...].first { $0.date > row.date }?.date ?? end
            switch row.kind {
            case let .tempBasal(rate, ownEnd, isScheduled):
                guard !isScheduled else { continue }
                let stop = min(ownEnd ?? next, next, end)
                if stop > row.date { events.append(.tempBasal(start: row.date, end: stop, unitsPerHour: rate)) }
            case .suspend:
                let stop = min(next, end)
                if stop > row.date { events.append(.suspend(start: row.date, end: stop)) }
            case .resume, .bolus:
                continue
            }
        }
        return events
    }

    // MARK: Applying

    func apply(_ review: ChangeReview, to snapshot: TherapyInsightsSnapshot) async throws -> TherapyInsightsSnapshot {
        guard review.canApply, let schedule = review.newSchedule else { throw TherapyInsightsServiceError.notReady }

        let base = snapshot.profile
        let updated = Self.profile(base, replacing: review.change.setting, with: schedule)

        // Trio's own checks, on top of the review's
        let pumpSettings = await storage.retrieveAsync(OpenAPS.Settings.settings, as: PumpSettings.self)
        let basalLimits = TherapyBasalLimits(pumpManager: deviceManager.pumpManager, maxBasal: pumpSettings?.maxBasal ?? 0)
        if let problem = TherapyProfileValidator.validateChanges(updated, from: base, basalLimits: basalLimits) {
            throw TherapyInsightsServiceError.invalid(problem)
        }

        let setting = review.change.setting
        let resolver = self.resolver
        _ = try await therapyProfileManager.saveLiveSettings(
            expectedActiveName: base.name,
            expectedFingerprint: base.fingerprint(units: .mgdL),
            writesBasalSchedule: setting == .basal
        ) {
            switch setting {
            case .basal:
                let provider = BasalProfileEditor.Provider(resolver: resolver)
                for try await _ in provider.saveProfile(updated.basalProfileEntries).values {}
            case .insulinSensitivity:
                ISFEditor.Provider(resolver: resolver).saveProfile(updated.insulinSensitivities)
            case .carbRatio:
                CarbRatioEditor.Provider(resolver: resolver).saveProfile(updated.carbRatios)
            case .target:
                TargetsEditor.Provider(resolver: resolver).saveProfile(updated.bgTargets)
            }
        }
        info(.settings, "Therapy Insights: applied \(setting.rawValue) change (\(review.change.source?.rawValue ?? "?"))")
        return try await loadHistory(days: Int((snapshot.history.end.timeIntervalSince(snapshot.history.start) / 86400).rounded()))
    }

    static func profile(_ base: TrioTherapyProfile, replacing setting: InsightsSetting, with schedule: InsightsSchedule<Double>) -> TrioTherapyProfile {
        let entries = schedule.entries.map { TherapyScheduleEntry(seconds: $0.minute * 60, value: Decimal($0.value).rounded(scale: 3)) }
        return TrioTherapyProfile(
            name: base.name,
            basal: setting == .basal ? entries : base.basal,
            carbRatio: setting == .carbRatio ? entries.map { .init(seconds: $0.seconds, value: $0.value.rounded(scale: 1)) } : base.carbRatio,
            sensitivity: setting == .insulinSensitivity ? entries.map { .init(seconds: $0.seconds, value: $0.value.rounded(scale: 0)) } : base.sensitivity,
            target: setting == .target
                ? entries.map { TherapyTargetEntry(seconds: $0.seconds, low: $0.value.rounded(scale: 0), high: $0.value.rounded(scale: 0)) }
                : base.target
        )
    }
}

private extension Decimal {
    var doubleValue: Double { NSDecimalNumber(decimal: self).doubleValue }
}
