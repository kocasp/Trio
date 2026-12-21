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

    private func render<V: View>(_ view: V, name: String, height: CGFloat = 2400) throws -> URL {
        let controller = UIHostingController(rootView: view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: height))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("MyAlgorithm-\(name).png")
        try #require(image.pngData()).write(to: url)
        print("SCREENSHOT \(url.path)")
        return url
    }

    @Test("Screen with a basal proposal") func screenWithProposal() throws {
        let model = TherapyInsightsStateModel(service: SampleService(), settingsManager: nil)
        let snapshot = sampleSnapshot()
        model.snapshot = snapshot
        model.activityValues = LoopActivityLevel.balanced.values
        model.maxIOB = 0
        let advice = BasalAdvisor.advise(history: snapshot.history)
        model.advice = advice
        model.review = advice.change.map { ChangeReview(change: $0, settings: snapshot.history.settings, pump: snapshot.pump) }
        #expect(model.review?.canApply == true)
        _ = try render(NavigationStack { TherapyInsightsView(model: model) }, name: "proposal")
    }

    @Test("Screen before any analysis, settings set by hand") func screenEmpty() throws {
        let model = TherapyInsightsStateModel(service: SampleService(), settingsManager: nil)
        var custom = LoopActivityLevel.balanced.values
        custom.maxSMBBasalMinutes = 45
        model.activityValues = custom
        model.maxIOB = 3
        _ = try render(NavigationStack { TherapyInsightsView(model: model) }, name: "empty", height: 1400)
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
