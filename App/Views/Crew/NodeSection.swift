import MeshKit
import SwiftUI

/// Pairing: the scan list while no node is paired, the link state and Unpair once one is.
struct NodeSection: View {
    let model: AppModel

    var body: some View {
        switch model.link {
        case .notPaired:
            ScanList(model: model, failure: nil)
        case .failed(let explanation) where model.pairedNodeName == nil:
            ScanList(model: model, failure: explanation)
        default:
            PairedNode(model: model)
        }
    }
}

private struct ScanList: View {
    let model: AppModel
    let failure: Explanation?
    @State private var selected: String?
    @State private var pairing = false

    private static func forgetCard(_ failure: Explanation) -> StatusCard {
        var card = StatusCards.card(for: failure, tone: .error, symbol: "xmark.octagon.fill")
        card.buttonTitle = "Forget this attempt"
        return card
    }

    var body: some View {
        Section {
            if let failure {
                // This button acts at once (it only forgets a failed attempt).
                StatusCardView(card: Self.forgetCard(failure), onButton: { Task { await model.unpair() } })
            }
            switch model.scanState {
            case .unavailable(let explanation):
                StatusCardView(card: StatusCards.card(for: explanation, tone: .error, symbol: "xmark.octagon.fill"))
            case .idle:
                Label("Not scanning", systemImage: "antenna.radiowaves.left.and.right")
            case .waitingForBluetooth:
                Label("Waiting for Bluetooth", systemImage: "antenna.radiowaves.left.and.right")
            case .scanning:
                if model.scanList.isEmpty {
                    HStack {
                        ProgressView()
                        Text("Looking for nodes nearby").padding(.leading, 8)
                    }
                }
            }
            ForEach(model.scanList) { listing in
                Button {
                    selected = listing.id
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(listing.name).foregroundStyle(.primary)
                            if listing.isSimulated && !listing.name.localizedCaseInsensitiveContains("simulated") {
                                Text("(simulated)").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        SignalBarsView(bars: listing.signalBars)
                        Image(systemName: selected == listing.id ? "checkmark.circle.fill" : "circle")
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityAddTraits(selected == listing.id ? .isSelected : [])
            }
            Button {
                guard let listing = model.scanList.first(where: { $0.id == selected }) else { return }
                pairing = true
                Task {
                    await model.pair(listing)
                    pairing = false
                }
            } label: {
                Label("Pair", systemImage: "link")
            }
            .disabled(selected == nil || pairing || !model.scanList.contains { $0.id == selected })
        } header: {
            Text("Node")
        } footer: {
            Text("iOS will ask for the node's six-digit Bluetooth PIN; a factory node uses 123456.")
        }
        .onAppear { model.startScan() }
        .onDisappear { model.stopScan() }
    }
}

private struct PairedNode: View {
    let model: AppModel
    @State private var confirmUnpair = false

    /// The link dropped and the app retries by itself; no Bluetooth problem is the cause, and the
    /// error card is not showing (it stands alone, P3-16).
    private var isReconnecting: Bool {
        if case .reconnecting = model.link { return model.bluetoothProblem == nil && model.linkNotice != .unreachable }
        return false
    }

    private var fixGate: (visible: Bool, enabled: Bool, caption: String?) {
        FixGpsGate.evaluate(
            state: model.gps, linkReady: model.link == .ready,
            crewPresent: model.crew != nil && model.crew?.keyLost != true, crewMatch: model.crewMatch, pinSaved: model.pinSaved,
            nodeMarked: model.pairedNodeMarked, busy: model.setupBusy,
            rereading: model.setup == .checking)
    }

    /// The node's GPS under the link row (P3-18), the sharing note once, and Fix GPS while it is off.
    /// Fix GPS only runs Check node; the Apply dialog and its restart wording are the setup section's.
    @ViewBuilder private var gpsRows: some View {
        if let line = model.gps.crewCardLine {
            Label(line, systemImage: model.gps.isWarning ? "exclamationmark.triangle.fill" : "location")
                .font(.subheadline)
                .foregroundStyle(model.gps.isWarning ? Color.orange : Color.secondary)
            if showsSharingNote, let secs = model.nodeBroadcastSecs {
                Text(NodeGpsState.sharingNote(broadcastSecs: secs)).font(.footnote).foregroundStyle(.secondary)
            }
        }
        let gate = fixGate
        if gate.visible {
            VStack(alignment: .leading, spacing: 4) {
                Text(FixGpsGate.buttonHint).font(.footnote).foregroundStyle(.secondary)
                Button {
                    Task { await model.fixGps() }
                } label: {
                    Label("Fix GPS", systemImage: "location.fill")
                }
                .buttonStyle(.bordered)
                .disabled(!gate.enabled)
                if let caption = gate.caption {
                    Text(caption).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var showsSharingNote: Bool {
        switch model.gps {
        case .onNoFix, .onFix: true
        default: false
        }
    }

    var body: some View {
        Section("Node") {
            HStack {
                Image(systemName: model.link.systemImage).accessibilityHidden(true)
                VStack(alignment: .leading) {
                    Text(model.pairedNodeName ?? "Node").font(.headline)
                    if model.bluetoothProblem == nil, !isReconnecting, model.linkNotice != .unreachable {
                        Text(model.link.summary).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            gpsRows
            if isReconnecting {
                // A clear state, not a small caption (P3-15); the error comes only if it stays down.
                HStack(spacing: 10) {
                    ProgressView()
                    Text(LinkLostText.headline).font(.title3.bold())
                }
                .accessibilityElement(children: .combine)
                if model.linkNotice == .none {
                    Text(LinkLostText.detail).font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let problem = model.bluetoothProblem {
                // The phone's radio is the cause: do not talk about the node, USB or the PIN (P3-12).
                StatusCardView(card: StatusCards.bluetoothProblem(problem))
            } else if case .failed(let explanation) = model.link {
                StatusCardView(card: StatusCards.card(for: explanation, tone: .error, symbol: "xmark.octagon.fill"))
            } else if model.linkNotice == .unreachable {
                StatusCardView(card: StatusCards.cantReachNode)
            } else if model.linkNotice == .nodeRestarting || model.setup == .restarting {
                StatusCardView(card: StatusCards.nodeRestarting)
            }
            Button("Unpair", role: .destructive) { confirmUnpair = true }
                .disabled(model.setupBusy)
                .confirmationDialog("Unpair this node?", isPresented: $confirmUnpair, titleVisibility: .visible) {
                    Button("Unpair", role: .destructive) { Task { await model.unpair() } }
                } message: {
                    Text("The crew and its texts stay on the phone. You can pair this or another node again.")
                }
        }
    }
}
