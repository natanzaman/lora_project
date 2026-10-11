import MeshKit
import Observation
import SwiftUI

/// Where the Message info page is, as a fraction: 0 hidden, 1 fully open. A `NavigationStack` push
/// cannot follow a finger, so the Texts tab slides its own two pages (UI spec 6).
@MainActor
@Observable
final class InfoSlideController {
    /// The row whose info is open or being dragged in; nil once the page is gone.
    var item: ConversationItem?
    var progress: CGFloat = 0
    /// The container's width, set by `InfoSlideContainer` as it is measured. The bubbles' drag handlers
    /// read it here: a width captured in a closure goes stale inside a `NavigationStack` root.
    @ObservationIgnored var width: CGFloat = 1

    /// Open when dragged this far, or when the finger was heading past half the width.
    private static let openThreshold: CGFloat = 0.35

    var isOpen: Bool { item != nil && progress >= 1 }

    /// A bubble drag to the left: `dx` is negative.
    func drag(item: ConversationItem, dx: CGFloat) {
        if self.item?.id != item.id { self.item = item }
        progress = min(max(-dx / width, 0), 1)
    }

    /// The finger lifted. `predictedDx` is where the drag would have ended.
    func release(predictedDx: CGFloat) {
        guard item != nil else { return }
        if progress > Self.openThreshold || -predictedDx > width / 2 { settleOpen() } else { close() }
    }

    /// The page opens by itself (context menu, accessibility action).
    func open(_ item: ConversationItem) {
        self.item = item
        progress = 0
        // One turn later, so the page is laid out off screen and then slides in.
        DispatchQueue.main.async { [weak self] in self?.settleOpen() }
    }

    /// A drag right from the page's leading edge: `dx` is positive.
    func dragBack(dx: CGFloat, width: CGFloat) {
        progress = min(max(1 - dx / width, 0), 1)
    }

    func releaseBack(predictedDx: CGFloat, width: CGFloat) {
        if 1 - progress > Self.openThreshold || predictedDx > width / 2 { close() } else { settleOpen() }
    }

    func close() {
        guard item != nil else { return }
        withAnimation(.spring(duration: 0.3), completionCriteria: .logicallyComplete) {
            progress = 0
        } completion: { [weak self] in
            guard let self, self.progress == 0 else { return }
            self.item = nil
        }
    }

    private func settleOpen() {
        withAnimation(.spring(duration: 0.3)) { progress = 1 }
    }
}

/// The conversation and the Message info page side by side: the conversation moves left as the page
/// comes in from the right, both following `controller.progress`.
struct InfoSlideContainer<Conversation: View, Info: View>: View {
    let controller: InfoSlideController
    /// Gets the container's width, which the bubbles need to turn a drag into progress.
    @ViewBuilder let conversation: (CGFloat) -> Conversation
    @ViewBuilder let info: (ConversationItem) -> Info

    @State private var measured: CGFloat = 0
    private var width: CGFloat { max(measured, 1) }

    var body: some View {
        ZStack {
            conversation(width)
                .modifier(SlideOffset(controller: controller, width: width, isInfo: false))
            if let item = controller.item {
                info(item)
                    .overlay(alignment: .leading) { backEdge }
                    .modifier(SlideOffset(controller: controller, width: width, isInfo: true))
            }
        }
        .clipped()
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
            measured = $0
            controller.width = max($0, 1)
        }
    }

    /// A drag right that starts within 24 pt of the leading edge takes the page back out.
    private var backEdge: some View {
        Color.clear
            .frame(width: 24)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 8, coordinateSpace: .global)  // the strip moves with the page
                    .onChanged { controller.dragBack(dx: max(0, $0.translation.width), width: width) }
                    .onEnded { controller.releaseBack(predictedDx: $0.predictedEndTranslation.width, width: width) }
            )
    }
}

/// Reads the progress here, so a drag redraws only the offsets, not the conversation behind them.
private struct SlideOffset: ViewModifier {
    let controller: InfoSlideController
    let width: CGFloat
    let isInfo: Bool

    func body(content: Content) -> some View {
        let progress = controller.progress
        return content
            .offset(x: isInfo ? width - progress * width : -progress * width)
            .accessibilityHidden(isInfo ? progress < 1 : progress >= 1)
            .allowsHitTesting(isInfo ? true : progress < 1)
    }
}
