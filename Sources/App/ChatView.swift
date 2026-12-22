import AVFoundation
import CoreTransferable
import QuickLook
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
#endif

enum TranscriptLayoutStrategy: String, CaseIterable {
    case safeAreaComposerLazy = "safe-area-lazy"
    case detachedComposerLazy = "detached-lazy"
    case detachedComposerEager = "detached-eager"

    #if os(macOS)
    // detached-lazy (LazyVStack) livelocks the macOS main thread on session switch: its
    // placement never converges, pinning a core at 100%. Eager survives the deterministic
    // watchdog and idles at 0% CPU in the real app. See docs/diagnostics/README.md. Revert to
    // lazy once the LazyVStack placement loop itself is fixed.
    static let productionDefault: Self = .detachedComposerEager
    #else
    // The livelock is macOS-specific; retain lazy rendering on iOS, where eager transcript
    // performance has not been validated and the freeze has not reproduced.
    static let productionDefault: Self = .detachedComposerLazy
    #endif

    var usesDetachedComposer: Bool { self != .safeAreaComposerLazy }
    var usesLazyTranscript: Bool { self != .detachedComposerEager }
    /// Independent of lazy vs eager rows. An unwindowed `LazyVStack` still has to estimate
    /// offsets across hundreds of unrealized rows, and those estimates are what left the iOS
    /// transcript parked short of the tail.
    var usesWindowedTranscript: Bool { true }
}

#if DEBUG
/// Test instrumentation: counts `ChatView` body evaluations so render-isolation
/// regressions are measured directly. Absent from release builds.
enum ChatViewRenderProbe {
    static var composerEvaluated: (() -> Void)?
    static var bodyEvaluated: (() -> Void)?
}
#endif

/// Reference storage for `ChatView`'s scroll position; see `scrollPositionStore`.
final class TranscriptScrollPositionStore {
    var position = ScrollPosition()
}

/// Observes everything that can move the live tail — persisted rows and the in-flight
/// stream — in its own invisible view, so a streamed token invalidates this view instead
/// of the transcript that contains it.
struct TranscriptTailFollower: View {
    struct Change: Equatable {
        let sessionKey: String?
        let revision: Int
        let text: String
        let reasoning: String
        let active: Bool
        /// Set when only the stream moved since the previous change: no row was added,
        /// replaced or removed and the conversation is the same.
        var isStreamOnly = false

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.sessionKey == rhs.sessionKey && lhs.revision == rhs.revision && lhs.text == rhs.text
                && lhs.reasoning == rhs.reasoning && lhs.active == rhs.active
        }
    }

    let store: ChatStore
    let onChange: (Change) async -> Void
    @State private var previous: Change?

    private var current: Change {
        Change(
            sessionKey: self.store.selectedSessionKey, revision: self.store.transcriptRevision,
            text: self.store.streamingText, reasoning: self.store.streamingReasoningText,
            active: self.store.isAgentTurnActive)
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .task(id: self.current) {
                var change = self.current
                if let previous = self.previous {
                    change.isStreamOnly = previous.sessionKey == change.sessionKey
                        && previous.revision == change.revision
                }
                await self.onChange(change)
                // Only a follow that ran to completion counts as handled. If the next token
                // cancelled this one mid-yield, a new row it was following must still be
                // treated as new rather than folded into a stream-only change.
                if !Task.isCancelled { self.previous = change }
            }
    }
}

/// When an eager transcript may spend main-thread time growing its window.
@MainActor
enum TranscriptGrowthPacing {
    static let idleSecondsBeforeGrowth: Double = 0.5
    static let stepIntervalMilliseconds = 60
    static let busyPollMilliseconds = 150

    #if DEBUG
    // Test instrumentation: responsiveness alone cannot identify the end of staging.
    // Absent from release builds and never used to decide production behavior.
    static var didGrowWindow: ((String?, Int) -> Void)?
    #endif

    /// Seconds since the reader last used the keyboard, mouse or trackpad. Replaceable so
    /// tests neither depend on nor are disturbed by whoever is using the machine.
    static var secondsSinceUserInput: () -> Double = {
        #if os(macOS)
        // `~0` is the documented "any input event" selector for this query.
        guard let anyInput = CGEventType(rawValue: ~0) else { return .infinity }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
        #else
        return .infinity
        #endif
    }
}

struct ChatView: View {
    let store: ChatStore
    @Environment(\.scenePhase) private var scenePhase
    let layoutStrategy: TranscriptLayoutStrategy
    let allowsSending: Bool
    let showsComposer: Bool
    @AppStorage("showAgentWork") private var showAgentWork = true
    // Transient view state (spec: no persistence for tool-run expansion).
    @State private var expandedRuns: Set<String> = []
    @Binding private var showingSideChat: Bool
    @State private var showingLibrary = false
    @State private var showingSecretRequests = false
    @State private var showingQuestions = false
    @State private var showingApprovals = false
    @State private var previewURL: URL?
    @State private var documentLink: DocumentLink?
    @State private var transcriptScrollable = false
    @State private var gestureStart: TranscriptScrollReading?
    #if os(iOS)
    @State private var suspendedReadingID: String?
    #endif

    private var canAutoFollow: Bool {
        self.followState.followsLatest && self.gestureStart == nil && self.focusedSearchItemID == nil
    }
    @State private var atBottom = true
    @State private var followState = TranscriptFollowState()
    /// Eager transcripts (macOS) open on a small first-paint window and grow it in steps;
    /// see `stagedWindowGrowth`. Lazy transcripts keep the full window from the start.
    @State private var transcriptWindow: TranscriptWindow
    /// The conversation `transcriptWindow` was last reset for. `onChange` runs only after
    /// the body has already been evaluated for a new selection, and a cached conversation
    /// publishes its rows in that same update — so the stored window alone would build the
    /// previous chat's full-size window for the new chat before being reset.
    @State private var transcriptWindowSessionKey: String?
    @State private var readingWindowStartID: String?
    @State private var readingWindowEndID: String?
    @State private var focusedSearchItemID: String?
    @State private var navigation = TranscriptNavigation()
    @State private var topVisibleItemID: String?
    @State private var showingFind = false
    @FocusState private var findFieldFocused: Bool
    @State private var findQuery = ""
    @State private var findMatches: [String] = []
    @State private var findIndex = -1
    @State private var navigationJumpVersion = 0
    @State private var navigationNotice: String?
    /// The transcript's scroll position, held by reference rather than as view state.
    /// SwiftUI writes the live position back through the binding whenever content moves
    /// under the bottom anchor — once per streamed token — and as `@State` each write-back
    /// re-evaluated every transcript row. Deliberate moves go through `requestScroll`.
    @State private var scrollPositionStore = TranscriptScrollPositionStore()
    /// Bumped by every deliberate move so the body re-reads the stored position.
    @State private var scrollRequest = 0
    /// Tail the reader was on when they stopped following, so the "Latest" pill can say how
    /// much has landed since. Only reliable now that message identifiers are stable.
    @State private var followAnchorID: String?
    @State private var lastTailID: String?
    /// Bounded so a transcript that genuinely cannot reach its own tail stops trying instead
    /// of re-scrolling on every geometry callback forever.
    @State private var reanchorAttempts = 0
    static let reanchorAttemptLimit = 3
    @FocusState private var composerFocused: Bool
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var softwareKeyboardVisible = false
    #endif
    private var usesShortLayout: Bool {
        #if os(iOS)
        verticalSizeClass == .compact || softwareKeyboardVisible
        #else
        false
        #endif
    }

    init(
        store: ChatStore,
        layoutStrategy: TranscriptLayoutStrategy = .productionDefault,
        allowsSending: Bool = true,
        showsComposer: Bool = true,
        showingSideChat: Binding<Bool> = .constant(false))
    {
        self.store = store
        self.layoutStrategy = layoutStrategy
        self.allowsSending = allowsSending
        self.showsComposer = showsComposer
        self._showingSideChat = showingSideChat
        self._transcriptWindow = State(initialValue: layoutStrategy.usesLazyTranscript
            ? TranscriptWindow()
            : TranscriptWindow.stagedForEagerRendering())
    }

    private var items: [TranscriptItem] {
        self.store.transcriptItems(showAgentWork: self.showAgentWork)
    }

    /// The window for the conversation on screen right now. Until `onChange` has caught up
    /// with a new selection this is a first-paint window, never the previous chat's.
    private var currentTranscriptWindow: TranscriptWindow {
        guard self.transcriptWindowSessionKey != self.store.selectedSessionKey else {
            return self.transcriptWindow
        }
        var fresh = self.transcriptWindow
        fresh.resetForFirstPaint()
        return fresh
    }

    private func restartTranscriptWindow() {
        self.transcriptWindow.resetForFirstPaint()
        self.transcriptWindowSessionKey = self.store.selectedSessionKey
    }

    private var windowSelection: TranscriptWindowSelection {
        self.currentTranscriptWindow.selection(
            totalItemCount: self.items.count,
            anchoredStartIndex: self.readingWindowStartID.flatMap { id in
                self.items.firstIndex { $0.id == id }
            },
            anchoredEndIndex: self.readingWindowEndID.flatMap { id in
                self.items.firstIndex { $0.id == id }.map { $0 + 1 }
            })
    }

    private var visibleItems: ArraySlice<TranscriptItem> {
        if let focusedSearchItemID, let index = items.firstIndex(where: { $0.id == focusedSearchItemID }) {
            return items[TranscriptWindow.searchRange(index: index, total: items.count)]
        }
        guard self.layoutStrategy.usesWindowedTranscript else { return self.items[...] }
        return self.windowSelection.items(from: self.items)
    }

    private func focusSearchMatch() {
        guard SessionKeyMatcher.matches(store.searchFocusSessionKey, store.selectedSessionKey),
              let messageID = store.searchFocusMessageID,
              let index = items.firstIndex(where: { item in
                  if case .group(let group) = item { return group.messages.contains { $0.id == messageID } }
                  return false
              }) else { return }
        let itemID = items[index].id
        rememberReadingPlace()
        // A deep search must not expand an eager Mac transcript to tens of thousands
        // of rows. Show a bounded neighborhood until the reader chooses Latest.
        if index < windowSelection.range.lowerBound { focusedSearchItemID = itemID }
        followState.scrollPhaseChanged(userDriven: true, isNearBottom: false)
        store.searchFocusMessageID = nil
        store.searchFocusExcerpt = nil
        jump(to: itemID)

    }

    /// Explicit jump to the tail.
    ///
    /// This used to be a hand-rolled six-pass settle loop, because late layout (async media,
    /// highlighted code, streamed deltas) kept landing after a single `scrollTo`. The system
    /// does that now: `.defaultScrollAnchor(_:for: .sizeChanges)` re-anchors on every content
    /// size change with no timer. What is left here is deliberate movement only — opening a
    /// session, the "Latest" pill, and the frame changes the anchor role does not observe.
    private func scrollToBottom(animated: Bool = true) {
        navigationJumpVersion += 1
        self.gestureStart = nil
        focusedSearchItemID = nil
        // Reveal the real tail before requesting movement. If already at the frozen
        // window's bottom, no geometry callback would arrive to unpin it later.
        if self.readingWindowStartID != nil || self.readingWindowEndID != nil {
            self.readingWindowStartID = nil
            self.readingWindowEndID = nil
            self.transcriptWindow.reset()
        }
        guard self.scenePhase == .active else {
            CastLifecycleDiagnostics.scrollRequested(deferred: true)
            return
        }
        CastLifecycleDiagnostics.scrollRequested(deferred: false)
        if animated {
            withAnimation(.easeOut(duration: 0.15)) { self.requestScroll { $0.scrollTo(edge: .bottom) } }
        } else {
            self.requestScroll { $0.scrollTo(edge: .bottom) }
        }
    }

    /// Remembers the tail the reader left behind when following stops, and forgets it the
    /// moment they are following again.
    private func syncFollowAnchor() {
        if self.followState.followsLatest {
            // Guarded: this runs on every scroll-geometry sample, and an unconditional write
            // to a non-trivial `@State` invalidates the whole transcript body per sample.
            if self.followAnchorID != nil { self.followAnchorID = nil }
            if self.readingWindowStartID != nil {
                self.readingWindowStartID = nil
                self.readingWindowEndID = nil
                self.transcriptWindow.reset()
            }
        } else if self.followAnchorID == nil {
            self.readingWindowEndID = self.visibleItems.last?.id
            self.readingWindowStartID = self.visibleItems.first?.id
            self.followAnchorID = self.store.messages.last?.id
        }
    }

    private var missedMessageCount: Int {
        guard let anchor = self.followAnchorID,
              let index = self.store.messages.lastIndex(where: { $0.id == anchor })
        else { return 0 }
        return self.store.messages.count - (index + 1)
    }

    private var title: String {
        guard let key = self.store.selectedSessionKey else { return "" }
        let project = self.store.projectName(for: key)
        let session = self.store.sessions.first(where: { $0.key == key })
            ?? self.store.projectSessions(for: project).first(where: { $0.key == key })
        return session.map { self.store.chatTitle($0) } ?? "Conversation"
    }

    @ViewBuilder
    private var transcriptRows: some View {
        if focusedSearchItemID == nil, self.layoutStrategy.usesWindowedTranscript,
           self.windowSelection.canShowEarlier
        {
            Button {
                let anchor = self.visibleItems.first?.id
                self.followState.scrollPhaseChanged(userDriven: true, isNearBottom: false)
                self.transcriptWindow.showEarlier(
                    totalItemCount: self.items.count,
                    anchoredStartIndex: self.windowSelection.range.lowerBound)
                self.readingWindowStartID = self.visibleItems.first?.id
                Task { @MainActor in
                    await Task.yield()
                    if let anchor { self.requestScroll { $0.scrollTo(id: anchor, anchor: .top) } }
                }
            } label: {
                Label(
                    "Show Earlier",
                    systemImage: "arrow.up.to.line")
            }
            .buttonStyle(.borderless)
            .frame(maxWidth: .infinity)
            .accessibilityLabel(
                "Show \(self.windowSelection.nextExpansionItemCount) earlier transcript items")
        }
        ForEach(self.visibleItems) { item in
            self.itemView(item).id(item.id)
                .overlay(alignment: .leading) {
                    if showingFind, currentFindMatchID == item.id {
                        RoundedRectangle(cornerRadius: 8).stroke(.tint, lineWidth: 2).allowsHitTesting(false)
                    }
                }
        }
        // Its own view: deliverable/progress observation stays out of this body. Placed
        // before approvals and questions so anything that needs the user stays nearest the
        // composer.
        ChatResultCard(store: self.store) { self.store.presentResultReview() }
            .id("result-card")
        // An approval is a decision to make, not an activity log. In answers-only
        // mode show decisions for this chat; workspace-wide items stay in Needs You.
        ForEach(self.store.approvals.filter { approval in
            self.showAgentWork || approval.belongs(to: self.store.selectedSessionKey)
        }) { approval in
            ApprovalCardView(approval: approval, store: self.store)
        }
        ForEach(store.questionInbox.sorted.filter { $0.request.belongs(to: store.selectedSessionKey) }) { entry in
            QuestionCardView(store: store, requestID: entry.id)
        }
    }

    private var liveTail: some View {
        LiveTranscriptTail(store: self.store, showAgentWork: self.showAgentWork, allowsSending: self.allowsSending)
            .id("streaming")
    }

    @ViewBuilder
    private var transcriptStack: some View {
        if self.layoutStrategy.usesLazyTranscript {
            LazyVStack(alignment: .leading, spacing: 20) {
                self.transcriptRows
                self.liveTail
            }
            .scrollTargetLayout()
        } else {
            // The live reply grows on every token. Inside the rows' own eager stack that
            // growth re-placed every row; as a sibling of that stack it leaves their layout
            // untouched, so a streaming reply costs the same in a long chat as a short one.
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 20) {
                    self.transcriptRows
                }
                .scrollTargetLayout()
                self.liveTail
            }
        }
    }

    private var transcriptScrollBody: some View {
        ScrollView {
            self.transcriptStack
            #if os(macOS)
            .background(TranscriptTailAnchor {
                self.followState.followsLatest && self.focusedSearchItemID == nil
            })
            #endif
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .accessibilityIdentifier("chat-transcript")
        .scrollPosition(self.scrollPositionBinding)
        .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.1) { ids in
            let visible = Set(ids)
            let first = visibleItems.first(where: { visible.contains($0.id) })?.id
            if topVisibleItemID != first { topVisibleItemID = first }
        }
        .defaultScrollAnchor(.bottom)
        // The systemic fix for late layout: async images, highlighted code blocks and
        // streamed deltas all re-anchor here with no timer of ours. Suppressed while the
        // reader is not following the tail, so prepending an older history page — or the
        // "Show Earlier" window expansion — cannot yank them back down.
        .defaultScrollAnchor(self.canAutoFollow ? .bottom : nil, for: .sizeChanges)
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.canvas)
        #if os(macOS)
        .background(TranscriptWheelObserver { scrollingUp in
            var state = self.followState
            if TranscriptNavigation.shouldResumeForWheel(scrollingUp: scrollingUp, atBottom: atBottom, focused: focusedSearchItemID != nil) {
                state.resume()
            } else if scrollingUp && self.transcriptScrollable {
                state.scrollPhaseChanged(userDriven: true, isNearBottom: false)
            }
            if state != self.followState { self.followState = state }
            self.syncFollowAnchor()
        })
        #endif
        .overlay {
            if self.items.isEmpty,
               !self.store.isAgentTurnActive,
               self.store.approvals.isEmpty,
               !self.store.questionInbox.sorted.contains(where: { $0.request.belongs(to: store.selectedSessionKey) })
            {
                self.emptyTranscriptView
                    .padding(28)
                    .allowsHitTesting(false)
            }
        }
        .onScrollGeometryChange(for: TranscriptScrollReading.self) { geometry in
            TranscriptScrollReading(
                containerHeight: geometry.containerSize.height,
                contentHeight: geometry.contentSize.height,
                offset: geometry.contentOffset.y)
        } action: { previous, reading in
            guard self.scenePhase != .background, focusedSearchItemID == nil,
                  let isNear = reading.isNearBottom else { return }
            #if os(macOS)
            let scrollable = reading.contentHeight > reading.containerHeight + 1
            if self.transcriptScrollable != scrollable { self.transcriptScrollable = scrollable }
            #endif
            // Geometry also moves when rows/media settle. On macOS real wheel intent is
            // observed above; treating those layout shifts as input incorrectly pauses a
            // completely untouched transcript.
            #if os(macOS)
            let readerScrolledAway = false
            let reachedTail = reading.isAtBottom && (reading.offset >= previous.offset || !previous.isAtBottom)
            #else
            // Dismissing the keyboard on Home can expose the bottom without a
            // single scroll. Only a gesture toward the end resumes a reader.
            let reachedTail = self.gestureStart.map { reading.returnedToTail(from: $0) } ?? false
            let readerScrolledAway = self.gestureStart.map { reading.movedIntoHistory(from: $0) } ?? false
            #endif
            if self.atBottom != reading.isAtBottom { self.atBottom = reading.isAtBottom }
            // Geometry samples arrive on every scrolled pixel and every content growth. Writing
            // `@State` for each one re-evaluated this whole view, rows included, mid-scroll.
            var followState = self.followState
            followState.geometryChanged(
                isNearBottom: reachedTail,
                readerScrolledAway: readerScrolledAway)
            if followState != self.followState { self.followState = followState }
            self.syncFollowAnchor()
            // Eager stacks have no estimated rows to settle. On Mac the native
            // tail anchor already corrects the document frame. A second request
            // here rebuilds the entire chat on each line of a streamed reply.
            guard self.layoutStrategy.usesLazyTranscript else { return }
            if isNear {
                if self.reanchorAttempts != 0 { self.reanchorAttempts = 0 }
            } else if TranscriptReanchorPolicy.shouldNudge(
                previous: previous,
                current: reading,
                followsLatest: self.canAutoFollow,
                attempts: self.reanchorAttempts,
                limit: Self.reanchorAttemptLimit)
            {
                // The `.sizeChanges` anchor above catches content that *grows*. A lazy
                // transcript also merely settles — rows realize and swap their estimated
                // heights for real ones without a growth event big enough to land the tail.
                // A reader who never scrolled away should never be left looking at blank
                // canvas, so nudge back, bounded, and never against the reader's own scroll.
                self.reanchorAttempts += 1
                self.scrollToBottom(animated: false)
            }
        }
    }

    private var scrollPositionBinding: Binding<ScrollPosition> {
        // Read here so a deliberate move re-evaluates the body; write-backs from the scroll
        // view land in the store silently.
        _ = self.scrollRequest
        let store = self.scrollPositionStore
        return Binding(get: { store.position }, set: { store.position = $0 })
    }

    private func requestScroll(_ move: (inout ScrollPosition) -> Void) {
        move(&self.scrollPositionStore.position)
        self.scrollRequest &+= 1
    }

    /// Follows the live tail after the transcript or the stream changes. The streaming
    /// fields are observed by `TranscriptTailFollower`, never by this body: reading them
    /// here re-evaluated every transcript row — an eager stack on macOS — once per streamed
    /// token, and that main-thread work is what queued the reader's keystrokes behind it.
    private func followTail(_ change: TranscriptTailFollower.Change) async {
        guard self.canAutoFollow else { return }
        // Let the new rows enter layout first. Recheck intent afterwards: a wheel
        // gesture or search during this yield must cancel the automatic movement.
        await Task.yield()
        guard !Task.isCancelled,
              self.store.selectedSessionKey == change.sessionKey,
              self.canAutoFollow else { return }
        // A token only grows the live tail, which the size-change anchor already holds at
        // the bottom. Requesting a scroll anyway writes view state, and that write
        // re-evaluates the whole transcript for no visible change.
        #if os(macOS)
        // `TranscriptTailAnchor` also re-pins the document's bottom on every frame change,
        // so the stream needs no request at all. Geometry can report a token's growth a
        // frame before that re-pin lands, which is why `atBottom` is not consulted here.
        if change.isStreamOnly { return }
        #else
        if change.isStreamOnly, self.atBottom { return }
        #endif
        if self.reanchorAttempts != 0 { self.reanchorAttempts = 0 }
        self.scrollToBottom(animated: false)
    }

    /// Everything that decides whether the first-paint window may keep growing. The task
    /// below is keyed on it, so selecting another conversation, scrolling away from the
    /// tail or starting a search cancels the growth in flight instead of racing it.
    private struct WindowGrowthTrigger: Equatable {
        let sessionKey: String?
        let needsGrowth: Bool
        let followsLatest: Bool
        let isSearching: Bool
        let hasItems: Bool
    }

    private var windowGrowthTrigger: WindowGrowthTrigger {
        WindowGrowthTrigger(
            sessionKey: self.store.selectedSessionKey,
            needsGrowth: self.currentTranscriptWindow.needsStagedGrowth,
            followsLatest: self.canAutoFollow,
            isSearching: self.focusedSearchItemID != nil,
            // A cold open publishes an empty transcript first. Growing against it would
            // spend the staging before the rows that need it arrive.
            hasItems: !self.items.isEmpty)
    }

    /// Restores the normal window after the first paint, a bounded slice of rows at a time.
    /// Each slice is real main-thread work, so it is spent only while the reader is not
    /// touching the Mac: rapid switching never pays for it, and a reader who starts typing
    /// or scrolling waits for at most the slice already in flight. Runs only while the
    /// reader follows the tail: the bottom scroll anchor absorbs rows added above the
    /// viewport, so growth is invisible. Scrolling up pins the window as before and offers
    /// Show Earlier.
    private func stagedWindowGrowth(_ trigger: WindowGrowthTrigger) async {
        guard trigger.needsGrowth, trigger.followsLatest, !trigger.isSearching, trigger.hasItems
        else { return }
        while !Task.isCancelled {
            let idle = TranscriptGrowthPacing.secondsSinceUserInput()
                >= TranscriptGrowthPacing.idleSecondsBeforeGrowth
            try? await Task.sleep(for: .milliseconds(idle
                ? TranscriptGrowthPacing.stepIntervalMilliseconds
                : TranscriptGrowthPacing.busyPollMilliseconds))
            guard !Task.isCancelled,
                  self.store.selectedSessionKey == trigger.sessionKey,
                  self.transcriptWindowSessionKey == trigger.sessionKey,
                  self.followState.followsLatest,
                  self.focusedSearchItemID == nil
            else { return }
            // Re-read after the sleep: input that arrived meanwhile postpones the slice.
            guard TranscriptGrowthPacing.secondsSinceUserInput()
                >= TranscriptGrowthPacing.idleSecondsBeforeGrowth
            else { continue }
            let hasMore = self.transcriptWindow.growTowardInitialWindow()
            #if DEBUG
            TranscriptGrowthPacing.didGrowWindow?(
                trigger.sessionKey, self.transcriptWindow.requestedItemCount)
            #endif
            guard hasMore else { return }
        }
    }

    private var liveTranscriptBody: some View {
        self.transcriptScrollBody
        .task(id: self.windowGrowthTrigger) {
            await self.stagedWindowGrowth(self.windowGrowthTrigger)
        }
        .background {
            TranscriptTailFollower(store: self.store) { change in
                await self.followTail(change)
            }
        }
    }

    private var transcriptView: some View {
        self.liveTranscriptBody
        .onChange(of: store.searchFocusMessageID) { _, _ in
            Task { @MainActor in await Task.yield(); focusSearchMatch() }
        }
        .onChange(of: store.transcriptRevision) { _, _ in
            Task { @MainActor in await Task.yield(); focusSearchMatch() }
        }
        // Touch tracking, deceleration and layout phases alone are not evidence
        // of reading history. Use actual movement above, or explicit navigation.
        #if !os(macOS)
        .onScrollPhaseChange { _, phase, context in
            let geometry = context.geometry
            let reading = TranscriptScrollReading(containerHeight: geometry.containerSize.height,
                contentHeight: geometry.contentSize.height, offset: geometry.contentOffset.y)
            if phase == .tracking || phase == .interacting || phase == .decelerating {
                if self.gestureStart == nil { self.gestureStart = reading }
            } else if let start = self.gestureStart {
                self.gestureStart = nil
                // The last geometry sample can arrive after the phase transition.
                if reading.returnedToTail(from: start), self.focusedSearchItemID == nil {
                    self.followState.resume()
                    self.syncFollowAnchor()
                } else if reading.movedIntoHistory(from: start) {
                    self.followState.geometryChanged(isNearBottom: false, readerScrolledAway: true)
                    self.syncFollowAnchor()
                } else if self.canAutoFollow && !reading.isAtBottom {
                    self.scrollToBottom(animated: false)
                }
            }
        }
        #endif
        .overlay(alignment: .bottom) {
            // atBottom changes as every streamed line is laid out. Reading it
            // here redraws the whole transcript; a near-tail sample already
            // resets reanchorAttempts, so only observe exhausted recovery.
            if !self.followState.followsLatest || self.reanchorAttempts >= Self.reanchorAttemptLimit {
                let missed = self.missedMessageCount
                Button {
                    self.followState.resume()
                    self.followAnchorID = nil
                    self.reanchorAttempts = 0
                    self.scrollToBottom()
                } label: {
                    Label(missed > 0 ? "Latest · \(missed)" : "Latest", systemImage: "arrow.down")
                        .font(.caption.weight(.semibold))
                        .fontDesign(.rounded)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(.regularMaterial))
                        .overlay(Capsule().strokeBorder(.quaternary, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .padding(.bottom, 10)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
                .accessibilityLabel(
                    missed > 0
                        ? "Jump to latest message, \(missed) new"
                        : "Jump to latest message")
            }
        }
        .onChange(of: self.store.transcriptRevision) {
            // Not `messages.count`: a history reconcile replaces rows in place, so the count
            // is unchanged and this never fired — the exact reason reopening a session left
            // readers parked at the top. Compare the tail identity instead, which is only
            // meaningful now that message ids survive a reconcile.
            let tailID = self.store.messages.last?.id
            let tailChanged = tailID != self.lastTailID
            self.lastTailID = tailID
            if tailChanged, let tail = self.store.messages.last, tail.isUser,
               tail.localIdempotencyKey != nil {
                // I just sent: always follow, wherever I was reading.
                self.followState.resume()
                self.followAnchorID = nil
                self.scrollToBottom()
            }
            // Automatic following is coalesced by `TranscriptTailFollower`/`followTail`, after
            // layout and a fresh intent check, including same-height replacements.
        }
        .onChange(of: self.store.pendingAttachments.count) {
            // A detached composer changes the scroll view's actual frame instead of its
            // safe-area proposal, and a frame change is not a content size change — the
            // `.sizeChanges` anchor above never sees it.
            if self.canAutoFollow {
                self.scrollToBottom(animated: false)
            }
        }
        .onChange(of: self.composerFocused) { _, focused in
            CastLifecycleDiagnostics.composerFocusChanged(focused: focused)
            // Same shape as the attachment case: the keyboard shrinks the scroll view's real
            // frame, so without this the newest row slides out of view and stays there.
            guard self.canAutoFollow else { return }
            self.scrollToBottom(animated: false)
        }
        .onChange(of: self.store.selectedSessionKey) {
            #if os(iOS)
            self.suspendedReadingID = nil
            #endif
            self.atBottom = true
            self.gestureStart = nil
            self.followState.resume()
            self.followAnchorID = nil
            self.reanchorAttempts = 0
            self.restartTranscriptWindow()
            self.readingWindowStartID = nil
            self.readingWindowEndID = nil
            self.scrollToBottom(animated: false)
        }
        .onChange(of: self.showAgentWork) {
            self.restartTranscriptWindow()
            self.readingWindowStartID = nil
            self.readingWindowEndID = nil
            if self.canAutoFollow {
                self.scrollToBottom(animated: false)
            }
        }
        .onAppear {
            // Reopening a session Cast already has cached rows for populates `messages`
            // before this view appears, so no transcript change follows to re-anchor.
            self.atBottom = true
            self.gestureStart = nil
            self.followState.resume()
            self.followAnchorID = nil
            self.reanchorAttempts = 0
            self.restartTranscriptWindow()
            self.readingWindowStartID = nil
            self.readingWindowEndID = nil
            self.lastTailID = self.store.messages.last?.id
            self.scrollToBottom(animated: false)
        }
        .onChange(of: self.scenePhase) { previous, phase in
            #if os(iOS)
            if previous == .active {
                self.suspendedReadingID = self.followState.followsLatest ? nil : self.topVisibleItemID
            }
            if phase == .active, let anchor = self.suspendedReadingID {
                self.suspendedReadingID = nil
                if !self.followState.followsLatest, self.visibleItems.contains(where: { $0.id == anchor }) {
                    self.requestScroll { $0.scrollTo(id: anchor, anchor: .top) }
                }
            }
            #endif
            // Suspended views need not receive a scroll request. Reassert the
            // live position even when the history merge has already completed.
            self.gestureStart = nil
            guard phase == .active, self.canAutoFollow else { return }
            self.scrollToBottom(animated: false)
        }
    }

    @ViewBuilder
    private var transcriptAndComposer: some View {
        if !self.showsComposer {
            self.transcriptView
        } else if self.layoutStrategy.usesDetachedComposer {
            VStack(spacing: 0) {
                self.transcriptView
                if !self.usesShortLayout { ProgressCardView(store: self.store) }
                Composer(
                    store: self.store,
                    allowsSending: self.allowsSending,
                    focused: self.$composerFocused)
                    .equatable()
                    .layoutPriority(1)
                    #if os(iOS)
                    // The attachment tray, import tiles and a growing draft all change the
                    // detached composer's height, which shrinks the transcript's real frame.
                    // Attachment count alone misses a tray that appears for an import still
                    // being prepared, so follow the height itself.
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height.rounded()
                    } action: { _ in
                        guard self.canAutoFollow else { return }
                        self.scrollToBottom(animated: false)
                    }
                    #endif
            }
        } else {
            self.transcriptView
                .safeAreaInset(edge: .bottom) {
                    VStack(spacing: 0) {
                        ProgressCardView(store: self.store)
                        Composer(
                            store: self.store,
                            allowsSending: self.allowsSending,
                            focused: self.$composerFocused)
                            .equatable()
                    }
                }
        }
    }

    var body: some View {
        #if DEBUG
        ChatViewRenderProbe.bodyEvaluated?()
        #endif
        return self.transcriptAndComposer
        .toolbar {
            #if os(iOS)
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Hide keyboard", systemImage: "keyboard.chevron.compact.down") { self.composerFocused = false }
                    if store.sideChat != nil {
                        Button("Side chat", systemImage: "bubble.left.and.bubble.right") { showingSideChat.toggle() }
                    }
                    Button("Questions", systemImage: "questionmark.bubble") { showingQuestions = true }
                    Button("Secure entry", systemImage: "key") { showingSecretRequests = true }
                    Divider()
                    Button("Find in chat", systemImage: "magnifyingglass") { showingFind.toggle() }
                    Button("Library", systemImage: "photo.on.rectangle.angled") { showingLibrary = true }
                    Button("Result", systemImage: "doc.text.magnifyingglass") {
                        store.presentResultReview(!store.isResultReviewPresented)
                    }
                    .accessibilityIdentifier("result-review-toggle")
                    Toggle("Show agent's work", isOn: self.$showAgentWork)
                } label: {
                    Label("Chat actions", systemImage: "ellipsis")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityIdentifier("chat-actions-menu")
            }
            #else
            // One menu for the chat's secondary actions, as on iOS. Questions, approvals and
            // secure entry that are actually waiting surface in the "Needs you" row instead
            // of as permanent toolbar buttons.
            ToolbarItem(placement: .automatic) {
                Menu {
                    if store.sideChat != nil {
                        Button("Side chat", systemImage: "bubble.left.and.bubble.right") { showingSideChat.toggle() }
                    }
                    Button("Questions", systemImage: "questionmark.bubble") { showingQuestions = true }
                    Button("Approvals", systemImage: "checkmark.shield") { showingApprovals = true }
                    Button("Secure entry", systemImage: "key") { showingSecretRequests = true }
                    Divider()
                    self.jumpMenuItems
                    Button("Find in chat", systemImage: "magnifyingglass") { showingFind.toggle() }
                    Button("Library", systemImage: "photo.on.rectangle.angled") { showingLibrary = true }
                    Divider()
                    Toggle("Show agent's work", isOn: self.$showAgentWork)
                } label: {
                    Label("Chat actions", systemImage: "ellipsis.circle")
                }
                .help("Chat actions")
                .accessibilityIdentifier("chat-actions-menu")
            }
            #endif
        }
        .sheet(isPresented: $showingApprovals) {
            NavigationStack {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            let pending = store.approvals.filter { !$0.isExpired }
                            if pending.isEmpty { Text("No approvals waiting in this workspace.").foregroundStyle(.secondary) }
                            ForEach(pending) { ApprovalCardView(approval: $0, store: store) }
                        }
                    }.padding()
                }
                .navigationTitle("Approvals")
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showingApprovals = false } } }
            }
        }
        .sheet(isPresented: $showingQuestions) { QuestionInboxView(store: store) }
        .sheet(isPresented: $showingSecretRequests) { SecretRequestsView(store: store) }
        .onChange(of: showingFind) { _, showing in
            refreshFindMatches()
            #if os(macOS)
            if showing {
                Task { @MainActor in await Task.yield(); self.findFieldFocused = true }
            } else {
                self.findFieldFocused = false
            }
            #endif
        }
        .onChange(of: store.transcriptRevision) { _, _ in refreshFindMatches() }
        .onChange(of: showAgentWork) { _, _ in refreshFindMatches() }
        .onChange(of: store.selectedSessionKey) { _, _ in
            navigation.reset(); navigationJumpVersion += 1; topVisibleItemID = nil; findQuery = ""; findIndex = -1
            showingFind = false; findMatches = []; navigationNotice = nil
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
            #if os(iOS)
            ConnectionStatusView(store: store, showsWhenHealthy: false, compact: self.usesShortLayout)
            #else
            // The window toolbar's connection badge already reports a healthy link; the bar
            // appears only when there is something to act on, as on iOS.
            ConnectionStatusView(store: store, showsWhenHealthy: false)
            #endif
            if self.showsNavigationControls { navigationControls }
            PendingAttentionControl(store: store, showingQuestions: $showingQuestions,
                                 showingApprovals: $showingApprovals, showingSecretRequests: $showingSecretRequests)
                .equatable()
            if focusedSearchItemID != nil {
                HStack {
                    Text("Viewing another part of the conversation").font(.caption)
                    Spacer()
                    Button("Latest") { focusedSearchItemID = nil; followState.resume(); scrollToBottom() }
                }.padding(10).background(.regularMaterial)
            }
            if store.searchFocusMessageID != nil, let excerpt = store.searchFocusExcerpt,
               SessionKeyMatcher.matches(store.searchFocusSessionKey, store.selectedSessionKey) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Search match").font(.caption.weight(.semibold))
                        Text(excerpt).font(.caption).lineLimit(3).textSelection(.enabled)
                        Text("Cast will jump to this message if it is in the loaded transcript. Older session versions may only be available in search.")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Dismiss") { store.searchFocusMessageID = nil; store.searchFocusExcerpt = nil }
                }.padding(10).background(.regularMaterial)
            }
            if case let .stale(message, retryScheduled) = self.store.historySyncState {
                HistorySyncBanner(message: message, retryScheduled: retryScheduled) {
                    self.store.retryHistoryNow()
                }
            }
            }
            .background(Theme.canvas)
        }
        #if os(iOS)
        .background {
            DockedKeyboardReader { self.softwareKeyboardVisible = $0 }
                .ignoresSafeArea(.keyboard)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onChange(of: self.usesShortLayout) { _, _ in
            guard self.canAutoFollow else { return }
            self.scrollToBottom(animated: false)
        }
        #endif
        .navigationTitle(self.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        #if os(macOS)
        // ⌘F must work while the find row is hidden, so it lives on an always-present,
        // invisible button rather than on the row's own Find button.
        .background {
            Button("Find in chat") { self.showingFind.toggle() }
                .keyboardShortcut("f", modifiers: .command)
                .focusable(false)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button {
                    self.store.presentResultReview(!self.store.isResultReviewPresented)
                } label: {
                    Label("Result", systemImage: "doc.text.magnifyingglass")
                }
                .help(self.store.isResultReviewPresented ? "Hide result review" : "Review this chat's files, progress and details")
                .accessibilityIdentifier("result-review-toggle")
            }
        }
        #endif
        .sheet(isPresented: self.$showingLibrary) {
            LibraryView(store: self.store)
        }
        .quickLookPreview(self.$previewURL)
        .environment(\.openURL, OpenURLAction { url in
            guard DocumentLink.intercepts(url) else { return .systemAction }
            guard let key = self.store.selectedSessionKey,
                  let link = DocumentLink(url: url, sessionKey: key) else { return .discarded }
            self.documentLink = link
            return .handled
        })
        .sheet(item: self.$documentLink) { link in
            DocumentLinkView(link: link, store: self.store)
        }
        #if os(macOS)
        // Bound the viewport's minimum, not the current transcript/status/composer
        // content. NavigationSplitView otherwise propagates changing fitting sizes to
        // NSWindow, so typing and sending can enlarge a manually resized window.
        .frame(minWidth: 480, minHeight: 320)
        #endif
    }

    private var currentFindMatchID: String? { findMatches.indices.contains(findIndex) ? findMatches[findIndex] : nil }
    private func refreshFindMatches() {
        let previous = currentFindMatchID
        findMatches = showingFind ? TranscriptNavigation.matches(items, query: findQuery) : []
        findIndex = previous.flatMap { findMatches.firstIndex(of: $0) } ?? -1
    }

    private func rememberReadingPlace() {
        navigation.remember(followState.followsLatest ? .latest : .item(topVisibleItemID ?? visibleItems.first?.id ?? "streaming"))
    }
    private func jump(to id: String) {
        navigationJumpVersion += 1
        let version = navigationJumpVersion
        let session = store.selectedSessionKey
        navigationNotice = nil
        if id == "streaming" {
            focusedSearchItemID = nil; readingWindowStartID = nil; readingWindowEndID = nil; transcriptWindow.reset()
        } else if items.contains(where: { $0.id == id }) {
            focusedSearchItemID = id
        } else { navigationNotice = "That reading place is no longer in the loaded conversation."; return }
        followState.scrollPhaseChanged(userDriven: true, isNearBottom: false)
        atBottom = false
        Task { @MainActor in
            await Task.yield()
            guard session == store.selectedSessionKey, version == navigationJumpVersion else { return }
            // The live tail is outside the eager stack's scroll targets; its place is the end.
            if id == "streaming" {
                requestScroll { $0.scrollTo(edge: .bottom) }
            } else {
                requestScroll { $0.scrollTo(id: id, anchor: .top) }
            }
        }
    }
    private func find(_ offset: Int) {
        let matches = findMatches
        guard !matches.isEmpty else { return }
        rememberReadingPlace()
        findIndex = findIndex < 0 ? (offset < 0 ? matches.count - 1 : 0) : (findIndex + offset + matches.count) % matches.count
        jump(to: matches[findIndex])
    }
    /// iOS keeps the navigation row for regular layouts; the Mac reaches Jump to and Find
    /// from the chat actions menu (and ⌘F), so the row appears only while it is in use.
    private var showsNavigationControls: Bool {
        #if os(macOS)
        self.showingFind || self.navigation.returnPlace != nil || self.navigationNotice != nil
        #else
        !self.usesShortLayout || self.showingFind
        #endif
    }

    @ViewBuilder private var jumpMenuItems: some View {
        Menu("Jump to", systemImage: "arrow.up.arrow.down") {
            Button("Latest reply", systemImage: "bubble.left") {
                if let id = TranscriptNavigation.latestReply(items) { rememberReadingPlace(); jump(to: id) }
            }.disabled(TranscriptNavigation.latestReply(items) == nil)
            Button("Active work", systemImage: "waveform.path.ecg") {
                rememberReadingPlace(); showAgentWork = true; jump(to: "streaming")
            }.disabled(!store.isAgentTurnActive)
            Button("Latest", systemImage: "arrow.down.to.line") {
                rememberReadingPlace(); followState.resume(); scrollToBottom()
            }
        }
    }

    @ViewBuilder private var navigationControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Menu {
                    Button("Latest reply", systemImage: "bubble.left") {
                        if let id = TranscriptNavigation.latestReply(items) { rememberReadingPlace(); jump(to: id) }
                    }.disabled(TranscriptNavigation.latestReply(items) == nil)
                    Button("Active work", systemImage: "waveform.path.ecg") {
                        rememberReadingPlace(); showAgentWork = true; jump(to: "streaming")
                    }.disabled(!store.isAgentTurnActive)
                    Button("Latest", systemImage: "arrow.down.to.line") {
                        rememberReadingPlace(); followState.resume(); scrollToBottom()
                    }
                } label: { Label("Jump to", systemImage: "arrow.up.arrow.down") }
                Button("Find", systemImage: "magnifyingglass") { showingFind.toggle() }
                    #if os(iOS)
                    .keyboardShortcut("f", modifiers: .command)
                    #endif
                Spacer()
                if navigation.returnPlace != nil {
                    Button("Back to reading", systemImage: "arrow.uturn.backward") {
                        switch navigation.takeReturn() {
                        case .latest: followState.resume(); scrollToBottom()
                        case .item(let id): jump(to: id)
                        case nil: break
                        }
                    }
                }
            }.font(.caption).buttonStyle(.borderless)
            if showingFind {
                HStack {
                    TextField("Find in loaded conversation", text: $findQuery)
                        .textFieldStyle(.roundedBorder).onSubmit { find(1) }
                        // Typing straight after ⌘F must search, never land in the draft.
                        .focused(self.$findFieldFocused)
                        #if os(macOS)
                        .onExitCommand {
                            self.showingFind = false
                            // Hand the keyboard back to the composer instead of leaving no
                            // first responder behind.
                            Task { @MainActor in
                                await Task.yield()
                                NotificationCenter.default.post(name: .castRestoreComposerFocus, object: nil)
                            }
                        }
                        #endif
                        .onChange(of: findQuery) { _, _ in findIndex = -1; refreshFindMatches() }
                    Text(findQuery.trimmingCharacters(in: .whitespacesAndNewlines).count < 2 ? "2+ characters" : findMatches.isEmpty ? "No matches" : findIndex < 0 ? "\(findMatches.count) matches" : "\(min(findIndex + 1, findMatches.count))/\(findMatches.count)\(findMatches.count == 200 ? "+" : "")")
                        .font(.caption).monospacedDigit()
                    Button("Previous match", systemImage: "chevron.up") { find(-1) }.labelStyle(.iconOnly).disabled(findMatches.isEmpty)
                    Button("Next match", systemImage: "chevron.down") { find(1) }.labelStyle(.iconOnly).disabled(findMatches.isEmpty)
                }
                Text("Searches loaded message groups. Use workspace Search for older history.").font(.caption2).foregroundStyle(.secondary)
            }
            if let navigationNotice { Text(navigationNotice).font(.caption).foregroundStyle(.secondary) }
        }.padding(.horizontal, 12).padding(.vertical, 8).background(.regularMaterial)
    }

    @ViewBuilder
    private var emptyTranscriptView: some View {
        if case .loading = self.store.historySyncState {
            VStack(spacing: 10) {
                ProgressView()
                Text("Loading conversation…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        } else {
            ContentUnavailableView(
                "No messages yet",
                systemImage: "bubble.left",
                description: Text("Send a message to start this conversation."))
        }
    }

    @ViewBuilder
    private func itemView(_ item: TranscriptItem) -> some View {
        switch item {
        case let .daySeparator(_, date):
            DaySeparatorView(date: date)
        case let .toolRun(run):
            ToolRunView(run: run, isExpanded: self.expandedRuns.contains(run.id)) {
                withAnimation(.easeInOut(duration: 0.15)) {
                    if self.expandedRuns.contains(run.id) {
                        self.expandedRuns.remove(run.id)
                    } else {
                        self.expandedRuns.insert(run.id)
                    }
                }
            }
            .equatable()
        case let .group(group):
            let activity = group.isUser ? nil
                : self.store.activityForGroup(group.messages)
            MessageGroupView(
                group: group,
                agentName: self.store.agentDisplayName,
                agentIdentity: self.store.agentIdentity,
                gatewayURL: self.store.profile.gatewayURL,
                workspaceID: self.store.profile.id,
                agentID: self.store.selectedAgentID,
                onOpenMedia: { url in self.previewURL = url },
                onRetrySend: { messageID in self.store.retrySend(messageID: messageID) },
                onAskAbout: store.supportsSideChat && allowsSending && store.sideChat?.isBusy != true ? { text in
                    store.openSideChat(context: text)
                    showingSideChat = true
                } : nil,
                downloadAttachment: { [sessionKey = self.store.selectedSessionKey] attachment in
                    guard let sessionKey else { throw ArtifactTransferError.unavailable }
                    return try await self.store.fetchDeliverable(attachment.deliverable(sessionKey: sessionKey))
                },
                activity: activity,
                showsInlineActivity: self.showAgentWork,
                isActivitySelected: activity != nil && self.store.activityInspectorReplyID == activity?.id,
                onShowActivity: { id in
                    // Second tap on the open reply closes the inspector; another reply retargets it.
                    self.store.activityInspectorReplyID = self.store.activityInspectorReplyID == id ? nil : id
                })
                .equatable()
        }
    }
}

private struct HistorySyncBanner: View {
    let message: String
    let retryScheduled: Bool
    let retry: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90")
                .foregroundStyle(.orange)
            Text(self.message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button(self.retryScheduled ? "Retry now" : "Retry", action: self.retry)
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderless)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .combine)
    }
}

private struct LiveTranscriptTail: View {
    let store: ChatStore
    let showAgentWork: Bool
    let allowsSending: Bool

    private var turnPresentation: AgentTurnPresentation {
        AgentTurnPresentation(
            isActive: self.store.isAgentTurnActive,
            showDetails: self.showAgentWork,
            assistantText: self.store.streamingText,
            reasoningText: self.store.streamingReasoningText,
            toolName: self.store.activeToolName,
            workItems: self.store.activeWorkItems)
    }

    var body: some View {
        if self.turnPresentation.shouldRender {
            StreamingView(
                presentation: self.turnPresentation,
                agentName: self.store.agentDisplayName,
                agentIdentity: self.store.agentIdentity,
                gatewayURL: self.store.profile.gatewayURL,
                workspaceID: self.store.profile.id,
                agentID: self.store.selectedAgentID,
                // The Stop affordance rides the same anchor as "Thinking…": it exists
                // exactly as long as a turn the operator might want to kill exists.
                onStop: self.allowsSending && self.store.isAgentTurnActive && !self.store.isAbortingRun
                    ? { self.store.abortActiveRun() }
                    : nil)
                .id("streaming")
        }
    }
}

struct StreamingView: View {
    let presentation: AgentTurnPresentation
    let agentName: String
    let agentIdentity: AgentIdentity?
    let gatewayURL: URL
    let workspaceID: String
    let agentID: String
    /// Aborts the active run. Optional so read-only surfaces can omit the Stop affordance.
    var onStop: (() -> Void)?
    @State private var pulsing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !self.presentation.visibleAssistantText.isEmpty {
                AgentHeader(
                    name: self.agentName,
                    identity: self.agentIdentity,
                    gatewayURL: self.gatewayURL,
                    workspaceID: self.workspaceID,
                    agentID: self.agentID,
                    date: nil)
                MarkdownBody(text: self.presentation.visibleAssistantText).equatable()
            }
            if !self.presentation.visibleReasoningText.isEmpty {
                Text(self.presentation.visibleReasoningText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            ForEach(self.presentation.visibleWorkItems) { item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: item.isComplete ? "checkmark.circle" : "gearshape")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .font(.caption.weight(.medium))
                        if let detail = item.detail {
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .lineLimit(2)
                        }
                    }
                }
            }
            if self.presentation.showsActivityIndicator {
                HStack(spacing: 6) {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 6))
                        .foregroundStyle(.tint)
                        .opacity(self.pulsing ? 0.25 : 1)
                        .animation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true), value: self.pulsing)
                    Text(self.presentation.statusLabel)
                        .font(.caption)
                        .fontDesign(.rounded)
                        .foregroundStyle(.secondary)
                    if let onStop = self.onStop {
                        Button(action: onStop) {
                            Label("Stop", systemImage: "stop.circle.fill")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.red)
                        .help("Stop the running turn")
                        .accessibilityLabel("Stop the running turn")
                    }
                }
                .onAppear { self.pulsing = true }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One "Needs you" row for questions, approvals and secure entry waiting in this chat.
/// iOS opens a sheet so the choice is never a keyboard-anchored native menu; the Mac uses
/// an ordinary menu. Replaces the Mac's separate banners and their one-second timeline.
private struct PendingAttentionControl: View, Equatable {
    let store: ChatStore
    let storeIdentity: ObjectIdentifier
    @Binding var showingQuestions: Bool
    @Binding var showingApprovals: Bool
    @Binding var showingSecretRequests: Bool
    @State private var attentionDate = Date.now
    @State private var showingOptions = false
    @State private var destination: Destination?
    private enum Destination { case questions, approvals, secure }

    init(store: ChatStore, showingQuestions: Binding<Bool>, showingApprovals: Binding<Bool>, showingSecretRequests: Binding<Bool>) {
        self.store = store
        self.storeIdentity = ObjectIdentifier(store)
        self._showingQuestions = showingQuestions
        self._showingApprovals = showingApprovals
        self._showingSecretRequests = showingSecretRequests
    }

    // These bindings only deliver actions to this stable parent; their values don't
    // determine this row. Store observation and local expiry state still invalidate it.
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.storeIdentity == rhs.storeIdentity }

    private struct Summary: Equatable {
        let questions: Int
        let approvals: Int
        let secure: Bool
        var total: Int { questions + approvals + (secure ? 1 : 0) }
    }

    private func summary(at date: Date) -> Summary {
        Summary(questions: store.questionInbox.sorted.filter { $0.request.isPending(at: date) }.count,
                approvals: store.approvals.filter { ($0.expiresAtMs ?? .greatestFiniteMagnitude) > date.timeIntervalSince1970 * 1000 }.count,
                secure: store.secretRequests.contains { $0.isPendingSecret && $0.belongs(to: store.selectedSessionKey) })
    }

    var body: some View {
        #if os(macOS)
        let pending = summary(at: attentionDate)
        Group {
            if pending.total > 0 {
                Menu {
                    if pending.questions > 0 {
                        Button("\(pending.questions) question\(pending.questions == 1 ? "" : "s") waiting", systemImage: "questionmark.bubble.fill") {
                            showingQuestions = true
                        }.accessibilityIdentifier("chat-pending-questions")
                    }
                    if pending.approvals > 0 {
                        Button("\(pending.approvals) approval\(pending.approvals == 1 ? "" : "s")", systemImage: "checkmark.shield") {
                            showingApprovals = true
                        }.accessibilityIdentifier("chat-pending-approvals")
                    }
                    if pending.secure {
                        Button("Secure entry requested", systemImage: "lock.fill") {
                            showingSecretRequests = true
                        }.accessibilityIdentifier("chat-pending-secure-entry")
                    }
                } label: {
                    Label("Needs you (\(pending.total))", systemImage: "exclamationmark.bubble")
                        .foregroundStyle(CastBrand.accent)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityIdentifier("chat-pending-attention-menu")
                .accessibilityValue("\(pending.questions) question\(pending.questions == 1 ? "" : "s"), \(pending.approvals) approval\(pending.approvals == 1 ? "" : "s")" + (pending.secure ? ", secure entry requested" : ""))
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.regularMaterial)
            }
        }
        .task { await self.trackExpiry() }
        #else
        let pending = summary(at: attentionDate)
        Group {
            if pending.total > 0 {
                Button { showingOptions = true } label: {
                    Label("Needs you (\(pending.total))", systemImage: "exclamationmark.bubble")
                        .frame(minHeight: 44)
                }
                .accessibilityIdentifier("chat-pending-attention-menu")
                .accessibilityValue("\(pending.questions) questions, \(pending.approvals) approvals" + (pending.secure ? ", secure entry requested" : ""))
                .font(.caption)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.regularMaterial)
            }
        }
        .sheet(isPresented: $showingOptions, onDismiss: {
            // Route only after the chooser has finished dismissing, so it never
            // competes with the destination sheet for the same presentation.
            let selected = destination
            destination = nil
            switch selected {
            case .questions: showingQuestions = true
            case .approvals: showingApprovals = true
            case .secure: showingSecretRequests = true
            case nil: break
            }
        }) {
            NavigationStack {
                List {
                    let current = summary(at: attentionDate)
                    if current.questions > 0 {
                        Button("\(current.questions) question\(current.questions == 1 ? "" : "s") waiting", systemImage: "questionmark.bubble.fill") {
                            destination = .questions; showingOptions = false
                        }.accessibilityIdentifier("chat-pending-questions")
                    }
                    if current.approvals > 0 {
                        Button("\(current.approvals) approval\(current.approvals == 1 ? "" : "s")", systemImage: "checkmark.shield") {
                            destination = .approvals; showingOptions = false
                        }.accessibilityIdentifier("chat-pending-approvals")
                    }
                    if current.secure {
                        Button("Secure entry requested", systemImage: "lock.fill") {
                            destination = .secure; showingOptions = false
                        }.accessibilityIdentifier("chat-pending-secure-entry")
                    }
                    if current.total == 0 { Text("Nothing waiting for you.").foregroundStyle(.secondary) }
                }
                .navigationTitle("Needs you")
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showingOptions = false } } }
            }
            .presentationDetents([.medium, .large])
        }
        .task { await self.trackExpiry() }
        #endif
    }

    /// Re-renders only when an expiry actually changes what is waiting.
    private func trackExpiry() async {
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            let now = Date.now
            if summary(at: now) != summary(at: attentionDate) { attentionDate = now }
        }
    }
}

#if os(iOS)
/// The field observes every edit. The surrounding photo picker, menus and voice
/// controls only need to know when the draft crosses the sendable boundary.
/// Bind each editor to its own session so a late edit can't overwrite another chat.
@MainActor
@Observable
final class IOSComposerDraft {
    private let store: ChatStore
    let sessionKey: String?
    private(set) var hasContent: Bool
    var text: String {
        didSet {
            let sendable = Self.containsContent(text)
            if hasContent != sendable { hasContent = sendable }
            if let sessionKey { store.setDraft(text, forSession: sessionKey) }
        }
    }

    init(store: ChatStore) {
        self.store = store
        let key = store.selectedSessionKey
        self.sessionKey = key
        let saved = key.map { store.draft(forSession: $0) } ?? ""
        self.text = saved
        self.hasContent = Self.containsContent(saved)
    }

    private static func containsContent(_ text: String) -> Bool {
        text.rangeOfCharacter(from: .whitespacesAndNewlines.inverted) != nil
    }
}
#endif

struct Composer: View, Equatable {
    let store: ChatStore
    var allowsSending = true
    /// Owned by `ChatView`: the detached composer resizes the transcript's actual frame, so
    /// the transcript has to know when the keyboard arrives in order to re-anchor.
    @FocusState.Binding var focused: Bool
    @State private var model: ComposerModel
    private let storeIdentity: ObjectIdentifier
    /// Snapshot focus for Equatable: comparing the live Binding on both sides reads the
    /// same new value and can suppress the update that dismisses the field's keyboard.
    private let focusSnapshot: Bool
    /// Imports chosen but not yet attached. Owned per store rather than per view, so it
    /// survives leaving and reopening a conversation.
    private let imports: ComposerImportQueue
    #if os(iOS)
    @State private var editorDraft: IOSComposerDraft
    private var draft: String {
        get { self.editorDraft.text }
        nonmutating set { self.editorDraft.text = newValue }
    }
    private var hasDraftContent: Bool { self.editorDraft.hasContent }
    #else
    @State private var draft = ""
    private var hasDraftContent: Bool { !self.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    #endif
    @State private var importing = false
    @State private var importTarget: ChatStore.AttachmentDraftTarget?
    @State private var confirmingDelivery = false
    @State private var dropTargeted = false
    @StateObject private var voiceRecorder = VoiceRecorderController()
    @StateObject private var dictation = LocalDictation()
    @AppStorage("dictationCorrections") private var dictationCorrections = DictationDraft.defaultCorrections
    /// Resolved at launch by `ComposerPreferences.migrate`; the `true` fallback only applies
    /// if that never ran, and then errs toward keeping the controls someone may rely on.
    @AppStorage(ComposerPreferences.showsModelControlsKey) private var showsModelControls = true
    /// Model settings opened from the menu while the inline control is hidden. Captured on
    /// tap so a selection change behind the sheet cannot redirect a model request.
    @State private var menuModelSettingsSession: String?
    @Environment(\.scenePhase) private var composerScenePhase
    #if os(macOS)
    @StateObject private var desktopAccess = DesktopAccess()
    @State private var showingDictationSetup = false
    @State private var showingDesktopPicker = false
    #endif
    #if os(macOS)
    @State private var pasteMonitor: Any?
    @State private var measuredTextHeight: CGFloat = 18
    /// Whether the AppKit editor is first responder. The shared `FocusState` binding can't
    /// observe an `NSViewRepresentable`, so the Mac focus ring reads this instead.
    @State private var editorFocused = false
    #endif

    init(
        store: ChatStore,
        allowsSending: Bool = true,
        focused: FocusState<Bool>.Binding)
    {
        self.store = store
        self.allowsSending = allowsSending
        self._focused = focused
        self.focusSnapshot = focused.wrappedValue
        self._model = State(wrappedValue: ComposerModel(store: store))
        #if os(iOS)
        self._editorDraft = State(wrappedValue: IOSComposerDraft(store: store))
        #endif
        self.storeIdentity = ObjectIdentifier(store)
        self.imports = ComposerImportQueue.queue(for: store)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.storeIdentity == rhs.storeIdentity && lhs.allowsSending == rhs.allowsSending
            && lhs.focusSnapshot == rhs.focusSnapshot
    }
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var composerVerticalSizeClass
    @Environment(\.horizontalSizeClass) private var composerHorizontalSizeClass
    @Environment(\.dynamicTypeSize) private var composerDynamicTypeSize
    @State private var sendPulse = 0
    @State private var showingPhotos = false
    @State private var selectedPhotos: [PhotosPickerItem] = []
    /// The draft the photo picker was opened for. Like `importTarget` for files, it is
    /// captured before the picker appears so a selection change behind the picker cannot
    /// redirect the photos.
    @State private var photoTarget: ChatStore.AttachmentDraftTarget?
    /// Whether the keyboard should come back when the model sheet closes.
    @State private var refocusAfterModelSheet = false
    @State private var expandedDraft = false
    #endif

    private var hasPendingModelChange: Bool {
        self.model.selectedSessionKey.map { self.store.pendingModelChanges[$0] != nil } ?? false
    }

    private var showsInlineModelControl: Bool {
        ComposerPreferences.showsInlineControl(
            optedIn: self.showsModelControls,
            hasPendingChange: self.hasPendingModelChange)
    }

    /// The model sheet stays one menu away even with the inline control hidden, and the
    /// opt-in is its own toggle so quiet writing never costs access.
    @ViewBuilder
    private var modelControlsMenuSection: some View {
        Section {
            Button("Model & Reasoning…", systemImage: "slider.horizontal.3") {
                self.menuModelSettingsSession = self.model.selectedSessionKey
            }
            .disabled(self.model.selectedSessionKey == nil)
            Toggle(isOn: self.$showsModelControls) {
                Label("Show Model Controls in Composer", systemImage: "rectangle.bottomthird.inset.filled")
            }
        }
    }

    private var sendDisabled: Bool {
        !self.allowsSending || self.dictation.phase != .idle || self.waitingForImports
            || (!self.hasDraftContent
                && self.model.pendingAttachments.isEmpty)
    }

    /// An import for this draft is still being prepared. Sending now would let it land in the
    /// draft after its message had gone, so every send path waits (button, Return, voice).
    private var waitingForImports: Bool {
        #if os(iOS)
        self.imports.hasPreparing(for: self.store.attachmentDraftTarget)
        #else
        false
        #endif
    }

    #if os(macOS)
    /// Explicit composer height driven by the field editor's actual laid-out text: one line
    /// minimum, grows with hard newlines AND soft wraps, capped at 12 rows. Beyond that
    /// NSTextView's internal scroll takes over so the transcript never gets pushed up.
    private var macOSComposerHeight: CGFloat {
        let lineHeight: CGFloat = 18
        let maxRows: CGFloat = 12
        let insets = ComposerNSTextView.textInset.height * 2
        let usable = max(lineHeight, self.measuredTextHeight)
        let capped = min(usable, lineHeight * maxRows)
        return capped + insets
    }
    #endif

    var body: some View {
        #if DEBUG
        ChatViewRenderProbe.composerEvaluated?()
        #endif
        return VStack(alignment: .leading, spacing: 4) {
            self.inputCard
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .padding(.top, 4)
        .onAppear { self.restoreDraft() }
        .sheet(isPresented: Binding(
            get: { self.menuModelSettingsSession != nil },
            set: { if !$0 { self.menuModelSettingsSession = nil } }))
        {
            if let key = self.menuModelSettingsSession {
                SessionModelSettingsView(store: self.store, sessionKey: key)
            }
        }
        #if os(iOS)
        .onChange(of: self.menuModelSettingsSession != nil) { _, presented in
            self.modelSheetPresentationChanged(presented)
        }
        #endif
        .onChange(of: self.model.selectedSessionKey) { _, _ in
            // The outgoing session's draft is already persisted keystroke-by-keystroke;
            // only the incoming session's saved text needs to be restored here. A voice
            // capture is context-bound to the chat it was recorded in, so discard it.
            self.restoreDraft()
            self.voiceRecorder.cancel()
            self.dictation.cancel()
            #if os(macOS)
            self.desktopAccess.stop()
            #endif
        }
        #if os(macOS)
        .onChange(of: self.draft) { _, text in
            guard let key = self.model.selectedSessionKey else { return }
            self.store.setDraft(text, forSession: key)
        }
        #endif
        .onChange(of: self.voiceRecorder.failureMessage) { _, message in
            guard let message else { return }
            self.store.showError(message)
            self.voiceRecorder.clearFailureMessage()
        }
        .onChange(of: self.dictation.output) { _, output in
            guard let output else { return }
            defer { self.dictation.output = nil }
            guard output.conversation == self.model.selectedSessionKey else { return }
            self.draft = DictationDraft.inserting(DictationDraft.corrected(output.text, rules: self.dictationCorrections), into: self.draft)
        }
        .onChange(of: self.dictation.failure) { _, error in
            if let error { self.store.showError(error); self.dictation.failure = nil }
        }
        .onChange(of: self.composerScenePhase) { _, phase in
            if phase == .background { self.dictation.cancel() }
        }
        .onDisappear {
            self.voiceRecorder.cancel()
            self.dictation.cancel()
            #if os(macOS)
            self.desktopAccess.stop()
            #endif
        }
        .onDrop(of: [.fileURL, .image], isTargeted: self.$dropTargeted) { providers in
            self.importDroppedProviders(providers)
        }
        #if os(macOS)
        .sheet(isPresented: self.$showingDictationSetup) { DictationSetupView() }
        .sheet(isPresented: self.$showingDesktopPicker) {
            DesktopWindowPicker(access: self.desktopAccess) { window, interact in
                let session = self.model.selectedSessionKey
                Task {
                    do {
                        let attachment = try await self.desktopAccess.begin(window: window, interact: interact, conversation: session ?? "")
                        guard session == self.model.selectedSessionKey else { self.desktopAccess.stop(); return }
                        for existing in self.model.pendingAttachments where existing.fileName == "Cast-window-context.txt" { self.store.removeAttachment(id: existing.id) }
                        self.store.addAttachments([attachment])
                    } catch { self.store.showError(error.localizedDescription) }
                }
            }
        }
        .onAppear { self.installPasteMonitor() }
        .onDisappear {
            if let monitor = self.pasteMonitor {
                NSEvent.removeMonitor(monitor)
                self.pasteMonitor = nil
            }
        }
        #endif
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in self.dictation.cancel() }
        .sensoryFeedback(.impact(weight: .light), trigger: self.sendPulse)
        .photosPicker(
            isPresented: self.$showingPhotos,
            selection: self.$selectedPhotos,
            maxSelectionCount: AttachmentLimits.maxFiles,
            matching: .any(of: [.images, .videos]),
            preferredItemEncoding: .automatic)
        .onChange(of: self.selectedPhotos) { _, items in
            guard !items.isEmpty else { return }
            self.selectedPhotos = []
            let target = self.photoTarget ?? self.store.attachmentDraftTarget
            self.photoTarget = nil
            self.imports.clearFailures(for: target)
            let importID = self.imports.begin(
                title: items.count == 1 ? "Photo or video" : "\(items.count) photos and videos",
                symbol: "photo",
                target: target)
            let task = Task { await self.importPhotos(items, target: target, importID: importID) }
            self.imports.attach(task, to: importID)
        }
        #endif
        .fileImporter(
            isPresented: self.$importing,
            allowedContentTypes: [.image, .pdf, .plainText, .data],
            allowsMultipleSelection: true)
        { result in
            let target = self.importTarget
            self.importTarget = nil
            if case let .success(urls) = result, let target {
                #if os(iOS)
                self.importFiles(urls, target: target)
                #else
                for url in urls { self.store.addAttachment(url: url, target: target) }
                #endif
            } else if case let .failure(error) = result { self.store.showError(error.localizedDescription) }
        }
        .confirmationDialog(
            "Deliver this reply through the session's external channel?",
            isPresented: self.$confirmingDelivery,
            titleVisibility: .visible)
        {
            Button("Deliver externally", role: .destructive) { self.performSend(deliver: true) }
            Button("Keep in Cast") { self.performSend(deliver: false) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This may send the agent's response to iMessage, Telegram, or another linked channel.")
        }
        .alert("Cast", isPresented: Binding(
            get: { self.model.lastError != nil },
            set: { if !$0 { self.store.clearError() } }))
        {
            // context_length is a dead end without this: the one-tap compact turns the
            // failure alert into the fix (sessions.compact, then a history reload).
            if let key = self.model.contextCompactionOfferKey {
                Button("Compact Conversation") { self.store.compactSession(key) }
            }
            Button("OK") { self.store.clearError() }
        } message: {
            Text(self.model.lastError ?? "Unknown error")
        }
    }

    private var dictationStatusRow: some View {
        HStack {
            if self.dictation.phase == .recording { Image(systemName: "record.circle").foregroundStyle(.red) }
            else { ProgressView().controlSize(.small) }
            Text(self.dictation.status).font(.caption)
            Spacer()
            if self.dictation.phase == .recording { Button("Finish") { self.dictation.finish() } }
            Button("Cancel") { self.dictation.cancel() }
        }.padding(.horizontal, 12).padding(.top, 8)
    }

    #if os(iOS)
    /// Two rows inside one card: the message on top, every control on the bottom edge where
    /// a thumb already is. Attachments, imports and the external-delivery state sit above
    /// the message and take no space when there is nothing to show.
    private var inputCard: some View {
        let target = self.store.attachmentDraftTarget
        let capturing = self.voiceRecorder.isCapturing
        return VStack(alignment: .leading, spacing: 0) {
            ComposerAttachmentTray(
                attachments: self.model.pendingAttachments,
                imports: self.imports.items(for: target),
                upload: self.store.currentUploadProgress,
                deliversExternally: self.model.deliverExternally,
                onRemove: { self.store.removeAttachment(id: $0.id) },
                onCancelImport: { self.imports.cancel($0) },
                onCancelUpload: { self.store.cancelCurrentUploads() },
                onDisableExternalDelivery: { self.store.deliverExternally = false })
            if self.dictation.phase != .idle {
                self.dictationStatusRow
            }
            if self.voiceRecorder.stoppedAtLimit, case .preview = self.voiceRecorder.state {
                VoiceLimitNotice()
                    .padding(.top, 8)
            }
            if case let .preview(recording) = self.voiceRecorder.state {
                VoicePreviewRow(
                    recording: recording,
                    onDelete: { self.voiceRecorder.cancel() },
                    onSend: { self.sendVoiceMessage() })
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
            } else {
                Group {
                    if capturing {
                        VoiceRecordingIndicator(controller: self.voiceRecorder)
                    } else {
                        HStack(alignment: .top, spacing: 4) {
                            self.messageField
                            if self.focused && self.showsModelControls {
                                Button {
                                    self.expandedDraft.toggle()
                                } label: {
                                    Image(systemName: self.expandedDraft
                                        ? "arrow.down.right.and.arrow.up.left"
                                        : "arrow.up.left.and.arrow.down.right")
                                        .font(.footnote)
                                        .frame(width: 44, height: 44)
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel(self.expandedDraft ? "Reduce writing area" : "Expand writing area")
                                .accessibilityIdentifier("composer-expand-draft")
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                HStack(spacing: 2) {
                    self.addMenu
                        .opacity(capturing ? 0 : 1)
                        .allowsHitTesting(!capturing)
                        .accessibilityHidden(capturing)
                    if self.showsInlineModelControl {
                        ComposerModelIndicator(store: self.store, style: .toolbar) { presented in
                            self.modelSheetPresentationChanged(presented)
                        }
                        .opacity(capturing ? 0 : 1)
                        .allowsHitTesting(!capturing)
                        .accessibilityHidden(capturing)
                    } else if !capturing {
                        ComposerModelName(store: self.store)
                    }
                    Spacer(minLength: 0)
                    Button { self.focused = false } label: {
                        Image(systemName: "keyboard.chevron.compact.down")
                            .font(.system(size: 19))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .disabled(!self.focused)
                    .opacity(capturing || !self.focused ? 0 : 1)
                    .allowsHitTesting(!capturing && self.focused)
                    .accessibilityHidden(capturing || !self.focused)
                    .accessibilityLabel("Hide keyboard")
                    .accessibilityIdentifier("composer-hide-keyboard")
                    if self.allowsSending {
                        // One structural slot in both states, so the in-flight hold gesture
                        // survives the idle → recording swap of the row above.
                        VoiceRecordButton(controller: self.voiceRecorder)
                            .disabled(self.dictation.phase != .idle)
                    }
                    // Hidden rather than removed while recording: removing it would slide
                    // the microphone sideways under the finger that is holding it.
                    self.sendButton
                        .opacity(capturing ? 0 : 1)
                        .allowsHitTesting(!capturing)
                        .accessibilityHidden(capturing)
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 2)
            }
        }
        .background(
            GlassCapsule()
                .overlay {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(CastBrand.accent.opacity(self.dropTargeted ? 1 : self.focused ? 0.65 : 0.15),
                                      lineWidth: self.dropTargeted ? 2 : 1)
                        .allowsHitTesting(false)
                })
    }

    /// The single entry point for everything that can be added to a message. Only sources
    /// this build can really attach are listed.
    private var addMenu: some View {
        Menu {
            Section {
                Button("Photos & Videos", systemImage: "photo.on.rectangle") {
                    self.photoTarget = self.store.attachmentDraftTarget
                    self.showingPhotos = true
                }
                Button("Files", systemImage: "folder") {
                    self.importTarget = self.store.attachmentDraftTarget
                    self.importing = true
                }
                Button("Paste Image", systemImage: "doc.on.clipboard") {
                    self.importFromUIPasteboard()
                }
            }
            if self.allowsSending {
                Section {
                    Button(
                        self.dictation.phase == .recording ? "Finish Dictation" : "Dictate into Draft",
                        systemImage: "waveform.badge.mic")
                    {
                        if self.dictation.phase == .recording { self.dictation.finish() }
                        else if let context = self.model.selectedSessionKey { self.dictation.start(context: context) }
                    }
                    .disabled(self.dictation.phase == .preparing || self.dictation.phase == .transcribing)
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                    Toggle(isOn: Binding(
                        get: { self.model.deliverExternally },
                        set: { self.store.deliverExternally = $0 }))
                    {
                        Label("Deliver Replies Externally", systemImage: "paperplane")
                    }
                }
            }
            self.modelControlsMenuSection
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 36, height: 36)
                .frame(width: ComposerSendGate.minimumHitTarget, height: ComposerSendGate.minimumHitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Add photos, files, or options")
        .accessibilityIdentifier("composer-add-menu")
    }

    private func modelSheetPresentationChanged(_ presented: Bool) {
        if presented {
            self.refocusAfterModelSheet = self.focused
        } else if self.refocusAfterModelSheet {
            self.refocusAfterModelSheet = false
            self.focused = true
        }
    }

    private var draftLineRange: ClosedRange<Int> {
        let usual = ComposerLayout.maximumLines(
            verticalCompact: self.composerVerticalSizeClass == .compact,
            regularWidth: self.composerHorizontalSizeClass == .regular,
            accessibilitySize: self.composerDynamicTypeSize.isAccessibilitySize)
        guard self.expandedDraft && self.focused && self.showsModelControls else { return 1...usual }
        // On a short landscape screen keep the transcript reachable even when expanded.
        let limit = self.composerVerticalSizeClass == .compact ? 3 : min(12, usual + 3)
        return 3...limit
    }

    private var messageField: some View {
        IOSDraftField(editor: self.editorDraft)
            .focused(self.$focused)
            .onSubmit { self.sendDraft() }
            .onAppear { self.focused = true }
            .lineLimit(self.draftLineRange)
            .padding(.vertical, 8)
    }

    private struct IOSDraftField: View {
        @Bindable var editor: IOSComposerDraft

        var body: some View {
            TextField("Message the fleet…", text: $editor.text, axis: .vertical)
                .accessibilityIdentifier("composer-message-field")
                .textFieldStyle(.plain)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
    #endif

    #if os(macOS)
    /// The same calm two-row card as iOS: the draft gets the full width, and everything
    /// that can be added to it lives behind one "+" menu in the row beneath.
    private var inputCard: some View {
        let capturing = self.voiceRecorder.isCapturing
        return VStack(alignment: .leading, spacing: 0) {
            ComposerAttachmentTray(
                attachments: self.model.pendingAttachments,
                imports: self.imports.items(for: self.store.attachmentDraftTarget),
                upload: self.store.currentUploadProgress,
                deliversExternally: self.model.deliverExternally,
                onRemove: { attachment in
                    self.store.removeAttachment(id: attachment.id)
                    if attachment.fileName == "Cast-window-context.txt" { self.desktopAccess.stop() }
                },
                onCancelImport: { self.imports.cancel($0) },
                onCancelUpload: { self.store.cancelCurrentUploads() },
                onDisableExternalDelivery: { self.store.deliverExternally = false })
            if self.dictation.phase != .idle {
                self.dictationStatusRow
            }
            if let window = self.desktopAccess.activeWindow {
                HStack {
                    Image(systemName: "macwindow")
                    Text("\(window.app_name) · \(self.desktopAccess.mode == "interact" ? "Interaction enabled" : "Inspect only")").font(.caption)
                    Spacer()
                    Button("Stop access", role: .destructive) { self.desktopAccess.stop(); if self.store.isAgentTurnActive { self.store.abortActiveRun() } }
                }.padding(.horizontal, 12).padding(.top, 8)
            }
            if self.voiceRecorder.stoppedAtLimit, case .preview = self.voiceRecorder.state {
                VoiceLimitNotice()
                    .padding(.top, 8)
            }
            if case let .preview(recording) = self.voiceRecorder.state {
                VoicePreviewRow(
                    recording: recording,
                    onDelete: { self.voiceRecorder.cancel() },
                    onSend: { self.sendVoiceMessage() })
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            } else {
                Group {
                    if capturing {
                        VoiceRecordingIndicator(controller: self.voiceRecorder)
                    } else {
                        self.messageEditor
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                HStack(spacing: 6) {
                    self.macAddMenu
                        .opacity(capturing ? 0 : 1)
                        .allowsHitTesting(!capturing)
                        .accessibilityHidden(capturing)
                    if self.showsInlineModelControl {
                        ComposerModelIndicator(store: self.store, style: .toolbar)
                            .opacity(capturing ? 0 : 1)
                            .allowsHitTesting(!capturing)
                            .accessibilityHidden(capturing)
                    } else if !capturing {
                        ComposerModelName(store: self.store)
                    }
                    Spacer(minLength: 0)
                    if self.allowsSending {
                        // One structural slot in both states, so the in-flight hold gesture
                        // survives the idle → recording swap of the row above.
                        VoiceRecordButton(controller: self.voiceRecorder)
                            .disabled(self.dictation.phase != .idle)
                    }
                    self.sendButton
                        .opacity(capturing ? 0 : 1)
                        .allowsHitTesting(!capturing)
                        .accessibilityHidden(capturing)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
        }
        .background(
            GlassCapsule()
                .overlay {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(CastBrand.accent.opacity(self.dropTargeted ? 1 : self.editorFocused ? 0.65 : 0.15),
                                      lineWidth: self.dropTargeted ? 2 : 1)
                        .allowsHitTesting(false)
                })
        // Shortcuts on items inside a closed in-window menu never fire, so dictation keeps
        // its own always-present target.
        .background {
            if self.allowsSending {
                Button("Dictate into Draft") { self.toggleDictation() }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                    .disabled(!self.dictationAvailable)
                    .focusable(false)
                    .opacity(0)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
        }
    }

    /// Dictation and a voice message both need the microphone; neither may start over the other.
    private var dictationAvailable: Bool {
        guard self.dictation.phase != .preparing, self.dictation.phase != .transcribing,
              !self.voiceRecorder.isCapturing else { return false }
        if case .preview = self.voiceRecorder.state { return false }
        return true
    }

    private func toggleDictation() {
        if self.dictation.phase == .recording { self.dictation.finish() }
        else if let context = self.model.selectedSessionKey { self.dictation.start(context: context) }
    }

    /// Everything that can be added to a Mac message, in one place. Only sources this build
    /// can really attach are listed.
    private var macAddMenu: some View {
        Menu {
            Section {
                Button("Files…", systemImage: "folder") {
                    self.importTarget = self.store.attachmentDraftTarget; self.importing = true
                }
                Button("Paste Image", systemImage: "doc.on.clipboard") {
                    _ = self.importFromGeneralPasteboard()
                }
                Button("Attach a Window…", systemImage: "macwindow") { self.showingDesktopPicker = true }
                    .disabled(!self.allowsSending || self.dictation.phase != .idle)
            }
            if self.allowsSending {
                Section {
                    Button(
                        self.dictation.phase == .recording ? "Finish Dictation (⇧⌘D)" : "Dictate into Draft (⇧⌘D)",
                        systemImage: "waveform.badge.mic")
                    { self.toggleDictation() }
                    .disabled(!self.dictationAvailable)
                    Button("Dictation Setup…", systemImage: "gearshape") { self.showingDictationSetup = true }
                    Toggle(isOn: Binding(
                        get: { self.model.deliverExternally },
                        set: { self.store.deliverExternally = $0 }))
                    {
                        Label("Deliver Replies Externally", systemImage: "paperplane")
                    }
                }
            }
            self.modelControlsMenuSection
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Add files, a window or dictation")
        .accessibilityLabel("Add files, a window, or options")
        .accessibilityIdentifier("composer-add-menu")
    }

    private var messageEditor: some View {
        // NSTextView representable so we control the insets ourselves; a SwiftUI
        // placeholder overlaid at the same origin lines up 1:1 with the caret.
        // Explicit height off the draft (line count) drives the scroll container
        // above a twelve-row ceiling.
        ZStack(alignment: .topLeading) {
            if self.draft.isEmpty {
                Text("Message the fleet…")
                    .foregroundStyle(.secondary)
                    .padding(.leading, ComposerNSTextView.textInset.width)
                    .padding(.top, ComposerNSTextView.textInset.height)
                    .allowsHitTesting(false)
            }
            ComposerNSTextView(
                text: self.$draft,
                onEditingChange: { self.focused = $0 },
                onCommit: { self.sendDraft() },
                onMeasuredHeightChange: { self.measuredTextHeight = $0 },
                onFocusChange: { focused in
                    // First-responder changes can happen inside a SwiftUI update pass.
                    DispatchQueue.main.async {
                        if self.editorFocused != focused { self.editorFocused = focused }
                    }
                })
            .onAppear { self.installDiagnosticDraftIfRequested() }
            .onPasteCommand(of: [.image, .fileURL]) { _ in
                _ = self.importFromGeneralPasteboard()
            }
        }
        .frame(height: self.macOSComposerHeight)
        .animation(.easeOut(duration: 0.12), value: self.macOSComposerHeight)
    }
    #endif

    #if os(iOS)
    private static let sendButtonSide: CGFloat = 34
    #else
    private static let sendButtonSide: CGFloat = 28
    #endif

    private var sendButton: some View {
        Button(action: self.sendDraft) {
            ZStack {
                Circle()
                    .fill(self.sendDisabled ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.tint))
                Image(systemName: "arrow.up")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(self.sendDisabled ? AnyShapeStyle(.secondary) : AnyShapeStyle(CastBrand.onAccent))
            }
            .frame(width: Self.sendButtonSide, height: Self.sendButtonSide)
            #if os(iOS)
            // The circle stays compact; the hit area meets the 44pt minimum.
            .frame(width: ComposerSendGate.minimumHitTarget, height: ComposerSendGate.minimumHitTarget)
            .contentShape(Rectangle())
            #else
            .contentShape(Circle())
            #endif
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .padding(.vertical, 4)
        #endif
        .disabled(self.sendDisabled)
        .accessibilityLabel("Send message")
        .accessibilityHint(self.waitingForImports ? ComposerSendGate.waitingMessage : "")
    }

    private func restoreDraft() {
        #if os(iOS)
        self.editorDraft = IOSComposerDraft(store: self.store)
        #else
        guard let key = self.model.selectedSessionKey else { return }
        self.draft = self.store.draft(forSession: key)
        #endif
    }

    private func installDiagnosticDraftIfRequested() {
        #if os(macOS) && DEBUG
        guard self.draft.isEmpty,
              let rawCount = ProcessInfo.processInfo.environment["CAST_COMPOSER_PREFILL_CHARACTERS"],
              let requestedCount = Int(rawCount),
              requestedCount > 0
        else { return }

        let characterCount = min(requestedCount, 200_000)
        let phrase = "Cast layout diagnostic text measurement. "
        let repetitions = (characterCount / phrase.count) + 1
        self.draft = String(String(repeating: phrase, count: repetitions).prefix(characterCount))
        #endif
    }

    private func sendDraft() {
        guard self.allowsSending, self.dictation.phase == .idle, !self.waitingForImports else { return }
        guard !self.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !self.model.pendingAttachments.isEmpty else { return }
        if self.model.deliverExternally {
            self.confirmingDelivery = true
        } else {
            self.performSend(deliver: false)
        }
    }

    /// Promotes the voice preview into a pending attachment and pushes it through the
    /// exact draft/send path images use, so frame validation and the external-delivery
    /// confirmation both still apply.
    private func sendVoiceMessage() {
        // Keep the preview: promoting it now would strand it beside an unfinished import.
        guard !self.waitingForImports else {
            self.store.showError(ComposerSendGate.waitingMessage)
            return
        }
        do {
            let attachment = try self.voiceRecorder.makeAttachment()
            self.store.addAttachments([attachment])
            self.sendDraft()
        } catch VoiceRecordingError.nothingToAttach {
            // A rapid second tap on Send races the preview → idle reset; the first tap
            // already handled the recording, so there is nothing to report.
        } catch {
            self.store.showError(error.localizedDescription)
        }
    }

    private func performSend(deliver: Bool) {
        guard self.dictation.phase == .idle else { return }
        let text = self.draft
        #if os(iOS)
        let target = self.store.attachmentDraftTarget
        #endif
        guard self.store.send(text, deliver: deliver) else { return }
        self.draft = ""
        #if os(iOS)
        self.imports.clearFailures(for: target)
        self.sendPulse += 1
        // iOS 17+ TextField(axis: .vertical) does not re-render when the binding is
        // cleared while the field is focused — the internal UITextView keeps the sent
        // text visible. Blipping focus on the next runloop forces SwiftUI to rebind and
        // the UITextView picks up the empty string. Refocus immediately so the keyboard
        // does not dismiss between sends.
        self.focused = false
        DispatchQueue.main.async {
            self.focused = true
        }
        #endif
    }

    #if os(iOS)
    /// Prepares one picker selection as a single tile in the tray. The tile is the source of
    /// truth for cancellation: once it is gone, nothing from this batch is attached.
    private func importPhotos(_ items: [PhotosPickerItem], target: ChatStore.AttachmentDraftTarget, importID: UUID) async {
        var prepared: [PreparedAttachment] = []
        var failures: [String] = []
        var committed = false
        defer { if !committed { prepared.forEach { $0.removeOwnedFile() } } }
        /// Attachments already in the destination draft, when it is still the one on screen.
        /// After a switch the store re-validates the whole batch on delivery instead.
        func existing() -> [PreparedAttachment] {
            self.store.attachmentDraftTarget == target ? self.model.pendingAttachments : []
        }
        for (index, item) in items.enumerated() {
            guard !Task.isCancelled, self.imports.isPreparing(importID) else { return }
            if items.count > 1 {
                self.imports.retitle(importID, "Preparing \(index + 1) of \(items.count)")
            }
            do {
                if item.supportedContentTypes.contains(where: { VideoAttachments.isVideo($0) }) {
                    guard let video = try await item.loadTransferable(type: PickedVideoAttachment.self) else {
                        throw VideoAttachments.ImportError.invalidVideo
                    }
                    prepared.append(video.attachment)
                    do {
                        try Task.checkCancellation()
                        try AttachmentProcessor.validateFrame(message: "", attachments: existing() + prepared)
                    } catch { prepared.removeLast().removeOwnedFile(); throw error }
                    continue
                }
                guard let data = try await item.loadTransferable(type: Data.self) else {
                    throw AttachmentError.unreadable
                }
                guard !Task.isCancelled else { return }
                let type = item.supportedContentTypes.first(where: { $0.conforms(to: .image) })
                let ext = type?.preferredFilenameExtension ?? "jpg"
                let name = "Photo \(index + 1).\(ext)"
                let attachment = try await Task.detached(priority: .userInitiated) {
                    try AttachmentProcessor.prepareImage(data: data, fileName: name)
                }.value
                guard !Task.isCancelled else { return }
                try AttachmentProcessor.validateFrame(message: "", attachments: existing() + prepared + [attachment])
                prepared.append(attachment)
            } catch {
                guard !Task.isCancelled else { return }
                failures.append(error.localizedDescription)
            }
        }
        guard !Task.isCancelled, self.imports.isPreparing(importID) else { return }
        // Delivered to the draft they were picked for, even if the operator has moved on;
        // that draft validates the batch and its answer settles this tile.
        let outcome = self.store.deliverPreparedAttachments(prepared, target: target)
        committed = true
        var notAttached = failures.count
        if outcome != .accepted { notAttached += prepared.count }
        if let first = outcome.failureMessage ?? failures.first {
            self.imports.retitle(importID, notAttached == 1 ? "1 item not attached" : "\(notAttached) items not attached")
            self.imports.fail(importID, message: first)
        } else {
            self.imports.finish(importID)
        }
    }

    /// Files prepare off the main actor behind a visible, cancellable tile and land in the
    /// draft that was on screen when the picker opened.
    private func importFiles(_ urls: [URL], target: ChatStore.AttachmentDraftTarget) {
        self.imports.clearFailures(for: target)
        let store = self.store
        for url in urls {
            self.imports.enqueue(
                title: url.lastPathComponent,
                symbol: "doc",
                target: target,
                work: { try await AttachmentProcessor.prepareForSending(url: url) },
                deliver: { (attachment: PreparedAttachment) -> ChatStore.AttachmentDeliveryOutcome in
                    store.deliverPreparedAttachments([attachment], target: target)
                })
        }
    }
    #endif

    // MARK: - Pasteboard and drag-and-drop import

    #if os(macOS)
    /// SwiftUI's onPasteCommand never fires while the TextField's AppKit field editor is
    /// first responder, so Cmd+V is intercepted app-locally. Returning true consumes the
    /// event (image/file attached); false lets the text view paste text as always.
    /// Enter handling lives in ComposerNSTextView's doCommandBy delegate — the global
    /// monitor's `firstResponder is NSTextView` check missed cases after Shift+Return.
    private func installPasteMonitor() {
        guard self.pasteMonitor == nil else { return }
        self.pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "v" {
                return self.importFromGeneralPasteboard() ? nil : event
            }
            return event
        }
    }

    @discardableResult
    private func importFromGeneralPasteboard() -> Bool {
        let pasteboard = NSPasteboard.general
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL], !urls.isEmpty {
            for url in urls { self.store.addAttachment(url: url) }
            return true
        }
        if let data = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff) {
            self.store.addAttachment(imageData: data, fileName: "Pasted Image")
            return true
        }
        return false
    }
    #endif

    #if os(iOS)
    private func importFromUIPasteboard() {
        let target = self.store.attachmentDraftTarget
        self.imports.clearFailures(for: target)
        let images = UIPasteboard.general.hasImages ? (UIPasteboard.general.images ?? []) : []
        guard !images.isEmpty else {
            // Say so in place; an action that silently does nothing reads as broken.
            self.imports.report(
                "The clipboard has no image.", title: "Paste Image", symbol: "doc.on.clipboard", target: target)
            return
        }
        let store = self.store
        for image in images {
            self.imports.enqueue(
                title: "Pasted Image",
                symbol: "doc.on.clipboard",
                target: target,
                work: {
                    guard let data = image.pngData() ?? image.jpegData(compressionQuality: 0.9) else {
                        throw AttachmentError.unreadable
                    }
                    return try AttachmentProcessor.prepareImage(data: data, fileName: "Pasted Image")
                },
                deliver: { (attachment: PreparedAttachment) -> ChatStore.AttachmentDeliveryOutcome in
                    store.deliverPreparedAttachments([attachment], target: target)
                })
        }
    }
    #endif

    private func importDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        let target = self.store.attachmentDraftTarget
        var handled = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                handled = true
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in self.store.addAttachment(url: url, target: target) }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                handled = true
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    guard let data else { return }
                    Task { @MainActor in self.store.addAttachment(imageData: data, fileName: "Dropped Image", target: target) }
                }
            }
        }
        return handled
    }
}

#if os(macOS)
/// AppKit-backed composer field. We drive the insets ourselves so the SwiftUI placeholder
/// overlay can share the exact origin as the caret. NSScrollView + NSTextView gives us a
/// real scroll container above the composer's height cap without extra plumbing.
struct ComposerNSTextView: NSViewRepresentable {
    @Binding var text: String
    var onEditingChange: (Bool) -> Void
    var onCommit: () -> Void
    var onMeasuredHeightChange: (CGFloat) -> Void
    var onFocusChange: (Bool) -> Void = { _ in }
    var isEditable = true
    var accessibilityLabel = "Message"

    /// Origin offset from the field's top-left corner where the first glyph lands. The
    /// SwiftUI placeholder uses these same numbers as its leading/top padding so the two
    /// stay pixel-aligned.
    static let textInset = CGSize(width: 5, height: 6)

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.autohidesScrollers = true

        let textView = MacOSComposerTextView()
        textView.delegate = context.coordinator
        textView.onFocusChange = { focused in context.coordinator.parent.onFocusChange(focused) }
        textView.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        textView.textColor = NSColor.textColor
        textView.insertionPointColor = CastBrand.nsAccent
        textView.drawsBackground = false
        textView.isEditable = self.isEditable
        textView.setAccessibilityLabel(self.accessibilityLabel)
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(
            width: Self.textInset.width,
            height: Self.textInset.height)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.string = self.text

        scrollView.documentView = textView
        context.coordinator.textView = textView

        // The text view restores focus on attachment and app/window activation.
        DispatchQueue.main.async {
            context.coordinator.reportMeasuredHeight()
        }

        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = nsView.documentView as? NSTextView else { return }
        textView.isEditable = self.isEditable
        textView.setAccessibilityLabel(self.accessibilityLabel)
        if textView.string != self.text {
            textView.string = self.text
            DispatchQueue.main.async {
                context.coordinator.reportMeasuredHeight()
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerNSTextView
        weak var textView: NSTextView?
        private var lastReportedHeight: CGFloat = -1

        init(_ parent: ComposerNSTextView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            let performanceInterval = CastPerformanceDiagnostics.begin(
                .composerKeystroke,
                metadata: "characters=\(textView.textStorage?.length ?? 0)")
            defer { CastPerformanceDiagnostics.end(performanceInterval) }
            self.parent.text = textView.string
            self.reportMeasuredHeight()
        }

        func textDidBeginEditing(_ notification: Notification) {
            self.parent.onEditingChange(true)
        }

        func textDidEndEditing(_ notification: Notification) {
            self.parent.onEditingChange(false)
        }

        /// Intercept Return semantics inside the field editor itself. The app-wide key
        /// monitor previously handled this, but its `firstResponder is NSTextView` check
        /// missed cases (e.g. right after Shift+Return moved focus internally), so Enter
        /// silently no-op'd instead of sending. Doing it here can't miss.
        ///
        /// Behavior:
        ///   Return              → send draft
        ///   Shift+Return        → newline (arrives as insertNewline:; AppKit has no
        ///                         separate Shift+Return binding, so check the live
        ///                         event's modifier flags)
        ///   Option/Ctrl+Return  → newline (insertLineBreak: / insertNewlineIgnoringFieldEditor:)
        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            guard parent.isEditable else { return true }
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                    textView.insertText("\n", replacementRange: textView.selectedRange())
                    self.reportMeasuredHeight()
                    return true
                }
                self.parent.onCommit()
                return true
            case #selector(NSResponder.insertLineBreak(_:)),
                 #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                textView.insertText("\n", replacementRange: textView.selectedRange())
                self.reportMeasuredHeight()
                return true
            default:
                return false
            }
        }

        /// Measure the field editor's used rect and report height only when it materially
        /// changes, so the SwiftUI parent doesn't re-render on every keystroke.
        func reportMeasuredHeight() {
            guard let textView = self.textView,
                  let layoutManager = textView.layoutManager,
                  let container = textView.textContainer
            else { return }
            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container).height
            let rounded = ceil(used)
            if abs(rounded - self.lastReportedHeight) < 0.5 { return }
            self.lastReportedHeight = rounded
            self.parent.onMeasuredHeightChange(rounded)
        }
    }
}
#endif

/// Pending-attachment chip: real thumbnail for images, filename + size for files.
struct AttachmentChip: View {
    let attachment: PreparedAttachment
    let onRemove: () -> Void

    private var thumbnail: Image? {
        guard self.attachment.type == "image" else { return nil }
        #if os(macOS)
        guard let image = NSImage(data: self.attachment.data) else { return nil }
        return Image(nsImage: image)
        #else
        guard let image = UIImage(data: self.attachment.data) else { return nil }
        return Image(uiImage: image)
        #endif
    }

    private var sizeText: String {
        ByteCountFormatter.string(fromByteCount: Int64(self.attachment.byteCount), countStyle: .file)
    }

    var body: some View {
        HStack(spacing: 6) {
            if let thumbnail = self.thumbnail {
                thumbnail
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                Image(systemName: self.attachment.mimeType.hasPrefix("video/") ? "video.fill" : (self.attachment.type == "audio" ? "waveform" : "doc"))
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 36)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(self.attachment.fileName)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Text(self.sizeText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Button(action: self.onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(self.attachment.fileName)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.quaternary.opacity(0.6)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Attachment \(self.attachment.fileName), \(self.sizeText)")
    }
}

/// Liquid Glass chrome on OS 26, system material fallback on macOS 15 (PRD 5.1).
/// Rounded-rectangle instead of a true capsule: at a single line the corner radius reads
/// as pill-shaped, but at multi-line heights it stays a clean rounded rect instead of
/// pinching to squashed hemispheres at the top and bottom.
struct GlassCapsule: View {
    private static let cornerRadius: CGFloat = 20

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        if #available(iOS 26.0, macOS 26.0, *) {
            shape.fill(.clear).glassEffect(.regular, in: shape)
        } else {
            shape
                .fill(.regularMaterial)
                .overlay(shape.strokeBorder(.quaternary, lineWidth: 0.5))
        }
    }
}

#if os(macOS)
/// Keep the native document's bottom attached as its actual frame changes. SwiftUI's
/// size-change anchor can run before staged rows finish layout on macOS 15; requesting
/// another SwiftUI scroll from that same update still races the final document size.
/// This observer changes only the clip origin, never the rows or the reader's intent.
struct TranscriptTailAnchor: NSViewRepresentable {
    let shouldFollow: () -> Bool

    func makeNSView(context: Context) -> AnchorView { AnchorView(shouldFollow: self.shouldFollow) }
    func updateNSView(_ view: AnchorView, context: Context) {
        view.shouldFollow = self.shouldFollow
        view.attach()
    }
    static func dismantleNSView(_ view: AnchorView, coordinator: ()) { view.stop() }

    final class AnchorView: NSView {
        var shouldFollow: () -> Bool
        private weak var observedDocument: NSView?

        init(shouldFollow: @escaping () -> Bool) {
            self.shouldFollow = shouldFollow
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if self.window == nil { self.stop() } else { self.attach() }
        }
        override func layout() {
            super.layout()
            self.attach()
        }
        func attach() {
            guard let document = self.enclosingScrollView?.documentView else { return }
            if self.observedDocument !== document {
                self.stop()
                self.observedDocument = document
                document.postsFrameChangedNotifications = true
                NotificationCenter.default.addObserver(
                    self, selector: #selector(self.documentFrameChanged),
                    name: NSView.frameDidChangeNotification, object: document)
            }
            self.reanchor()
        }
        @objc private func documentFrameChanged(_ notification: Notification) { self.reanchor() }
        private func reanchor() {
            guard self.shouldFollow(), let scroll = self.enclosingScrollView,
                  let document = self.observedDocument, scroll.documentView === document else { return }
            let clip = scroll.contentView
            let bottom = document.isFlipped
                ? max(document.bounds.minY, document.bounds.maxY - clip.bounds.height)
                : document.bounds.minY
            guard abs(clip.bounds.origin.y - bottom) > 0.5 else { return }
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: bottom))
            scroll.reflectScrolledClipView(clip)
        }
        func stop() {
            NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: self.observedDocument)
            self.observedDocument = nil
        }
        deinit { NotificationCenter.default.removeObserver(self) }
    }
}

/// Observe only real scroll input delivered to this transcript's window and bounds.
/// Never consume the event: native scrolling, momentum and accessibility remain AppKit's.
private struct TranscriptWheelObserver: NSViewRepresentable {
    let onWheel: (Bool) -> Void

    func makeNSView(context: Context) -> WheelView { WheelView(onWheel: self.onWheel) }
    func updateNSView(_ view: WheelView, context: Context) { view.onWheel = self.onWheel }
    static func dismantleNSView(_ view: WheelView, coordinator: ()) { view.stop() }

    final class WheelView: NSView {
        var onWheel: (Bool) -> Void
        private var monitor: Any?

        init(onWheel: @escaping (Bool) -> Void) {
            self.onWheel = onWheel
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            self.stop()
            guard self.window != nil else { return }
            self.monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown, .leftMouseDown]) { [weak self] event in
                guard let self, let window = self.window, event.window === window else { return event }
                if event.type == .keyDown {
                    // Keyboard navigation belongs to the transcript only when its responder
                    // is inside these bounds, never while typing in the detached composer.
                    guard let responder = window.firstResponder as? NSView,
                          self.bounds.intersects(self.convert(responder.bounds, from: responder)),
                          [49, 115, 116, 119, 121, 125, 126].contains(Int(event.keyCode))
                    else { return event }
                    self.onWheel(
                        (event.keyCode == 49 && event.modifierFlags.contains(.shift))
                            || ![49, 119, 121, 125].contains(Int(event.keyCode)))
                } else {
                    guard self.bounds.contains(self.convert(event.locationInWindow, from: nil)) else { return event }
                    if event.type == .scrollWheel, event.scrollingDeltaY != 0 {
                        self.onWheel(event.scrollingDeltaY > 0)
                    } else if event.type == .leftMouseDown,
                              let content = window.contentView,
                              content.hitTest(content.convert(event.locationInWindow, from: nil)) is NSScroller {
                        self.onWheel(true)
                    }
                }
                return event
            }
        }
        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            self.monitor = nil
        }
        deinit { self.stop() }
    }
}
#endif
