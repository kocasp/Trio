import PhotosUI
import SwiftUI
import UIKit

/// Estimates a meal from a photo and hands the corrected grams to the bolus calculator, which works out the insulin.
struct MealPhotoView: View {
    /// Whether the calculator has fat and protein fields
    let entersFatAndProtein: Bool
    /// Carbs already in the calculator, which would be replaced
    let currentCarbs: Decimal
    let enter: (MealPhotoModel.Totals) -> Void

    @State private var model: MealPhotoModel
    @State private var showsCamera = false
    @State private var pickedItem: PhotosPickerItem?
    @FocusState private var isTyping: Bool
    @Environment(\.dismiss) private var dismiss

    init(
        model: MealPhotoModel,
        entersFatAndProtein: Bool,
        currentCarbs: Decimal,
        enter: @escaping (MealPhotoModel.Totals) -> Void
    ) {
        _model = State(initialValue: model)
        self.entersFatAndProtein = entersFatAndProtein
        self.currentCarbs = currentCarbs
        self.enter = enter
    }

    var body: some View {
        NavigationStack {
            Group {
                if model.hasKey, model.hasConsent { content } else { MealPhotoSetupView(model: model) }
            }
            .navigationTitle(String(localized: "Meal from photo"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Close")) { dismiss() }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button(String(localized: "Done")) { isTyping = false }
                }
            }
        }
        .fullScreenCover(isPresented: $showsCamera) {
            MealCamera { image in
                showsCamera = false
                if let image { model.show(image) }
            }
            .ignoresSafeArea()
        }
        .onChange(of: pickedItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                    model.show(image)
                } else {
                    model.showLoadingFailure()
                }
                pickedItem = nil
            }
        }
        .onDisappear { if !showsCamera { model.cancel() } }
    }

    private var content: some View {
        Form {
            photoSection
            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            if let estimate = model.estimate {
                itemsSection
                totalsSection(estimate)
                enterSection
            }
        }
    }

    private var photoSection: some View {
        Section {
            if let photo = model.photo {
                Image(uiImage: photo)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 220)
                    .accessibilityLabel(Text("Photo of the meal"))
            }
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button(String(localized: "Take photo"), systemImage: "camera") { showsCamera = true }
                    .disabled(model.isWaiting)
            }
            PhotosPicker(selection: $pickedItem, matching: .images) {
                Label(String(localized: "Choose from library"), systemImage: "photo")
            }
            .disabled(model.isWaiting)
            if model.photo != nil {
                TextField(String(localized: "Add what you know, e.g. 200 g of rice, diet cola"), text: $model.details, axis: .vertical)
                    .focused($isTyping)
                    .disabled(model.isWaiting)
                Button {
                    isTyping = false
                    model.startAnalysis()
                } label: {
                    if model.isWaiting {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Analyzing… this can take a minute.")
                        }
                    } else {
                        Text(model.estimate == nil ? String(localized: "Analyze meal") : String(localized: "Analyze again"))
                    }
                }
                .disabled(model.isWaiting)
            }
        } footer: {
            Text("Put a fork or your hand next to the plate for scale. The photo is sent to DeepSeek when you tap Analyze.")
        }
    }

    private var itemsSection: some View {
        Section {
            ForEach($model.rows) { $row in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(row.original.name)
                        Spacer()
                        TextField("0", text: gramsText($row.grams))
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 64)
                            .focused($isTyping)
                            .accessibilityLabel(Text("Amount of \(row.original.name) in grams"))
                        Text("g").foregroundStyle(.secondary)
                    }
                    Text("Carbs \(grams(row.item.carbs)) · Fat \(grams(row.item.fat)) · Protein \(grams(row.item.protein))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .onDelete { model.rows.remove(atOffsets: $0) }
        } header: {
            Text("What is on the plate")
        } footer: {
            Text("Correct the amounts, ideally by weighing. Swipe to remove what you will not eat.")
        }
    }

    private func totalsSection(_ estimate: MealEstimate) -> some View {
        let totals = model.totals
        return Section {
            LabeledContent(String(localized: "Carbs (without fiber)")) {
                Text("\(totals.carbs) g").font(.title2.bold()).foregroundStyle(.primary)
            }
            LabeledContent(String(localized: "Likely range"), value: "\(totals.carbsLow)–\(totals.carbsHigh) g")
            LabeledContent(String(localized: "Fiber"), value: "\(totals.fiber) g")
            LabeledContent(String(localized: "Fat"), value: "\(totals.fat) g")
            LabeledContent(String(localized: "Protein"), value: "\(totals.protein) g")
            LabeledContent(String(localized: "Absorption"), value: absorption(estimate.absorption))
            LabeledContent(String(localized: "Certainty"), value: confidence(estimate.confidence))
            if estimate.confidence == .low {
                Label(String(localized: "This estimate is uncertain. Weigh the food or check the label."), systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
            }
            if !estimate.note.isEmpty { Text(estimate.note).font(.subheadline) }
        } header: {
            Text("For the dose")
        } footer: {
            Text("Fat and protein can raise glucose hours later, and slow meals can need insulin later.")
        }
    }

    private var enterSection: some View {
        let totals = model.totals
        return Section {
            Button {
                enter(totals)
                dismiss()
            } label: {
                Text(
                    entersFatAndProtein
                        ? String(localized: "Enter \(totals.carbs) g carbs, \(totals.fat) g fat, \(totals.protein) g protein")
                        : String(localized: "Enter \(totals.carbs) g carbs")
                )
                .font(.headline)
                .frame(maxWidth: .infinity)
            }
            .disabled(model.isWaiting || (totals.carbs == 0 && !(entersFatAndProtein && totals.fat + totals.protein > 0)))
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if currentCarbs > 0 { Text("This replaces the \(currentCarbs.formatted()) g of carbs already entered.") }
                Text("Trio then calculates the insulin. Nothing is saved or delivered until you confirm it there. AI can be wrong.")
            }
        }
    }

    /// Updates with every key, so the button never enters an amount older than the one on the screen.
    private func gramsText(_ value: Binding<Int>) -> Binding<String> {
        Binding(
            get: { value.wrappedValue == 0 ? "" : String(value.wrappedValue) },
            set: { value.wrappedValue = min(Int($0.filter(\.isNumber).prefix(5)) ?? 0, MealPhotoModel.maximumGrams) }
        )
    }

    private func grams(_ value: Double) -> String { "\(Int(value.rounded())) g" }

    private func absorption(_ value: MealEstimate.Absorption) -> String {
        switch value {
        case .fast: return String(localized: "Fast (absorption)", defaultValue: "Fast")
        case .medium: return String(localized: "Medium (absorption)", defaultValue: "Medium")
        case .slow: return String(localized: "Slow (absorption)", defaultValue: "Slow")
        }
    }

    private func confidence(_ value: MealEstimate.Confidence) -> String {
        switch value {
        case .low: return String(localized: "Low (certainty)", defaultValue: "Low")
        case .medium: return String(localized: "Medium (certainty)", defaultValue: "Medium")
        case .high: return String(localized: "High (certainty)", defaultValue: "High")
        }
    }
}

/// Shown until the person agrees to sending photos: what is sent and to whom.
private struct MealPhotoSetupView: View {
    let model: MealPhotoModel
    @State private var key = ""

    var body: some View {
        Form {
            Section {
                Label(String(localized: "The photo of your meal, without its location"), systemImage: "camera")
                Label(String(localized: "What you write about the meal"), systemImage: "text.bubble")
            } header: {
                Text("What is sent to DeepSeek")
            } footer: {
                Text(
                    "DeepSeek is a company in China and processes the photo on its servers there. Your glucose, insulin and name are not sent. Avoid photos that show people or documents."
                )
            }
            if !model.hasKey {
                Section {
                    SecureField(String(localized: "DeepSeek API key"), text: $key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SwiftUI.Link(String(localized: "Create a key on platform.deepseek.com"), destination: URL(string: "https://platform.deepseek.com/api_keys")!)
                } footer: {
                    Text("The key stays in the keychain of this iPhone. DeepSeek charges your account for each question.")
                }
            }
            Section {
                Button(String(localized: "I agree")) {
                    model.agree(key: key)
                    key = ""
                }
                .disabled(!model.hasKey && key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
    }
}

private struct MealCamera: UIViewControllerRepresentable {
    /// nil when the person cancels
    let finish: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_: UIImagePickerController, context _: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let finish: (UIImage?) -> Void
        init(finish: @escaping (UIImage?) -> Void) { self.finish = finish }

        func imagePickerController(_: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            finish(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_: UIImagePickerController) { finish(nil) }
    }
}
