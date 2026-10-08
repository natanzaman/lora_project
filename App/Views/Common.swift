import MeshKit
import SwiftUI

/// Shared bits for the screens. Nothing here knows about MeshKit logic: it lays out plain values.

/// An `Explanation` as title, detail and the things to try. Never shows a value of a setting.
struct ExplanationView: View {
    let explanation: Explanation

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(explanation.title).font(.headline)
            Text(explanation.detail).font(.subheadline)
            ForEach(Array(explanation.advice.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\u{2022}").accessibilityHidden(true)
                    Text(line).font(.footnote)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// A card with an icon, so a warning never relies on colour alone.
struct WarningCard<Content: View>: View {
    var systemImage = "exclamationmark.triangle.fill"
    var tint: Color = .orange
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            content
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(tint.opacity(0.6), lineWidth: 1))
    }
}

/// 0 to 4 bars; 0 means the strength is unknown.
struct SignalBarsView: View {
    let bars: Int

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(1...4, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1)
                    .fill(i <= bars ? Color.primary : Color.secondary.opacity(0.3))
                    .frame(width: 4, height: CGFloat(4 + i * 3))
            }
        }
        .accessibilityElement()
        .accessibilityLabel(bars > 0 ? "Signal \(bars) of 4" : "Signal unknown")
    }
}

extension LinkState {
    var summary: String {
        switch self {
        case .notPaired: "Not paired"
        case .connecting: "Connecting"
        case .handshaking: "Reading the node's settings"
        case .ready: "Connected"
        case .reconnecting(let attempt): "Connection lost, reconnecting (attempt \(attempt))"
        case .failed: "Could not connect"
        }
    }

    var systemImage: String {
        switch self {
        case .notPaired: "antenna.radiowaves.left.and.right.slash"
        case .connecting, .handshaking: "arrow.triangle.2.circlepath"
        case .ready: "checkmark.circle.fill"
        case .reconnecting: "exclamationmark.arrow.triangle.2.circlepath"
        case .failed: "xmark.octagon.fill"
        }
    }
}

/// Calls `model.refresh()` every few seconds while a screen that shows ages is on screen.
struct RefreshWhileVisible: ViewModifier {
    let model: AppModel
    var seconds: Double = 5

    func body(content: Content) -> some View {
        content.task {
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            }
        }
    }
}

extension View {
    func refreshesAges(_ model: AppModel) -> some View { modifier(RefreshWhileVisible(model: model)) }
}
