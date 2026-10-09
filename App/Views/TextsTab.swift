import MeshKit
import SwiftUI

/// The conversation (inbound left, outbound right) and the composer.
struct TextsTab: View {
    let model: AppModel
    @State private var draft = ""
    @State private var sendProblem: Explanation?
    @State private var sending = false
    @FocusState private var composerFocused: Bool

    private var byteCount: Int { draft.utf8.count }
    private var overLimit: Bool { byteCount > AppModel.maxTextBytes }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                conversation
                Divider()
                composer
            }
            .navigationTitle("Texts")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var conversation: some View {
        // The timeline is rebuilt every 2 s so retry countdowns tick; reading `model.conversation`
        // also redraws as soon as a text arrives.
        TimelineView(.periodic(from: .now, by: 2)) { context in
            let _ = model.conversation
            let items = model.conversation(at: Int64(context.date.timeIntervalSince1970 * 1000))
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 8) {
                        if items.isEmpty {
                            Text("No texts yet. Texts go to everyone in your crew.")
                                .foregroundStyle(.secondary)
                                .padding(.top, 40)
                        }
                        ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                            BubbleRow(item: item, heldReason: model.textsHeldReason).id(index)
                        }
                    }
                    .padding()
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: items.count) { _, count in
                    if count > 0 { withAnimation { proxy.scrollTo(count - 1, anchor: .bottom) } }
                }
            }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let reason = model.textsHeldReason {
                Label("Waiting: \(reason)", systemImage: "hourglass").font(.footnote)
            }
            if let sendProblem { ExplanationView(explanation: sendProblem) }
            HStack(alignment: .bottom) {
                TextField("Message to the crew", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
                    .focused($composerFocused)
                    .toolbar {
                        ToolbarItemGroup(placement: .keyboard) {
                            Spacer()
                            Button("Done") { composerFocused = false }
                        }
                    }
                Button {
                    send()
                } label: {
                    Image(systemName: "paperplane.fill").padding(8)
                }
                .buttonStyle(.borderedProminent)
                .disabled(sending || !DraftText.isSendable(draft) || overLimit)
                .accessibilityLabel("Send")
            }
            HStack(spacing: 4) {
                if overLimit { Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true) }
                Text("\(byteCount) of \(AppModel.maxTextBytes) bytes")
                    .monospacedDigit()
                if overLimit { Text("too long").bold() }
            }
            .font(.caption)
            .foregroundStyle(overLimit ? Color.red : Color.secondary)
            .accessibilityElement(children: .combine)
        }
        .padding()
    }

    private func send() {
        let text = draft
        sending = true
        Task {
            switch await model.send(text: text) {
            case .queued:
                draft = ""
                sendProblem = nil
            case .failed(let explanation):
                sendProblem = explanation
            }
            sending = false
        }
    }
}

private struct BubbleRow: View {
    let item: ConversationItem
    let heldReason: String?

    private var outbound: Bool { item.direction == .outbound }

    var body: some View {
        HStack {
            if outbound { Spacer(minLength: 40) }
            VStack(alignment: outbound ? .trailing : .leading, spacing: 4) {
                if !outbound, let name = item.senderName {
                    Text(name).font(.caption.bold()).foregroundStyle(.secondary)
                }
                Text(item.text)
                    .padding(10)
                    .background(
                        outbound ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.2),
                        in: RoundedRectangle(cornerRadius: 14))
                if let delivery = item.delivery {
                    DeliveryLine(delivery: delivery, heldReason: heldReason)
                } else if let hops = item.hopsAway {
                    Text("\(hops) hop\(hops == 1 ? "" : "s") away").font(.caption2).foregroundStyle(.secondary)
                }
            }
            if !outbound { Spacer(minLength: 40) }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct DeliveryLine: View {
    let delivery: DeliveryPresentation
    let heldReason: String?

    private var failed: Bool { delivery.label.hasPrefix("Failed") }

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            Label(delivery.label, systemImage: icon).font(.caption)
            if let detail = delivery.detail { Text(detail).font(.caption2) }
            if let retry = delivery.retry { Text(retry).font(.caption2).foregroundStyle(.secondary) }
            if !delivery.isFinal, let heldReason {
                Text("Waiting: \(heldReason)").font(.caption2)
            }
        }
        .multilineTextAlignment(.trailing)
        .foregroundStyle(failed ? Color.red : Color.secondary)
    }

    private var icon: String {
        if failed { return "exclamationmark.triangle.fill" }
        if delivery.isFinal { return "checkmark.circle.fill" }
        if delivery.label.hasPrefix("Heard") { return "dot.radiowaves.left.and.right" }
        if delivery.label.hasPrefix("Handed") { return "arrow.up.circle" }
        return "clock"
    }
}

#Preview("Texts") { TextsTab(model: .preview()) }
