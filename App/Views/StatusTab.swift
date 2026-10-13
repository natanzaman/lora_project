import MeshKit
import SwiftUI

/// Link, node readings, airtime, what is stored where, SOS and (simulated runs only) the debug panel.
struct StatusTab: View {
    let model: AppModel
    @State private var showSOS = false

    var body: some View {
        NavigationStack {
            List {
                if let status = model.status {
                    Section("Node") { rows(status) }
                } else {
                    Section("Node") { Text("No status yet.").foregroundStyle(.secondary) }
                }
                if model.airtime.isRaised, let line = model.airtime.line {
                    Section {
                        WarningCard(systemImage: "waveform.badge.exclamationmark") {
                            Text(line).font(.subheadline)
                        }
                    }
                }
                Section("Crew") {
                    if let crew = model.crew {
                        row("Crew", crew.name)
                        row("Key id", crew.keyIdHex, monospaced: true)
                    } else {
                        Text("No crew yet.").foregroundStyle(.secondary)
                    }
                }
                Section {
                    ForEach(model.storageSummary) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).font(.subheadline.bold())
                            Text(item.location).font(.footnote)
                            Text(item.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    Text("Stored on this phone")
                }
                LogsSection(model: model)
                sosSection
                #if DEBUG
                if model.isSimulated { DebugPanel(model: model) }
                #endif
            }
            .navigationTitle("Status")
            .navigationBarTitleDisplayMode(.inline)
            .refreshesAges(model)
            .sheet(isPresented: $showSOS) { SOSSheet(model: model) }
        }
    }

    @ViewBuilder private func rows(_ status: StatusSummary) -> some View {
        row("Link", status.link)
        row("Location source", status.locationSource)
        if let name = status.nodeName { row("Node", name) }
        if let firmware = status.firmwareVersion { row("Firmware", firmware) }
        row("Node battery", status.battery ?? "unknown")
        row("GPS", model.gps.statusValue)
        row("Channel utilization", status.channelUtilization ?? "unknown")
        row("Airtime on air", status.airUtilTx ?? "unknown")
        row("Hops away", status.hopsAway.map(String.init) ?? "unknown")
        row("Last heard", status.lastHeard)
        if let text = status.crewText { row("Crew setup", text) }
    }

    private func row(_ title: String, _ value: String, monospaced: Bool = false) -> some View {
        LabeledContent(title) {
            Text(value).font(monospaced ? .body.monospaced() : .body)
        }
        .accessibilityElement(children: .combine)
    }

    private var sosSection: some View {
        Section {
            Button(role: .destructive) {
                showSOS = true
            } label: {
                Label("Send SOS\u{2026}", systemImage: "sos")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .foregroundStyle(.white)
                    .background(Color.red, in: RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            .disabled(model.link != .ready)
            switch model.sos {
            case .idle: EmptyView()
            case .sending: Label("SOS: sending", systemImage: "clock")
            case .sent(let removed):
                Label("SOS: handed to the node", systemImage: "checkmark.circle")
                if !removed { Text("The public SOS channel could not be removed yet; see the message at the top.").font(.footnote) }
            case .failed(let explanation): ExplanationView(explanation: explanation)
            }
        } header: {
            Text("Emergency")
        } footer: {
            if model.link != .ready { Text("SOS needs a connected node.") }
        }
    }
}

/// The SOS confirmation: the exact text, where it goes, an "I understand" toggle and a 1.5 s hold.
/// `AppModel.sendSOS()` is called only from the hold button here.
struct SOSSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var understood = false
    @State private var submitted = false
    @State private var cancelRecorded = false

    /// Records the cancellation once, whether by the Cancel button or a swipe down, never after a submit.
    private func recordCancelIfNeeded() {
        guard !submitted, !cancelRecorded else { return }
        cancelRecorded = true
        model.sosCancelled()
    }

    var body: some View {
        NavigationStack {
            Form {
                if !submitted {
                    confirmation
                } else {
                    result
                }
            }
            .navigationTitle("Send SOS")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(submitted ? "Close" : "Cancel") {
                        recordCancelIfNeeded()
                        dismiss()
                    }
                }
            }
            .onDisappear { recordCancelIfNeeded() }
        }
    }

    @ViewBuilder private var confirmation: some View {
        Section("This exact text will be sent") {
            Text(AppModel.sosText).font(.body.monospaced())
        }
        Section {
            if model.isSimulated {
                Label("Simulated run: it goes to the simulated node only. Nothing is sent over the air.", systemImage: "testtube.2")
            } else {
                Label(
                    "It goes out on the PUBLIC channel to everyone in radio range, not only your crew.",
                    systemImage: "megaphone.fill")
            }
            Text("The exact SOS format is not final. Other apps may not recognise it as an SOS.")
                .font(.footnote)
        }
        Section {
            Toggle("I understand", isOn: $understood)
            HoldToConfirmButton(title: "Hold to send SOS", seconds: 1.5, enabled: understood) {
                guard !submitted else { return }
                submitted = true
                Task { await model.sendSOS() }
            }
        }
    }

    @ViewBuilder private var result: some View {
        Section {
            switch model.sos {
            case .idle, .sending:
                HStack { ProgressView(); Text("Sending").padding(.leading, 8) }
            case .sent(let removed):
                Label("Handed to the node", systemImage: "checkmark.circle.fill")
                Text("The node sends it when it can. A node in range of a mesh may take a moment.").font(.footnote)
                if !removed { Text("The public SOS channel could not be removed yet; see the message at the top.").font(.footnote) }
            case .failed(let explanation):
                ExplanationView(explanation: explanation)
            }
        }
    }
}

/// A button that fires only after being held for `seconds`. VoiceOver users get a named action
/// instead, which is also gated by `enabled`.
struct HoldToConfirmButton: View {
    let title: String
    let seconds: Double
    let enabled: Bool
    let action: () -> Void
    @State private var progress: CGFloat = 0
    @State private var holding = false

    var body: some View {
        ZStack(alignment: .leading) {
            GeometryReader { proxy in
                Rectangle()
                    .fill(Color.red.opacity(0.35))
                    .frame(width: proxy.size.width * progress)
            }
            Label(title, systemImage: "hand.tap.fill")
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
        }
        .background(Color.red.opacity(enabled ? 0.12 : 0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.red.opacity(enabled ? 1 : 0.3), lineWidth: 2))
        .opacity(enabled ? 1 : 0.5)
        .contentShape(Rectangle())
        .onLongPressGesture(minimumDuration: seconds, maximumDistance: 60, perform: {
            guard enabled else { return }
            reset()
            action()
        }, onPressingChanged: { pressing in
            guard enabled else { return }
            if pressing {
                holding = true
                withAnimation(.linear(duration: seconds)) { progress = 1 }
            } else {
                reset()
            }
        })
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityHint(enabled ? "Press and hold for 1.5 seconds" : "Turn on I understand first")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Send SOS now") { if enabled { action() } }
    }

    private func reset() {
        holding = false
        withAnimation(.easeOut(duration: 0.15)) { progress = 0 }
    }
}

#Preview("Status") { StatusTab(model: .preview()) }
#Preview("SOS sheet, simulated") { SOSSheet(model: .preview(simulated: true)) }
#Preview("SOS sheet") { SOSSheet(model: .preview()) }
