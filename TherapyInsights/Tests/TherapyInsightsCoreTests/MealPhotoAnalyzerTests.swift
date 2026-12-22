import XCTest
@testable import TherapyInsightsCore

final class MealPhotoAnalyzerTests: XCTestCase {
    private actor Server {
        let status: Int
        let body: String
        var request: URLRequest?
        init(status: Int = 200, body: String) {
            self.status = status
            self.body = body
        }

        func handle(_ request: URLRequest) -> (Data, URLResponse) {
            self.request = request
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    private func item(grams: Double = 200, carbs: Double = 50, low: Double = 40, high: Double = 60, fat: Double = 4) -> String {
        #"{"name":"Ryż","grams":\#(grams),"carbs":\#(carbs),"carbsLow":\#(low),"carbsHigh":\#(high),"fiber":2,"fat":\#(fat),"protein":6}"#
    }

    private func answer(_ items: String) -> String {
        #"{"items":[\#(items)],"confidence":"medium","absorption":"slow","note":"Sprawdź sos"}"#
    }

    private func reply(_ content: String, finish: String = "stop") -> String {
        let escaped = String(decoding: try! JSONEncoder().encode(content), as: UTF8.self)
        return #"{"choices":[{"finish_reason":"\#(finish)","message":{"role":"assistant","content":\#(escaped)}}]}"#
    }

    private func analyze(_ server: Server) async throws -> MealEstimate {
        try await MealPhotoAnalyzer(key: "test-key") { await server.handle($0) }
            .analyze(jpeg: Data([1, 2, 3]), description: " 200 g ryżu ", language: "Polish")
    }

    func testThePhotoIsSentToTheModelThatSeesImages() async throws {
        let server = Server(body: reply(answer(item())))
        let estimate = try await analyze(server)
        XCTAssertEqual(estimate.items.map(\.carbs), [50])
        XCTAssertEqual(estimate.absorption, .slow)

        let sent = await server.request
        let request = try XCTUnwrap(sent)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "deepseek-flash")
        XCTAssertEqual((body["response_format"] as? [String: String])?["type"], "json_object")
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        let content = try XCTUnwrap(messages[1]["content"] as? [[String: Any]])
        XCTAssertTrue(try XCTUnwrap(content[0]["text"] as? String).hasSuffix("200 g ryżu"))
        XCTAssertEqual((content[1]["image_url"] as? [String: String])?["url"], "data:image/jpeg;base64,AQID")
    }

    func testNoFoodIsAnEmptyEstimate() throws {
        XCTAssertTrue(try MealPhotoAnalyzer.estimate(from: answer("")).items.isEmpty)
    }

    func testImpossibleOrMissingNumbersAreRefused() {
        let bad = [
            item(carbs: -1, low: -1), item(grams: 0), item(grams: 30), item(low: 55), item(high: 45), item(fat: 190), item(grams: 9000),
            #"{"name":"Ryż","grams":200}"#
        ].map(answer) + ["", "   ", "sorry"]
        for content in bad {
            XCTAssertThrowsError(try MealPhotoAnalyzer.estimate(from: content), content) {
                XCTAssertEqual($0 as? InsightsAssistant.Failure, .unreadable)
            }
        }
    }

    func testFailures() async {
        let cases: [(Server, InsightsAssistant.Failure)] = [
            (Server(status: 401, body: ""), .invalidKey),
            (Server(status: 402, body: ""), .noBalance),
            (Server(status: 503, body: ""), .busy),
            (Server(status: 400, body: ""), .server(status: 400)),
            (Server(body: reply(answer(item()), finish: "length")), .incomplete),
            (Server(body: reply("", finish: "content_filter")), .refused)
        ]
        for (server, expected) in cases {
            do {
                _ = try await analyze(server)
                XCTFail("Expected \(expected)")
            } catch { XCTAssertEqual(error as? InsightsAssistant.Failure, expected) }
        }
    }

    func testAnotherAmountScalesEveryNutrient() throws {
        let item = try MealPhotoAnalyzer.estimate(from: answer(item())).items[0].scaled(toGrams: 100)
        XCTAssertEqual([item.grams, item.carbs, item.carbsLow, item.carbsHigh, item.fiber, item.fat, item.protein], [100, 25, 20, 30, 1, 2, 3])
        XCTAssertEqual(item.scaled(toGrams: 0).carbs, 0)
    }
}
