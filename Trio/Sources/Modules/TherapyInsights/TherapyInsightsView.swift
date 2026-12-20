import SwiftUI
import Swinject

/// "My Algorithm": analysis of recurring lows and highs with proposed setting changes the person can apply or dismiss.
struct TherapyInsightsView: View {
    @State private var model: TherapyInsightsStateModel
    @State private var confirmingApply = false
    @State private var confirmingUndo: TherapyInsightsChangeLogEntry?

    init(resolver: Resolver) {
        _model = State(initialValue: TherapyInsightsStateModel(service: resolver.resolve(TherapyInsightsService.self)!))
    }

    init(model: TherapyInsightsStateModel) {
        _model = State(initialValue: model)
    }

    var body: some View {
        List {
            analysisSection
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

    // MARK: Sections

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
            ForEach(review.rows, id: \.minute) { row in
                HStack {
                    Text(TherapyInsightsText.time(row.minute)).monospacedDigit()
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
