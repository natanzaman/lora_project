import MeshKit
import SwiftUI
import UIKit

// The bubble (content only), the swipeable row around it, and the tick glyphs.

/// Two overlapping checks, the way a chat app draws "delivered" and "read".
struct DoubleCheck: View {
    var color: Color

    var body: some View {
        ZStack {
            Image(systemName: "checkmark").offset(x: -3)
            Image(systemName: "checkmark").offset(x: 3)
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(color)
        .frame(width: 20)
    }
}

/// The delivery tick at the bubble's bottom-right corner (outbound only). Spoken as part of the row.
struct TickView: View {
    let tick: Tick

    var body: some View {
        Group {
            switch tick {
            case .pending: Image(systemName: "clock").foregroundStyle(.secondary)
            case .sent: Image(systemName: "checkmark").foregroundStyle(.secondary)
            case .delivered: DoubleCheck(color: .secondary)
            case .read: DoubleCheck(color: .accentColor)
            case .failed: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
            }
        }
        .font(.system(size: 11, weight: .semibold))
        .accessibilityHidden(true)
    }

    static func spoken(_ tick: Tick) -> String {
        switch tick {
        case .pending: "Sending"
        case .sent: "Sent"
        case .delivered: "Delivered"
        case .read: "Read by everyone"
        case .failed: "Failed"
        }
    }
}

/// The bubble as drawn in the conversation and at the top of Message info: sender name, quote, text,
/// then the time and tick in the bottom-right corner. No gestures here.
struct MessageBubble: View {
    let item: ConversationItem
    var highlighted = false
    /// Nil: the quote is not tappable (the info page).
    var onQuoteTap: ((String) -> Void)?

    private var outbound: Bool { item.direction == .outbound }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !outbound, let name = item.senderName {
                Text(name).font(.caption.bold()).foregroundStyle(.secondary)
            }
            if let quote = item.quote { QuoteBlock(quote: quote, onTap: onQuoteTap) }
            // A short text and its time share a line; a long one gets the time on a last line.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .lastTextBaseline, spacing: 8) {
                    Text(item.text)
                    footer
                }
                VStack(alignment: .trailing, spacing: 2) {
                    Text(item.text).frame(maxWidth: .infinity, alignment: .leading)
                    footer
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            outbound ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.2),
            in: RoundedRectangle(cornerRadius: 14)
        )
        .overlay {
            // Flashes when a quote jumps here; the fade-out is animated by whoever clears it.
            RoundedRectangle(cornerRadius: 14)
                .fill(Color.yellow.opacity(highlighted ? 0.45 : 0))
                .allowsHitTesting(false)
        }
    }

    private var footer: some View {
        HStack(spacing: 3) {
            Text(PresentationFormat.bubbleTime(ms: item.bubbleTimeMs))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            // The sender's time is shown; a text that reached this phone late says when it did.
            if let arrived = item.arrivedLabelMs {
                Text("· arrived \(PresentationFormat.bubbleTime(ms: arrived))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            if outbound, let tick = item.tick { TickView(tick: tick) }
        }
    }
}

/// The quoted text of a reply: a rounded box with a coloured leading bar. Tapping jumps to the
/// original; a missing original is italic and not tappable.
struct QuoteBlock: View {
    let quote: Quote
    var onTap: ((String) -> Void)?

    private var barColor: Color { quote.isMine ? Color.accentColor : Color.orange }

    var body: some View {
        if let target = quote.targetId, let onTap {
            Button { onTap(target) } label: { box }
                .buttonStyle(.plain)
        } else {
            box
        }
    }

    private var box: some View {
        HStack(spacing: 0) {
            Rectangle().fill(quote.targetId == nil ? Color.secondary : barColor).frame(width: 3)
            VStack(alignment: .leading, spacing: 1) {
                if quote.targetId != nil {
                    Text(quote.isMine ? "You" : (quote.senderName ?? "Crew member"))
                        .font(.caption.bold())
                        .foregroundStyle(barColor)
                }
                if quote.targetId == nil {
                    Text(quote.text).italic().foregroundStyle(.secondary)
                } else {
                    Text(quote.text)
                }
            }
            .font(.caption)
            .lineLimit(2)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
        .background(Color.black.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// What a bubble can ask its tab to do.
struct BubbleActions {
    var reply: () -> Void
    var openInfo: () -> Void
    /// A drag to the left, as a translation (negative), and its release with the predicted end.
    var infoDrag: (CGFloat) -> Void
    var infoRelease: (CGFloat) -> Void
    var jumpTo: (String) -> Void
    var appeared: () -> Void
    var disappeared: () -> Void
}

/// One conversation row: day separator is the tab's business, this is the bubble with its drag
/// gestures (right = reply, left = Message info), context menu, status line and accessibility.
struct BubbleRow: View {
    let item: ConversationItem
    let heldReason: String?
    let highlighted: Bool
    let actions: BubbleActions

    /// How far the bubble follows a reply drag, and where the reply arms.
    private static let replyCap: CGFloat = 80
    private static let replyTrigger: CGFloat = 60

    private enum Direction { case reply, info }

    @State private var dragX: CGFloat = 0
    @State private var direction: Direction?
    @State private var armed = false
    @GestureState private var touching = false

    private var outbound: Bool { item.direction == .outbound }
    private var canReply: Bool { item.replyRef != nil }

    var body: some View {
        ZStack(alignment: .leading) {
            replyArrow
            HStack(spacing: 0) {
                if outbound { Spacer(minLength: 40) }
                content
                if !outbound { Spacer(minLength: 40) }
            }
            .offset(x: dragX)
        }
        .frame(maxWidth: .infinity)
        .simultaneousGesture(drag)
        .onChange(of: touching) { _, nowTouching in
            // A scroll can take the touch away without `onEnded`: settle whatever was in progress.
            if !nowTouching, direction != nil { finish(predictedDx: 0) }
        }
        .onAppear { actions.appeared() }
        .onDisappear { actions.disappeared() }
    }

    private var content: some View {
        VStack(alignment: outbound ? .trailing : .leading, spacing: 2) {
            MessageBubble(item: item, highlighted: highlighted, onQuoteTap: actions.jumpTo)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spokenText)
                .accessibilityValue(spokenValue)
                .accessibilityAction(named: "Reply") { if canReply { actions.reply() } }
                .accessibilityAction(named: "Message info") { actions.openInfo() }
                .accessibilityAction(named: "Go to original") {
                    if let target = item.quote?.targetId { actions.jumpTo(target) }
                }
                .contextMenu {
                    Button { actions.reply() } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") }
                        .disabled(!canReply)
                    Button { actions.openInfo() } label: { Label("Message info", systemImage: "info.circle") }
                    Button { UIPasteboard.general.string = item.text } label: {
                        Label("Copy text", systemImage: "doc.on.doc")
                    }
                }
            status
        }
    }

    /// Only what needs attention: a failure (tap for the details) or a text waiting for the node.
    @ViewBuilder private var status: some View {
        if item.tick == .failed, let delivery = item.delivery {
            Button { actions.openInfo() } label: {
                Label(delivery.label, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens message info")
        } else if let delivery = item.delivery, !delivery.isFinal, let heldReason {
            Text("Waiting: \(heldReason)").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var replyArrow: some View {
        let fraction = Double(min(1, dragX / Self.replyTrigger))
        return Image(systemName: "arrowshape.turn.up.left.fill")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(width: 32, height: 32)
            .background(Circle().fill(Color.secondary.opacity(0.2)))
            .opacity(fraction)
            .scaleEffect(0.6 + 0.4 * fraction)
            .accessibilityHidden(true)
    }

    // MARK: Gesture

    private var drag: some Gesture {
        DragGesture(minimumDistance: 16, coordinateSpace: .global)  // the whole list slides under the finger
            .updating($touching) { _, state, _ in state = true }
            .onChanged { value in
                let dx = value.translation.width
                if direction == nil {
                    // Mostly sideways, else the list is scrolling. Decided once, at the first sideways move.
                    guard abs(dx) > abs(value.translation.height) * 1.5 else { return }
                    direction = dx > 0 ? .reply : .info
                }
                switch direction {
                case .reply?:
                    guard canReply else { return }
                    dragX = min(max(dx, 0), Self.replyCap)
                    if dragX >= Self.replyTrigger, !armed {
                        armed = true
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    } else if dragX < Self.replyTrigger {
                        armed = false
                    }
                case .info?:
                    actions.infoDrag(min(dx, 0))
                case nil:
                    break
                }
            }
            .onEnded { value in finish(predictedDx: value.predictedEndTranslation.width) }
    }

    private func finish(predictedDx: CGFloat) {
        let was = direction
        direction = nil
        armed = false
        switch was {
        case .reply?:
            let reached = dragX >= Self.replyTrigger
            withAnimation(.spring(duration: 0.25)) { dragX = 0 }
            if reached, canReply { actions.reply() }
        case .info?:
            actions.infoRelease(predictedDx)
        case nil:
            break
        }
    }

    // MARK: Accessibility

    private var spokenText: String {
        var parts: [String] = []
        if outbound { parts.append("You") } else if let name = item.senderName { parts.append(name) }
        if let quote = item.quote { parts.append("replying to \(quote.isMine ? "you" : quote.senderName ?? "a message"): \(quote.text)") }
        parts.append(item.text)
        return parts.joined(separator: ", ")
    }

    private var spokenValue: String {
        var parts = [PresentationFormat.bubbleTime(ms: item.bubbleTimeMs)]
        if let arrived = item.arrivedLabelMs { parts.append("arrived \(PresentationFormat.bubbleTime(ms: arrived))") }
        if outbound, let tick = item.tick { parts.append(TickView.spoken(tick)) }
        return parts.joined(separator: ", ")
    }
}

#Preview("Bubbles") {
    let model = AppModel.preview()
    return ScrollView {
        VStack(spacing: 8) {
            ForEach(model.conversation) { item in
                MessageBubble(item: item, onQuoteTap: { _ in })
                    .frame(maxWidth: .infinity, alignment: item.direction == .outbound ? .trailing : .leading)
            }
        }
        .padding()
    }
}
