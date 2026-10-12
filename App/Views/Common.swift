import MeshKit
import SwiftUI
import UIKit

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

/// An expandable one-liner status card (P3-16). Collapsed: a top row (empty, icon, "Tap for
/// details"), the title, an optional full-width button. A tap anywhere but the button shows the
/// bullets below the button; another tap hides them. A card is closable only when its owner gives
/// `onClose`. The Restart button never acts alone: the owner's `onButton` opens a confirmation.
/// Other buttons ("Forget this attempt") act at once. Expansion is in memory only.
struct StatusCardView: View {
    let card: StatusCard
    var buttonDisabled = false
    var onButton: (() -> Void)?
    var onClose: (() -> Void)?
    @State private var expansion: CardExpansion
    @Environment(\.dynamicTypeSize) private var typeSize

    init(card: StatusCard, buttonDisabled: Bool = false, startExpanded: Bool = false,
         onButton: (() -> Void)? = nil, onClose: (() -> Void)? = nil) {
        self.onClose = onClose
        self.card = card
        self.buttonDisabled = buttonDisabled
        self.onButton = onButton
        _expansion = State(initialValue: CardExpansion(isExpanded: startExpanded))
    }

    @Environment(\.colorScheme) private var scheme

    private var isNote: Bool { card.tone == .note }
    private var palette: CardPalette { CardPalette(dark: scheme == .dark, orange: card.tone == .warning) }
    private var tint: Color { isNote ? .secondary : palette.accent }

    var body: some View {
        CollapsibleLayout(progress: expansion.isExpanded ? 1 : 0) {
            VStack(spacing: 0) {
                VStack(spacing: 6) {
                    topRow
                    Text(card.title)
                        .font(.headline)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(headerLabel)
                .accessibilityHint("Shows or hides details")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { toggle() }
                if let title = card.buttonTitle {
                    Button { onButton?() } label: {
                        Text(title).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(isNote ? .accentColor : CardPalette.button)
                    .disabled(buttonDisabled)
                    .padding(.top, 8)
                }
            }
            details
                .opacity(expansion.isExpanded ? 1 : 0)
                .accessibilityHidden(true)
        }
        .clipped()
        .animation(.easeInOut(duration: 0.32), value: expansion.isExpanded)
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(isNote ? Color.secondary.opacity(0.12) : palette.background, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(isNote ? Color.secondary.opacity(0.5) : palette.accent, lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .onTapGesture { toggle() }
    }

    /// The divider and bullets, always in the tree at their natural height; the layout reveals them
    /// by `progress` and the container clips. The 8 pt gap above is inside, so a collapsed card has no stray space.
    private var details: some View {
        VStack(spacing: 8) {
            Rectangle().fill(isNote ? Color.secondary.opacity(0.3) : palette.divider).frame(height: 1)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(card.bullets.enumerated()), id: \.offset) { _, line in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\u{2022}")
                        if card.singleLineBullets && !typeSize.isAccessibilitySize {
                            Text(line).font(.footnote).lineLimit(1).minimumScaleFactor(0.8)
                        } else {
                            Text(line).font(.footnote).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .foregroundStyle(isNote ? Color.primary : palette.bulletText)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, 8)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var topRow: some View {
        let icon = Image(systemName: card.symbol).foregroundStyle(tint).accessibilityHidden(true)
        let hint = Text(expansion.hint)
            .font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
            .fixedSize(horizontal: false, vertical: true)
            .contentTransition(.identity)
            .transaction { $0.animation = nil }
        if typeSize.isAccessibilitySize {
            // Large text: the hint wraps under the icon instead of squeezing the row.
            VStack(spacing: 2) {
                if card.isClosable { closeCell.frame(maxWidth: .infinity, alignment: .leading) }
                icon
                hint
            }.frame(maxWidth: .infinity)
        } else {
            HStack(alignment: .top, spacing: 0) {
                closeCell
                icon
                hint.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    /// The top row's left cell: the close button, or nothing.
    @ViewBuilder private var closeCell: some View {
        if card.isClosable, let onClose {
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
        }
    }

    private var headerLabel: String {
        expansion.isExpanded ? ([card.title] + card.bullets).joined(separator: ". ") : card.title
    }

    private func toggle() { expansion.toggle() }
}

/// Two subviews: the header and the details. Its height is the header plus `progress` (0 collapsed,
/// 1 expanded) times the details' natural height. The details sit below the header; the owner clips.
private struct CollapsibleLayout: Layout {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return .zero }
        let width = ProposedViewSize(width: proposal.width, height: nil)
        let header = subviews[0].sizeThatFits(width)
        let details = subviews[1].sizeThatFits(width)
        return CGSize(
            width: proposal.width ?? max(header.width, details.width),
            height: header.height + max(0, min(1, progress)) * details.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let width = ProposedViewSize(width: bounds.width, height: nil)
        let header = subviews[0].sizeThatFits(width)
        subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: width)
        subviews[1].place(
            at: CGPoint(x: bounds.minX, y: bounds.minY + header.height), anchor: .topLeading, proposal: width)
    }
}

/// Colors of the red (error) and orange (warning) cards, in one place. System colors adapt to the
/// mode by themselves; only the bullet text switches by hand. The button is system blue.
private struct CardPalette {
    let dark: Bool
    let orange: Bool

    static let button = Color.blue
    private var base: Color { orange ? .orange : .red }
    var background: Color { base.opacity(0.13) }
    var accent: Color { base }
    var divider: Color { base.opacity(0.30) }
    var bulletText: Color {
        switch (orange, dark) {
        case (false, true): Self.rgb(242, 212, 210)  // #f2d4d2
        case (false, false): Self.rgb(90, 42, 38)  // #5a2a26
        case (true, true): Self.rgb(255, 227, 194)  // #ffe3c2
        case (true, false): Self.rgb(90, 58, 18)  // #5a3a12
        }
    }

    private static func rgb(_ r: Double, _ g: Double, _ b: Double) -> Color {
        Color(.sRGB, red: r / 255, green: g / 255, blue: b / 255, opacity: 1)
    }
}

#Preview("Status cards, light") { StatusCardPreviewList(expanded: false).preferredColorScheme(.light) }
#Preview("Status cards, expanded") { StatusCardPreviewList(expanded: true).preferredColorScheme(.light) }
#Preview("Status cards, dark") { StatusCardPreviewList(expanded: true).preferredColorScheme(.dark) }
#Preview("Status cards, large text") {
    StatusCardPreviewList(expanded: false).environment(\.dynamicTypeSize, .accessibility3)
}

private struct StatusCardPreviewList: View {
    let expanded: Bool

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                StatusCardView(card: StatusCards.thisNodeUnsaved, startExpanded: expanded, onButton: {})
                StatusCardView(card: StatusCards.cantReachNode, startExpanded: expanded)
                StatusCardView(card: StatusCards.nodeRestarting, startExpanded: expanded)
                StatusCardView(
                    card: StatusCards.bluetoothProblem(FailureExplainer.bluetoothProblem(.poweredOff)!, isClosable: true),
                    startExpanded: expanded, onClose: {})
                StatusCardView(
                    card: StatusCards.savedPinDiffers(differences: [StatusCards.pinSettingId])!, startExpanded: expanded)
            }
            .padding()
        }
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
        case .reconnecting: "Reconnecting..."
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

/// `UIActivityViewController` for a string. `onFinish` runs when the sheet is done (shared or
/// cancelled), so the caller can close it.
struct ActivitySheet: UIViewControllerRepresentable {
    let items: [Any]
    let onFinish: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in onFinish() }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
