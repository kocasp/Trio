import CoreData
import Foundation
import Swinject
import Testing
@testable import Trio

@Suite("Therapy Insights Service") struct TherapyInsightsServiceTests {
    typealias Row = BaseTherapyInsightsService.PumpRow

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }

    @Test("A temp basal ends when the next basal row starts") func tempBasalClippedByNextRow() {
        let rows = [
            Row(date: at(0), kind: .tempBasal(rate: 2, end: at(30), isScheduled: false)),
            Row(date: at(10), kind: .tempBasal(rate: 0, end: at(10), isScheduled: false)), // cancel
            Row(date: at(10), kind: .tempBasal(rate: 1, end: at(40), isScheduled: true)) // back to the schedule
        ]
        let events = BaseTherapyInsightsService.insulinEvents(from: rows, until: at(120))
        #expect(events == [.tempBasal(start: at(0), end: at(10), unitsPerHour: 2)])
    }

    @Test("A temp basal without a later row runs to its own end") func tempBasalOwnEnd() {
        let rows = [Row(date: at(0), kind: .tempBasal(rate: 0.5, end: at(30), isScheduled: false))]
        #expect(BaseTherapyInsightsService.insulinEvents(from: rows, until: at(120)) == [
            .tempBasal(start: at(0), end: at(30), unitsPerHour: 0.5)
        ])
    }

    @Test("A suspend lasts until the resume; boluses keep SMB flag") func suspendAndBoluses() {
        let rows = [
            Row(date: at(0), kind: .suspend),
            Row(date: at(5), kind: .bolus(units: 0.3, automatic: true)),
            Row(date: at(45), kind: .resume),
            Row(date: at(50), kind: .bolus(units: 4, automatic: false))
        ]
        let events = BaseTherapyInsightsService.insulinEvents(from: rows, until: at(120))
        #expect(events.contains(.suspend(start: at(0), end: at(45))))
        #expect(events.contains(.bolus(date: at(5), units: 0.3, automatic: true)))
        #expect(events.contains(.bolus(date: at(50), units: 4, automatic: false)))
        #expect(events.count == 3)
    }

    @Test("Only the changed schedule is replaced, in Trio's precision") func profileReplacement() throws {
        let base = TrioTherapyProfile(
            name: "Default",
            basal: [.init(seconds: 0, value: 0.8), .init(seconds: 21600, value: 1.0)],
            carbRatio: [.init(seconds: 0, value: 10)],
            sensitivity: [.init(seconds: 0, value: 50)],
            target: [.init(seconds: 0, low: 100, high: 100)]
        )
        let schedule = try #require(InsightsSchedule<Double>([.init(minute: 0, value: 0.725), .init(minute: 360, value: 1.0)]))
        let updated = BaseTherapyInsightsService.profile(base, replacing: .basal, with: schedule)
        #expect(updated.basal == [.init(seconds: 0, value: Decimal(string: "0.725")!), .init(seconds: 21600, value: 1)])
        #expect(updated.carbRatio == base.carbRatio)
        #expect(updated.sensitivity == base.sensitivity)
        #expect(updated.target == base.target)
        #expect(updated.name == "Default")
    }

    @Test("The snapshot reads the profile in mg/dL") func snapshotFromProfile() throws {
        let profile = TrioTherapyProfile(
            name: "Default",
            basal: [.init(seconds: 0, value: 0.8)],
            carbRatio: [.init(seconds: 0, value: 10)],
            sensitivity: [.init(seconds: 0, value: 54)],
            target: [.init(seconds: 0, low: 99, high: 99), .init(seconds: 25200, low: 110, high: 110)]
        )
        let snapshot = try BaseTherapyInsightsService.snapshot(of: profile, pumpSettings: nil, units: .mmolL)
        #expect(snapshot.target.value(atMinute: 420) == 110)
        #expect(snapshot.insulinSensitivity.value(atMinute: 0) == 54)
        #expect(snapshot.displayUnit == .mmolL)
        #expect(snapshot.maximumBasal == nil)
    }
}
