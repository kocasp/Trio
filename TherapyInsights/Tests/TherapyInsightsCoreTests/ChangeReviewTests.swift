import XCTest
@testable import TherapyInsightsCore

final class ChangeReviewTests: XCTestCase {
    let settings = Fixture.settings(basal: InsightsSchedule([.init(minute: 0, value: 0.8), .init(minute: 360, value: 1.0)])!, maximumBasal: 2)

    func basal(_ entries: [(String, Double)]) -> ProposedChange {
        ProposedChange(setting: .basal, reason: nil, schedule: entries.map { .init(start: $0.0, value: $0.1) }, source: .ai)
    }

    func testSmallChangeIsReady() throws {
        let review = ChangeReview(change: basal([("00:00", 0.75), ("06:00", 1.05)]), settings: settings)
        XCTAssertNil(review.problem)
        XCTAssertTrue(review.canApply)
        XCTAssertEqual(review.rows.map(\.minute), [0, 360])
        XCTAssertEqual(review.newSchedule?.entries.map(\.value), [0.75, 1.05])
    }

    func testChangesOverTwentyPercentAreRefused() {
        let review = ChangeReview(change: basal([("00:00", 0.8), ("06:00", 1.25)]), settings: settings)
        XCTAssertEqual(review.problem, .changeTooLarge(minute: 360, percent: 20))
        XCTAssertNil(review.newSchedule)
    }

    func testAComparisonAtEveryBoundaryOfEitherSchedule() {
        // A new 03:00 entry is compared with the 0.8 in effect then, not skipped
        let review = ChangeReview(change: basal([("00:00", 0.8), ("03:00", 0.5), ("06:00", 1.0)]), settings: settings)
        XCTAssertEqual(review.problem, .changeTooLarge(minute: 180, percent: 20))
    }

    func testAboveMaximumBasalIsRefused() {
        let tight = Fixture.settings(basal: Fixture.schedule(1.0), maximumBasal: 1.1)
        let review = ChangeReview(change: basal([("00:00", 1.15)]), settings: tight)
        XCTAssertEqual(review.problem, .aboveMaximumBasal(value: 1.15, maximum: 1.1))
    }

    func testBasalRoundsToWhatThePumpSupports() {
        let pump = PumpConstraints(supportedBasalRates: stride(from: 0.025, through: 35, by: 0.025).map { ($0 * 1000).rounded() / 1000 })
        let review = ChangeReview(change: basal([("00:00", 0.7333), ("06:00", 1.0)]), settings: settings, pump: pump)
        XCTAssertEqual(review.newSchedule?.value(atMinute: 0), 0.725)
    }

    func testMalformedSchedulesAreRefused() {
        for entries in [[("01:00", 0.8)], [("00:00", 0.8), ("00:15", 0.9)], [("00:00", 0.8), ("06:00", -1)], [("00:00", 0.8), ("06:00", 1.0), ("05:00", 1.0)]] {
            XCTAssertEqual(ChangeReview(change: basal(entries), settings: settings).problem, .malformed, "\(entries)")
        }
    }

    func testNoChangeIsNotOffered() {
        XCTAssertEqual(ChangeReview(change: basal([("00:00", 0.8), ("06:00", 1.0)]), settings: settings).problem, .noChange)
    }

    func testTrioLimitsForOtherSettings() {
        let isf = ProposedChange(setting: .insulinSensitivity, reason: nil, schedule: [.init(start: "00:00", value: 8)], source: .ai)
        let low = Fixture.settings()
        XCTAssertEqual(ChangeReview(change: isf, settings: low.applying(.insulinSensitivity, Fixture.schedule(9))).problem, .outsideLimits(value: 8))
        let target = ProposedChange(setting: .target, reason: nil, schedule: [.init(start: "00:00", value: 70)], source: .ai)
        XCTAssertEqual(ChangeReview(change: target, settings: low.applying(.target, Fixture.schedule(80))).problem, .outsideLimits(value: 70))
        let ratio = ProposedChange(setting: .carbRatio, reason: nil, schedule: [.init(start: "00:00", value: 9.04)], source: .ai)
        XCTAssertEqual(ChangeReview(change: ratio, settings: low).newSchedule?.value(atMinute: 0), 9.0)
    }

    func testTooManyEntriesForThePump() {
        let entries = stride(from: 0, to: 1440, by: 30).map { (insightsTimeString(minute: $0), $0 % 60 == 0 ? 0.8 : 0.85) }
        let pump = PumpConstraints(maximumBasalScheduleEntries: 24)
        XCTAssertEqual(ChangeReview(change: basal(entries), settings: settings, pump: pump).problem, .tooManyEntries(maximum: 24))
    }
}
