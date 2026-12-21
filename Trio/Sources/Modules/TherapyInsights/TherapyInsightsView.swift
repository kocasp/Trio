import SwiftUI
import Swinject

/// "My Algorithm": the few choices that matter, in plain words. How actively the loop works, basal suggestions from
/// the person's own data, and the therapy settings, with the detailed settings one tap away.
struct TherapyInsightsView: View {
    @State private var model: TherapyInsightsStateModel
    @State private var confirmingApply = false
    @State private var confirmingUndo: TherapyInsightsChangeLogEntry?
    @State private var proposedLevel: LoopActivityLevel?

    init(resolver: Resolver) {
        _model = State(initialValue: TherapyInsightsStateModel(
            service: resolver.resolve(TherapyInsightsService.self)!,
            settingsManager: resolver.resolve(SettingsManager.self)
        ))
    }

    init(model: TherapyInsightsStateModel) {
        _model = State(initialValue: model)
    }

    var body: some View {
        List {
            loopSection
            basalSection
            if let advice = model.advice {
                resultSection(advice)
            }
            if let review = model.review {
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
        .confirmationDialog(
            String(localized: "Apply these basal rates?"),
            isPresented: $confirmingApply,
            titleVisibility: .visible
        ) {
            Button(String(localized: "Apply")) { Task { await model.applyReview() } }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text("The new schedule is sent to the pump and used by the loop right away. You can undo it below.")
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

    // MARK: Basal suggestions

    private var basalSection: some View {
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
                    Label(String(localized: "Analyze basal rates"), systemImage: "waveform.path.ecg")
                    Spacer()
                    if model.phase == .loading { ProgressView() }
                }
            }
            .disabled(model.phase != .idle)
        } header: {
            Text("Basal analysis")
        } footer: {
            Text(
                "Looks for lows and highs that repeat at the same time of day and are not explained by meals or boluses. Basal is judged by glucose 1–2 hours later, because that is when it acts."
            )
        }
    }

    @ViewBuilder private func resultSection(_ advice: BasalAdvisor.Advice) -> some View {
        Section {
            if let changed = model.analysisStartedAfterChange {
                Label(
                    String(localized: "Only data since your last basal change on \(changed.formatted(date: .abbreviated, time: .shortened)) is used."),
                    systemImage: "info.circle"
                )
                .font(.footnote)
            }
            if !advice.enoughData {
                Label(
                    String(localized: "Not enough data yet: \(advice.daysAnalyzed) days with full CGM data, 7 are needed."),
                    systemImage: "hourglass"
                )
            } else if advice.findings.isEmpty {
                Label(String(localized: "No basal change needed. No lows or highs repeat at the same time of day."), systemImage: "checkmark.seal")
            } else {
                ForEach(advice.findings, id: \.startHour) { finding in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(TherapyInsightsText.headline(finding))
                            .font(.headline)
                            .foregroundStyle(finding.relativeChange < 0 ? Color.orange : Color.blue)
                        Text(TherapyInsightsText.evidence(finding))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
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

    @ViewBuilder private func reviewSection(_ review: ChangeReview) -> some View {
        Section {
            ForEach(review.blocks, id: \.row.minute) { block in
                let row = block.row
                HStack {
                    Text("\(TherapyInsightsText.time(row.minute))–\(TherapyInsightsText.time(block.endMinute))")
                    Spacer()
                    Text(TherapyInsightsText.value(row.current, setting: review.change.setting, unit: model.displayUnit))
                        .foregroundStyle(.secondary)
                    if row.isChanged {
                        Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
                        Text(TherapyInsightsText.value(row.proposed, setting: review.change.setting, unit: model.displayUnit))
                            .bold()
                        Text(TherapyInsightsText.percent(row.relativeChange))
                            .font(.caption)
                            .foregroundStyle(row.relativeChange < 0 ? Color.orange : Color.blue)
                    }
                }
                .monospacedDigit()
            }
            if let problem = TherapyInsightsText.problem(review.problem, unit: model.displayUnit) {
                Label(problem, systemImage: "xmark.octagon").foregroundStyle(.red)
            }
            HStack {
                Button(String(localized: "Dismiss"), role: .cancel) { model.dismissReview() }
                    .buttonStyle(.bordered)
                Spacer()
                Button {
                    confirmingApply = true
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
