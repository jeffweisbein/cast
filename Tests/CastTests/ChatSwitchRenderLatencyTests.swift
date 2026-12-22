#if os(macOS)
import AppKit
import SwiftUI
import XCTest
@testable import Cast

/// Measures how long the main thread is unavailable after a conversation is selected, the
/// same quantity the production `MainThreadWatchdog` persists. A background timer pings the
/// main queue; the time each ping waits is main-thread work the reader experiences as a
/// frozen window.
final class MainThreadStallProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let timer: DispatchSourceTimer
    private var pingOutstanding = false
    private var longest: Double = 0
    private var lastBusyEnd: UInt64 = 0
    private var firstBusyEnd: UInt64 = 0
    private static let busyThresholdMilliseconds: Double = 34

    init() {
        self.timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
        self.timer.schedule(deadline: .now(), repeating: .milliseconds(4))
        self.timer.setEventHandler { [weak self] in self?.ping() }
        self.timer.resume()
    }

    deinit { self.timer.cancel() }

    private func ping() {
        self.lock.lock()
        guard !self.pingOutstanding else { self.lock.unlock(); return }
        self.pingOutstanding = true
        self.lock.unlock()
        let enqueued = DispatchTime.now().uptimeNanoseconds
        DispatchQueue.main.async {
            let now = DispatchTime.now().uptimeNanoseconds
            let waited = Double(now - enqueued) / 1_000_000
            self.lock.lock()
            self.pingOutstanding = false
            self.longest = max(self.longest, waited)
            if waited >= Self.busyThresholdMilliseconds {
                if self.firstBusyEnd == 0 { self.firstBusyEnd = now }
                self.lastBusyEnd = now
            }
            self.lock.unlock()
        }
    }

    func reset() {
        self.lock.lock()
        self.longest = 0
        self.lastBusyEnd = 0
        self.firstBusyEnd = 0
        self.lock.unlock()
    }

    /// Longest single main-thread stall since `reset`, and when the last stall ended.
    func reading() -> (longestMilliseconds: Double, firstBusyEnd: UInt64, lastBusyEnd: UInt64) {
        self.lock.lock()
        defer { self.lock.unlock() }
        return (self.longest, self.firstBusyEnd, self.lastBusyEnd)
    }
}

/// Hosts the production `ChatView` in a real window and rotates through more conversations
/// than the in-memory snapshot cache holds. Everything is synthetic and offline: no gateway,
/// no reader data.
@MainActor
final class ChatSwitchRenderLatencyTests: XCTestCase {

    // A 1,500-row Markdown rotation misses the whole-history work of tool-heavy chats.
    func testTypingDuringLiveEventsInLargeToolHistory() async throws {
        let store = await makeStore()
        let key = Self.key(0)
        store.selectedSessionKey = key
        for _ in 0..<200 where store.messages.count != Self.messagesPerChat {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(store.messages.count, Self.messagesPerChat)
        var rows: [ChatMessage] = []
        for i in 0..<90_000 {
            let slot = i % 18
            let tool = slot > 0 && slot % 2 == 1 && slot < 17
            let role = slot == 0 ? "user" : (tool || slot == 17 ? "assistant" : "toolResult")
            let block = tool ? ChatContentBlock(type: "toolCall", text: nil, thinking: nil,
                name: "bash", mimeType: nil, fileName: nil, id: "c-\(i)",
                arguments: AnyCodable(["command": AnyCodable("swift test --filter sample\(i)")]))
                : ChatContentBlock(type: "text", text: "sample \(i)", thinking: nil, name: nil, mimeType: nil, fileName: nil)
            rows.append(ChatMessage(id: "row-\(i)", role: role, blocks: [block], timestamp: Double(i)*1000))
        }
        store.installOfflineDiagnosticTranscript(rows)
        self.setReaderIdle(false)
        let window = host(store, withSidebar: true, withComposer: true)
        func editor(_ view: NSView) -> MacOSComposerTextView? {
            if let field = view as? MacOSComposerTextView { return field }
            for child in view.subviews { if let field = editor(child) { return field } }
            return nil
        }
        try await Task.sleep(for: .milliseconds(600))
        let field = try XCTUnwrap(editor(try XCTUnwrap(window.contentView)))
        var expected = ""
        var worst = 0.0
        XCTAssertEqual(store.displayedTurn(containing: "row-89999").activity(id: "row-89999")?.records.count, 8)
        for i in 0..<4 {
            let event = try JSONDecoder().decode(EventFrame.self, from: JSONSerialization.data(withJSONObject:
                ["event":"session.message","payload":["sessionKey":key,"message":["id":"live-\(i)",
                 "role":"assistant","timestamp":91000000+i,"content":[["type":"text","text":"update \(i)"]]]]]))
            let start = DispatchTime.now().uptimeNanoseconds
            store.handleEvent(event)
            try await Task.sleep(for: .milliseconds(35))
            let late = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 - 35
            worst = max(worst, late)
            field.insertText("x", replacementRange: NSRange(location: expected.utf16.count, length: 0))
            expected.append("x")
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(store.messages.last?.id, "live-\(i)")
            let turn = store.displayedTurn(containing: "row-89999")
            XCTAssertNil(turn.activity(id: "row-89999"))
            XCTAssertEqual(turn.activity(id: "live-\(i)")?.records.count, 8)
            XCTAssertEqual(store.displayedTurn(containing: "row-89981").activity(id: "row-89981")?.records.count, 8)
            print("INPUT_LATENCY phase=live90k event=\(i) late_ms=\(late)")
        }
        XCTAssertEqual(field.string, expected)
        XCTAssertEqual(store.draft(forSession: key), expected)
        XCTAssertEqual(store.messages.count, 90_004)
        XCTAssertLessThan(worst, 200)
    }
    struct Sample {
        let round: Int
        let chat: Int
        /// Longest single main-thread freeze after the selection.
        let stallMilliseconds: Double
        /// Selection until the first main-thread freeze ended: the first frame of the new
        /// conversation. Hosted-view timing, not a physical click or a display refresh.
        let firstPaintMilliseconds: Double
        /// Selection until the main thread stayed quiet: the whole window is restored.
        let settledMilliseconds: Double
        let firstPaintDocumentHeight: CGFloat
        let settledDocumentHeight: CGFloat
        let distanceFromBottom: CGFloat
    }

    static let chatCount = 7
    static let messagesPerChat = 1_500

    static func key(_ chat: Int) -> String { "agent:main:render-latency-\(chat)" }

    /// Deterministic assistant prose shaped like real replies: headings, lists, inline code,
    /// fenced code and tables, so each row pays representative Markdown layout cost.
    static func assistantText(chat: Int, index: Int) -> String {
        var parts = [
            "## Update \(index) for workspace \(chat)",
            "The build finished and the **verification** step reported `exit 0` for target `module-\(index % 9)`. "
                + String(repeating: "Each stage keeps its receipt next to the artifact it describes. ", count: 4),
            "- First finding with a [reference](https://example.com/\(index))\n- Second finding about `cache-\(index % 5)`\n- Third finding that spans a slightly longer line of synthetic text",
        ]
        if index.isMultiple(of: 3) {
            parts.append("```swift\nfunc step\(index)() -> Int {\n    let value = \(index) * 2\n    return value + 1\n}\n```")
        }
        if index.isMultiple(of: 7) {
            parts.append("| Check | Result |\n| --- | --- |\n| unit | pass |\n| release | pass |")
        }
        parts.append(String(repeating: "Closing paragraph with ordinary sentence structure. ", count: 3))
        return parts.joined(separator: "\n\n")
    }

    static func transcript(chat: Int, count: Int = messagesPerChat, withArtifacts: Bool = false) -> [ChatMessage] {
        (0..<count).map { index in
            let isUser = index.isMultiple(of: 2)
            let text = isUser
                ? "Synthetic request \(index) in chat \(chat): please continue."
                : Self.assistantText(chat: chat, index: index)
            var blocks = [ChatContentBlock(
                type: "text", text: text, thinking: nil, name: nil, mimeType: nil, fileName: nil)]
            // Results-bearing variant: every 25th reply attaches a gateway artifact, so the
            // deliverable index, cached counts, sidebar states and result card all do work.
            if withArtifacts, !isUser, index % 25 == 1 {
                blocks.append(ChatContentBlock(
                    type: "file", text: nil, thinking: nil, name: nil, mimeType: "image/png", fileName: nil,
                    attachment: ManagedChatAttachment(artifactId: "art-\(chat)-\(index)", label: "result-\(index).png",
                                                      mimeType: "image/png", sizeBytes: 40_000)))
            }
            return ChatMessage(
                id: "render-\(chat)-\(index)",
                role: isUser ? "user" : "assistant",
                blocks: blocks,
                timestamp: Double(index) * 60_000)
        }
    }

    private func makeStore(withArtifacts: Bool = false) async -> ChatStore {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CastRenderLatency-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let cache = TranscriptCache(workspaceID: "render-latency", root: root)
        for chat in 0..<Self.chatCount {
            await cache.save(Self.transcript(chat: chat, withArtifacts: withArtifacts), sessionKey: Self.key(chat))
        }
        return ChatStore(
            profile: .init(
                id: "render-latency", name: "Test",
                gatewayURL: URL(string: "wss://example.invalid")!, accent: "blue"),
            transcriptCacheRoot: root,
            operationsLedgerRoot: root.appendingPathComponent("operations"))
    }

    /// Growth is paced by reader input in production. Tests pin that signal so results do
    /// not depend on whether someone is using the machine running them.
    private func setReaderIdle(_ idle: Bool) {
        TranscriptGrowthPacing.secondsSinceUserInput = { idle ? .infinity : 0 }
    }

    private var completedGrowth: Set<String> = []

    override func setUp() async throws {
        let original = TranscriptGrowthPacing.secondsSinceUserInput
        let originalGrowthObserver = TranscriptGrowthPacing.didGrowWindow
        addTeardownBlock { @MainActor in
            TranscriptGrowthPacing.secondsSinceUserInput = original
            TranscriptGrowthPacing.didGrowWindow = originalGrowthObserver
        }
        TranscriptGrowthPacing.didGrowWindow = { [weak self] key, count in
            if let key, count >= TranscriptWindow.eagerInitialItemCount {
                self?.completedGrowth.insert(key)
            }
        }
        self.setReaderIdle(true)
    }

    private func host(_ store: ChatStore, withSidebar: Bool = false, withComposer: Bool = false) -> NSWindow {
        let chat = ChatView(store: store, allowsSending: withComposer, showsComposer: withComposer)
        let view: NSView = withSidebar
            // Transcript first so `scrollView(in:)` (first NSScrollView, depth-first) keeps
            // measuring the transcript, not the sidebar list.
            ? NSHostingView(rootView: HStack(spacing: 0) {
                chat
                SessionListView(store: store).frame(width: 280)
            }.environment(\.scenePhase, .active))
            : NSHostingView(rootView: chat.environment(\.scenePhase, .active))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: withSidebar ? 1180 : 900, height: 800),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = view
        window.orderFront(nil)
        addTeardownBlock { @MainActor in
            window.orderOut(nil)
            window.contentView = nil
        }
        return window
    }

    private func scrollView(in window: NSWindow) -> NSScrollView? {
        func find(_ view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap(find).first
        }
        return window.contentView.flatMap(find)
    }

    private func documentHeight(_ window: NSWindow) -> CGFloat {
        self.scrollView(in: window)?.documentView?.bounds.height ?? 0
    }

    private func distanceFromBottom(_ window: NSWindow) -> CGFloat {
        guard let scroll = self.scrollView(in: window), let document = scroll.documentView else { return .infinity }
        let visible = scroll.documentVisibleRect
        return document.isFlipped ? document.bounds.maxY - visible.maxY : visible.minY - document.bounds.minY
    }

    /// Selects `chat` and waits until its transcript is loaded and the main thread has been
    /// continuously responsive for `quietMilliseconds`.
    private func measureSwitch(
        to chat: Int, round: Int, store: ChatStore, window: NSWindow, probe: MainThreadStallProbe,
        quietMilliseconds: Double = 400) async throws -> Sample
    {
        probe.reset()
        self.completedGrowth.remove(Self.key(chat))
        let start = DispatchTime.now().uptimeNanoseconds
        store.selectedSessionKey = Self.key(chat)
        let deadline = start + 20_000_000_000
        var firstPaintHeight: CGFloat?
        while DispatchTime.now().uptimeNanoseconds < deadline {
            try await Task.sleep(for: .milliseconds(10))
            let reading = probe.reading()
            let now = DispatchTime.now().uptimeNanoseconds
            let loaded = store.historySyncState == .idle && store.messages.count == Self.messagesPerChat
            // The previous chat's full window stays on screen until the new chat's first
            // frame replaces it, so the first paint is the smallest document seen since.
            if loaded, reading.firstBusyEnd > start {
                let height = self.documentHeight(window)
                if height > 0 { firstPaintHeight = min(firstPaintHeight ?? height, height) }
            }
            let quietSince = max(reading.lastBusyEnd, start)
            // A responsive gap is not proof that asynchronous staging finished. Hosted
            // Macs can yield for 400 ms between slices, including after the first paint.
            // Observe the final window step, then wait for layout responsiveness; the
            // same deadline and every performance/growth assertion remain in force.
            if loaded, self.completedGrowth.contains(Self.key(chat)),
               Double(now - quietSince) / 1_000_000 >= quietMilliseconds {
                func elapsed(_ end: UInt64) -> Double { end > start ? Double(end - start) / 1_000_000 : 0 }
                return Sample(
                    round: round, chat: chat,
                    stallMilliseconds: reading.longestMilliseconds,
                    firstPaintMilliseconds: elapsed(reading.firstBusyEnd),
                    settledMilliseconds: elapsed(reading.lastBusyEnd),
                    firstPaintDocumentHeight: firstPaintHeight ?? self.documentHeight(window),
                    settledDocumentHeight: self.documentHeight(window),
                    distanceFromBottom: self.distanceFromBottom(window))
            }
        }
        XCTFail("Chat \(chat) did not settle after selection")
        return Sample(
            round: round, chat: chat, stallMilliseconds: .infinity, firstPaintMilliseconds: .infinity,
            settledMilliseconds: .infinity, firstPaintDocumentHeight: 0, settledDocumentHeight: 0,
            distanceFromBottom: .infinity)
    }

    private func report(_ sample: Sample) {
        print(String(
            format: "CHAT_SWITCH_RENDER round=%d chat=%d stall_ms=%.0f first_paint_ms=%.0f settled_ms=%.0f "
                + "first_paint_height=%.0f settled_height=%.0f from_bottom=%.0f",
            sample.round, sample.chat, sample.stallMilliseconds, sample.firstPaintMilliseconds,
            sample.settledMilliseconds, Double(sample.firstPaintDocumentHeight),
            Double(sample.settledDocumentHeight), Double(sample.distanceFromBottom)))
    }

    /// Schedule input during expansion, then type again after the chat settles. These are
    /// main-queue scheduling delays, not a measurement of physical key-to-display time.
    func testComposerDuringHistoryGrowth() async throws {
        let store = await makeStore(withArtifacts: true)
        let window = host(store, withSidebar: true, withComposer: true)
        func editor(_ view: NSView) -> MacOSComposerTextView? {
            if let field = view as? MacOSComposerTextView { return field }
            for child in view.subviews {
                if let field = editor(child) { return field }
            }
            return nil
        }
        try await Task.sleep(for: .milliseconds(300))
        let key = Self.key(0)
        store.selectedSessionKey = key
        for _ in 0..<200 where store.messages.count != Self.messagesPerChat {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(store.messages.count, Self.messagesPerChat)
        let field = try XCTUnwrap(editor(try XCTUnwrap(window.contentView)))
        var expected = ""
        for phase in ["opening", "settled"] {
            if phase == "settled" {
                self.setReaderIdle(true)
                for _ in 0..<400 where !self.completedGrowth.contains(key) {
                    try await Task.sleep(for: .milliseconds(50))
                }
                XCTAssertTrue(self.completedGrowth.contains(key))
                try await Task.sleep(for: .milliseconds(400))
            }
            var worst = 0.0
            for character in "typing while history loads " {
                let delay = expected.isEmpty ? 100 : 35
                let start = DispatchTime.now().uptimeNanoseconds
                try await Task.sleep(for: .milliseconds(delay))
                let waited = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                worst = max(worst, waited - Double(delay))
                self.setReaderIdle(false)
                field.insertText(String(character), replacementRange: NSRange(location: expected.utf16.count, length: 0))
                expected.append(character)
            }
            try await Task.sleep(for: .milliseconds(150))
            print("INPUT_LATENCY phase=\(phase) max_late_ms=\(worst)")
            XCTAssertEqual(field.string, expected)
            XCTAssertEqual(store.draft(forSession: key), expected)
            XCTAssertLessThan(worst, 200, "Input must not queue behind a large history batch")
        }
        // Selection restores the right text, without leaking the previous draft.
        for (target, draft) in [(Self.key(1), ""), (key, expected)] {
            store.selectedSessionKey = target
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(20))
                if editor(try XCTUnwrap(window.contentView))?.string == draft { break }
            }
            XCTAssertEqual(editor(try XCTUnwrap(window.contentView))?.string, draft)
            XCTAssertEqual(store.draft(forSession: target), draft)
        }
    }

    /// Rotating through seven conversations exceeds the five-entry snapshot cache, so every
    /// later round mixes warm restores with evicted disk restores.
    func testRotatingThroughMoreChatsThanTheSnapshotCacheStaysResponsive() async throws {
        let store = await makeStore()
        let window = host(store)
        let probe = MainThreadStallProbe()
        try await Task.sleep(for: .milliseconds(300))

        var samples: [Sample] = []
        for round in 0..<3 {
            for chat in 0..<Self.chatCount {
                let sample = try await measureSwitch(
                    to: chat, round: round, store: store, window: window, probe: probe)
                samples.append(sample)
                self.report(sample)
                XCTAssertEqual(store.selectedSessionKey, Self.key(chat))
                XCTAssertEqual(store.messages.last?.id, "render-\(chat)-\(Self.messagesPerChat - 1)")
            }
        }
        // A warm A/B flip is the most common real gesture; measure it separately.
        for flip in 0..<6 {
            let sample = try await measureSwitch(
                to: flip.isMultiple(of: 2) ? 5 : 6, round: 3, store: store, window: window, probe: probe)
            samples.append(sample)
            self.report(sample)
        }
        let later = samples.filter { $0.round > 0 }
        func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
        // A good first-frame/settled ratio can still hide a second-long freeze.
        XCTAssertLessThan(median(later.map(\.stallMilliseconds)), 350)
        let medianFirstPaint = median(later.map(\.firstPaintMilliseconds))
        let medianSettled = median(later.map(\.settledMilliseconds))
        print(String(
            format: "CHAT_SWITCH_RENDER_SUMMARY switches=%d median_stall_ms=%.0f worst_stall_ms=%.0f "
                + "median_first_paint_ms=%.0f worst_first_paint_ms=%.0f median_settled_ms=%.0f",
            later.count, median(later.map(\.stallMilliseconds)), later.map(\.stallMilliseconds).max() ?? 0,
            medianFirstPaint, later.map(\.firstPaintMilliseconds).max() ?? 0, medianSettled))
        // Machine-independent form of "the switch no longer waits for the whole window":
        // the first frame must land in a fraction of the time the full window takes. Before
        // staging, the first frame *was* the full window and this ratio sat near one.
        XCTAssertLessThan(
            medianFirstPaint, medianSettled / 3,
            "The first frame of a switched conversation must not wait for the whole window")
        for sample in later {
            XCTAssertLessThan(
                sample.firstPaintMilliseconds, sample.settledMilliseconds / 2,
                "Warm and evicted opens alike must paint before the window is complete (chat \(sample.chat))")
            // Staging must not cost the reader any transcript or their place at the tail.
            XCTAssertGreaterThan(
                sample.settledDocumentHeight, sample.firstPaintDocumentHeight * 2,
                "The window must grow back after the first paint (chat \(sample.chat))")
            XCTAssertLessThan(
                sample.distanceFromBottom, 4,
                "Growth above the viewport must leave the newest row in view (chat \(sample.chat))")
        }
    }

    /// Same rotation with results-bearing chats: artifact attachments in every transcript, a
    /// 1,000-item deliverable ledger, the production sidebar (states + filter) hosted beside
    /// the chat, and the in-chat result card. The tail-first paint must be preserved.
    func testResultsBearingRotationKeepsTailFirstPaint() async throws {
        let store = await makeStore(withArtifacts: true)
        let rows = (0..<Self.chatCount).map { chat in
            SessionRow(key: Self.key(chat), kind: "direct", displayName: "Render \(chat)", derivedTitle: nil,
                       lastMessagePreview: "Synthetic preview \(chat)", channel: nil, updatedAt: Double(chat) * 1000,
                       unread: nil, pinned: nil, hasActiveRun: chat == 3, model: "test-model")
        }
        store.installSessionSnapshotForTesting(rows)
        for (index, row) in rows.enumerated() {
            store.updatePersonalChat(row.key) { $0.kept = true; $0.pinned = index < 3; $0.rank = Double(index) }
        }
        store.installDeliverablesForTesting((0..<1_000).map { index in
            let chat = index % Self.chatCount
            return Deliverable(id: "seed-\(index)", sessionKey: Self.key(chat), messageID: "seed-\(index)",
                               title: "seed-\(index).png", target: "artifact:seed-\(index)", kind: "Image",
                               sharedAt: Double(index), artifactID: "seed-\(index)")
        })
        XCTAssertEqual(store.resultArtifactCounts(for: Self.key(0))?.total, 143)
        XCTAssertEqual(store.chatWorkStates(for: store.personalChats).count, Self.chatCount)
        let window = host(store, withSidebar: true)
        let probe = MainThreadStallProbe()
        try await Task.sleep(for: .milliseconds(300))

        var samples: [Sample] = []
        for round in 0..<2 {
            for chat in 0..<Self.chatCount {
                let sample = try await measureSwitch(to: chat, round: round, store: store, window: window, probe: probe)
                samples.append(sample)
                print(String(format: "CHAT_SWITCH_RESULTS round=%d chat=%d stall_ms=%.0f first_paint_ms=%.0f settled_ms=%.0f",
                             sample.round, sample.chat, sample.stallMilliseconds,
                             sample.firstPaintMilliseconds, sample.settledMilliseconds))
            }
        }
        // The selected chat's transcript attachments reach the ledger, and the cached counts
        // stay coherent with a fresh index of that ledger.
        let last = Self.key(Self.chatCount - 1)
        XCTAssertGreaterThan(store.messages.reduce(0) { $0 + $1.managedAttachments.count }, 0,
                             "The results-bearing transcript must carry gateway attachments")
        var indexed = false
        for _ in 0..<50 where !indexed {
            indexed = store.deliverableLedger.items.contains { $0.artifactID?.hasPrefix("art-\(Self.chatCount - 1)-") == true }
            if !indexed { try await Task.sleep(for: .milliseconds(100)) }
        }
        XCTAssertTrue(indexed, "Selected chat's attachments must be indexed")
        XCTAssertEqual(store.resultArtifactCounts(for: last),
                       ResultArtifactCounts.index(ledger: store.deliverableLedger.items, reviewed: store.reviewedWork.ids)[last])
        let later = samples.filter { $0.round > 0 }
        func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
        // A good first-frame/settled ratio can still hide a second-long freeze.
        XCTAssertLessThan(median(later.map(\.stallMilliseconds)), 350)
        let medianFirstPaint = median(later.map(\.firstPaintMilliseconds))
        let medianSettled = median(later.map(\.settledMilliseconds))
        print(String(format: "CHAT_SWITCH_RESULTS_SUMMARY switches=%d median_stall_ms=%.0f worst_stall_ms=%.0f "
                     + "median_first_paint_ms=%.0f median_settled_ms=%.0f",
                     later.count, median(later.map(\.stallMilliseconds)), later.map(\.stallMilliseconds).max() ?? 0,
                     medianFirstPaint, medianSettled))
        XCTAssertLessThan(medianFirstPaint, medianSettled / 3,
                          "Results-bearing chats must still paint the tail before the whole window")
        for sample in later {
            XCTAssertLessThan(sample.distanceFromBottom, 4, "Result card must not push the tail out of view (chat \(sample.chat))")
        }
    }

    /// Growth is main-thread work, so it must wait while the reader is using the Mac and
    /// resume once they stop, without losing the tail.
    func testWindowGrowthWaitsForTheReaderToBeIdle() async throws {
        let store = await makeStore()
        let window = host(store)
        try await Task.sleep(for: .milliseconds(300))
        self.setReaderIdle(false)
        store.selectedSessionKey = Self.key(3)
        try await Task.sleep(for: .milliseconds(1_500))
        XCTAssertEqual(store.messages.count, Self.messagesPerChat)
        let firstPaintHeight = self.documentHeight(window)
        XCTAssertGreaterThan(firstPaintHeight, 0)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(
            self.documentHeight(window), firstPaintHeight, accuracy: 1,
            "No rows may be built while the reader is active")
        XCTAssertLessThan(self.distanceFromBottom(window), 4)

        self.setReaderIdle(true)
        var grownHeight = firstPaintHeight
        for _ in 0..<400 {
            try await Task.sleep(for: .milliseconds(50))
            let height = self.documentHeight(window)
            if height == grownHeight, height > firstPaintHeight * 2 { break }
            grownHeight = height
        }
        print(String(
            format: "CHAT_SWITCH_RENDER_IDLE first_paint_height=%.0f grown_height=%.0f",
            Double(firstPaintHeight), Double(grownHeight)))
        XCTAssertGreaterThan(grownHeight, firstPaintHeight * 2, "Growth must resume once the reader is idle")
        XCTAssertLessThan(self.distanceFromBottom(window), 4)
    }

    /// Selecting another conversation while the previous one is still growing must cancel
    /// that growth: the next chat starts from its own first paint and shows only its rows.
    func testSwitchingDuringStagedGrowthSettlesOnTheLastSelectedChat() async throws {
        let store = await makeStore()
        let window = host(store)
        let probe = MainThreadStallProbe()
        try await Task.sleep(for: .milliseconds(300))
        let reference = try await measureSwitch(to: 2, round: 0, store: store, window: window, probe: probe)
        _ = try await measureSwitch(to: 0, round: 0, store: store, window: window, probe: probe)

        // Interrupt at several points of the staging, including before the first paint.
        for (step, delay) in [0, 40, 150, 260, 420, 90].enumerated() {
            store.selectedSessionKey = Self.key(step.isMultiple(of: 2) ? 1 : 0)
            try await Task.sleep(for: .milliseconds(delay))
        }
        let settled = try await measureSwitch(to: 2, round: 1, store: store, window: window, probe: probe)
        self.report(settled)
        XCTAssertEqual(store.selectedSessionKey, Self.key(2))
        XCTAssertEqual(store.messages.first?.id, "render-2-0")
        XCTAssertEqual(store.messages.last?.id, "render-2-\(Self.messagesPerChat - 1)")
        XCTAssertEqual(
            settled.settledDocumentHeight, reference.settledDocumentHeight, accuracy: 1,
            "An interrupted growth must not leave a short or oversized window behind")
        XCTAssertLessThan(settled.distanceFromBottom, 4)
        XCTAssertLessThan(
            settled.firstPaintMilliseconds, settled.settledMilliseconds / 2,
            "A chat reopened after interrupted growth still paints its tail first")
    }
}
#endif
