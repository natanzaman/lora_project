import MeshKit
import SwiftUI

/// The reply being composed, above the text field: whose text, the text, and a button to drop it.
struct ReplyPreviewBar: View {
    let item: ConversationItem
    let onCancel: () -> Void

    private var name: String { item.direction == .outbound ? "You" : (item.senderName ?? "Crew member") }

    var body: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 2).fill(Color.accentColor).frame(width: 4)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.caption.bold()).foregroundStyle(Color.accentColor)
                Text(item.text).font(.caption).lineLimit(2).truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Replying to \(name): \(item.text)")
            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .accessibilityLabel("Cancel reply")
        }
        .padding(8)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }
}

#Preview("Reply bar") {
    ReplyPreviewBar(
        item: ConversationItem(
            direction: .inbound, node: 1, senderName: "Ari", msgId: 1,
            text: "Meet at the red flag? Bring water and a warm layer, it gets cold after sunset.", sentAtMs: 0),
        onCancel: {}
    )
    .padding()
}
