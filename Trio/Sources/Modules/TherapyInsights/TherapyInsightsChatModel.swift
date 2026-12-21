import Foundation
import Observation

/// The conversation with DeepSeek. Everything it proposes is checked by `ChangeReview` and shown with its own Apply
/// button; the model itself has no way to change a setting.
@MainActor @Observable final class TherapyInsightsChatModel {
    enum ProposalState: Equatable {
        case open
        case applied
        case dismissed
    }

    struct Item: Identifiable, Equatable {
        enum Content: Equatable {
            case question(String)
            case answer(String)
            case proposal(ChangeReview, ProposalState)
        }

        let id = UUID()
        var content: Content
    }

    static let keychainKey = "TherapyInsights.deepSeekKey"

    var items: [Item] = []
    var draft = ""
    var isWaiting = false
    var errorMessage: String?
    private(set) var hasKey: Bool

    @ObservationIgnored private let insights: TherapyInsightsStateModel
    @ObservationIgnored private let keychain: Keychain
    @ObservationIgnored private let transport: InsightsAssistant.Transport
    @ObservationIgnored private var conversation: [InsightsAssistant.Message] = []
    @ObservationIgnored private var systemPrompt: String?
    @ObservationIgnored private var daysWithData = 0
    /// The usable proposal of the answer being written; the last one counts
    @ObservationIgnored private var proposed: ChangeReview?

    nonisolated static let network: InsightsAssistant.Transport = { request in
        // Nothing of the conversation stays on disk
        try await URLSession(configuration: .ephemeral).data(for: request)
    }

    init(
        insights: TherapyInsightsStateModel,
        keychain: Keychain,
        transport: @escaping InsightsAssistant.Transport = TherapyInsightsChatModel.network
    ) {
        self.insights = insights
        self.keychain = keychain
        self.transport = transport
        let key: String? = keychain.getValue(String.self, forKey: Self.keychainKey)
        hasKey = key?.isEmpty == false
    }

    // MARK: Key

    /// Saves the key; the person agreed on the same screen to what is sent.
    func saveKey(_ key: String) {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        keychain.setValue(key, forKey: Self.keychainKey)
        let saved: String? = keychain.getValue(String.self, forKey: Self.keychainKey)
        hasKey = saved == key
        errorMessage = hasKey ? nil : String(localized: "The key could not be saved.")
    }

    func removeKey() {
        keychain.removeObject(forKey: Self.keychainKey)
        hasKey = false
        startOver()
    }

    // MARK: Conversation

    func startOver() {
        items = []
        conversation = []
        systemPrompt = nil
        errorMessage = nil
    }

    func send(_ text: String) async {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isWaiting else { return }
        guard let key: String = keychain.getValue(String.self, forKey: Self.keychainKey) else {
            hasKey = false
            return
        }
        isWaiting = true
        errorMessage = nil
        draft = ""
        let question = Item(content: .question(text))
        items.append(question)
        defer { isWaiting = false }

        do {
            let system = try await prompt()
            let message = InsightsAssistant.Message(role: "user", content: text)
            proposed = nil
            let added = try await InsightsAssistant(key: key, transport: transport)
                .reply(system: system, conversation: conversation + [message]) { change in
                    guard let review = self.review(change) else { return "Rejected: the settings could not be read." }
                    guard review.canApply else { return "Rejected by the app: \(Self.explanation(review.problem))" }
                    self.proposed = review
                    return "Shown to the person, who decides whether to apply it. Nothing has changed yet."
                }
            conversation += [message] + added
            items.append(Item(content: .answer(added.last?.content ?? "")))
            if let proposed { items.append(Item(content: .proposal(proposed, .open))) }
        } catch {
            // The question goes back into the field, so sending again does not repeat it in the conversation
            items.removeAll { $0.id == question.id }
            draft = text
            errorMessage = TherapyInsightsText.assistantFailure(error)
        }
    }

    private func prompt() async throws -> String {
        if let systemPrompt { return systemPrompt }
        let snapshot = try await insights.loadChatHistory()
        let basal = BasalAdvisor.advise(history: snapshot.history)
        let ratios = RatioAdvisor.advise(
            history: snapshot.history, basalNeedsChange: basal.change != nil, analyzesSensitivity: !insights.usesDynamicISF
        )
        daysWithData = basal.daysAnalyzed
        var findings = [basal.change, ratios.sensitivity, ratios.carbRatio].compactMap { $0?.reason }
        if insights.usesDynamicISF { findings.append("Dynamic ISF is on, so the sensitivity schedule has little effect; do not propose changing it.") }
        let prompt = try InsightsAssistant.systemPrompt(
            history: snapshot.history,
            advisorFindings: findings,
            appliedChanges: insights.log.prefix(10).map { .init(date: $0.date, setting: $0.setting, undone: $0.undone) }
        )
        systemPrompt = prompt
        return prompt
    }

    // MARK: Proposals

    /// `change` checked against the settings and the change log as they are now.
    func review(_ change: ProposedChange) -> ChangeReview? {
        guard let snapshot = insights.snapshot else { return nil }
        return ChangeReview(change: change, settings: snapshot.history.settings, pump: snapshot.pump)
            .gatedForAI(daysWithData: daysWithData, lastChange: insights.log.first?.date, now: Date())
    }

    /// Whether an open proposal is still the comparison the person saw.
    func isCurrent(_ review: ChangeReview) -> Bool {
        self.review(review.change) == review
    }

    func apply(_ review: ChangeReview) async {
        guard isCurrent(review), let id = items.last(where: { $0.content == .proposal(review, .open) })?.id else { return }
        if await insights.applyConfirmed(review) {
            setState(.applied, item: id)
            // The model hears about the change with the next question, from fresh data
            systemPrompt = nil
        } else {
            errorMessage = insights.errorMessage
        }
    }

    func dismiss(item id: UUID) { setState(.dismissed, item: id) }

    private func setState(_ state: ProposalState, item id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }), case let .proposal(review, _) = items[index].content else { return }
        items[index].content = .proposal(review, state)
    }

    /// Why the app refused a proposal, for the model.
    static func explanation(_ problem: ReviewProblem?) -> String {
        switch problem {
        case .malformed: return "the schedule must start at 00:00, use hours or half hours in order, and have positive values."
        case let .outsideLimits(value): return "\(value) is outside the allowed range."
        case let .aboveMaximumBasal(value, maximum): return "\(value) U/h is above the maximum basal of \(maximum) U/h."
        case let .tooManyEntries(maximum): return "the pump accepts at most \(maximum) entries."
        case let .changeTooLarge(minute, percent): return "the value at \(insightsTimeString(minute: minute)) changes by more than \(percent)%."
        case .noChange: return "it equals the current settings."
        case let .tooSoon(hours): return "more insulin needs \(hours) hours since the last change. Tell the person to wait; do not retry."
        case let .notEnoughData(days, needed): return "more insulin needs \(needed) days of full CGM data, there are \(days). Tell the person; do not retry."
        case nil: return "it cannot be applied."
        }
    }
}
