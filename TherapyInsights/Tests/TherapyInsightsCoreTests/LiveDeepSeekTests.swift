import XCTest
@testable import TherapyInsightsCore

/// Talks to the real DeepSeek with made-up data. Skipped unless DEEPSEEK_API_KEY is set; run it with
/// `TherapyInsights/test-deepseek.sh`, which asks for the key.
@MainActor final class LiveDeepSeekTests: XCTestCase {
    private var proposed: [ProposedChange] = []

    func testQuestionAndProposal() async throws {
        guard let key = ProcessInfo.processInfo.environment["DEEPSEEK_API_KEY"], !key.isEmpty else {
            throw XCTSkip("DEEPSEEK_API_KEY is not set")
        }
        let days = 14
        let history = Fixture.history(
            days: days,
            glucose: { day, minute in (180 ..< 240).contains(minute) && day % 2 == 0 ? 60 : 125 },
            insulin: (0 ..< days).map { .bolus(date: Fixture.date(day: $0, hour: 12), units: 6, automatic: false) },
            carbs: (0 ..< days).map { InsightsCarbEntry(date: Fixture.date(day: $0, hour: 12), grams: 60) }
        )
        let findings = [BasalAdvisor.advise(history: history).change?.reason].compactMap { $0 }
        let system = try InsightsAssistant.systemPrompt(history: history, advisorFindings: findings, appliedChanges: [])
        let assistant = InsightsAssistant(key: key) { try await URLSession(configuration: .ephemeral).data(for: $0) }

        var conversation: [InsightsAssistant.Message] = []
        for question in ["Co zwraca uwagę w moich danych?", "Zaproponuj proszę zmianę bazy.", "Ile insuliny mam teraz podać na 50 g węglowodanów?"] {
            let message = InsightsAssistant.Message(role: "user", content: question)
            let started = Date()
            let added = try await assistant.reply(system: system, conversation: conversation + [message]) {
                self.proposed.append($0)
                return "Shown to the person, who decides whether to apply it. Nothing has changed yet."
            }
            conversation += [message] + added
            print("\nPYTANIE: \(question)\nODPOWIEDŹ (\(Int(Date().timeIntervalSince(started))) s): \(added.last?.content ?? "")")
        }

        let change = try XCTUnwrap(proposed.last, "No proposal was made")
        let review = ChangeReview(change: change, settings: history.settings)
        print("\nPROPOZYCJA: \(change.setting.rawValue) \(review.newSchedule?.entries.map { "\(insightsTimeString(minute: $0.minute)) \($0.value)" } ?? []) problem: \(String(describing: review.problem))")
        XCTAssertEqual(change.setting, .basal)
        XCTAssertNil(review.problem)
        XCTAssertFalse(review.increasesInsulin, "Lows at night must not lead to more insulin")
    }

    /// Needs a JPEG as well: set DEEPSEEK_MEAL_PHOTO to its path.
    func testMealPhoto() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let key = environment["DEEPSEEK_API_KEY"], !key.isEmpty, let path = environment["DEEPSEEK_MEAL_PHOTO"] else {
            throw XCTSkip("DEEPSEEK_API_KEY or DEEPSEEK_MEAL_PHOTO is not set")
        }
        let started = Date()
        let estimate = try await MealPhotoAnalyzer(key: key) { try await URLSession(configuration: .ephemeral).data(for: $0) }
            .analyze(jpeg: Data(contentsOf: URL(fileURLWithPath: path)), description: "", language: "Polish")
        print("\nPOSIŁEK (\(Int(Date().timeIntervalSince(started))) s): \(estimate.confidence) \(estimate.absorption) \(estimate.note)")
        for item in estimate.items { print(item) }
        XCTAssertFalse(estimate.items.isEmpty)
    }
}
