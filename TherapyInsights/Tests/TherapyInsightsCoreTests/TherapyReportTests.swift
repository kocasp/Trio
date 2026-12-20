import XCTest
@testable import TherapyInsightsCore

final class TherapyReportTests: XCTestCase {
    func testSummaryCountsTimeInRangeAndDeliveredBasal() throws {
        let history = Fixture.history(
            days: 2,
            glucose: { _, minute in minute < 360 ? 60 : 120 },
            insulin: [
                .tempBasal(start: Fixture.date(day: 0, hour: 0), end: Fixture.date(day: 0, hour: 6), unitsPerHour: 0),
                .bolus(date: Fixture.date(day: 0, hour: 8), units: 4, automatic: false),
                .bolus(date: Fixture.date(day: 0, hour: 9), units: 0.5, automatic: true)
            ],
            carbs: [InsightsCarbEntry(date: Fixture.date(day: 0, hour: 8), grams: 40)]
        )

        let report = TherapyReport(history: history)
        let glucose = try XCTUnwrap(report.glucose)
        XCTAssertEqual(glucose.percentBelow70, 25)
        XCTAssertEqual(glucose.percentInRange70To180, 75)
        XCTAssertEqual(glucose.hypoglycemiaEvents, 2)
        XCTAssertEqual(report.period.cgmCoveragePercent, 100)
        XCTAssertEqual(report.insulin.averageDailyScheduledBasal, 24)
        XCTAssertEqual(report.insulin.averageDailyDeliveredBasal, 21)
        XCTAssertEqual(report.insulin.averageDailyManualBolus, 2)
        XCTAssertEqual(report.insulin.averageDailyAutomaticBolus, 0.3)
        XCTAssertEqual(report.hourly[3].deliveredBasalUnitsPerHour, 0.5)
        XCTAssertEqual(report.meals.first?.name, "breakfast (04-10)")
        XCTAssertNoThrow(try report.jsonString())
    }
}
