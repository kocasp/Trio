import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Trio

/// Renders the My Algorithm screen with sample data to PNG files, so its layout can be checked without a device.
/// The files go to the temporary directory as `MyAlgorithm-*.png`; CI collects them.
@MainActor @Suite("My Algorithm screenshots", .serialized) struct TherapyInsightsScreenshotTests {
    private final class SampleService: TherapyInsightsService {
        var history: TherapyInsightsSnapshot?
        var applied: [ChangeReview] = []

        func loadHistory(days _: Int) async throws -> TherapyInsightsSnapshot {
            guard let history else { throw CancellationError() }
            return history
        }

        func apply(_ review: ChangeReview, to snapshot: TherapyInsightsSnapshot) async throws -> TherapyInsightsSnapshot {
            applied.append(review)
            return snapshot
        }
    }

    private actor Replies {
        private var bodies: [String]
        init(_ bodies: [String]) { self.bodies = bodies }

        func next(for request: URLRequest) -> (Data, URLResponse) {
            let body = bodies.isEmpty ? "" : bodies.removeFirst()
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    private func sampleSnapshot() -> TherapyInsightsSnapshot {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Warsaw")!
        let start = calendar.date(from: DateComponents(year: 2026, month: 11, day: 1))!
        let lowNights: Set<Int> = [1, 4, 7, 10, 13, 16]
        var glucose: [InsightsGlucoseReading] = []
        for day in 0 ..< 21 {
            for minute in stride(from: 0, to: 1440, by: 5) {
                let date = start.addingTimeInterval(Double(day * 86400 + minute * 60))
                let low = lowNights.contains(day) && (180 ..< 240).contains(minute) || day % 2 == 0 && (900 ..< 930).contains(minute)
                glucose.append(InsightsGlucoseReading(date: date, mgdL: low ? 62 : 115))
            }
        }
        func lunch(_ day: Int) -> Date { start.addingTimeInterval(Double(day * 86400 + 12 * 3600)) }
        let settings = TherapySnapshot(
            basal: InsightsSchedule([.init(minute: 0, value: 0.85), .init(minute: 360, value: 1.0), .init(minute: 1200, value: 0.9)])!,
            insulinSensitivity: InsightsSchedule([.init(minute: 0, value: 50)])!,
            carbRatio: InsightsSchedule([.init(minute: 0, value: 10)])!,
            target: InsightsSchedule([.init(minute: 0, value: 100)])!,
            maximumBasal: 3,
            maximumBolus: 8,
            displayUnit: .mgdL
        )
        let history = TherapyHistory(
            start: start,
            end: start.addingTimeInterval(21 * 86400),
            glucose: glucose,
            insulin: (0 ..< 21).map { .bolus(date: lunch($0), units: 6, automatic: false) },
            carbs: (0 ..< 21).map { InsightsCarbEntry(date: lunch($0), grams: 60) },
            settings: settings,
            calendar: calendar
        )
        let profile = TrioTherapyProfile(
            name: "Default",
            basal: [.init(seconds: 0, value: 0.85), .init(seconds: 21600, value: 1.0), .init(seconds: 72000, value: 0.9)],
            carbRatio: [.init(seconds: 0, value: 10)],
            sensitivity: [.init(seconds: 0, value: 50)],
            target: [.init(seconds: 0, low: 100, high: 100)]
        )
        let rates = stride(from: 0.025, through: 35, by: 0.025).map { ($0 * 1000).rounded() / 1000 }
        return TherapyInsightsSnapshot(history: history, profile: profile, pump: PumpConstraints(supportedBasalRates: rates, maximumBasalScheduleEntries: 48))
    }

    private func chatModel(
        _ model: TherapyInsightsStateModel, transport: @escaping InsightsAssistant.Transport = { _ in throw CancellationError() }
    ) -> TherapyInsightsChatModel {
        TherapyInsightsChatModel(insights: model, keychain: BaseKeychain(serviceName: "TherapyInsightsTests"), transport: transport)
    }

    /// The scene of the app hosting the tests; a window outside a scene draws nothing.
    private func windowScene() async throws -> UIWindowScene {
        for _ in 0 ..< 100 {
            if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first { return scene }
            try await Task.sleep(for: .milliseconds(100))
        }
        return try #require(nil as UIWindowScene?, "No window scene connected")
    }

    /// Different colors in a small copy of the image; a blank image has one.
    private func distinctColors(_ image: UIImage) throws -> Int {
        let width = 100, height = 200
        var pixels = [UInt32](repeating: 0, count: width * height)
        let source = try #require(image.cgImage)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return Set(pixels).count
    }

    private func render<V: View>(_ view: V, name: String, height: CGFloat) async throws {
        let window = UIWindow(windowScene: try await windowScene())
        window.frame = CGRect(x: 0, y: 0, width: 402, height: height)
        window.backgroundColor = .systemBackground
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .seconds(2))
        window.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("MyAlgorithm-\(name).png")
        try #require(image.pngData()).write(to: url)
        print("SCREENSHOT \(url.path)")
        #expect(try distinctColors(image) > 20, "The screenshot is blank")
    }

    @Test("Screen with a basal proposal") func screenWithProposal() async throws {
        let model = TherapyInsightsStateModel(service: SampleService(), settingsManager: nil)
        let snapshot = sampleSnapshot()
        model.snapshot = snapshot
        model.activityValues = LoopActivityLevel.balanced.values
        model.maxIOB = 0
        model.show(snapshot)
        #expect(model.reviews.map(\.change.setting) == [.basal, .carbRatio])
        #expect(model.reviews.filter(\.canApply).count == 2)
        try await render(
            NavigationStack { TherapyInsightsView(model: model, chat: chatModel(model)) }, name: "proposal", height: 2500
        )
    }

    @Test("Screen before any analysis, settings set by hand") func screenEmpty() async throws {
        let model = TherapyInsightsStateModel(service: SampleService(), settingsManager: nil)
        var custom = LoopActivityLevel.balanced.values
        custom.maxSMBBasalMinutes = 45
        model.activityValues = custom
        model.maxIOB = 3
        try await render(NavigationStack { TherapyInsightsView(model: model, chat: chatModel(model)) }, name: "empty", height: 1300)
    }

    @Test("Chat before a key is saved") func chatSetup() async throws {
        let model = TherapyInsightsStateModel(service: SampleService(), settingsManager: nil)
        let chat = chatModel(model)
        chat.removeKey()
        try await render(TherapyInsightsChatView(chat: chat, insights: model), name: "chat-setup", height: 874)
    }

    @Test("Chat with an answer and a proposal") func chatConversation() async throws {
        let snapshot = sampleSnapshot()
        let service = SampleService()
        service.history = snapshot
        let model = TherapyInsightsStateModel(service: service, settingsManager: nil)
        let arguments = #"{\"setting\":\"carbRatio\",\"reason\":\"Spadki po obiedzie\",\"schedule\":[{\"start\":\"00:00\",\"value\":10},{\"start\":\"10:00\",\"value\":11},{\"start\":\"15:00\",\"value\":10}]}"#
        let replies = Replies([
            #"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","content":null,"tool_calls":[{"id":"1","type":"function","function":{"name":"propose_change","arguments":"\#(arguments)"}}]}}]}"#,
            #"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Po obiedzie cukier spada poniżej **70** w ponad połowie dni. Możesz zacząć od nieco słabszego współczynnika między 10:00 a 15:00."}}]}"#
        ])
        let chat = chatModel(model) { request in await replies.next(for: request) }
        chat.saveKey("test-key")
        defer { chat.removeKey() }
        #expect(chat.hasKey)

        await chat.send("Dlaczego mam niskie cukry po obiedzie?")
        #expect(chat.errorMessage == nil)
        #expect(chat.items.count == 3)
        guard case let .proposal(review, .open) = chat.items.last?.content else {
            Issue.record("No proposal")
            return
        }
        #expect(chat.isCurrent(review))
        #expect(!review.increasesInsulin)
        try await render(TherapyInsightsChatView(chat: chat, insights: model), name: "chat", height: 874)

        #expect(service.applied.isEmpty, "Nothing is applied before the person confirms")
        // A proposal compared with settings that are no longer active is not saved
        let old = try #require(model.snapshot)
        var changed = old.history
        changed.settings.carbRatio = InsightsSchedule([.init(minute: 0, value: 12)])!
        model.snapshot = TherapyInsightsSnapshot(history: changed, profile: old.profile, pump: old.pump)
        #expect(!chat.isCurrent(review))
        await chat.apply(review)
        #expect(await model.applyConfirmed(review) == false)
        #expect(service.applied.isEmpty)
    }

    @Test("A failed question goes back into the field") func chatFailure() async {
        let service = SampleService()
        service.history = sampleSnapshot()
        let model = TherapyInsightsStateModel(service: service, settingsManager: nil)
        let chat = chatModel(model) { request in
            (Data(), HTTPURLResponse(url: request.url!, statusCode: 402, httpVersion: nil, headerFields: nil)!)
        }
        chat.saveKey("test-key")
        await chat.send("Pytanie")
        #expect(chat.items.isEmpty)
        #expect(chat.draft == "Pytanie")
        #expect(chat.errorMessage != nil)
        chat.removeKey()
        #expect(!chat.hasKey)
    }

    private func mealReply(items: String) -> String {
        let content = #"{"items":[\#(items)],"confidence":"medium","absorption":"slow","note":"Sprawdź, czy sos jest słodzony."}"#
        let escaped = String(decoding: try! JSONEncoder().encode(content), as: UTF8.self)
        return #"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":\#(escaped)}}]}"#
    }

    private func mealPhoto() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 3000, height: 2000)).image { context in
            UIColor.orange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 3000, height: 2000))
        }
    }

    @Test("Meal estimated from a photo") func mealFromPhoto() async throws {
        let defaults = try #require(UserDefaults(suiteName: "MealPhotoTests"))
        defaults.removePersistentDomain(forName: "MealPhotoTests")
        let keychain = BaseKeychain(serviceName: "MealPhotoTests")
        keychain.removeObject(forKey: TherapyInsightsChatModel.keychainKey)
        let replies = Replies([
            mealReply(items: """
            {"name":"Ryż gotowany","grams":200,"carbs":56,"carbsLow":45,"carbsHigh":68,"fiber":1,"fat":1,"protein":5},\
            {"name":"Kurczak w sosie","grams":150,"carbs":8,"carbsLow":3,"carbsHigh":15,"fiber":1,"fat":9,"protein":33}
            """),
            mealReply(items: "")
        ])
        let model = MealPhotoModel(keychain: keychain, defaults: defaults) { await replies.next(for: $0) }
        try await render(
            MealPhotoView(model: model, entersFatAndProtein: true, currentCarbs: 0) { _ in }, name: "meal-setup", height: 874
        )
        model.show(mealPhoto())
        #expect(model.photo?.size == CGSize(width: 1600, height: 1067))
        await model.analyze()
        #expect(model.estimate == nil, "Nothing is sent before the person agrees")

        model.agree(key: "test-key")
        defer { keychain.removeObject(forKey: TherapyInsightsChatModel.keychainKey) }
        await model.analyze()
        #expect(model.totals == .init(carbs: 64, carbsLow: 48, carbsHigh: 83, fiber: 2, fat: 10, protein: 38))
        model.rows[0].grams = 100
        #expect(model.totals.carbs == 36)
        try await render(
            MealPhotoView(model: model, entersFatAndProtein: true, currentCarbs: 20) { _ in }, name: "meal", height: 1500
        )

        await model.analyze()
        #expect(model.rows.isEmpty)
        #expect(model.errorMessage != nil, "A photo without food says so")
    }

    @Test("Level comparison sheet") func levelSheet() async throws {
        let sheet = LevelComparisonSheet(
            level: .balanced, current: LoopActivityLevel.cautious.values, apply: {}, cancel: {}
        )
        try await render(sheet, name: "level", height: 1000)
    }

    @Test("Level comparison") func levelComparison() throws {
        let rows = LoopActivityLevel.active.values.rows(comparedTo: LoopActivityLevel.cautious.values)
        #expect(rows.filter(\.isChanged).count == 5)
        #expect(LoopActivityLevel.matching(LoopActivityLevel.cautious.values) == .cautious)
        var custom = LoopActivityLevel.balanced.values
        custom.smbDeliveryRatio = 0.6
        #expect(LoopActivityLevel.matching(custom) == nil)
    }

    @Test("A level changes only its own preferences") func levelKeepsOtherPreferences() {
        var preferences = Preferences()
        preferences.maxIOB = 4
        preferences.useNewFormula = true
        preferences.enableSMBAlways = false
        let applied = LoopActivityLevel.active.values.applied(to: preferences)
        #expect(applied.maxIOB == 4)
        #expect(applied.useNewFormula == true)
        #expect(applied.enableSMBAlways == true)
        #expect(applied.maxSMBBasalMinutes == 60)
        #expect(LoopActivityValues(applied) == LoopActivityLevel.active.values)
    }
}
