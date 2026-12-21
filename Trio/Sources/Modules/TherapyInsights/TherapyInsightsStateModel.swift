import Foundation
import Observation
import Swinject

/// A change applied from Therapy Insights, kept so it can be reviewed and undone.
struct TherapyInsightsChangeLogEntry: Codable, Identifiable, Equatable {
    var id = UUID()
    var date: Date
    var setting: InsightsSetting
    var source: ProposedChange.Source?
    var reason: String?
    var previous: [ProposedChange.Entry]
    var applied: [ProposedChange.Entry]
    var undone = false
}

/// The applied changes, newest first, in UserDefaults.
enum TherapyInsightsChangeLog {
    private static let key = "TherapyInsights.changeLog"

    static func load(defaults: UserDefaults = .standard) -> [TherapyInsightsChangeLogEntry] {
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([TherapyInsightsChangeLogEntry].self, from: data)) ?? []
    }

    static func save(_ entries: [TherapyInsightsChangeLogEntry], defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(Array(entries.prefix(100))), forKey: key)
    }

    /// The last time a dosing setting changed here; data before it says little about the current settings.
    static func lastDosingChange(in entries: [TherapyInsightsChangeLogEntry]) -> Date? {
        entries.filter { $0.setting != .target }.map(\.date).max()
    }
}

extension InsightsSchedule where Value == Double {
    var proposedEntries: [ProposedChange.Entry] {
        entries.map { .init(start: insightsTimeString(minute: $0.minute), value: $0.value) }
    }
}

@Observable final class TherapyInsightsStateModel {
    enum Phase: Equatable {
        case idle
        case loading
        case applying
    }

    static let dayOptions = [14, 21, 28]

    var days = 21
    var phase: Phase = .idle
    var errorMessage: String?
    var snapshot: TherapyInsightsSnapshot?
    var advice: BasalAdvisor.Advice?
    var ratioAdvice: RatioAdvisor.Advice?
    /// The proposals from the last analysis, at most one per setting
    var reviews: [ChangeReview] = []
    /// Dynamic ISF replaces the sensitivity setting, so proposing a change to it makes no sense
    var usesDynamicISF = false
    /// Set when analysis started later than requested because the settings changed recently
    var analysisStartedAfterChange: Date?
    var log: [TherapyInsightsChangeLogEntry] = TherapyInsightsChangeLog.load()
    var lastAppliedMessage: String?

    /// The algorithm settings the level choice covers, as they are now
    var activityValues: LoopActivityValues?
    var maxIOB: Decimal?
    var levelMessage: String?

    @ObservationIgnored private let service: TherapyInsightsService
    @ObservationIgnored private let settingsManager: SettingsManager?

    init(service: TherapyInsightsService, settingsManager: SettingsManager?) {
        self.service = service
        self.settingsManager = settingsManager
        refreshAlgorithm()
    }

    var activityLevel: LoopActivityLevel? { activityValues.flatMap(LoopActivityLevel.matching) }

    func refreshAlgorithm() {
        guard let preferences = settingsManager?.preferences else { return }
        activityValues = LoopActivityValues(preferences)
        maxIOB = preferences.maxIOB
        usesDynamicISF = preferences.useNewFormula
    }

    /// Sets the algorithm settings of `level`, the person having confirmed the comparison.
    func applyLevel(_ level: LoopActivityLevel) {
        guard let settingsManager else { return }
        settingsManager.preferences = level.values.applied(to: settingsManager.preferences)
        refreshAlgorithm()
        levelMessage = String(localized: "\(level.title) is active now. The loop uses it from its next run.")
        info(.settings, "My Algorithm: loop activity set to \(level.rawValue)")
    }

    var displayUnit: GlucoseUnit { snapshot?.history.settings.displayUnit ?? .mgdL }

    @MainActor func analyze() async {
        phase = .loading
        errorMessage = nil
        lastAppliedMessage = nil
        defer { phase = .idle }
        do {
            var snapshot = try await service.loadHistory(days: days)
            analysisStartedAfterChange = nil
            if let changed = TherapyInsightsChangeLog.lastDosingChange(in: log), changed > snapshot.history.start {
                var history = snapshot.history
                history.start = changed
                snapshot = TherapyInsightsSnapshot(history: history, profile: snapshot.profile, pump: snapshot.pump)
                analysisStartedAfterChange = changed
            }
            show(snapshot)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Analyzes `snapshot` and shows what follows from it.
    func show(_ snapshot: TherapyInsightsSnapshot) {
        let basal = BasalAdvisor.advise(history: snapshot.history)
        let ratios = RatioAdvisor.advise(
            history: snapshot.history,
            basalNeedsChange: basal.change != nil,
            analyzesSensitivity: !usesDynamicISF
        )
        self.snapshot = snapshot
        advice = basal
        ratioAdvice = ratios
        reviews = [basal.change, ratios.sensitivity, ratios.carbRatio].compactMap { $0 }.map {
            ChangeReview(change: $0, settings: snapshot.history.settings, pump: snapshot.pump)
        }
    }

    /// Applies a change the person confirmed. It is checked again first: when the settings are no longer the ones the
    /// proposal was compared with, nothing is saved.
    @discardableResult @MainActor func applyConfirmed(_ review: ChangeReview) async -> Bool {
        guard phase == .idle else { return false }
        guard let snapshot, review.canApply,
              ChangeReview(change: review.change, settings: snapshot.history.settings, pump: snapshot.pump) == review
        else {
            errorMessage = TherapyInsightsServiceError.notReady.localizedDescription
            return false
        }
        guard await apply(review) else { return false }
        // The other proposals were made for the settings before this change
        clearAnalysis()
        return true
    }

    func dismiss(_ review: ChangeReview) {
        reviews.removeAll { $0 == review }
        if reviews.isEmpty { clearAnalysis() }
    }

    private func clearAnalysis() {
        reviews = []
        advice = nil
        ratioAdvice = nil
    }

    /// The history the chat talks about, read now. The last changes stay in it; the model is told when they were.
    @MainActor func loadChatHistory() async throws -> TherapyInsightsSnapshot {
        let loaded = try await service.loadHistory(days: Self.dayOptions.last!)
        snapshot = loaded
        return loaded
    }

    /// A review that puts back the schedule from before `entry`; it goes through the same checks as any change.
    func undoReview(for entry: TherapyInsightsChangeLogEntry) -> ChangeReview? {
        guard let snapshot else { return nil }
        let change = ProposedChange(
            setting: entry.setting,
            reason: String(localized: "Undo the change from \(entry.date.formatted(date: .abbreviated, time: .shortened))"),
            schedule: entry.previous,
            source: entry.source
        )
        return ChangeReview(change: change, settings: snapshot.history.settings, pump: snapshot.pump)
    }

    @MainActor func undo(_ entry: TherapyInsightsChangeLogEntry) async {
        if snapshot == nil {
            await analyze()
        }
        guard let review = undoReview(for: entry) else { return }
        guard review.canApply else {
            errorMessage = TherapyInsightsText.problem(review.problem, unit: displayUnit)
                ?? String(localized: "This change cannot be undone from here. Edit the settings in Therapy instead.")
            return
        }
        if await apply(review), let index = log.firstIndex(where: { $0.id == entry.id }) {
            log[index].undone = true
            TherapyInsightsChangeLog.save(log)
        }
    }

    /// What the change log says: the findings in the person's language, or the model's own words.
    private func logReason(for review: ChangeReview) -> String? {
        guard review.change.source == .advisor else { return review.change.reason }
        let headlines = review.change.setting == .basal
            ? (advice?.findings ?? []).map(TherapyInsightsText.headline)
            : (ratioAdvice?.findings ?? []).filter { $0.setting == review.change.setting }.map(TherapyInsightsText.headline)
        return headlines.isEmpty ? review.change.reason : headlines.joined(separator: "\n")
    }

    @discardableResult @MainActor private func apply(_ review: ChangeReview) async -> Bool {
        guard let snapshot, let schedule = review.newSchedule else { return false }
        phase = .applying
        errorMessage = nil
        defer { phase = .idle }
        do {
            let previous = snapshot.history.settings.schedule(for: review.change.setting)
            self.snapshot = try await service.apply(review, to: snapshot)
            log.insert(
                TherapyInsightsChangeLogEntry(
                    date: Date(),
                    setting: review.change.setting,
                    source: review.change.source,
                    reason: logReason(for: review),
                    previous: previous.proposedEntries,
                    applied: schedule.proposedEntries
                ),
                at: 0
            )
            TherapyInsightsChangeLog.save(log)
            lastAppliedMessage = review.change.setting == .basal
                ? String(localized: "The new basal rates were sent to the pump and are active now.")
                : String(localized: "The new settings are active now.")
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
}
