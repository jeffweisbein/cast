#if os(macOS)
import AppKit
import SwiftUI
import XCTest
@testable import Cast

/// A streamed reply must not re-render the transcript it is streaming into.
///
/// The Mac transcript is an eager stack, so every `ChatView` body evaluation rebuilds and
/// diffs every row in the window. When that happened once per streamed token, an active
/// agent kept the main thread busy enough that the reader's keystrokes queued behind it
/// (the intermittent "typing is slow" report). Everything here is synthetic and offline.
@MainActor
final class StreamingRenderIsolationTests: XCTestCase {
    static let key = "agent:main:streaming-isolation"
    static let messageCount = 600
    static let tokenCount = 120

    private var grown = false

    override func setUp() async throws {
        let originalInput = TranscriptGrowthPacing.secondsSinceUserInput
        let originalGrowth = TranscriptGrowthPacing.didGrowWindow
        let originalProbe = ChatViewRenderProbe.bodyEvaluated
        addTeardownBlock { @MainActor in
            TranscriptGrowthPacing.secondsSinceUserInput = originalInput
            TranscriptGrowthPacing.didGrowWindow = originalGrowth
            ChatViewRenderProbe.bodyEvaluated = originalProbe
        }
        TranscriptGrowthPacing.secondsSinceUserInput = { .infinity }
        TranscriptGrowthPacing.didGrowWindow = { [weak self] key, count in
            if key == Self.key, count >= TranscriptWindow.defaultInitialItemCount { self?.grown = true }
        }
    }

    private func makeStore() async -> ChatStore {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CastStreamingIsolation-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let cache = TranscriptCache(workspaceID: "streaming-isolation", root: root)
        let messages = ChatSwitchRenderLatencyTests.transcript(chat: 0, count: Self.messageCount)
        await cache.save(messages, sessionKey: Self.key)
        return ChatStore(
            profile: .init(
                id: "streaming-isolation", name: "Test",
                gatewayURL: URL(string: "wss://example.invalid")!, accent: "blue"),
            transcriptCacheRoot: root,
            operationsLedgerRoot: root.appendingPathComponent("operations"))
    }

    private func host(_ store: ChatStore) -> NSWindow {
        let view = NSHostingView(rootView: HStack(spacing: 0) {
            ChatView(store: store, allowsSending: false, showsComposer: false)
            SessionListView(store: store).frame(width: 280)
        }.environment(\.scenePhase, .active))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 800),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = view
        window.orderFront(nil)
        addTeardownBlock { @MainActor in
            window.orderOut(nil)
            window.contentView = nil
        }
        return window
    }

    private func transcriptScrollView(in window: NSWindow) -> NSScrollView? {
        func find(_ view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap(find).first
        }
        return window.contentView.flatMap(find)
    }

    private func distanceFromBottom(_ window: NSWindow) -> CGFloat {
        guard let scroll = self.transcriptScrollView(in: window), let document = scroll.documentView
        else { return .infinity }
        let visible = scroll.documentVisibleRect
        return document.isFlipped ? document.bounds.maxY - visible.maxY : visible.minY - document.bounds.minY
    }

    private static func event(_ name: String, payload: [String: Any]) throws -> EventFrame {
        let data = try JSONSerialization.data(withJSONObject: ["event": name, "payload": payload])
        return try JSONDecoder().decode(EventFrame.self, from: data)
    }

    private func agent(_ stream: String, _ data: [String: Any]) throws -> EventFrame {
        try Self.event("agent", payload: [
            "runId": "run-stream", "sessionKey": Self.key, "stream": stream, "data": data,
        ])
    }

    func testStreamedTokensDoNotReevaluateTheTranscript() async throws {
        let store = await makeStore()
        let window = self.host(store)
        store.selectedSessionKey = Self.key

        // Open the conversation and let the staged window finish growing, as a reader who
        // has had the chat open for a while would see it.
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, !(self.grown && store.messages.count == Self.messageCount) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(store.messages.count, Self.messageCount)
        XCTAssertTrue(self.grown, "The transcript window must reach its full size before streaming")
        try await Task.sleep(for: .milliseconds(500))

        var evaluations = 0
        ChatViewRenderProbe.bodyEvaluated = { evaluations += 1 }
        let probe = MainThreadStallProbe()
        try await Task.sleep(for: .milliseconds(50))
        probe.reset()
        let started = DispatchTime.now().uptimeNanoseconds

        // One agent turn at a realistic token cadence, with tool activity interleaved.
        store.handleEvent(try self.agent("lifecycle", ["phase": "start"]))
        var expected = ""
        for token in 0..<Self.tokenCount {
            let word = "word\(token) "
            expected += word
            store.handleEvent(try self.agent("assistant", ["delta": word]))
            if token.isMultiple(of: 20) {
                store.handleEvent(try self.agent("tool", ["phase": "start", "name": "exec", "toolCallId": "call-\(token)"]))
                store.handleEvent(try self.agent("tool", ["phase": "result", "name": "exec", "toolCallId": "call-\(token)"]))
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        try await Task.sleep(for: .milliseconds(400))

        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        let reading = probe.reading()
        let fromBottom = self.distanceFromBottom(window)
        print(String(
            format: "STREAMING_RENDER tokens=%d chatview_body_evaluations=%d longest_stall_ms=%.0f elapsed_ms=%.0f from_bottom=%.0f",
            Self.tokenCount, evaluations, reading.longestMilliseconds, elapsed, Double(fromBottom)))

        XCTAssertEqual(store.streamingText, expected, "Every token must still reach the live tail")
        XCTAssertTrue(store.isAgentTurnActive)
        // Before isolation this was at least one evaluation per token. A handful covers the
        // turn becoming active; the stream itself must re-render only the live tail.
        XCTAssertLessThanOrEqual(
            evaluations, 8,
            "Streamed tokens must not re-evaluate the transcript (\(evaluations) for \(Self.tokenCount) tokens)")
        XCTAssertLessThan(fromBottom, 4, "The growing reply must stay in view at the tail")
    }
}
#endif
