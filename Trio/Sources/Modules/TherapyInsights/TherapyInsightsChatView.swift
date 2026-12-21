import SwiftUI

/// Chat about the person's own data. Proposals appear as cards with the same comparison and confirmation as on the
/// My Algorithm screen.
struct TherapyInsightsChatView: View {
    @Bindable var chat: TherapyInsightsChatModel
    let insights: TherapyInsightsStateModel

    @Environment(\.dismiss) private var dismiss
    @State private var confirming: ChangeReview?

    private var suggestions: [String] {
        [
            String(localized: "What stands out in my data?"),
            String(localized: "Why do I have lows?"),
            String(localized: "Which setting should I check first?")
        ]
    }

    var body: some View {
        NavigationStack {
            Group {
                if chat.hasKey { conversation } else { ChatSetupView(chat: chat) }
            }
            .navigationTitle(String(localized: "Ask AI"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Close")) { dismiss() }
                }
                if chat.hasKey {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Button(String(localized: "New conversation"), systemImage: "square.and.pencil") { chat.startOver() }
                            Button(String(localized: "Remove API key"), systemImage: "key.slash", role: .destructive) { chat.removeKey() }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .disabled(chat.isWaiting)
                        .accessibilityLabel(Text("More"))
                    }
                }
            }
        }
        .confirmsApplying($confirming) { review in
            Task { await chat.apply(review) }
        }
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if chat.items.isEmpty { introduction }
                    ForEach(chat.items) { item in
                        row(item).id(item.id)
                    }
                    if chat.isWaiting {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Thinking… this can take a minute.").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    if let error = chat.errorMessage {
                        Label(error, systemImage: "exclamationmark.triangle.fill").font(.subheadline).foregroundStyle(.orange)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: chat.items.count) {
                if let last = chat.items.last { withAnimation { proxy.scrollTo(last.id, anchor: .top) } }
            }
        }
        .safeAreaInset(edge: .bottom) { inputBar }
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Ask about your glucose, insulin and settings from the last 28 days.").foregroundStyle(.secondary)
            ForEach(suggestions, id: \.self) { suggestion in
                Button(suggestion) { Task { await chat.send(suggestion) } }
                    .buttonStyle(.bordered)
                    .disabled(chat.isWaiting)
            }
        }
    }

    private var inputBar: some View {
        VStack(spacing: 6) {
            HStack(alignment: .bottom, spacing: 8) {
                TextField(String(localized: "Your question"), text: $chat.draft, axis: .vertical)
                    .lineLimit(1 ... 5)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color.secondary.opacity(0.12), in: .rect(cornerRadius: 18))
                Button {
                    let text = chat.draft
                    Task { await chat.send(text) }
                } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 32))
                }
                .disabled(chat.isWaiting || chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel(Text("Send"))
            }
            Text("AI can be wrong. It does not see your glucose live and is not for emergencies.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    @ViewBuilder private func row(_ item: TherapyInsightsChatModel.Item) -> some View {
        switch item.content {
        case let .question(text):
            Text(text)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Color.accentColor, in: .rect(cornerRadius: 18))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.leading, 40)
        case let .answer(text):
            Text(Self.formatted(text)).textSelection(.enabled)
        case let .proposal(review, state):
            proposal(review, state, item: item.id)
        }
    }

    private func proposal(_ review: ChangeReview, _ state: TherapyInsightsChatModel.ProposalState, item: UUID) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Proposed \(TherapyInsightsText.title(review.change.setting))").font(.headline)
            Text(review.increasesInsulin ? "This gives more insulin." : "This gives less insulin.")
                .font(.subheadline)
                .foregroundStyle(review.increasesInsulin ? Color.blue : Color.orange)
            ChangeReviewRows(review: review, unit: insights.displayUnit)
            switch state {
            case .applied:
                Label(String(localized: "Applied"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .dismissed:
                Text("Dismissed").foregroundStyle(.secondary)
            case .open where !chat.isCurrent(review):
                Text("Your settings changed since this proposal. Ask again.").font(.subheadline).foregroundStyle(.secondary)
            case .open:
                HStack {
                    Button(String(localized: "Dismiss"), role: .cancel) { chat.dismiss(item: item) }.buttonStyle(.bordered)
                    Spacer()
                    Button {
                        confirming = review
                    } label: {
                        if insights.phase == .applying { ProgressView() } else { Text("Apply…") }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(insights.phase != .idle || chat.isWaiting)
                }
            }
        }
        .padding(14)
        .background(Color.secondary.opacity(0.1), in: .rect(cornerRadius: 16))
    }

    private static func formatted(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}

/// Shown until a key is saved: what is sent and to whom, before anything is.
private struct ChatSetupView: View {
    let chat: TherapyInsightsChatModel
    @State private var key = ""

    var body: some View {
        Form {
            Section {
                Label(String(localized: "Your questions"), systemImage: "text.bubble")
                Label(
                    String(localized: "A summary of glucose, insulin, carbs and settings from the last 28 days"),
                    systemImage: "chart.xyaxis.line"
                )
                Label(String(localized: "The last 24 hours in half-hour steps"), systemImage: "clock")
            } header: {
                Text("What is sent to DeepSeek")
            } footer: {
                Text(
                    "DeepSeek is a company in China and processes this health data on its servers there. Your name and account are not sent. Nothing is sent until you ask a question."
                )
            }
            Section {
                SecureField(String(localized: "DeepSeek API key"), text: $key)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SwiftUI.Link(String(localized: "Create a key on platform.deepseek.com"), destination: URL(string: "https://platform.deepseek.com/api_keys")!)
            } footer: {
                Text("The key stays in the keychain of this iPhone. DeepSeek charges your account for each question.")
            }
            Section {
                Button(String(localized: "I agree, save the key")) {
                    chat.saveKey(key)
                    key = ""
                }
                .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let error = chat.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
    }
}
