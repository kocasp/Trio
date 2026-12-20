import Foundation

/// The person-facing wording of Therapy Insights results.
enum TherapyInsightsText {
    static func time(_ minute: Int) -> String {
        insightsTimeString(minute: minute % 1440)
    }

    static func hours(_ start: Int, _ end: Int) -> String {
        "\(time(start * 60))–\(time((end % 24) * 60))"
    }

    static func percent(_ relativeChange: Double) -> String {
        let value = Int((relativeChange * 100).rounded())
        return value > 0 ? "+\(value)%" : "\(value)%"
    }

    static func value(_ value: Double, setting: InsightsSetting, unit: GlucoseUnit) -> String {
        switch setting {
        case .basal:
            return String(localized: "\(value.formatted(.number.precision(.fractionLength(0 ... 3)))) U/hr")
        case .carbRatio:
            return String(localized: "\(value.formatted(.number.precision(.fractionLength(0 ... 1)))) g/U")
        case .insulinSensitivity:
            return "\(glucose(value, unit: unit))/U"
        case .target:
            return glucose(value, unit: unit)
        }
    }

    static func glucose(_ mgdL: Double, unit: GlucoseUnit) -> String {
        let value = unit.fromMgdL(mgdL)
        let digits = unit == .mgdL ? 0 : 1
        return "\(value.formatted(.number.precision(.fractionLength(digits)))) \(unit.rawValue)"
    }

    static func title(_ setting: InsightsSetting) -> String {
        switch setting {
        case .basal: return String(localized: "Basal Rates")
        case .insulinSensitivity: return String(localized: "Insulin Sensitivities")
        case .carbRatio: return String(localized: "Carb Ratios")
        case .target: return String(localized: "Glucose Targets")
        }
    }

    static func headline(_ finding: BasalAdvisor.Finding) -> String {
        let direction = finding.relativeChange < 0
            ? String(localized: "Lower basal")
            : String(localized: "Raise basal")
        return "\(hours(finding.startHour, finding.endHour)) · \(direction) \(percent(finding.relativeChange))"
    }

    static func evidence(_ finding: BasalAdvisor.Finding) -> String {
        let window = hours(finding.glucoseStartHour, finding.glucoseEndHour)
        var text = finding.relativeChange < 0
            ? String(localized: "Lows between \(window) on \(finding.lowDays) of \(finding.days) days, not explained by meals or boluses.")
            : String(localized: "High between \(window) on \(finding.highDays) of \(finding.days) days without meals or boluses.")
        if let loop = finding.loopDeliveryPercent {
            text += " " + String(localized: "The loop delivered \(Int(loop))% of the scheduled basal at these hours.")
        }
        return text
    }

    static func problem(_ problem: ReviewProblem?, unit _: GlucoseUnit) -> String? {
        switch problem {
        case .none:
            return nil
        case .malformed:
            return String(localized: "The proposal has invalid values and cannot be applied.")
        case let .outsideLimits(value):
            return String(localized: "\(value.formatted()) is outside Trio's limits.")
        case let .aboveMaximumBasal(value, maximum):
            return String(localized: "\(value.formatted()) U/hr is above your max basal rate of \(maximum.formatted()) U/hr.")
        case let .tooManyEntries(maximum):
            return String(localized: "The pump accepts at most \(maximum) entries.")
        case let .changeTooLarge(minute, percent):
            return String(localized: "Changes the value at \(time(minute)) by more than \(percent)%. Only small steps can be applied from here.")
        case .noChange:
            return String(localized: "Your settings already match this proposal.")
        }
    }
}
