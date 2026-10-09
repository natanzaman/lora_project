import MeshKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// "Show invite": the invite link is a secret, so it is hidden until the user asks. It shows while
/// the "Hold to show" button is held, or for 30 s after a tap, and hides when the app goes
/// inactive or the screen goes away. The text lives only in this view's state while shown.
struct InviteReveal: View {
    let model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var invite: String?
    @State private var sticky = false
    @State private var holding = false
    @State private var unavailable = false
    @State private var copied = false
    /// The text the open share sheet carries; nil when no sheet is open. Never logged.
    @State private var shareText: String?
    @State private var hideWhenShareEnds = false
    @State private var task: Task<Void, Never>?

    private let autoHideSeconds: UInt64 = 30

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let invite {
                QRCodeImage(text: invite)
                    .frame(maxWidth: 260)
                    .frame(maxWidth: .infinity)
                Text(invite)
                    .font(.caption.monospaced())
                    .privacySensitive()
                HStack {
                    Button(copied ? "Copied" : "Copy link") { copy(invite) }
                        .buttonStyle(.bordered)
                    // `ShareLink` highlighted but never opened a sheet on the phone (P3-15), so the
                    // activity sheet is presented through UIKit. UNVERIFIED on a device.
                    Button { shareText = invite } label: { Label("Share", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.bordered)
                }
                Text(InvitePasteboardPolicy.footnote)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text("Hides by itself after 30 seconds.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if unavailable {
                Text("The invite is not available on this phone. Join the crew again.")
                    .font(.footnote)
            }
            HStack {
                Button(sticky && invite != nil ? "Hide invite" : "Show invite") {
                    if sticky && invite != nil { hide() } else { reveal(sticky: true) }
                }
                .buttonStyle(.bordered)
                Label("Hold to show", systemImage: "hand.tap")
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.accentColor.opacity(0.15), in: Capsule())
                    .onLongPressGesture(minimumDuration: 60, maximumDistance: 80, perform: {}, onPressingChanged: { pressing in
                        if pressing {
                            holding = true
                            if !sticky { reveal(sticky: false) }
                        } else {
                            holding = false
                            if !sticky { hide() }
                        }
                    })
                    .accessibilityLabel("Hold to show the invite")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { reveal(sticky: true) }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // AirDrop and other targets can make the scene inactive while the sheet is open.
            if InviteHidePolicy.shouldHide(
                isActive: phase == .active, isBackground: phase == .background, sharing: shareText != nil)
            { hide() }
        }
        .sheet(isPresented: Binding(get: { shareText != nil }, set: { if !$0 { shareText = nil } }), onDismiss: {
            if hideWhenShareEnds || InviteHidePolicy.shouldHideAfterShare(isActive: scenePhase == .active) { hide() }
        }) {
            if let text = shareText {
                ActivitySheet(items: [text]) { shareText = nil }
                    .presentationDetents([.medium, .large])
                    .ignoresSafeArea()
            }
        }
        .onDisappear { hide() }
    }

    private func reveal(sticky wantsSticky: Bool) {
        task?.cancel()
        if wantsSticky { sticky = true }
        task = Task {
            let text = await model.revealInvite()
            guard !Task.isCancelled, wantsSticky || holding else { return }
            invite = text
            unavailable = text == nil
            if wantsSticky {
                try? await Task.sleep(nanoseconds: autoHideSeconds * 1_000_000_000)
                guard !Task.isCancelled else { return }
                // The sheet closing the invite under the user would lose the share; hide after it.
                if shareText == nil { hide() } else { hideWhenShareEnds = true }
            }
        }
    }

    /// Local-only and expiring (P3-10): no Universal Clipboard, gone after a minute. The link is
    /// handed to the pasteboard and nowhere else; it is never logged.
    private func copy(_ text: String) {
        let policy = InvitePasteboardPolicy(now: Date())
        UIPasteboard.general.setItems(
            [[UTType.plainText.identifier: text]],
            options: [.localOnly: policy.localOnly, .expirationDate: policy.expirationDate])
        copied = true
    }

    private func hide() {
        copied = false
        task?.cancel()
        task = nil
        invite = nil
        shareText = nil
        hideWhenShareEnds = false
        sticky = false
        holding = false
        unavailable = false
    }
}

/// `UIActivityViewController` for a string. `onFinish` runs when the sheet is done (shared or
/// cancelled), so the caller can close it.
private struct ActivitySheet: UIViewControllerRepresentable {
    let items: [Any]
    let onFinish: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in onFinish() }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
