import Foundation
import Observation
import UIKit

/// One meal photo: sending it to DeepSeek and correcting the estimate. Nothing is entered until the person says so.
@MainActor @Observable final class MealPhotoModel {
    struct Row: Identifiable, Equatable {
        let id = UUID()
        /// As estimated, before the person changed the amount
        let original: MealEstimate.Item
        var grams: Int

        var item: MealEstimate.Item { original.scaled(toGrams: Double(grams)) }
    }

    /// Whole grams, as they go into the bolus calculator.
    struct Totals: Equatable {
        var carbs = 0
        var carbsLow = 0
        var carbsHigh = 0
        var fiber = 0
        var fat = 0
        var protein = 0
    }

    /// Photos were not part of what the person agreed to for the chat, so they are agreed to separately
    static let consentKey = "TherapyInsights.mealPhotoConsent"
    static let maximumGrams = 5000

    private(set) var photo: UIImage?
    private(set) var estimate: MealEstimate?
    var rows: [Row] = []
    var details = ""
    private(set) var isWaiting = false
    private(set) var errorMessage: String?
    private(set) var hasKey: Bool
    private(set) var hasConsent: Bool

    @ObservationIgnored private let keychain: Keychain
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let transport: InsightsAssistant.Transport
    @ObservationIgnored private var task: Task<Void, Never>?

    init(
        keychain: Keychain,
        defaults: UserDefaults = .standard,
        transport: @escaping InsightsAssistant.Transport = TherapyInsightsChatModel.network
    ) {
        self.keychain = keychain
        self.defaults = defaults
        self.transport = transport
        let key: String? = keychain.getValue(String.self, forKey: TherapyInsightsChatModel.keychainKey)
        hasKey = key?.isEmpty == false
        hasConsent = defaults.bool(forKey: Self.consentKey)
    }

    /// Agrees to sending photos. `key` is used only when none is saved.
    func agree(key: String) {
        if !hasKey {
            let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { return }
            keychain.setValue(key, forKey: TherapyInsightsChatModel.keychainKey)
            let saved: String? = keychain.getValue(String.self, forKey: TherapyInsightsChatModel.keychainKey)
            guard saved == key else {
                errorMessage = String(localized: "The key could not be saved.")
                return
            }
            hasKey = true
        }
        defaults.set(true, forKey: Self.consentKey)
        hasConsent = true
        errorMessage = nil
    }

    func show(_ image: UIImage) {
        cancel()
        photo = Self.prepared(image)
        clearEstimate()
    }

    func showLoadingFailure() {
        errorMessage = String(localized: "The photo could not be opened.")
    }

    func startAnalysis() {
        guard !isWaiting else { return }
        task = Task { await analyze() }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    func analyze() async {
        guard hasConsent, !isWaiting, let photo, let jpeg = photo.jpegData(compressionQuality: 0.8) else { return }
        guard let key: String = keychain.getValue(String.self, forKey: TherapyInsightsChatModel.keychainKey) else {
            hasKey = false
            return
        }
        isWaiting = true
        clearEstimate()
        defer { isWaiting = false }
        do {
            let result = try await MealPhotoAnalyzer(key: key, transport: transport)
                .analyze(jpeg: jpeg, description: details, language: Self.language)
            // Another photo may have been chosen in the meantime
            guard !Task.isCancelled, self.photo === photo else { return }
            guard !result.items.isEmpty else {
                errorMessage = String(localized: "No food was recognized on this photo. Try another one.")
                return
            }
            estimate = result
            rows = result.items.map { Row(original: $0, grams: max(1, Int($0.grams.rounded()))) }
        } catch {
            guard !Task.isCancelled, self.photo === photo else { return }
            // Asks for a key again
            if error as? InsightsAssistant.Failure == .invalidKey { hasKey = false }
            errorMessage = TherapyInsightsText.assistantFailure(error)
        }
    }

    var totals: Totals {
        func sum(_ nutrient: KeyPath<MealEstimate.Item, Double>) -> Int {
            Int(rows.reduce(0) { $0 + $1.item[keyPath: nutrient] }.rounded())
        }
        return Totals(
            carbs: sum(\.carbs), carbsLow: sum(\.carbsLow), carbsHigh: sum(\.carbsHigh),
            fiber: sum(\.fiber), fat: sum(\.fat), protein: sum(\.protein)
        )
    }

    private func clearEstimate() {
        estimate = nil
        rows = []
        errorMessage = nil
    }

    /// Smaller, and drawn anew so that the location and time stored in the file are not sent.
    static func prepared(_ image: UIImage) -> UIImage {
        let longest = max(image.size.width, image.size.height)
        guard longest > 0 else { return image }
        let factor = min(1, 1600 / longest)
        let size = CGSize(width: (image.size.width * factor).rounded(), height: (image.size.height * factor).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
    }

    private static var language: String {
        let code = Bundle.main.preferredLocalizations.first ?? "en"
        return Locale(identifier: "en").localizedString(forIdentifier: code) ?? "English"
    }
}
