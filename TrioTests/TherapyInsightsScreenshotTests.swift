import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Trio

/// Renders the My Algorithm screen with sample data to PNG files, so its layout can be checked without a device.
/// The files go to the temporary directory as `MyAlgorithm-*.png`; CI collects them.
@MainActor @Suite("My Algorithm screenshots", .serialized) struct TherapyInsightsScreenshotTests {
    private final class SampleService: TherapyInsightsService {
        func loadHistory(days _: Int) async throws -> TherapyInsightsSnapshot { throw CancellationError() }
        func apply(_: ChangeReview, to snapshot: TherapyInsightsSnapshot) async throws -> TherapyInsightsSnapshot { snapshot }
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
                let low = lowNights.contains(day) && (180 ..< 240).contains(minute)
                glucose.append(InsightsGlucoseReading(date: date, mgdL: low ? 62 : 115))
            }
        }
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
            insulin: [],
            carbs: [],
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
        let advice = BasalAdvisor.advise(history: snapshot.history)
        model.advice = advice
        model.review = advice.change.map { ChangeReview(change: $0, settings: snapshot.history.settings, pump: snapshot.pump) }
        #expect(model.review?.canApply == true)
        try await render(NavigationStack { TherapyInsightsView(model: model) }, name: "proposal", height: 1900)
    }

    @Test("Screen before any analysis, settings set by hand") func screenEmpty() async throws {
        let model = TherapyInsightsStateModel(service: SampleService(), settingsManager: nil)
        var custom = LoopActivityLevel.balanced.values
        custom.maxSMBBasalMinutes = 45
        model.activityValues = custom
        model.maxIOB = 3
        try await render(NavigationStack { TherapyInsightsView(model: model) }, name: "empty", height: 1200)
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
