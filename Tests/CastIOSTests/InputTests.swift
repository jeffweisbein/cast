import UIKit
import SwiftUI
import XCTest
@testable import Cast

/// Offline iPhone simulator replay. Delays measure scheduling overrun, not physical
/// keyboard latency. Keep structural assertions independent of host speed.
@MainActor
final class InputTests: XCTestCase {
    func testPauseAndReconnectPermission() async throws {
        let suite = "cast.privacy." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = WorkspaceManager(defaults: defaults, credentialProvider: { _ in nil },
            includeDevelopmentWorkspaces: false, legacyLocalCredentialAvailable: false)
        XCTAssertFalse(defaults.bool(forKey: WorkspaceDisclosure.key))
        manager.allowSharing()
        XCTAssertTrue(defaults.bool(forKey: WorkspaceDisclosure.key))
        manager.pauseSharing()
        await manager.refreshAllAfterActivation()
        XCTAssertTrue(manager.sharingPaused)
        XCTAssertFalse(defaults.bool(forKey: WorkspaceDisclosure.key))
        manager.allowSharing()
        XCTAssertFalse(manager.sharingPaused)
    }

    func testTypingDuringLiveEvents() async throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "showAgentWork")
        defaults.set(false, forKey: "showAgentWork")
        defer { defaults.set(previous, forKey: "showAgentWork") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ChatStore(profile: .init(id: "typing", name: "Test",
            gatewayURL: URL(string: "wss://example.invalid")!, accent: "blue"),
            transcriptCacheRoot: root, operationsLedgerRoot: root.appendingPathComponent("operations"))
        let key = "agent:main:typing"
        store.selectedSessionKey = key
        try await Task.sleep(for: .milliseconds(200))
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
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView:
            ChatView(store: store, allowsSending: true, showsComposer: true).environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func editor(_ view: UIView) -> UITextView? {
            if let field = view as? UITextView { return field }
            for child in view.subviews { if let field = editor(child) { return field } }
            return nil
        }
        try await Task.sleep(for: .seconds(2))
        let field = try XCTUnwrap(editor(window))
        XCTAssertTrue(field.isFirstResponder)
        try await Task.sleep(for: .seconds(1))
        var expected = ""
        var renders = 0
        var composer = 0
        ChatViewRenderProbe.composerEvaluated = { composer += 1 }
        defer { ChatViewRenderProbe.composerEvaluated = nil }
        ChatViewRenderProbe.bodyEvaluated = { renders += 1 }
        defer { ChatViewRenderProbe.bodyEvaluated = nil }
        for phase in ["typing", "live"] {
            renders = 0
            composer = 0
            var delays: [Double] = []
            for i in 0..<60 {
                let start = DispatchTime.now().uptimeNanoseconds
                if phase == "live", i % 5 == 0 {
                    let event = try JSONDecoder().decode(EventFrame.self, from: JSONSerialization.data(withJSONObject:
                        ["event":"session.message","payload":["sessionKey":key,"message":["id":"live-\(i)",
                         "role":"assistant","timestamp":91000000+i,"content":[["type":"text","text":"update \(i)"]]]]]))
                    store.handleEvent(event)
                }
                try await Task.sleep(for: .milliseconds(35))
                delays.append(Double(DispatchTime.now().uptimeNanoseconds - start)/1e6 - 35)
                let char = i % 7 == 0 ? " " : "x"
                field.insertText(char)
                expected += char
            }
            try await Task.sleep(for: .milliseconds(400))
            print("IOS_INPUT \(phase) composer=\(composer) renders=\(renders) p95=\(delays.sorted()[56]) worst=\(delays.max()!) total=\(delays.reduce(0,+))")
            XCTAssertLessThan(composer, 10, "Do not rebuild the entire toolbar for every character")
            XCTAssertEqual(field.text, expected)
            XCTAssertEqual(store.draft(forSession: key), expected)
        }
        XCTAssertEqual(store.messages.last?.id, "live-55")
        XCTAssertEqual(store.messages.count, 90_012)
        XCTAssertEqual(store.transcriptItems(showAgentWork: false),
                       TranscriptBuilder.items(from: store.messages, showAgentWork: false))

        let other = "agent:main:other"
        store.setDraft("other draft", forSession: other)
        store.selectedSessionKey = other
        try await Task.sleep(for: .milliseconds(500))
        let otherField = try XCTUnwrap(editor(window))
        XCTAssertEqual(otherField.text, "other draft")
        otherField.insertText("!")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(store.draft(forSession: other), "other draft!")
        XCTAssertEqual(store.draft(forSession: key), expected)
        store.selectedSessionKey = key
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(editor(window)?.text, expected)
    }

    func testWhitespaceClearingAndLateEditsStayWithTheirOwnChat() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ChatStore(profile: .unconfigured, transcriptCacheRoot: root, operationsLedgerRoot: root)
        store.selectedSessionKey = "a"
        let a = IOSComposerDraft(store: store)
        a.text = "  \n"
        XCTAssertFalse(a.hasContent)
        a.text = "hello 👋"
        XCTAssertTrue(a.hasContent)
        store.selectedSessionKey = "b"
        let b = IOSComposerDraft(store: store)
        b.text = "new"
        a.text = "late edit"
        XCTAssertEqual(store.draft(forSession: "a"), "late edit")
        XCTAssertEqual(store.draft(forSession: "b"), "new")
        b.text = ""
        XCTAssertFalse(b.hasContent)
        XCTAssertEqual(store.draft(forSession: "b"), "")
    }
}
