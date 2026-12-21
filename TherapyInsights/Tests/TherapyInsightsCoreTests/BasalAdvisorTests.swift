import XCTest
@testable import TherapyInsightsCore

final class BasalAdvisorTests: XCTestCase {
    /// Lows between 03:00 and 04:00 on 6 of 21 nights while the loop suspends: lower the basal that acts then
    func testRecurringNightLowsLowerTheBasalOneToTwoHoursEarlier() throws {
        let lowNights: Set<Int> = [1, 4, 7, 10, 13, 16]
        let history = Fixture.history(
            days: 21,
            glucose: { day, minute in
                lowNights.contains(day) && (180 ..< 240).contains(minute) ? 62 : 110
            },
            insulin: Fixture.tempBasals(days: 21, onDays: lowNights.contains, fromHour: 2, toHour: 4, rate: 0)
        )

        let advice = BasalAdvisor.advise(history: history)

        XCTAssertTrue(advice.enoughData)
        XCTAssertEqual(advice.findings.count, 1)
        let finding = try XCTUnwrap(advice.findings.first)
        XCTAssertEqual(finding.startHour, 1)
        XCTAssertEqual(finding.endHour, 3)
        XCTAssertEqual(finding.relativeChange, -0.1, accuracy: 0.0001)
        XCTAssertEqual(finding.lowDays, 6)

        let change = try XCTUnwrap(advice.change)
        let review = ChangeReview(change: change, settings: history.settings)
        XCTAssertNil(review.problem)
        let schedule = try XCTUnwrap(review.newSchedule)
        XCTAssertEqual(schedule.value(atMinute: 0), 1.0)
        XCTAssertEqual(schedule.value(atMinute: 60), 0.9, accuracy: 0.0001)
        XCTAssertEqual(schedule.value(atMinute: 150), 0.9, accuracy: 0.0001)
        XCTAssertEqual(schedule.value(atMinute: 180), 1.0)
        XCTAssertEqual(schedule.entries.count, 3)

        // Shown as three blocks of the day, not 48 half hours
        XCTAssertEqual(review.rows.count, 48)
        XCTAssertEqual(review.blocks.map(\.row.minute), [0, 60, 180])
        XCTAssertEqual(review.blocks.map(\.endMinute), [60, 180, 1440])
        XCTAssertEqual(review.blocks.map(\.row.isChanged), [false, true, false])
    }

    func testFrequentLowsTakeABiggerStep() throws {
        let history = Fixture.history(
            days: 14,
            glucose: { day, minute in day % 2 == 0 && (180 ..< 240).contains(minute) ? 60 : 110 }
        )
        let finding = try XCTUnwrap(BasalAdvisor.advise(history: history).findings.first)
        XCTAssertEqual(finding.relativeChange, -0.15, accuracy: 0.0001)
    }

    /// High in the afternoon without meals while the loop runs 160% temp basals: raise the basal before it
    func testHighsTheLoopKeepsFightingRaiseTheBasal() throws {
        let history = Fixture.history(
            days: 14,
            glucose: { _, minute in (14 * 60 ..< 17 * 60).contains(minute) ? 220 : 115 },
            insulin: Fixture.tempBasals(days: 14, fromHour: 12, toHour: 17, rate: 1.6)
        )

        let advice = BasalAdvisor.advise(history: history)
        let raised = advice.findings.filter { $0.relativeChange > 0 }
        XCTAssertFalse(raised.isEmpty)
        XCTAssertTrue(raised.allSatisfy { $0.startHour >= 12 && $0.endHour <= 16 })
        XCTAssertEqual(raised.first?.relativeChange ?? 0, 0.15, accuracy: 0.0001)
        XCTAssertNil(ChangeReview(change: try XCTUnwrap(advice.change), settings: history.settings).problem)
    }

    /// The same highs, but each follows a meal: that is the carb ratio, not basal
    func testHighsAfterMealsDoNotRaiseTheBasal() {
        let history = Fixture.history(
            days: 14,
            glucose: { _, minute in (14 * 60 ..< 17 * 60).contains(minute) ? 220 : 115 },
            insulin: Fixture.tempBasals(days: 14, fromHour: 12, toHour: 17, rate: 1.6),
            carbs: (0 ..< 14).map { InsightsCarbEntry(date: Fixture.date(day: $0, hour: 13, minute: 30), grams: 60) }
        )
        XCTAssertNil(BasalAdvisor.advise(history: history).change)
    }

    /// Highs without lows would raise, but lows soon after (even meal-related) block it
    func testLowsNearbyBlockARaise() {
        let history = Fixture.history(
            days: 14,
            glucose: { day, minute in
                if (14 * 60 ..< 17 * 60).contains(minute) { return 220 }
                if day % 3 == 0, (17 * 60 ..< 17 * 60 + 30).contains(minute) { return 60 }
                return 115
            },
            insulin: Fixture.tempBasals(days: 14, fromHour: 12, toHour: 17, rate: 1.6)
        )
        let advice = BasalAdvisor.advise(history: history)
        // Without the 17:00 lows basal from 13:00 would rise (see testHighsTheLoopKeepsFightingRaiseTheBasal);
        // it still acts at 17:00, so nothing rises
        XCTAssertFalse(advice.findings.contains { $0.relativeChange > 0 })
    }

    func testRaisesStopAtTheMaximumBasal() throws {
        let history = Fixture.history(
            days: 14,
            settings: Fixture.settings(basal: Fixture.schedule(1.0), maximumBasal: 1.05),
            glucose: { _, minute in (14 * 60 ..< 17 * 60).contains(minute) ? 220 : 115 },
            insulin: Fixture.tempBasals(days: 14, fromHour: 12, toHour: 17, rate: 1.05)
        )
        let advice = BasalAdvisor.advise(history: history)
        if let change = advice.change {
            let review = ChangeReview(change: change, settings: history.settings)
            XCTAssertNil(review.problem)
            XCTAssertLessThanOrEqual(review.newSchedule!.entries.map(\.value).max()!, 1.05)
        }
    }

    func testTooFewDaysGiveNoAdvice() {
        let history = Fixture.history(days: 4, glucose: { _, minute in (180 ..< 240).contains(minute) ? 55 : 110 })
        let advice = BasalAdvisor.advise(history: history)
        XCTAssertFalse(advice.enoughData)
        XCTAssertNil(advice.change)
    }

    func testCGMGapsDoNotCountAsDays() {
        // Data only every other day: 7 usable days out of 14 is enough; 6 of 12 is not, even though the hours
        // around midnight borrow the next day's data
        let enough = Fixture.history(days: 14, glucose: { day, _ in day % 2 == 0 ? 110 : nil })
        XCTAssertTrue(BasalAdvisor.advise(history: enough).enoughData)
        let notEnough = Fixture.history(days: 12, glucose: { day, _ in day % 2 == 0 ? 110 : nil })
        XCTAssertFalse(BasalAdvisor.advise(history: notEnough).enoughData)
    }

    func testStableGlucoseProposesNothing() {
        let history = Fixture.history(days: 21, glucose: { _, _ in 115 })
        let advice = BasalAdvisor.advise(history: history)
        XCTAssertTrue(advice.enoughData)
        XCTAssertTrue(advice.findings.isEmpty)
        XCTAssertNil(advice.change)
    }

    func testLowsJustAfterMidnightLowerTheBasalBeforeIt() throws {
        // Lows 00:00–01:00 are judged against basal at 22:00 and 23:00 of the previous day
        let history = Fixture.history(
            days: 14,
            glucose: { day, minute in day % 4 == 1 && minute < 60 ? 60 : 110 }
        )
        let lowered = BasalAdvisor.advise(history: history).findings.filter { $0.relativeChange < 0 }
        XCTAssertEqual(lowered.flatMap { Array($0.startHour ..< $0.endHour) }, [22, 23])
    }
}

extension BasalAdvisorTests {
    /// 25 Oct 2026 has 25 hours in Warsaw; lows at 03:00–04:00 every night must still point at 01:00–03:00
    func testClockChangeKeepsHoursAligned() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Warsaw")!
        let start = calendar.date(from: DateComponents(year: 2026, month: 10, day: 18))!
        let end = calendar.date(from: DateComponents(year: 2026, month: 11, day: 1))!
        var readings: [InsightsGlucoseReading] = []
        var date = start
        while date < end {
            let hour = calendar.component(.hour, from: date)
            let day = calendar.component(.day, from: date)
            readings.append(InsightsGlucoseReading(date: date, mgdL: hour == 3 && day % 3 == 0 ? 60 : 110))
            date = date.addingTimeInterval(300)
        }
        let history = TherapyHistory(start: start, end: end, glucose: readings, insulin: [], carbs: [], settings: Fixture.settings(), calendar: calendar)
        let lowered = BasalAdvisor.advise(history: history).findings.filter { $0.relativeChange < 0 }
        XCTAssertEqual(lowered.flatMap { Array($0.startHour ..< $0.endHour) }, [1, 2])
    }
}
