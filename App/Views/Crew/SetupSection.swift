import MeshKit
import SwiftUI

/// "Set up this node": the Bluetooth PIN, then check (read-only), then apply what differs. Only
/// setting ids are shown, never values.
struct SetupSection: View {
    let model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var pinInput = ""
    @State private var pinProblem: Explanation?
    @State private var shownPIN: String?
    @State private var hideTask: Task<Void, Never>?
    @State private var confirmApply = false
    @State private var confirmRestart = false

    private let pinShownSeconds: UInt64 = 10

    private var busy: Bool {
        switch model.setup {
        case .checking, .applying, .restarting: true
        default: false
        }
    }

    var body: some View {
        Section {
            if model.crew == nil || model.crew?.keyLost == true {
                Text("Create or join a crew first.").foregroundStyle(.secondary)
            } else if model.link != .ready && !busy {
                Text("Connect to a node first. This needs a working link.").foregroundStyle(.secondary)
            } else {
                pinRows
                matchRow
                restartAtOnce
                setupRows
            }
        } header: {
            Text("Set up this node")
        } footer: {
            Text("Setup changes only the crew's radio settings on the node. Values are never shown, only which settings differ.")
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active { hidePIN() } }
        .onDisappear { hidePIN() }
    }

    // MARK: PIN

    @ViewBuilder private var pinRows: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Node Bluetooth PIN").font(.subheadline.bold())
            SecureField("Six-digit PIN", text: $pinInput)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .onChange(of: pinInput) { _, value in
                    let digits = String(value.filter(\.isNumber).prefix(6))
                    if digits != value { pinInput = digits }
                }
            HStack {
                Button("Save PIN") {
                    let digits = pinInput
                    Task {
                        pinProblem = await model.savePIN(digits)
                        if pinProblem == nil { pinInput = "" }
                    }
                }
                .disabled(pinInput.count != 6)
                Button("Generate") {
                    Task {
                        pinProblem = await model.generatePIN()
                        pinInput = ""
                    }
                }
            }
            .buttonStyle(.bordered)
            if let pinProblem { ExplanationView(explanation: pinProblem) }
            if model.pinSaved {
                Label("A PIN is saved on this phone", systemImage: "checkmark.seal")
                    .font(.footnote)
                if let shownPIN {
                    Text(shownPIN)
                        .font(.title3.monospaced())
                        .privacySensitive()
                        .accessibilityLabel("PIN \(shownPIN.map(String.init).joined(separator: " "))")
                    Button("Hide PIN") { hidePIN() }.buttonStyle(.bordered)
                } else {
                    Button("Show PIN") { revealPIN() }.buttonStyle(.bordered)
                }
            } else {
                Text("Save or generate a PIN before checking the node. The node is set to this PIN when you apply.")
                    .font(.footnote)
            }
        }
    }

    private func revealPIN() {
        hideTask?.cancel()
        hideTask = Task {
            let pin = await model.revealPIN()
            guard !Task.isCancelled else { return }
            shownPIN = pin
            try? await Task.sleep(nanoseconds: pinShownSeconds * 1_000_000_000)
            if !Task.isCancelled { hidePIN() }
        }
    }

    private func hidePIN() {
        hideTask?.cancel()
        hideTask = nil
        shownPIN = nil
    }

    // MARK: Check and apply

    /// The setup state below already says the node matches ("Done.", "already matches"): the match
    /// row would repeat it.
    private var setupRowSaysMatch: Bool {
        model.crewMatch == true && (model.setup == .done || model.setup == .differences([]))
    }

    /// The restart warning below contradicts a "set up for your crew" row.
    private var setupNeedsRestart: Bool {
        if case .needsRestart = model.setup { return true }
        return false
    }

    @ViewBuilder private var matchRow: some View {
        // A node mark contradicts "set up for your crew" (the red card above says it may hold an unsaved change).
        if let match = model.crewMatch, !setupRowSaysMatch, !setupNeedsRestart, !model.pairedNodeMarked {
            Label(
                match ? "This node is set up for your crew" : "This node is not set up for your crew",
                systemImage: match ? "checkmark.circle" : "exclamationmark.circle")
                .font(.subheadline)
        }
    }

    /// A node mark exists: the restart button shows at once, without "Check node" first. The check's
    /// own `.needsRestart` card and a shown list of differences (whose Apply also starts with the
    /// discard reboot) already have their own buttons.
    private var restartAtOnceShown: Bool {
        guard model.pairedNodeMarked, !busy else { return false }
        switch model.setup {
        case .needsRestart: return false
        case .differences(let ids): return ids.isEmpty
        default: return true
        }
    }

    @ViewBuilder private var restartAtOnce: some View {
        if restartAtOnceShown {
            restartButton
            if !model.pinSaved { pinFirstCaption }
        }
    }

    private var pinFirstCaption: some View {
        Text("Save the node's Bluetooth PIN first.").font(.footnote).foregroundStyle(.secondary)
    }

    private var restartButton: some View {
        Button("Restart the node and set it up") { confirmRestart = true }
            .buttonStyle(.borderedProminent)
            .disabled(!model.pinSaved)
            .confirmationDialog(
                "Restart \(model.pairedNodeName ?? "the node") and set it up?",
                isPresented: $confirmRestart, titleVisibility: .visible
            ) {
                Button("Restart and set up") { Task { await model.applyUnconfirmedNode() } }
            } message: {
                Text("The node restarts, which takes about a minute. Keep the phone close.")
            }
    }

    @ViewBuilder private var setupRows: some View {
        switch model.setup {
        case .notStarted:
            checkButton
        case .checking:
            progress("Checking the node. Nothing is changed yet.")
        case .differences(let ids):
            if ids.isEmpty {
                Label("The node already matches the crew setup.", systemImage: "checkmark.circle")
                checkButton
            } else {
                Text("\(ids.count) setting\(ids.count == 1 ? "" : "s") differ:").font(.subheadline.bold())
                ForEach(ids, id: \.self) { id in
                    Text(id).font(.callout.monospaced())
                }
                Text("Values are not shown here. Apply writes the crew's values to these settings only.")
                    .font(.footnote)
                Button("Apply\u{2026}") { confirmApply = true }
                    .buttonStyle(.borderedProminent)
                    .confirmationDialog(
                        "Apply \(ids.count) setting\(ids.count == 1 ? "" : "s") to the node?",
                        isPresented: $confirmApply, titleVisibility: .visible
                    ) {
                        Button("Apply and restart the node") { Task { await model.applyNode(confirming: ids) } }
                    } message: {
                        Text("The node saves the change and restarts, which takes about a minute. Keep the phone close.")
                    }
                Button("Cancel") { model.resetSetup() }
            }
        case .applying:
            progress("Saving to the node. Keep the phone close.")
        case .restarting:
            progress(model.setupNote ?? SetupText.restarting)
        case .done:
            Label("Done. The node is set up for your crew.", systemImage: "checkmark.circle.fill")
            Button("Check again") { model.resetSetup() }
        case .failed(let explanation):
            ExplanationView(explanation: explanation)
            Button("Try again") { model.resetSetup() }
        case .needsRestart(let explanation):
            ExplanationView(explanation: explanation)
            Text("\(model.pairedNodeName ?? "This node") may hold an unsaved change. Setting it up restarts it first.")
                .font(.footnote)
            restartButton
            if !model.pinSaved { pinFirstCaption }
            Button("Cancel") { model.resetSetup() }
        }
        if let note = model.setupNote, model.setup != .restarting {
            Text(note).font(.footnote)
        }
    }

    private var checkButton: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                Task { await model.checkNode() }
            } label: {
                Label("Check node", systemImage: "checklist")
            }
            .disabled(!model.pinSaved)
            // Say why it is greyed (P3-15).
            if !model.pinSaved { pinFirstCaption }
        }
    }

    private func progress(_ text: String) -> some View {
        HStack(alignment: .top) {
            ProgressView()
            Text(text).padding(.leading, 8)
        }
        .accessibilityElement(children: .combine)
    }
}
