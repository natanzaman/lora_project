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

    var body: some View {
        Section {
            if let failure {
                WarningCard(systemImage: "xmark.octagon.fill", tint: .red) {
                    VStack(alignment: .leading, spacing: 8) {
                        ExplanationView(explanation: failure)
                        Button("Forget this attempt") { Task { await model.unpair() } }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
            }
            switch model.scanState {
            case .unavailable(let explanation):
                ExplanationView(explanation: explanation)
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

    var body: some View {
        Section("Node") {
            HStack {
                Image(systemName: model.link.systemImage).accessibilityHidden(true)
                VStack(alignment: .leading) {
                    Text(model.pairedNodeName ?? "Node").font(.headline)
                    if model.bluetoothProblem == nil {
                        Text(model.link.summary).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            if let problem = model.bluetoothProblem {
                // The phone's radio is the cause: do not talk about the node, USB or the PIN (P3-12).
                ExplanationView(explanation: problem)
            } else if case .failed(let explanation) = model.link {
                ExplanationView(explanation: explanation)
            } else if let problem = model.linkProblem {
                ExplanationView(explanation: problem)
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
