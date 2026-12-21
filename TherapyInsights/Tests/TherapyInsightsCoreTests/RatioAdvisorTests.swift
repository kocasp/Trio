import XCTest
@testable import TherapyInsightsCore

/// Glucose is simulated from a known true sensitivity and carb ratio, so the advisor's answer can be checked.
final class RatioAdvisorTests: XCTestCase {
    private let model = InsulinModel(actionHours: 6, peakMinutes: 75)

    /// Each day: a correction from 220 mg/dL at 02:00 and a 60 g lunch at 12:00, both dosed with ISF 50 and ratio 10.
    private func history(
        days: Int = 14, trueSensitivity: Double = 50, trueCarbRatio: Double = 10,
        lunchDip: Bool = false, extraCarbs: [InsightsCarbEntry] = []
    ) -> TherapyHistory {
        let correction = 2.4, meal = 6.0
        var insulin: [InsulinEvent] = []
        var carbs: [InsightsCarbEntry] = extraCarbs
        for day in 0 ..< days {
            insulin.append(.bolus(date: Fixture.date(day: day, hour: 2), units: correction, automatic: day % 2 == 0))
            insulin.append(.bolus(date: Fixture.date(day: day, hour: 12), units: meal, automatic: false))
            carbs.append(InsightsCarbEntry(date: Fixture.date(day: day, hour: 12), grams: 60))
        }
        return Fixture.history(days: days, glucose: { [model] _, minute in
            if (120 ..< 540).contains(minute) {
                return 220 - correction * trueSensitivity * model.actedFraction(after: Double(minute - 120) * 60)
            }
            if (720 ..< 1140).contains(minute) {
                if lunchDip, (900 ..< 930).contains(minute) { return 60 }
                let elapsed = Double(minute - 720)
                let absorbed = min(1, elapsed / 180) * 60
                return 130 + absorbed * trueSensitivity / trueCarbRatio - meal * trueSensitivity * model.actedFraction(after: elapsed * 60)
            }
            return 120
        }, insulin: insulin, carbs: carbs)
    }

    private func advise(_ history: TherapyHistory, basalNeedsChange: Bool = false, sensitivity: Bool = true) -> RatioAdvisor.Advice {
        RatioAdvisor.advise(history: history, basalNeedsChange: basalNeedsChange, analyzesSensitivity: sensitivity)
    }

    func testInsulinModel() {
        XCTAssertEqual(model.actedFraction(after: 0), 0)
        XCTAssertEqual(model.actedFraction(after: 6 * 3600), 1)
        let fractions = stride(from: 0.0, through: 21600, by: 300).map(model.actedFraction)
        XCTAssertTrue(zip(fractions, fractions.dropFirst()).allSatisfy { $0 <= $1 })
        XCTAssertEqual(model.actedFraction(after: 2 * 3600), 0.5, accuracy: 0.1)
    }

    func testRightSettingsNeedNoChange() {
        let advice = advise(history())
        XCTAssertTrue(advice.enoughData)
        XCTAssertGreaterThanOrEqual(advice.correctionEpisodes, 10)
        XCTAssertGreaterThanOrEqual(advice.mealEpisodes, 10)
        XCTAssertEqual(advice.findings, [])
        XCTAssertNil(advice.sensitivity)
        XCTAssertNil(advice.carbRatio)
    }

    func testStrongerInsulinThanSetRaisesSensitivity() throws {
        let advice = advise(history(trueSensitivity: 70))
        let finding = try XCTUnwrap(advice.findings.first { $0.setting == .insulinSensitivity })
        XCTAssertEqual(try XCTUnwrap(finding.observed), 70, accuracy: 2)
        XCTAssertFalse(finding.increasesInsulin)
        let review = ChangeReview(change: try XCTUnwrap(advice.sensitivity), settings: Fixture.settings())
        XCTAssertEqual(review.newSchedule?.entries.map(\.value), [55])
        XCTAssertFalse(review.increasesInsulin)
    }

    func testWeakerInsulinThanSetLowersSensitivityUnlessBasalComesFirst() throws {
        let weak = history(trueSensitivity: 32)
        let review = ChangeReview(change: try XCTUnwrap(advise(weak).sensitivity), settings: Fixture.settings())
        XCTAssertEqual(review.newSchedule?.entries.map(\.value), [45])
        XCTAssertTrue(review.increasesInsulin)
        // A carb ratio judged with a sensitivity that is itself off never adds insulin
        XCTAssertFalse(advise(weak).findings.contains { $0.setting == .carbRatio && $0.increasesInsulin })
        XCTAssertNil(advise(weak, basalNeedsChange: true).sensitivity)
    }

    func testCarbRatioChangesOnlyAtTheMealsThatShowIt() throws {
        let less = advise(history(trueCarbRatio: 13))
        XCTAssertNil(less.sensitivity)
        let finding = try XCTUnwrap(less.findings.first)
        XCTAssertEqual(try XCTUnwrap(finding.observed), 13, accuracy: 0.6)
        XCTAssertEqual([finding.startHour, finding.endHour], [10, 15])
        let review = ChangeReview(change: try XCTUnwrap(less.carbRatio), settings: Fixture.settings())
        XCTAssertEqual(review.newSchedule?.entries, [.init(minute: 0, value: 10), .init(minute: 600, value: 11), .init(minute: 900, value: 10)])

        let more = ChangeReview(change: try XCTUnwrap(advise(history(trueCarbRatio: 7.5)).carbRatio), settings: Fixture.settings())
        XCTAssertEqual(more.newSchedule?.value(atMinute: 720), 9)
        XCTAssertNil(advise(history(trueCarbRatio: 7.5), basalNeedsChange: true).carbRatio)
    }

    func testLowsAfterMealsAreEnoughForLessInsulin() throws {
        let advice = advise(history(lunchDip: true), basalNeedsChange: true)
        XCTAssertEqual(advice.findings.map(\.setting), [.carbRatio])
        XCTAssertFalse(try XCTUnwrap(advice.findings.first).increasesInsulin)
    }

    func testLowsBlockMoreInsulin() {
        // Same high-running meals as in a strengthening case, but every one is followed by a low
        let advice = advise(history(trueCarbRatio: 7.5, lunchDip: true))
        XCTAssertFalse(advice.findings.contains(where: \.increasesInsulin))
    }

    func testMealsWithSnacksAndShortHistoriesAreIgnored() {
        let snacks = (0 ..< 14).map { InsightsCarbEntry(date: Fixture.date(day: $0, hour: 14), grams: 20) }
        let advice = advise(history(trueCarbRatio: 7.5, extraCarbs: snacks))
        XCTAssertEqual(advice.mealEpisodes, 0)
        XCTAssertNil(advice.carbRatio)
        XCTAssertFalse(advise(history(days: 6, trueCarbRatio: 13)).enoughData)
    }

    func testDynamicISFSkipsSensitivity() {
        XCTAssertNil(advise(history(trueSensitivity: 70), sensitivity: false).sensitivity)
    }

    func testMealBlockAcrossMidnight() {
        XCTAssertTrue(RatioAdvisor.contains((21, 4), hour: 23))
        XCTAssertTrue(RatioAdvisor.contains((21, 4), hour: 3))
        XCTAssertFalse(RatioAdvisor.contains((21, 4), hour: 4))
        XCTAssertTrue(RatioAdvisor.contains((0, 24), hour: 23))
    }
}
