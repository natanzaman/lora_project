import MeshKit
import SwiftUI

/// The Message info page: the bubble again, then when it was sent, who has read it, who has only
/// got it and who is still waited for. Refreshes every 2 s with the conversation.
struct MessageInfoView: View {
    let model: AppModel
    /// The row as it was when the page opened; the live row is looked up by id on every refresh.
    let item: ConversationItem
    let onBack: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            TimelineView(.periodic(from: .now, by: 2)) { context in
                let nowMs = Int64(context.date.timeIntervalSince1970 * 1000)
                let _ = model.conversation
                let current = model.conversation(at: nowMs).first { $0.id == item.id } ?? item
                content(current, info: model.messageInfo(for: current, nowMs: nowMs))
            }
        }
        .background(Color(.systemGroupedBackground))
    }

    private var header: some View {
        ZStack {
            Text("Message info").font(.headline)
            HStack {
                Button(action: onBack) {
                    Image(systemName: "chevron.left").font(.title3.weight(.semibold)).padding(8)
                }
                .accessibilityLabel("Back")
                Spacer()
            }
        }
        // The 24 pt strip at the leading edge belongs to the swipe-back drag (InfoSlideContainer),
        // so the button starts to the right of it, whatever the text size.
        .padding(.leading, 26)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .background(Color(.systemBackground))
    }

    private func content(_ current: ConversationItem, info: MessageInfo?) -> some View {
        List {
            Section {
                MessageBubble(item: current)
                    .frame(maxWidth: .infinity, alignment: current.direction == .outbound ? .trailing : .leading)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
                    .accessibilityElement(children: .combine)
            }
            if let info {
                switch info.direction {
                case .outbound: outboundSections(current, info)
                case .inbound: inboundSection(info)
                }
            } else {
                Section {
                    Text("No details are kept for this text any more.").foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    // MARK: Outbound

    @ViewBuilder private func outboundSections(_ current: ConversationItem, _ info: MessageInfo) -> some View {
        Section("Sent") {
            InfoRow(title: "Queued", value: time(info.queuedAtMs))
            InfoRow(title: "Sent", value: sentText(current, info))
            if let heard = info.heardAtMs { InfoRow(title: "Heard on mesh", value: time(heard)) }
        }
        Section {
            if info.readBy.isEmpty {
                Text("No one yet").foregroundStyle(.secondary)
            }
            ForEach(info.readBy, id: \.node) { row in
                PersonRow(
                    name: row.name, time: row.readAtMs.map(time) ?? Self.notRecorded,
                    subtitle: row.deliveredAtMs.flatMap { $0 == row.readAtMs ? nil : "Delivered \(time($0))" })
            }
        } header: {
            HStack(spacing: 6) { DoubleCheck(color: .accentColor); Text("READ BY") }
        }
        Section {
            if info.deliveredTo.isEmpty {
                Text("No one yet").foregroundStyle(.secondary)
            }
            ForEach(info.deliveredTo, id: \.node) { row in
                PersonRow(name: row.name, time: row.deliveredAtMs.map(time) ?? Self.notRecorded, subtitle: nil)
            }
        } header: {
            HStack(spacing: 6) { DoubleCheck(color: .secondary); Text("DELIVERED TO") }
        }
        if !info.waiting.isEmpty {
            Section {
                ForEach(info.waiting, id: \.node) { row in Text(row.name) }
            } header: {
                HStack(spacing: 6) { Image(systemName: "clock").font(.caption); Text("WAITING FOR") }
            }
        }
        if let delivery = info.delivery {
            Section("Status") {
                Text(delivery.label)
                if let detail = delivery.detail { Text(detail).font(.footnote).foregroundStyle(.secondary) }
                if let retry = delivery.retry { Text(retry).font(.footnote).foregroundStyle(.secondary) }
            }
        }
    }

    /// "Not sent yet" only for a text that is still on its way; a delivered or failed one with no
    /// recorded time was sent before the stage was tracked.
    private func sentText(_ current: ConversationItem, _ info: MessageInfo) -> String {
        if let sent = info.sentAtMs { return time(sent) }
        return current.tick == .pending && info.heardAtMs == nil ? "Not sent yet" : Self.notRecorded
    }

    // MARK: Inbound

    private func inboundSection(_ info: MessageInfo) -> some View {
        Section {
            InfoRow(title: "From", value: info.senderName ?? "Unknown")
            InfoRow(title: "Received", value: time(info.receivedAtMs))
            InfoRow(title: "Sent", value: time(info.sentAtMs), note: "sender's clock")
            InfoRow(title: "Hops", value: info.hopsAway.map(String.init) ?? "unknown")
        }
    }

    private static let notRecorded = "time not recorded"

    private func time(_ ms: Int64?) -> String {
        guard let ms else { return Self.notRecorded }
        return PresentationFormat.infoTime(ms: ms)
    }
}

private struct InfoRow: View {
    let title: String
    let value: String
    var note: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
            Spacer()
            VStack(alignment: .trailing, spacing: 1) {
                Text(value).foregroundStyle(.secondary)
                if let note { Text(note).font(.caption2).foregroundStyle(.secondary) }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct PersonRow: View {
    let name: String
    let time: String
    let subtitle: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(name)
            Spacer()
            VStack(alignment: .trailing, spacing: 1) {
                Text(time).foregroundStyle(.secondary)
                if let subtitle { Text(subtitle).font(.caption2).foregroundStyle(.secondary) }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

#Preview("Info, sent text") {
    let model = AppModel.preview()
    return MessageInfoView(model: model, item: model.conversation[1], onBack: {})
}

#Preview("Info, received text") {
    let model = AppModel.preview()
    return MessageInfoView(model: model, item: model.conversation[2], onBack: {})
}
