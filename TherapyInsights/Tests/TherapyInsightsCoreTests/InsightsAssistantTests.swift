import XCTest
@testable import TherapyInsightsCore

@MainActor final class InsightsAssistantTests: XCTestCase {
    private var proposed: [ProposedChange] = []

    /// Answers with the queued bodies in order and keeps the requests.
    private actor Server {
        var replies: [(Int, String)]
        var requests: [URLRequest] = []
        init(_ replies: [(Int, String)]) { self.replies = replies }

        func handle(_ request: URLRequest) -> (Data, URLResponse) {
            requests.append(request)
            let (status, body) = replies.count > 1 ? replies.removeFirst() : replies[0]
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }

        func body(_ index: Int) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(requests[index].httpBody)) as? [String: Any])
        }
    }

    private func assistant(_ server: Server) -> InsightsAssistant {
        InsightsAssistant(key: "test-key") { await server.handle($0) }
    }

    private let answer = #"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Done","reasoning_content":"r2"}}]}"#
    private func toolCall(_ arguments: String) -> String {
        let escaped = String(decoding: try! JSONEncoder().encode(arguments), as: UTF8.self)
        return #"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","content":null,"reasoning_content":"r1","tool_calls":[{"id":"c1","type":"function","function":{"name":"propose_change","arguments":\#(escaped)}}]}}]}"#
    }

    func testAPlainAnswer() async throws {
        let server = Server([(200, answer)])
        let added = try await assistant(server).reply(system: "S", conversation: [.init(role: "user", content: "Hi")]) { _ in "" }
        XCTAssertEqual(added.map(\.content), ["Done"])
        let request = await server.requests[0]
        XCTAssertEqual(request.url, URL(string: "https://api.deepseek.com/chat/completions"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        let body = try await server.body(0)
        XCTAssertEqual((body["messages"] as? [[String: Any]])?.compactMap { $0["role"] as? String }, ["system", "user"])
    }

    func testAProposalGoesToTheAppAndItsAnswerAndReasoningGoBack() async throws {
        let server = Server([(200, toolCall(#"{"setting":"carbRatio","reason":"Lows","schedule":[{"start":"00:00","value":11}]}"#)), (200, answer)])
        let added = try await assistant(server).reply(system: "S", conversation: [.init(role: "user", content: "Hi")]) {
            self.proposed.append($0)
            return "Shown"
        }
        XCTAssertEqual(proposed, [ProposedChange(setting: .carbRatio, reason: "Lows", schedule: [.init(start: "00:00", value: 11)], source: .ai)])
        XCTAssertEqual(added.map(\.role), ["assistant", "tool", "assistant"])

        let body = try await server.body(1)
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages[2]["reasoning_content"] as? String, "r1")
        XCTAssertEqual((messages[2]["tool_calls"] as? [[String: Any]])?.first?["id"] as? String, "c1")
        XCTAssertEqual(messages[3]["tool_call_id"] as? String, "c1")
        XCTAssertEqual(messages[3]["content"] as? String, "Shown")
    }

    func testInvalidArgumentsNeverReachTheApp() async throws {
        for arguments in ["{not json", #"{"setting":"maxIOB","reason":"","schedule":[{"start":"00:00","value":9}]}"#, #"{"setting":"basal","reason":"","schedule":[]}"#] {
            let server = Server([(200, toolCall(arguments)), (200, answer)])
            let added = try await assistant(server).reply(system: "S", conversation: []) { _ in XCTFail("proposed"); return "" }
            XCTAssertTrue(added[1].content.hasPrefix("Rejected"))
        }
    }

    func testEndlessProposalsStop() async throws {
        let server = Server([(200, toolCall(#"{"setting":"carbRatio","reason":"","schedule":[{"start":"00:00","value":11}]}"#))])
        do {
            _ = try await assistant(server).reply(system: "S", conversation: []) { _ in "ok" }
            XCTFail("expected an error")
        } catch { XCTAssertEqual(error as? InsightsAssistant.Failure, .incomplete) }
        let count = await server.requests.count
        XCTAssertEqual(count, InsightsAssistant.maximumRounds)
        let last = try await server.body(count - 1)
        XCTAssertEqual(last["tool_choice"] as? String, "none")
    }

    func testFailures() async {
        let cut = #"{"choices":[{"finish_reason":"length","message":{"role":"assistant","content":"half"}}]}"#
        let cases: [(Int, String, InsightsAssistant.Failure)] = [
            (401, "", .invalidKey), (402, "", .noBalance), (429, "", .busy), (503, "", .busy), (400, "", .server(status: 400)),
            (200, "<html>", .unreadable), (200, #"{"choices":[]}"#, .unreadable), (200, cut, .incomplete)
        ]
        for (status, body, expected) in cases {
            do {
                _ = try await assistant(Server([(status, body)])).reply(system: "S", conversation: []) { _ in "" }
                XCTFail("expected \(expected)")
            } catch { XCTAssertEqual(error as? InsightsAssistant.Failure, expected) }
        }
    }

    func testThePromptHasTheDataAndTheRecentDay() throws {
        let history = Fixture.history(
            days: 8, glucose: { _, _ in 118 },
            insulin: [.bolus(date: Fixture.date(day: 7, hour: 12), units: 5, automatic: false)],
            carbs: [InsightsCarbEntry(date: Fixture.date(day: 7, hour: 12), grams: 50)]
        )
        let prompt = try InsightsAssistant.systemPrompt(
            history: history, advisorFindings: ["finding-x"],
            appliedChanges: [.init(date: Fixture.date(day: 1, hour: 0), setting: .basal, undone: false)]
        )
        for part in ["finding-x", "\"daysWithFullCGMData\":8", "\"carbsGrams\":50", "\"manualBolusUnits\":5", "Never say how much insulin"] {
            XCTAssertTrue(prompt.contains(part), part)
        }
        XCTAssertEqual(InsightsAssistant.recentSteps(InsightsTimeline(history: history)).count, 48)
        print("PROMPT CHARACTERS \(prompt.count)")
    }

    // MARK: The rules for AI proposals

    private func review(_ setting: InsightsSetting, _ value: Double) -> ChangeReview {
        ChangeReview(change: ProposedChange(setting: setting, reason: nil, schedule: [.init(start: "00:00", value: value)], source: .ai), settings: Fixture.settings())
    }

    func testMoreInsulinNeedsDataAndTime() {
        let now = Fixture.date(day: 20, hour: 0)
        let recent = now.addingTimeInterval(-3600 * 24), old = now.addingTimeInterval(-3600 * 100)
        for more in [review(.basal, 1.1), review(.insulinSensitivity, 45), review(.carbRatio, 9), review(.target, 90)] {
            XCTAssertTrue(more.increasesInsulin)
            XCTAssertEqual(more.gatedForAI(daysWithData: 6, lastChange: nil, now: now).problem, .notEnoughData(days: 6, needed: 7))
            let early = more.gatedForAI(daysWithData: 14, lastChange: recent, now: now)
            XCTAssertEqual(early.problem, .tooSoon(hours: 72))
            XCTAssertFalse(early.canApply)
            XCTAssertTrue(more.gatedForAI(daysWithData: 14, lastChange: old, now: now).canApply)
        }
        for less in [review(.basal, 0.9), review(.insulinSensitivity, 55), review(.carbRatio, 11), review(.target, 110)] {
            XCTAssertTrue(less.gatedForAI(daysWithData: 1, lastChange: recent, now: now).canApply)
        }
    }
}
