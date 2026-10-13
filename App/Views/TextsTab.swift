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
    /// When the list scrolls and when the button shows. Not observed (row callbacks feed it, and a
    /// state write there can loop the layout); only `buttonVisible` is mirrored into `newMessagesShown`.
    @State private var scroll = ScrollPolicyBox()
    /// Mirror of the policy's `buttonVisible`, written only when it changes. The button is an overlay,
    /// so showing it never changes the list's layout.
    @State private var newMessagesShown = false
    /// Fixed, so the timeline does not restart on every body run.
    @State private var timelineStart = Date()
    /// Every scroll goes to the bottom sentinel, not to the last row: the last row's bottom edge is one
    /// spacing short of the sentinel, which could then never appear.
    private let bottomId = "texts.bottom"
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
            let newestIsOwn = items.last?.direction == .outbound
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
                        // 1 pt after the last row: on screen means the user is at the bottom.
                        Color.clear.frame(height: 1)
                            .id(bottomId)
                            .onAppear { bottomSentinel(reached: true) }
                            .onDisappear { bottomSentinel(reached: false) }
                    }
                    .padding()
                }
                .scrollDismissesKeyboard(.interactively)
                .overlay(alignment: .bottom) {
                    // Its own view with a binding: showing it re-evaluates only the overlay.
                    NewMessagesOverlay(shown: $newMessagesShown) {
                        perform(scroll.policy.buttonTapped(), proxy: proxy)
                    }
                }
                .onAppear {
                    // First look at the list: sync the state, then start at the bottom. One turn later,
                    // so the rows exist when the scroll runs.
                    let first = scroll.policy.showingChanged(isShowing)
                    let start = scroll.policy.firstAppear(newestId: items.last?.id)
                    // Nothing to scroll to: nothing will move, so the visible set can be trusted.
                    if items.isEmpty { visible.settled = true }
                    perform(first, proxy: proxy)
                    perform(start, proxy: proxy, afterLayout: true)
                }
                .onChange(of: items.last?.id) { _, id in
                    perform(scroll.policy.newestChanged(id: id, isOwn: newestIsOwn), proxy: proxy)
                }
                .onChange(of: isShowing) { _, showing in
                    perform(scroll.policy.showingChanged(showing), proxy: proxy)
                }
                .onChange(of: composerFocused) { _, focused in
                    guard focused else {
                        // Blur: the pending keyboard scroll is moot, and the latch it would have
                        // ended through a scroll must not stay set.
                        if scroll.keyboardTask != nil {
                            scroll.keyboardTask?.cancel()
                            scroll.keyboardTask = nil
                            scroll.policy.followSettled()
                        }
                        return
                    }
                    // The keyboard shrinks the list: wait for it, then keep the bottom in view.
                    // UNVERIFIED: the delay is a guess at the keyboard animation.
                    let action = scroll.policy.composerFocused()
                    guard action != .none else { return }
                    // An older settle task must not clear the latch just set.
                    scroll.settleTask?.cancel()
                    scroll.keyboardTask?.cancel()
                    scroll.keyboardTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 350_000_000)
                        guard !Task.isCancelled else { return }
                        scroll.keyboardTask = nil
                        // Re-check: the user may have scrolled up or left since focus.
                        guard scroll.policy.showing, scroll.policy.atBottom else {
                            scroll.policy.followSettled()
                            return
                        }
                        perform(action, proxy: proxy)
                    }
                }
            }
        }
    }

    /// The bottom sentinel appeared or went away. Counted for the DEBUG storm print; the policy ignores
    /// it while the list is hidden (hidden rows disappear, which is not the user scrolling up).
    private func bottomSentinel(reached: Bool) {
        countRowCallback()
        #if DEBUG
        print("TextsTab: bottom sentinel \(reached ? "appeared" : "disappeared")")
        #endif
        guard isShowing else { return }
        // The first scroll has landed and the layout pass that dropped the old rows is done.
        if reached { flushPendingMark() }
        scroll.policy.atBottomChanged(reached)
        syncNewMessagesButton()
    }

    /// Does what the policy says, then mirrors the button. `afterLayout`: one turn later, and the id
    /// is not captured, the task asks the policy for the newest text when it runs. The scroll target
    /// is always the bottom sentinel. The first scroll settles the rows (see `VisibleRows`).
    private func perform(_ action: ChatScrollAction, proxy: ScrollViewProxy, afterLayout: Bool = false) {
        syncNewMessagesButton()
        guard case .scroll(_, let animated) = action else { return }
        let go = {
            scroll.keyboardTask?.cancel()
            scroll.keyboardTask = nil
            if animated {
                withAnimation { proxy.scrollTo(bottomId, anchor: .bottom) }
            } else {
                proxy.scrollTo(bottomId, anchor: .bottom)
            }
            settleRows()
            scheduleFollowSettled()
        }
        if afterLayout {
            Task { @MainActor in
                await Task.yield()
                // The list may have emptied (or been left for good) in the meantime.
                guard scroll.policy.newestId != nil else {
                    settleRows()
                    return
                }
                go()
            }
        } else {
            go()
        }
    }

    /// About 0.6 s after the last scroll the animation is over: the policy then trusts the sentinel
    /// again (it may never have left the screen, so no event would have ended the follow). A newer
    /// scroll restarts the wait.
    private func scheduleFollowSettled() {
        scroll.settleTask?.cancel()
        scroll.settleTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            scroll.policy.followSettled()
        }
    }

    /// The first scroll has run: rows that appeared before it were the oldest ones, not what the user
    /// sees. From now on `rowAppeared` marks, and the set is read once more.
    private func settleRows() {
        guard !visible.settled else { return }
        visible.settled = true
        visible.markPending = true
        // The sentinel's next onAppear marks; if it never comes (short content: already on screen,
        // so every row is visible), 400 ms later.
        visible.pendingTask?.cancel()
        visible.pendingTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            flushPendingMark()
        }
    }

    /// Marks once after the first scroll, from whichever of sentinel or timer comes first.
    private func flushPendingMark() {
        guard visible.markPending else { return }
        visible.markPending = false
        visible.pendingTask?.cancel()
        visible.pendingTask = nil
        markVisibleReadNextTurn()
    }

    /// Writes the state only when it changes, so a row callback never queues needless layout passes.
    private func syncNewMessagesButton() {
        let visible = scroll.policy.buttonVisible
        if newMessagesShown != visible {
            newMessagesShown = visible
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
        if visible.settled, canMarkRead, !item.isRead { model.markRead(item) }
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
        guard visible.settled, canMarkRead else { return }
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

/// The scroll policy, held where SwiftUI does not watch it. Deliberately not observable.
@MainActor private final class ScrollPolicyBox {
    var policy = ChatScrollPolicy()
    var settleTask: Task<Void, Never>?
    var keyboardTask: Task<Void, Never>?
}

/// Row ids on screen. Deliberately not observable.
@MainActor private final class VisibleRows {
    var ids: Set<String> = []
    /// False until the first-appear scroll has run: before it, the rows that report `onAppear` are the
    /// oldest ones, which the user never sees, so they are recorded but not marked read.
    var settled = false
    /// The first scroll has run but the one marking pass after it has not (see `flushPendingMark`).
    var markPending = false
    var pendingTask: Task<Void, Never>?
}

#if DEBUG
/// Counts row and bottom-sentinel appear/disappear callbacks per second and prints once per second above 200.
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

/// The "New messages" capsule. A separate view so its show/hide does not rebuild the list.
private struct NewMessagesOverlay: View {
    @Binding var shown: Bool
    let action: () -> Void

    var body: some View {
        // The animation sits on the container, so the state write itself stays plain.
        ZStack {
            if shown {
                Button(action: action) {
                    Label("New messages", systemImage: "arrow.down")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .clipShape(Capsule())
                .padding(.bottom, 8)
                .accessibilityLabel("New messages, go to the newest")
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: shown)
    }
}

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
