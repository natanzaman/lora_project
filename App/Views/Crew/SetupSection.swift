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
    /// The ids the Apply dialog is open for (nil: closed).
    @State private var applyIds: [String]?
    @State private var showGeneratedNotice = false
    @State private var noticeTask: Task<Void, Never>?
    @State private var isShown = false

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
                setupRows
            }
        } header: {
            Text("Set up this node")
        } footer: {
            Text("Setup changes only the crew's radio settings on the node. Values are never shown, only which settings differ.")
        }
        // On the section, not the Apply button: the GPS-only case has no button, and Fix GPS opens it too.
        .confirmationDialog(
            "Apply \(applyIds?.count ?? 0) setting\(applyIds?.count == 1 ? "" : "s") to the node?", isPresented: dialogOpen, titleVisibility: .visible, presenting: applyIds
        ) { ids in
            Button("Apply and restart the node") { Task { await model.applyNode(confirming: ids) } }
        } message: { _ in
            Text("The node saves the change and restarts, which takes about a minute. Keep the phone close.")
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active { hidePIN() } }
        .onDisappear { hidePIN(); clearGeneratedNotice() }
        .onChange(of: model.setup) { _, state in
            if state != .notStarted { clearGeneratedNotice() }
            // A link drop or a new check must not leave a dialog for ids that are gone.
            if let open = applyIds, case .differences(let now) = state, now == open {} else { applyIds = nil }
        }
        .onChange(of: model.fixGpsApplyIds) { _, _ in presentFixGpsApply() }
        .onAppear { isShown = true; presentFixGpsApply() }
        .onDisappear { isShown = false }
    }

    /// Fix GPS's check found the GPS mode among the differences (P3-18): show the same Apply dialog once.
    /// The request is cleared at once, so it cannot fire later. The row is built lazily, so the dialog
    /// waits a moment after the scroll; it is dropped if this tab is gone by then. The user still
    /// confirms; Cancel leaves the differences.
    private func presentFixGpsApply() {
        guard let ids = model.fixGpsApplyIds else { return }
        var current: [String]?
        if case .differences(let now) = model.setup { current = now }
        model.fixGpsApplyIds = nil
        guard FixGpsRequest.shouldPresent(requested: ids, currentDifferences: current) else { return }
        Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard isShown, case .differences(let now) = model.setup, now == ids else { return }
            applyIds = ids
        }
    }

    private func clearGeneratedNotice() {
        noticeTask?.cancel()
        noticeTask = nil
        showGeneratedNotice = false
    }

    /// Memory only; never contains the PIN.
    private func showNotice() {
        noticeTask?.cancel()
        showGeneratedNotice = true
        noticeTask = Task {
            try? await Task.sleep(nanoseconds: GeneratedPinNotice.seconds * 1_000_000_000)
            if !Task.isCancelled { showGeneratedNotice = false }
        }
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
                    clearGeneratedNotice()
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
                        if pinProblem == nil { showNotice() } else { clearGeneratedNotice() }
                    }
                }
            }
            .buttonStyle(.bordered)
            if showGeneratedNotice {
                Text(GeneratedPinNotice.text).font(.footnote).foregroundStyle(.secondary)
            }
            if let pinProblem {
                StatusCardView(card: StatusCards.card(for: pinProblem, tone: .error, symbol: "xmark.octagon.fill"))
            }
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
        guard model.crewMatch == true else { return false }
        if case .differences(let ids) = model.setup, FixGpsRequest.isGpsOnly(ids) { return true }
        return model.setup == .done || model.setup == .differences([])
    }

    /// The restart warning below contradicts a "set up for your crew" row.
    private var setupNeedsRestart: Bool {
        if case .needsRestart = model.setup { return true }
        return false
    }

    /// A check just found differences: the match row would contradict the result.
    private var setupFoundDifferences: Bool {
        if case .differences(let ids) = model.setup { return !ids.isEmpty && !FixGpsRequest.isGpsOnly(ids) }
        return false
    }

    private var dialogOpen: Binding<Bool> {
        Binding(get: { applyIds != nil }, set: { if !$0 { applyIds = nil } })
    }

    @ViewBuilder private var matchRow: some View {
        // A node mark contradicts "set up for your crew" (the red card above says it may hold an unsaved change).
        if let match = model.crewMatch, MatchRow.isVisible(
            crewMatch: model.crewMatch, setupSaysMatch: setupRowSaysMatch, needsRestart: setupNeedsRestart,
            marked: model.pairedNodeMarked, differencesListed: setupFoundDifferences,
            generatedPinNotApplied: model.generatedPinNotApplied) {
            Label(
                match ? "This node is set up for your crew" : "This node is not set up for your crew",
                systemImage: match ? "checkmark.circle" : "exclamationmark.circle")
                .font(.subheadline)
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
            } else if FixGpsRequest.isGpsOnly(ids) {
                // N49: a button toggle on the node; Apply would turn the GPS on and restart the node.
                Label("The node matches the crew setup.", systemImage: "checkmark.circle")
                Text("Its GPS is off. \(FixGpsGate.buttonHint) Fix GPS on the Node card turns it on from the phone; the node restarts.")
                    .font(.footnote)
                checkButton
            } else {
                if let card = StatusCards.savedPinDiffers(differences: ids) { StatusCardView(card: card) }
                Text("\(ids.count) setting\(ids.count == 1 ? "" : "s") differ:").font(.subheadline.bold())
                ForEach(ids, id: \.self) { id in
                    Text(id).font(.callout.monospaced())
                }
                Text("Values are not shown here. Apply writes the crew's values to these settings only.")
                    .font(.footnote)
                Button("Apply\u{2026}") { applyIds = ids }
                    .buttonStyle(.borderedProminent)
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
            StatusCardView(card: StatusCards.card(for: explanation, tone: .error, symbol: "xmark.octagon.fill"))
            Button("Try again") { model.resetSetup() }
        case .needsRestart:
            // The unsaved-change card at the top of the tab carries the Restart button.
            Button("Cancel") { model.resetSetup() }
        }
        if let note = model.setupNote, model.setup != .restarting {
            Text(note).font(.footnote)
        }
    }

    private var gate: (enabled: Bool, caption: SetupCheckGate.Caption?) {
        SetupCheckGate.evaluate(marked: model.pairedNodeMarked, busy: busy, pinSaved: model.pinSaved)
    }

    private var checkButton: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                clearGeneratedNotice()
                Task { await model.checkNode() }
            } label: {
                Label("Check node", systemImage: "checklist")
            }
            .buttonStyle(.bordered)
            .disabled(!gate.enabled)
            // Say why it is greyed (P3-15): one line only.
            if let caption = gate.caption {
                Text(caption.text).font(.footnote).foregroundStyle(.secondary)
            }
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
