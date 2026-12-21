import SwiftUI
import Swinject

/// "My Algorithm": the few choices that matter, in plain words. How actively the loop works, basal suggestions from
/// the person's own data, and the therapy settings, with the detailed settings one tap away.
struct TherapyInsightsView: View {
    @State private var model: TherapyInsightsStateModel
    @State private var chat: TherapyInsightsChatModel
    @State private var showsChat = false
    @State private var confirmingApply: ChangeReview?
    @State private var confirmingUndo: TherapyInsightsChangeLogEntry?
    @State private var proposedLevel: LoopActivityLevel?

    init(resolver: Resolver) {
        let model = TherapyInsightsStateModel(
            service: resolver.resolve(TherapyInsightsService.self)!,
            settingsManager: resolver.resolve(SettingsManager.self)
        )
        self.init(model: model, chat: TherapyInsightsChatModel(insights: model, keychain: resolver.resolve(Keychain.self)!))
    }

    init(model: TherapyInsightsStateModel, chat: TherapyInsightsChatModel) {
        _model = State(initialValue: model)
        _chat = State(initialValue: chat)
    }

    var body: some View {
        List {
            loopSection
            chatSection
            analysisSection
            if let advice = model.advice {
                resultSection(advice)
            }
            ForEach(model.reviews, id: \.change.setting) { review in
                reviewSection(review)
            }
            if let message = model.lastAppliedMessage {
                Section { Label(message, systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
            }
            if let error = model.errorMessage {
                Section { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            }
            therapySection
            historySection
            Section {
                Text(
                    "Suggestions come from your own data and are limited to small steps. They do not replace advice from your diabetes care team. Nothing changes until you confirm it."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        }
        .navigationTitle(String(localized: "My Algorithm"))
        .navigationBarTitleDisplayMode(.inline)
        .disabled(model.phase == .applying)
        .onAppear { model.refreshAlgorithm() }
        .sheet(item: $proposedLevel) { level in
            LevelComparisonSheet(level: level, current: model.activityValues) {
                model.applyLevel(level)
                proposedLevel = nil
            } cancel: {
                proposedLevel = nil
            }
        }
        .sheet(isPresented: $showsChat) {
            TherapyInsightsChatView(chat: chat, insights: model)
        }
        .confirmsApplying($confirmingApply) { review in
            Task { await model.applyConfirmed(review) }
        }
        .confirmationDialog(
            String(localized: "Undo this change?"),
            isPresented: Binding(get: { confirmingUndo != nil }, set: { if !$0 { confirmingUndo = nil } }),
            titleVisibility: .visible,
            presenting: confirmingUndo
        ) { entry in
            Button(String(localized: "Undo")) { Task { await model.undo(entry) } }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: { _ in
            Text("The previous values are restored, if they are still within the limits.")
        }
    }

    // MARK: How actively the loop works

    private var loopSection: some View {
        Section {
            HStack(spacing: 8) {
                ForEach(LoopActivityLevel.allCases) { level in
                    let selected = model.activityLevel == level
                    Button {
                        if !selected { proposedLevel = level }
                    } label: {
                        Text(level.title)
                            .font(.subheadline.weight(selected ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .padding(.horizontal, 6)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(selected ? Color.accentColor : Color.secondary.opacity(0.12), in: .rect(cornerRadius: 10))
                            .foregroundStyle(selected ? Color.white : Color.primary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.vertical, 4)

            if let level = model.activityLevel {
                Text(level.summary).font(.subheadline).foregroundStyle(.secondary)
            } else if model.activityValues != nil {
                Label(
                    String(localized: "Your settings were set by hand and match none of the levels. Choosing a level replaces them; you can always fine-tune them in Advanced."),
                    systemImage: "slider.horizontal.3"
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }

            if let maxIOB = model.maxIOB, maxIOB == 0 {
                NavigationLink(value: Screen.unitsAndLimits) {
                    Label(
                        String(localized: "Max IOB is 0 U, so the loop cannot give any microbolus or basal above your schedule. Set it in Units and Limits."),
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                }
            }
            if let message = model.levelMessage {
                Label(message, systemImage: "checkmark.circle.fill").font(.subheadline).foregroundStyle(.green)
            }
            NavigationLink(value: Screen.algorithmSettings) {
                Label(String(localized: "Advanced algorithm settings"), systemImage: "gearshape.2")
            }
        } header: {
            Text("How actively the loop works")
        }
    }

    // MARK: AI chat

    private var chatSection: some View {
        Section {
            Button {
                showsChat = true
            } label: {
                Label(String(localized: "Ask AI about my data"), systemImage: "bubble.left.and.text.bubble.right")
            }
        } footer: {
            Text("Explains your results and can propose changes. You decide about each one.")
        }
    }

    // MARK: Suggestions from the data

    private var analysisSection: some View {
        Section {
            Picker(String(localized: "Analyze the last"), selection: $model.days) {
                ForEach(TherapyInsightsStateModel.dayOptions, id: \.self) { days in
                    Text("\(days) days").tag(days)
                }
            }
            Button {
                Task { await model.analyze() }
            } label: {
                HStack {
                    Label(String(localized: "Analyze my settings"), systemImage: "waveform.path.ecg")
                    Spacer()
                    if model.phase == .loading { ProgressView() }
                }
            }
            .disabled(model.phase != .idle)
        } header: {
            Text("Settings analysis")
        } footer: {
            Text(
                "Checks basal rates away from meals, sensitivity from corrections without food, and carb ratios from your meals."
            )
        }
    }

    @ViewBuilder private func resultSection(_ advice: BasalAdvisor.Advice) -> some View {
        Section {
            if let changed = model.analysisStartedAfterChange {
                Label(
                    String(localized: "Only data since your last settings change on \(changed.formatted(date: .abbreviated, time: .shortened)) is used."),
                    systemImage: "info.circle"
                )
                .font(.footnote)
            }
            if !advice.enoughData {
                Label(
                    String(localized: "Not enough data yet: \(advice.daysAnalyzed) days with full CGM data, 7 are needed."),
                    systemImage: "hourglass"
                )
            } else {
                if advice.findings.isEmpty {
                    Label(
                        String(localized: "No basal change needed. No lows or highs repeat at the same time of day."),
                        systemImage: "checkmark.seal"
                    )
                }
                ForEach(advice.findings, id: \.startHour) { finding in
                    findingRow(
                        TherapyInsightsText.headline(finding), TherapyInsightsText.evidence(finding),
                        lessInsulin: finding.relativeChange < 0
                    )
                }
                if let ratios = model.ratioAdvice {
                    ratioRows(ratios)
                }
            }
        } header: {
            Text("What the data shows")
        } footer: {
            if advice.enoughData {
                Text("\(advice.daysAnalyzed) days with full CGM data analyzed.")
            }
        }
    }

    @ViewBuilder private func ratioRows(_ ratios: RatioAdvisor.Advice) -> some View {
        ForEach(ratios.findings, id: \.id) { finding in
            findingRow(
                TherapyInsightsText.headline(finding), TherapyInsightsText.evidence(finding, unit: model.displayUnit),
                lessInsulin: !finding.increasesInsulin
            )
        }
        if model.usesDynamicISF {
            Label(
                String(localized: "Sensitivity is not checked, because Dynamic ISF sets it instead of your schedule."),
                systemImage: "info.circle"
            )
            .font(.subheadline)
        } else if ratios.sensitivity == nil {
            unchangedRow(
                String(localized: "Insulin sensitivity: no change proposed. Corrections without food found: \(ratios.correctionEpisodes)."),
                systemImage: "arrow.down.forward"
            )
        }
        if ratios.carbRatio == nil {
            unchangedRow(
                String(localized: "Carb ratios: no change proposed. Meals that can be compared: \(ratios.mealEpisodes)."),
                systemImage: "fork.knife"
            )
        }
    }

    private func unchangedRow(_ text: String, systemImage: String) -> some View {
        Label(text, systemImage: systemImage).font(.subheadline).foregroundStyle(.secondary)
    }

    private func findingRow(_ headline: String, _ evidence: String, lessInsulin: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(headline)
                .font(.headline)
                .foregroundStyle(lessInsulin ? Color.orange : Color.blue)
            Text(evidence)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private func reviewSection(_ review: ChangeReview) -> some View {
        Section {
            ChangeReviewRows(review: review, unit: model.displayUnit)
            HStack {
                Button(String(localized: "Dismiss"), role: .cancel) { model.dismiss(review) }
                    .buttonStyle(.bordered)
                Spacer()
                Button {
                    confirmingApply = review
                } label: {
                    if model.phase == .applying { ProgressView() } else { Text("Apply…") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!review.canApply || model.phase != .idle)
            }
        } header: {
            Text("Proposed \(TherapyInsightsText.title(review.change.setting))")
        }
    }

    // MARK: Therapy settings

    private var therapySection: some View {
        Section {
            NavigationLink(value: Screen.basalProfileEditor) {
                Label(String(localized: "Basal Rates"), systemImage: "chart.bar.xaxis")
            }
            NavigationLink(value: Screen.isfEditor) {
                Label(String(localized: "Insulin Sensitivities"), systemImage: "arrow.down.forward")
            }
            NavigationLink(value: Screen.crEditor) {
                Label(String(localized: "Carb Ratios"), systemImage: "fork.knife")
            }
            NavigationLink(value: Screen.targetsEditor) {
                Label(String(localized: "Glucose Targets"), systemImage: "target")
            }
        } header: {
            Text("Therapy settings")
        }
    }

    // MARK: History

    @ViewBuilder private var historySection: some View {
        if !model.log.isEmpty {
            Section {
                ForEach(model.log) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(TherapyInsightsText.title(entry.setting)).font(.headline)
                            Spacer()
                            Text(entry.date.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let reason = entry.reason {
                            Text(reason).font(.caption).foregroundStyle(.secondary)
                        }
                        if entry.undone {
                            Text("Undone").font(.caption).foregroundStyle(.secondary)
                        } else {
                            Button(String(localized: "Undo…")) { confirmingUndo = entry }
                                .font(.subheadline)
                                .buttonStyle(.borderless)
                        }
                    }
                }
            } header: {
                Text("Applied changes")
            }
        }
    }
}

/// What changes when the person picks a level, before anything is saved.
struct LevelComparisonSheet: View {
    let level: LoopActivityLevel
    let current: LoopActivityValues?
    let apply: () -> Void
    let cancel: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(level.summary)
                }
                if let current {
                    Section {
                        ForEach(level.values.rows(comparedTo: current)) { row in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(row.label).font(.subheadline)
                                HStack {
                                    Text(row.current).foregroundStyle(.secondary)
                                    if row.isChanged {
                                        Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
                                        Text(row.proposed).bold()
                                    } else {
                                        Text("(no change)").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .monospacedDigit()
                            }
                        }
                    } header: {
                        Text("Now → after the change")
                    } footer: {
                        Text("Max IOB, Dynamic ISF and all safety limits stay as they are.")
                    }
                }
            }
            .navigationTitle(level.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel"), action: cancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Apply"), action: apply).bold()
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

extension RatioAdvisor.Finding: Identifiable {
    public var id: String { "\(setting.rawValue)-\(startHour)" }
}

/// Current and proposed values, one row per block of the day with the same values.
struct ChangeReviewRows: View {
    let review: ChangeReview
    let unit: GlucoseUnit

    var body: some View {
        ForEach(review.blocks, id: \.row.minute) { block in
            let row = block.row
            HStack {
                Text("\(TherapyInsightsText.time(row.minute))–\(TherapyInsightsText.time(block.endMinute))")
                Spacer()
                Text(TherapyInsightsText.value(row.current, setting: review.change.setting, unit: unit))
                    .foregroundStyle(.secondary)
                if row.isChanged {
                    Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
                    Text(TherapyInsightsText.value(row.proposed, setting: review.change.setting, unit: unit))
                        .bold()
                    Text(TherapyInsightsText.percent(row.relativeChange))
                        .font(.caption)
                        .foregroundStyle(row.relativeChange < 0 ? Color.orange : Color.blue)
                }
            }
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.7)
        }
        if let problem = TherapyInsightsText.problem(review.problem, unit: unit) {
            Label(problem, systemImage: "xmark.octagon").foregroundStyle(.red)
        }
    }
}

extension View {
    /// The last question before a proposal is saved.
    func confirmsApplying(_ review: Binding<ChangeReview?>, apply: @escaping (ChangeReview) -> Void) -> some View {
        confirmationDialog(
            String(localized: "Apply this change?"),
            isPresented: Binding(get: { review.wrappedValue != nil }, set: { if !$0 { review.wrappedValue = nil } }),
            titleVisibility: .visible,
            presenting: review.wrappedValue
        ) { change in
            Button(String(localized: "Apply")) { apply(change) }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: { change in
            if change.change.setting == .basal {
                Text("The new schedule is sent to the pump and used by the loop right away. You can undo it in My Algorithm.")
            } else {
                Text("The loop and the bolus calculator use the new values right away. You can undo it in My Algorithm.")
            }
        }
    }
}
