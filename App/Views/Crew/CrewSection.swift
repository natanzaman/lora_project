import MeshKit
import SwiftUI

/// Cards of the Crew section that have no MeshKit builder (App wording only).
enum CrewCards {
    static let keyLost = StatusCard(
        title: "Crew key lost",
        bullets: ["This phone no longer has the invite. Join again with the invite link or QR code."],
        symbol: "key.slash", tone: .error)
}

/// Create, join (QR or pasted link), show the invite, leave. The pasted link goes into a secure
/// field, is cleared the moment it is submitted and is never shown or logged.
struct CrewSection: View {
    let model: AppModel
    @State private var name = ""
    @State private var pastedLink = ""
    @State private var showScanner = false
    @State private var scannerNote: String?
    @State private var busy = false
    @State private var failure: Explanation?
    @State private var pending: Pending?
    @State private var unfinished = 0
    @State private var confirmDrop = false
    @State private var confirmLeave = false

    /// What waits for the "drop unfinished texts" answer. Its description hides the link.
    private enum Pending: CustomStringConvertible {
        case create(String)
        case join(String)
        var description: String { "pending crew action" }
    }

    private var needsJoin: Bool { model.crew == nil || model.crew?.keyLost == true }

    var body: some View {
        Section {
            if let crew = model.crew {
                VStack(alignment: .leading, spacing: 2) {
                    Text(crew.name).font(.headline)
                    Text("Key id \(crew.keyIdHex)").font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                if crew.keyLost {
                    StatusCardView(card: CrewCards.keyLost)
                } else {
                    InviteReveal(model: model)
                }
                readReceiptsToggle
            }
            if let failure {
                StatusCardView(card: StatusCards.card(for: failure, tone: .error, symbol: "xmark.octagon.fill"))
            }
            if needsJoin { createAndJoin }
            if model.crew != nil {
                Button("Leave crew", role: .destructive) { confirmLeave = true }
                    .disabled(model.setupBusy)
            }
        } header: {
            Text("Crew")
        } footer: {
            if model.crew == nil {
                Text("A crew shares one secret key. Create one and invite friends, or join with an invite.")
            }
        }
        .confirmationDialog(
            "Drop \(unfinished) unfinished text\(unfinished == 1 ? "" : "s")?", isPresented: $confirmDrop,
            titleVisibility: .visible
        ) {
            Button("Drop them and continue", role: .destructive) {
                if let pending { Task { await run(pending, confirmed: true) } }
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: {
            Text("Texts for the current crew are not delivered yet. Changing crew deletes them from this phone.")
        }
        .confirmationDialog("Leave this crew?", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("Leave crew", role: .destructive) { Task { await model.leaveCrew() } }
        } message: {
            Text("This removes the invite and the crew's texts from this phone. The saved Bluetooth PIN stays on the phone, and the node keeps its PIN.")
        }
        .sheet(isPresented: $showScanner) {
            ScannerSheet(note: scannerNote) { code in
                showScanner = false
                Task { await run(.join(code), confirmed: false) }
            } onUnavailable: { reason in
                scannerNote = reason
            } onCancel: {
                showScanner = false
            }
        }
    }

    /// Client-only choice (decisions P3-17): off sends no read entries; texts still show read here.
    private var readReceiptsToggle: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Read receipts", isOn: Binding(
                get: { model.sendReadReceipts }, set: { model.setSendReadReceipts($0) }))
            Text("Crew members can see when you read a text.").font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var createAndJoin: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Create a crew").font(.subheadline.bold())
            TextField("Crew name", text: $name)
                .textInputAutocapitalization(.words)
            Button {
                let crewName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                Task { await run(.create(crewName), confirmed: false) }
            } label: {
                Label("Create crew", systemImage: "plus.circle")
            }
            .disabled(busy || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        VStack(alignment: .leading, spacing: 8) {
            Text("Join with an invite").font(.subheadline.bold())
            Button {
                scannerNote = nil
                showScanner = true
            } label: {
                Label("Scan invite QR code", systemImage: "qrcode.viewfinder")
            }
            .disabled(busy)
            SecureField("Paste invite link", text: $pastedLink)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button {
                let link = pastedLink
                pastedLink = ""
                Task { await run(.join(link), confirmed: false) }
            } label: {
                Label("Join crew", systemImage: "person.badge.plus")
            }
            .disabled(busy || pastedLink.isEmpty)
        }
    }

    private func run(_ action: Pending, confirmed: Bool) async {
        busy = true
        defer { busy = false }
        let result: CrewActionResult
        switch action {
        case .create(let crewName): result = await model.createCrew(name: crewName, confirmLeaving: confirmed)
        case .join(let link): result = await model.joinCrew(link: link, confirmLeaving: confirmed)
        }
        switch result {
        case .done:
            failure = nil
            pending = nil
            name = ""
            model.joinRequested = false
        case .needsConfirmation(let count):
            pending = action
            unfinished = count
            confirmDrop = true
        case .failed(let explanation):
            failure = explanation
            pending = nil
        }
    }
}

private struct ScannerSheet: View {
    let note: String?
    let onCode: (String) -> Void
    let onUnavailable: (String) -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            ZStack {
                QRScannerView(onCode: onCode, onUnavailable: onUnavailable)
                    .ignoresSafeArea()
                    .accessibilityLabel("Camera view for scanning the crew invite QR code")
                if let note {
                    Text(note)
                        .padding()
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                        .padding()
                }
            }
            .navigationTitle("Scan invite")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onCancel) }
            }
        }
    }
}
