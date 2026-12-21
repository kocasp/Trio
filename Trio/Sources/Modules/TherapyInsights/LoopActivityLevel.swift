import Foundation

/// The algorithm settings one choice on the My Algorithm screen sets together. Only how SMBs, UAM and autosens behave;
/// max IOB, Dynamic ISF and every safety limit stay as the person set them.
struct LoopActivityValues: Equatable {
    var enableSMBAlways: Bool
    var enableSMBWithCOB: Bool
    var enableSMBAfterCarbs: Bool
    var enableUAM: Bool
    var maxSMBBasalMinutes: Decimal
    var maxUAMSMBBasalMinutes: Decimal
    var smbDeliveryRatio: Decimal
    var autosensMin: Decimal
    var autosensMax: Decimal

    init(
        enableSMBAlways: Bool,
        enableSMBWithCOB: Bool,
        enableSMBAfterCarbs: Bool,
        enableUAM: Bool,
        maxSMBBasalMinutes: Decimal,
        maxUAMSMBBasalMinutes: Decimal,
        smbDeliveryRatio: Decimal,
        autosensMin: Decimal,
        autosensMax: Decimal
    ) {
        self.enableSMBAlways = enableSMBAlways
        self.enableSMBWithCOB = enableSMBWithCOB
        self.enableSMBAfterCarbs = enableSMBAfterCarbs
        self.enableUAM = enableUAM
        self.maxSMBBasalMinutes = maxSMBBasalMinutes
        self.maxUAMSMBBasalMinutes = maxUAMSMBBasalMinutes
        self.smbDeliveryRatio = smbDeliveryRatio
        self.autosensMin = autosensMin
        self.autosensMax = autosensMax
    }

    init(_ preferences: Preferences) {
        self.init(
            enableSMBAlways: preferences.enableSMBAlways,
            enableSMBWithCOB: preferences.enableSMBWithCOB,
            enableSMBAfterCarbs: preferences.enableSMBAfterCarbs,
            enableUAM: preferences.enableUAM,
            maxSMBBasalMinutes: preferences.maxSMBBasalMinutes,
            maxUAMSMBBasalMinutes: preferences.maxUAMSMBBasalMinutes,
            smbDeliveryRatio: preferences.smbDeliveryRatio,
            autosensMin: preferences.autosensMin,
            autosensMax: preferences.autosensMax
        )
    }

    /// `preferences` with these values and everything else unchanged.
    func applied(to preferences: Preferences) -> Preferences {
        var copy = preferences
        copy.enableSMBAlways = enableSMBAlways
        copy.enableSMBWithCOB = enableSMBWithCOB
        copy.enableSMBAfterCarbs = enableSMBAfterCarbs
        copy.enableUAM = enableUAM
        copy.maxSMBBasalMinutes = maxSMBBasalMinutes
        copy.maxUAMSMBBasalMinutes = maxUAMSMBBasalMinutes
        copy.smbDeliveryRatio = smbDeliveryRatio
        copy.autosensMin = autosensMin
        copy.autosensMax = autosensMax
        return copy
    }

    struct Row: Equatable, Identifiable {
        let label: String
        let current: String
        let proposed: String
        var id: String { label }
        var isChanged: Bool { current != proposed }
    }

    /// Every value side by side, in plain words.
    func rows(comparedTo current: LoopActivityValues) -> [Row] {
        func onOff(_ value: Bool) -> String { value ? String(localized: "Turned on") : String(localized: "Turned off") }
        func minutes(_ value: Decimal) -> String { String(localized: "\(NSDecimalNumber(decimal: value).intValue) min") }
        func percent(_ value: Decimal) -> String { "\(NSDecimalNumber(decimal: value * 100).intValue)%" }
        func range(_ low: Decimal, _ high: Decimal) -> String { "\(percent(low))–\(percent(high))" }
        return [
            Row(label: String(localized: "Microboluses (SMB) at any time"), current: onOff(current.enableSMBAlways), proposed: onOff(enableSMBAlways)),
            Row(label: String(localized: "Microboluses after meals"), current: onOff(current.enableSMBWithCOB && current.enableSMBAfterCarbs), proposed: onOff(enableSMBWithCOB && enableSMBAfterCarbs)),
            Row(label: String(localized: "Correct unannounced meals (UAM)"), current: onOff(current.enableUAM), proposed: onOff(enableUAM)),
            Row(label: String(localized: "Largest microbolus (as minutes of basal)"), current: minutes(current.maxSMBBasalMinutes), proposed: minutes(maxSMBBasalMinutes)),
            Row(label: String(localized: "Largest microbolus without carbs (UAM)"), current: minutes(current.maxUAMSMBBasalMinutes), proposed: minutes(maxUAMSMBBasalMinutes)),
            Row(label: String(localized: "Share of the needed insulin given at once"), current: percent(current.smbDeliveryRatio), proposed: percent(smbDeliveryRatio)),
            Row(label: String(localized: "Sensitivity adjustment range (autosens)"), current: range(current.autosensMin, current.autosensMax), proposed: range(autosensMin, autosensMax))
        ]
    }
}

enum LoopActivityLevel: String, CaseIterable, Identifiable {
    case cautious
    case balanced
    case active

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cautious: return String(localized: "Cautious")
        case .balanced: return String(localized: "Balanced")
        case .active: return String(localized: "Proactive")
        }
    }

    var summary: String {
        switch self {
        case .cautious:
            return String(localized: "Microboluses only after meals you enter. Unannounced meals are not corrected. Autosens adjusts sensitivity only a little. Good for a start.")
        case .balanced:
            return String(localized: "Microboluses at any time and correction of unannounced meals, with Trio's standard limits. Good for most people.")
        case .active:
            return String(localized: "Like Balanced, but microboluses can be twice as large, so rises after meals are corrected faster. Choose it only once Balanced works well for you.")
        }
    }

    /// Trio's defaults where they exist; every value lies within Trio's own settings ranges.
    var values: LoopActivityValues {
        switch self {
        case .cautious:
            return LoopActivityValues(
                enableSMBAlways: false, enableSMBWithCOB: true, enableSMBAfterCarbs: true, enableUAM: false,
                maxSMBBasalMinutes: 30, maxUAMSMBBasalMinutes: 30, smbDeliveryRatio: 0.5,
                autosensMin: 0.8, autosensMax: 1.1
            )
        case .balanced:
            return LoopActivityValues(
                enableSMBAlways: true, enableSMBWithCOB: true, enableSMBAfterCarbs: true, enableUAM: true,
                maxSMBBasalMinutes: 30, maxUAMSMBBasalMinutes: 30, smbDeliveryRatio: 0.5,
                autosensMin: 0.7, autosensMax: 1.2
            )
        case .active:
            return LoopActivityValues(
                enableSMBAlways: true, enableSMBWithCOB: true, enableSMBAfterCarbs: true, enableUAM: true,
                maxSMBBasalMinutes: 60, maxUAMSMBBasalMinutes: 60, smbDeliveryRatio: 0.5,
                autosensMin: 0.7, autosensMax: 1.2
            )
        }
    }

    /// The level the settings match exactly, or nil when they were set by hand.
    static func matching(_ values: LoopActivityValues) -> LoopActivityLevel? {
        allCases.first { $0.values == values }
    }
}
