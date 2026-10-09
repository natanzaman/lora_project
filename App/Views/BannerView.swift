import MeshKit
import SwiftUI

/// The messages from `AppModel.messages`, above the tabs. Persistent ones have no dismiss button
/// unless they are closable (the location banner).
struct BannerStack: View {
    let model: AppModel
    @State private var expanded = false
    private let collapsedCount = 2

    var body: some View {
        let all = model.messages
        let shown = expanded ? all : Array(all.prefix(collapsedCount))
        if !all.isEmpty {
            VStack(spacing: 6) {
                ForEach(shown) { banner in
                    BannerView(model: model, banner: banner)
                }
                if all.count > collapsedCount {
                    Button(expanded ? "Show fewer messages" : "Show \(all.count - collapsedCount) more messages") {
                        expanded.toggle()
                    }
                    .font(.footnote)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }
}

struct BannerView: View {
    let model: AppModel
    let banner: Banner

    var body: some View {
        if let card = banner.statusCard {
            StatusCardView(card: card, onClose: card.isClosable ? { model.dismissBanner(banner.id) } : nil)
        } else {
            plain
        }
    }

    private var plain: some View {
        WarningCard(systemImage: icon, tint: tint) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top) {
                    if banner.isClosable {
                        CompactExplanationView(explanation: banner.explanation)
                    } else {
                        ExplanationView(explanation: banner.explanation)
                    }
                    if !banner.isPersistent || banner.isClosable {
                        Button {
                            model.dismissBanner(banner.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Dismiss message")
                    }
                }
                if !banner.actions.isEmpty {
                    HStack {
                        ForEach(banner.actions, id: \.self) { action in
                            Button(label(for: action)) {
                                Task { await model.perform(action) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(action == .reconnect && model.setupBusy)
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var icon: String {
        switch banner.kind {
        case .info: "info.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        }
    }

    private var tint: Color {
        switch banner.kind {
        case .info: .blue
        case .warning: .orange
        case .error: .red
        }
    }

    private func label(for action: Banner.Action) -> String {
        switch action {
        case .setUpNode: "Set up this node"
        case .reconnect: "Reconnect"
        case .retryRemoval: "Retry removal"
        case .joinAgain: "Join again"
        }
    }
}

/// Title in the usual headline size, then the detail and advice as short separate lines in a
/// smaller style, without bullets (the location banner, P3-15).
private struct CompactExplanationView: View {
    let explanation: Explanation

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(explanation.title).font(.headline)
            Text(explanation.detail).font(.footnote)
            ForEach(Array(explanation.advice.enumerated()), id: \.offset) { _, line in
                Text(line).font(.footnote)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
