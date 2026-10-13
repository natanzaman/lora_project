import MeshKit
import SwiftUI

// The Status tab's "Logs" section and its viewers. All logic (what is recorded, redaction, what a
// snapshot holds) lives in MeshKit's `DiagnosticLog`; this file only lists, shows and shares.

/// Where share files are written: one folder under `tmp/`, so "Delete logs" and the next launch
/// can remove every export that a closed share sheet or a kill left behind.
enum LogExports {
    static var directory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("meshkit-log-exports", isDirectory: true)
    }

    /// A fresh path inside the folder, which is created (protected until first unlock) if needed.
    static func newFileURL() throws -> URL {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return directory.appendingPathComponent(
            "meshkit-log-\(formatter.string(from: Date()))-\(UUID().uuidString.prefix(6)).jsonl")
    }

    /// Removes the folder with everything in it.
    static func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }
}

/// A file prepared for the share sheet. The sheet's end deletes it.
private struct LogShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

/// Writes the export to a temporary file and records that logs were shared. nil when it failed.
/// `.logsShared` is recorded when the file is handed to the share sheet (the sheet does not say
/// whether the user finished), and after the export, so the exported file does not hold it.
@MainActor
private func exportForSharing(_ log: DiagnosticLog, _ source: DiagnosticExportSource) async -> LogShareItem? {
    let url: URL
    do {
        url = try LogExports.newFileURL()
        try await log.export(source, to: url)
    } catch {
        return nil
    }
    // The viewer went away while the export ran: nobody will show the sheet, so nothing is left behind.
    if Task.isCancelled {
        try? FileManager.default.removeItem(at: url)
        return nil
    }
    log.record(.logsShared)
    return LogShareItem(url: url)
}

private extension View {
    /// The share sheet for a prepared log file; the temporary file goes when the sheet finishes.
    func logShareSheet(_ item: Binding<LogShareItem?>) -> some View {
        sheet(item: item) { shared in
            ActivitySheet(items: [shared.url]) {
                try? FileManager.default.removeItem(at: shared.url)
                item.wrappedValue = nil
            }
            .presentationDetents([.medium, .large])
            .ignoresSafeArea()
        }
    }
}

// MARK: - Section

struct LogsSection: View {
    let model: AppModel
    @State private var snapshots: [DiagnosticSnapshotInfo] = []
    @State private var counters = DiagnosticCounters()
    @State private var showSaved = false
    @State private var confirmDelete = false
    @State private var busy = false
    @State private var savedTask: Task<Void, Never>?

    var body: some View {
        Section {
            fieldTestRow
            if let log = model.diagnosticLog {
                Button("Save snapshot now") { save(log) }
                    .disabled(busy)
                if showSaved {
                    Label("Snapshot saved", systemImage: "checkmark.circle").font(.footnote)
                }
                NavigationLink("Snapshots (\(snapshots.count))") {
                    SnapshotListView(log: log, snapshots: snapshots)
                }
                NavigationLink("Last 48 hours") { LogViewer(log: log, source: .rolling) }
                Button("Delete logs", role: .destructive) { confirmDelete = true }
                    .disabled(busy)
            } else {
                Text("Logs are not available yet.").foregroundStyle(.secondary)
            }
        } header: {
            Text("Logs")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Logs stay on this phone until you share them. They never hold message text, keys, PINs or locations.")
                if counters.writeFailures > 0 || counters.dropped > 0 {
                    Text("Some log lines were lost: \(counters.writeFailures) write failures, \(counters.dropped) dropped.")
                }
            }
        }
        .task { await reload() }
        .confirmationDialog(
            "Delete all logs and snapshots on this phone?", isPresented: $confirmDelete, titleVisibility: .visible
        ) {
            Button("Delete logs", role: .destructive) { deleteAll() }
        }
        .onDisappear { savedTask?.cancel() }
    }

    /// The switch for the accuracy measurement (spec-free: nothing is sent over the air). The line
    /// under it says why nothing is logged when the phone's location is refused.
    private var fieldTestRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Field-test mode", isOn: Binding(get: { model.fieldTestMode }, set: { model.setFieldTestMode($0) }))
            Text(model.fieldTestMode && model.locationDenied
                ? "Location is off for this app."
                : "Runs the phone's GPS next to the node to measure its accuracy. Uses more phone battery; works only while the app is open.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func reload() async {
        guard let log = model.diagnosticLog else { return }
        snapshots = await log.snapshots()
        counters = await log.counters()
    }

    private func save(_ log: DiagnosticLog) {
        busy = true
        Task {
            // `saveSnapshot()` records the manual event itself.
            _ = await log.saveSnapshot()
            await reload()
            busy = false
            showSaved = true
            savedTask?.cancel()
            savedTask = Task {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if !Task.isCancelled { showSaved = false }
            }
        }
    }

    private func deleteAll() {
        guard let log = model.diagnosticLog else { return }
        busy = true
        Task {
            await log.deleteAll()
            LogExports.removeAll()
            log.record(.logsDeleted)
            await reload()
            busy = false
        }
    }
}

// MARK: - Snapshot list

private struct SnapshotListView: View {
    let log: DiagnosticLog
    @State private var snapshots: [DiagnosticSnapshotInfo]

    init(log: DiagnosticLog, snapshots: [DiagnosticSnapshotInfo]) {
        self.log = log
        _snapshots = State(initialValue: snapshots)
    }

    var body: some View {
        List {
            if snapshots.isEmpty {
                Text("No error snapshots.").foregroundStyle(.secondary)
            }
            ForEach(snapshots) { snapshot in
                NavigationLink {
                    LogViewer(log: log, source: .snapshot(snapshot))
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            Date(timeIntervalSince1970: Double(snapshot.wallMs) / 1000),
                            format: .dateTime.year().month().day().hour().minute().second()
                        )
                        .font(.subheadline.bold())
                        HStack {
                            Text(snapshot.trigger).font(.footnote.monospaced())
                            Text("\(snapshot.eventCount) events").font(.footnote)
                            if !snapshot.complete { Text("incomplete").font(.footnote).foregroundStyle(.orange) }
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .navigationTitle("Snapshots")
        .navigationBarTitleDisplayMode(.inline)
        .task { snapshots = await log.snapshots() }
    }
}

// MARK: - Viewer

private struct LogViewer: View {
    enum Source {
        case rolling
        case snapshot(DiagnosticSnapshotInfo)
    }

    /// The newest lines shown from the rolling log; Share exports all of it.
    static let maxLines = 2000

    let log: DiagnosticLog
    let source: Source
    @State private var lines: [String]?
    @State private var note: String?
    @State private var shareItem: LogShareItem?
    @State private var exportFailed = false
    @State private var shareTask: Task<Void, Never>?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let note { Text(note).font(.footnote).foregroundStyle(.secondary) }
                    if let lines {
                        if lines.isEmpty { Text("No lines.").font(.system(size: 10, design: .monospaced)) }
                        // Lazy, one `Text` per line: 2000 lines are not laid out as one big text.
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(size: 10, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    } else {
                        ProgressView()
                    }
                    if exportFailed { Text("Could not prepare the log for sharing.").font(.footnote) }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding()
            }
            .onChange(of: lines) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    share()
                } label: {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
            }
        }
        .logShareSheet($shareItem)
        .task { await load() }
        .onDisappear {
            // An export still running is cancelled and deletes its own file; a prepared file whose
            // sheet never showed is deleted here.
            shareTask?.cancel()
            shareTask = nil
            if let item = shareItem { try? FileManager.default.removeItem(at: item.url) }
            shareItem = nil
        }
    }

    private var title: String {
        switch source {
        case .rolling: "Last 48 hours"
        case .snapshot: "Snapshot"
        }
    }

    private func load() async {
        let result: DiagnosticReadResult?
        var more = false
        switch source {
        case .rolling:
            var read = await log.rollingEvents(limit: Self.maxLines + 1)
            if read.events.count > Self.maxLines {
                more = true
                read.events = Array(read.events.suffix(Self.maxLines))
            }
            result = read
        case .snapshot(let info):
            result = await log.events(inSnapshot: info.id)
        }
        guard let result else {
            lines = []
            note = "This snapshot is gone."
            return
        }
        lines = result.events.map { DiagnosticFormat.line($0) }
        var notes: [String] = []
        if more { notes.append("Showing the newest \(Self.maxLines) lines. Share exports all 48 hours.") }
        if result.skippedLines > 0 { notes.append("\(result.skippedLines) unreadable lines were skipped.") }
        note = notes.isEmpty ? nil : notes.joined(separator: " ")
    }

    private func share() {
        let exportSource: DiagnosticExportSource
        switch source {
        case .rolling: exportSource = .rolling
        case .snapshot(let info): exportSource = .snapshot(info.id)
        }
        shareTask?.cancel()
        shareTask = Task {
            exportFailed = false
            if let item = await exportForSharing(log, exportSource) {
                shareItem = item
            } else if !Task.isCancelled {
                exportFailed = true
            }
        }
    }
}
