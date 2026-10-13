import MeshKit
import SwiftUI

/// The conversation (inbound left, outbound right), the composer and the Message info page that
/// slides in over them. Chat behaviour follows P3-17: time in every bubble, drag right to reply,
/// drag left for Message info, read marking when the user can see a text.
struct TextsTab: View {
    let model: AppModel
    /// The tab the root view shows: texts are marked read only while this one is.
    let selectedTab: RootView.Tab

    @Environment(\.scenePhase) private var scenePhase
    @State private var draft = ""
    @State private var sendProblem: Explanation?
    @State private var sending = false
    @State private var replyTarget: ConversationItem?
    @State private var slide = InfoSlideController()
    /// The row a quote jumped to; it flashes while this holds its id.
    @State private var highlightedId: String?
    @State private var highlightTask: Task<Void, Never>?
    /// Inbound rows currently on screen, so they can be marked read when the tab or scene wakes up.
    /// A plain object, not state: row callbacks run during layout, and a state write there queues
    /// another layout pass, which can make rows appear and disappear in a loop.
    @State private var visible = VisibleRows()
    /// A scroll to a new text that arrived while the list was hidden; done once when it shows.
    @State private var scrollGate = AutoScrollGate()
    /// Fixed, so the timeline does not restart on every body run.
    @State private var timelineStart = Date()
    #if DEBUG
    @State private var callbackMeter = RowCallbackMeter()
    #endif
    @FocusState private var composerFocused: Bool

    private var byteCount: Int { draft.utf8.count }
    private var maxBytes: Int { DraftText.maxBytes(replying: replyTarget != nil) }
    private var overLimit: Bool { byteCount > maxBytes }

    /// The user can see the conversation: the app is in front, this tab is up, the info page is shut.
    private var canMarkRead: Bool {
        scenePhase == .active && selectedTab == .texts && slide.item == nil
    }

    /// The user can see the list, so scrolling it is safe.
    private var isShowing: Bool { selectedTab == .texts && scenePhase == .active }

    var body: some View {
        InfoSlideContainer(controller: slide) { _ in
            NavigationStack {
                VStack(spacing: 0) {
                    conversation()
                    Divider()
                    composer
                }
                .navigationTitle("Texts")
                .navigationBarTitleDisplayMode(.inline)
            }
        } info: { item in
            MessageInfoView(model: model, item: item, onBack: { slide.close() })
        }
        .onChange(of: slide.item?.id) { _, id in if id != nil { composerFocused = false } }
        // One turn later: rows of a hidden tab report `onAppear` too, so the set is trusted only
        // after the deferred scroll has put the rows where the user sees them.
        .onChange(of: scenePhase) { _, _ in markVisibleReadNextTurn() }
        .onChange(of: selectedTab) { _, _ in markVisibleReadNextTurn() }
        .onChange(of: slide.item == nil) { _, closed in if closed { markVisibleRead() } }
    }

    // MARK: Conversation

    private func conversation() -> some View {
        // The timeline is rebuilt every 2 s so retry countdowns tick; reading `model.conversation`
        // also redraws as soon as a text arrives.
        TimelineView(.periodic(from: timelineStart, by: 2)) { context in
            let nowMs = Int64(context.date.timeIntervalSince1970 * 1000)
            let _ = model.conversation
            let items = model.conversation(at: nowMs)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 8) {
                        if items.isEmpty {
                            Text("No texts yet. Texts go to everyone in your crew.")
                                .foregroundStyle(.secondary)
                                .padding(.top, 40)
                        }
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            VStack(spacing: 8) {
                                if startsNewDay(items, at: index) {
                                    DaySeparator(label: PresentationFormat.dayLabel(ms: item.sentAtMs, nowMs: nowMs))
                                }
                                BubbleRow(
                                    item: item, heldReason: model.textsHeldReason,
                                    highlighted: highlightedId == item.id,
                                    actions: actions(for: item, proxy: proxy))
                            }
                        }
                    }
                    .padding()
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: items.last?.id) { _, id in
                    if let id = scrollGate.lastIdChanged(id, showing: isShowing) {
                        withAnimation { proxy.scrollTo(id, anchor: .bottom) }
                    }
                }
                .onChange(of: isShowing) { _, showing in
                    guard showing, let id = scrollGate.becameVisible(lastId: items.last?.id) else { return }
                    proxy.scrollTo(id, anchor: .bottom)
                }
            }
        }
    }

    /// The day comes from `sentAtMs`, the key the rows are ordered by, so separators never go back
    /// in time (a text the node held overnight still sits among its sender's day).
    /// A separator goes before the first row and before any row on another day than the one above.
    private func startsNewDay(_ items: [ConversationItem], at index: Int) -> Bool {
        guard index > 0 else { return true }
        let calendar = Calendar.current
        func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: TimeInterval(ms) / 1000) }
        return !calendar.isDate(date(items[index].sentAtMs), inSameDayAs: date(items[index - 1].sentAtMs))
    }

    private func actions(for item: ConversationItem, proxy: ScrollViewProxy) -> BubbleActions {
        BubbleActions(
            reply: { startReply(to: item) },
            openInfo: { slide.open(item) },
            infoDrag: { slide.drag(item: item, dx: $0) },
            infoRelease: { slide.release(predictedDx: $0) },
            jumpTo: { jump(to: $0, proxy: proxy) },
            appeared: { rowAppeared(item) }, disappeared: { rowDisappeared(item) })
    }

    private func startReply(to item: ConversationItem) {
        guard item.replyRef != nil else { return }
        replyTarget = item
        composerFocused = true
    }

    /// Scrolls to the original and flashes it: bright at once, fading out over a second.
    private func jump(to id: String, proxy: ScrollViewProxy) {
        guard selectedTab == .texts else { return }
        highlightTask?.cancel()
        withAnimation { proxy.scrollTo(id, anchor: .center) }
        highlightedId = id
        highlightTask = Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 1)) { highlightedId = nil }
        }
    }

    // MARK: Marking read

    private func rowAppeared(_ item: ConversationItem) {
        countRowCallback()
        guard item.direction == .inbound else { return }
        visible.ids.insert(item.id)
        if canMarkRead, !item.isRead { model.markRead(item) }
    }

    private func rowDisappeared(_ item: ConversationItem) {
        countRowCallback()
        guard item.direction == .inbound else { return }
        visible.ids.remove(item.id)
    }

    private func markVisibleReadNextTurn() {
        Task { @MainActor in
            await Task.yield()
            markVisibleRead()
        }
    }

    /// DEBUG only: a loop of row callbacks shows in the console without needing `sample`.
    private func countRowCallback() {
        #if DEBUG
        callbackMeter.count()
        #endif
    }

    private func markVisibleRead() {
        guard canMarkRead else { return }
        for item in model.conversation where item.direction == .inbound && !item.isRead && visible.ids.contains(item.id) {
            model.markRead(item)
        }
    }

    // MARK: Composer

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let reason = model.textsHeldReason {
                Label("Waiting: \(reason)", systemImage: "hourglass").font(.footnote)
            }
            if let sendProblem { ExplanationView(explanation: sendProblem) }
            if let replyTarget {
                ReplyPreviewBar(item: replyTarget) { self.replyTarget = nil }
            }
            HStack(alignment: .bottom) {
                TextField("Message to the crew", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
                    .focused($composerFocused)
                    .toolbar {
                        ToolbarItemGroup(placement: .keyboard) {
                            Spacer()
                            Button("Done") { composerFocused = false }
                        }
                    }
                Button {
                    send()
                } label: {
                    Image(systemName: "paperplane.fill").padding(8)
                }
                .buttonStyle(.borderedProminent)
                .disabled(sending || !DraftText.isSendable(draft) || overLimit)
                .accessibilityLabel("Send")
            }
            HStack(spacing: 4) {
                if overLimit { Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true) }
                Text("\(byteCount) of \(maxBytes) bytes")
                    .monospacedDigit()
                if overLimit { Text("too long").bold() }
            }
            .font(.caption)
            .foregroundStyle(overLimit ? Color.red : Color.secondary)
            .accessibilityElement(children: .combine)
        }
        .padding()
    }

    private func send() {
        let text = draft
        let target = replyTarget
        sending = true
        Task {
            switch await model.send(text: text, replyTo: target?.replyRef) {
            case .queued:
                draft = ""
                sendProblem = nil
                // Only the reply that was sent: the user may have picked another while it was queued.
                if replyTarget?.id == target?.id { replyTarget = nil }
            case .failed(let explanation):
                sendProblem = explanation
            }
            sending = false
        }
    }
}

/// Row ids on screen. Deliberately not observable.
@MainActor private final class VisibleRows {
    var ids: Set<String> = []
}

#if DEBUG
/// Counts row appear/disappear callbacks per second and prints once per second above 200.
@MainActor private final class RowCallbackMeter {
    private var windowStart = Date()
    private var n = 0

    func count() {
        let now = Date()
        if now.timeIntervalSince(windowStart) >= 1 {
            if n > 200 { print("TextsTab: row callback storm, \(n)/s") }
            windowStart = now
            n = 0
        }
        n += 1
    }
}
#endif

/// The capsule above a day's first bubble.
private struct DaySeparator: View {
    let label: String

    var body: some View {
        Text(label)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.secondary.opacity(0.15)))
            .padding(.vertical, 4)
            .accessibilityAddTraits(.isHeader)
    }
}

#Preview("Texts") { TextsTab(model: .preview(), selectedTab: .texts) }
