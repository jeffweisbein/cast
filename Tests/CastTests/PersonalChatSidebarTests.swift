import Foundation
import XCTest
@testable import Cast

final class PersonalChatSidebarTests: XCTestCase {
    let chatKey = "agent:main:cast-chat-11111111-1111-4111-8111-111111111111"
    func row(_ key: String, _ extra: [String: Any] = [:]) throws -> SessionRow {
        var data: [String: Any] = ["key": key, "sessionId": "same-identity", "displayName": key]
        data.merge(extra) { _, new in new }
        return try JSONDecoder().decode(SessionRow.self, from: JSONSerialization.data(withJSONObject: data))
    }
    @MainActor func store(root: URL? = nil) -> ChatStore {
        let root = root ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ChatStore(profile: .init(id: "personal-tests", name: "Test", gatewayURL: URL(string: "wss://example.invalid")!, accent: "blue"), transcriptCacheRoot: root, operationsLedgerRoot: root)
        store.isNotificationContextVisible = false
        return store
    }
    @MainActor func testRelaunchRestoresLastChatButNeverOverridesBackOrExplicitRoute() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = store(root: root)
        first.selectedSessionKey = chatKey
        let reopened = store(root: root)
        reopened.restoreLastChatIfNeeded()
        XCTAssertEqual(reopened.selectedSessionKey, chatKey)
        reopened.selectedSessionKey = nil
        reopened.restoreLastChatIfNeeded()
        XCTAssertNil(reopened.selectedSessionKey)
        let list = store(root: root)
        list.restoreLastChatIfNeeded()
        XCTAssertNil(list.selectedSessionKey)
        list.selectedSessionKey = chatKey
        let linked = store(root: root)
        linked.selectedSessionKey = "agent:main:other"
        linked.restoreLastChatIfNeeded()
        XCTAssertEqual(linked.selectedSessionKey, "agent:main:other")
    }

    @MainActor func testRelaunchIsGatewayScopedAndHonorsHidingAndRepairing() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let original = store(root: root)
        original.selectedSessionKey = chatKey
        let other = ChatStore(profile: .init(id: "personal-tests", name: "Test", gatewayURL: URL(string: "wss://elsewhere.invalid")!, accent: "blue"), transcriptCacheRoot: root, operationsLedgerRoot: root)
        other.restoreLastChatIfNeeded()
        XCTAssertNil(other.selectedSessionKey)
        original.setSessionHidden(true, sessionKey: chatKey)
        let hidden = store(root: root)
        hidden.restoreLastChatIfNeeded()
        XCTAssertNil(hidden.selectedSessionKey)
        original.selectedSessionKey = "agent:main:other"
        original.forgetLastChat()
        let reset = store(root: root)
        reset.restoreLastChatIfNeeded()
        XCTAssertNil(reset.selectedSessionKey)
    }

    func data(_ value: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: value) }

    func testIconScopeUsesTheProjectNotTheTitleAndKeepsUnassignedChatsSeparate() throws {
        let one = try row(chatKey, ["projectId": "repo-A"])
        let two = try row("agent:main:two", ["projectId": "repo-A"])
        XCTAssertEqual(one.iconScope, two.iconScope)
        XCTAssertTrue(one.hasIconProject)
        XCTAssertEqual(one.settingUnread(true).iconScope, one.iconScope)
        XCTAssertNotEqual(try row(chatKey).iconScope, try row(two.key).iconScope)
    }

    @MainActor func testProjectIconRoundTripAndRepairLegacyRankOnRefresh() async throws {
        let first = store(), second = store()
        let row = try row(chatKey, ["category": "Sample"])
        for device in [first, second] { device.installSessionSnapshotForTesting([row]) }
        var server: [String: Any] = [SidebarPreferences.chatPreferenceKey: [chatKey: ["rank": true, "pinned": true]]]
        func rpc(_ method: String, _ params: [String: Any?]) async throws -> Data {
            if method == "users.self" { return try data(["profile": ["id": "owner"]]) }
            if method == "users.prefs.get" {
                let keys = try XCTUnwrap(params["keys"] as? [String])
                return try data(["status": "ok", "entries": server.filter { keys.contains($0.key) }])
            }
            let wire = try JSONEncoder().encode(GatewayClient.jsonValue(params))
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: wire) as? [String: Any])
            for (k, v) in try XCTUnwrap(payload["entries"] as? [String: Any]) {
                server[k] = v is NSNull ? nil : v
            }
            return try data(["status": "ok"])
        }
        let icon = Data([11, 22, 33])
        first.setProjectIcon(icon, project: row.iconScope, workspace: first.profile.id)
        await first.syncChatSidebar(request: rpc)
        await second.syncChatSidebar(request: rpc)
        XCTAssertNil(first.chatSidebarSyncNotice)
        XCTAssertNil(second.chatSidebarSyncNotice)
        XCTAssertEqual(second.projectIcon(row.iconScope), icon)
        let repaired = try XCTUnwrap((server[SidebarPreferences.chatPreferenceKey] as? [String: [String: Any]])?[chatKey]?["rank"] as? NSNumber)
        XCTAssertNotEqual(CFGetTypeID(repaired), CFBooleanGetTypeID())
        XCTAssertEqual(repaired.intValue, 1)
        second.setProjectIcon(Data(), project: row.iconScope, workspace: second.profile.id)
        await second.syncChatSidebar(request: rpc)
        await first.syncChatSidebar(request: rpc)
        XCTAssertNil(first.projectIcon(row.iconScope))
    }

    @MainActor func testSidebarUsesLiveMessageWithoutSelectionAndIgnoresStaleRefresh() throws {
        let store = store()
        let stale = try row(chatKey, ["lastMessagePreview": "Old update", "updatedAt": 1000])
        store.installSessionSnapshotForTesting([stale])
        store.keepPersonalChat(chatKey)
        func message(_ role: String, _ text: String, at time: Double) throws {
            let payload: [String: Any] = ["sessionKey": chatKey, "message": [
                "role": role, "content": text, "timestamp": time] as [String: Any]]
            store.handleEvent(try JSONDecoder().decode(EventFrame.self, from:
                data(["event": "session.message", "payload": payload])))
        }
        try message("user", "New question", at: 2000)
        XCTAssertEqual(store.sidebarMessage(for: stale).text, "New question")
        try message("assistant", "New answer", at: 3000)
        try message("toolResult", "Not preview text", at: 4000)
        try message("assistant", "Earlier answer", at: 1500)
        try message("assistant", "NO_REPLY", at: 5000)
        store.installSessionSnapshotForTesting([stale])
        let latest = store.sidebarMessage(for: try XCTUnwrap(store.personalChats.first))
        XCTAssertEqual(latest.text, "New answer")
        XCTAssertEqual(latest.date, Date(timeIntervalSince1970: 3))
        let newer = try row(chatKey, ["lastMessagePreview": "From another device", "updatedAt": 6000])
        store.installSessionSnapshotForTesting([newer])
        try message("assistant", "New answer", at: 3000)
        XCTAssertEqual(store.sidebarMessage(for: newer).text, "From another device")
        let replacement = try row(chatKey, ["sessionId": "replacement", "lastMessagePreview": "Reset chat"])
        XCTAssertEqual(store.sidebarMessage(for: replacement).text, "Reset chat")
    }

    @MainActor func testUnopenedChatCatchesUpWithoutChangingSelectionOrLosingNewerEvents() async throws {
        let store = store()
        let stale = try row(chatKey, ["lastMessagePreview": "Yesterday", "updatedAt": 1000])
        store.installSessionSnapshotForTesting([stale])
        store.keepPersonalChat(chatKey)
        let selection = store.selectedSessionKey
        let response = try data(["previews": [["key": chatKey, "status": "ok", "items": [
            ["role": "assistant", "text": "While the phone was asleep"],
            ["role": "tool", "text": "tool output"],
            ["role": "assistant", "text": "NO_REPLY"]]]]])
        await store.refreshVisibleSidebar([chatKey]) { batch in
            XCTAssertEqual(batch, [self.chatKey])
            return response
        }
        XCTAssertEqual(store.sidebarMessage(for: stale).text, "While the phone was asleep")
        XCTAssertEqual(store.selectedSessionKey, selection)
        await store.refreshVisibleSidebar([chatKey]) { _ in
            let payload: [String: Any] = ["sessionKey": self.chatKey, "message": [
                "role": "user", "content": "Even newer", "timestamp": 3000] as [String: Any]]
            store.handleEvent(try JSONDecoder().decode(EventFrame.self, from:
                self.data(["event": "session.message", "payload": payload])))
            return response
        }
        XCTAssertEqual(store.sidebarMessage(for: stale).text, "Even newer")
    }

    @MainActor func testSidebarShowsAssistantStreamBeforeItsCommittedMessage() throws {
        let store = store()
        let stale = try row(chatKey, ["lastMessagePreview": "Old text"])
        store.installSessionSnapshotForTesting([stale])
        store.selectFromSidebar(chatKey)
        let payload = ["sessionKey": chatKey, "state": "delta", "deltaText": "Live reply"]
        store.handleEvent(try JSONDecoder().decode(EventFrame.self, from: data(["event": "chat", "payload": payload])))
        XCTAssertEqual(store.sidebarMessage(for: stale).text, "Live reply")
        XCTAssertNotEqual(store.sidebarMessage(for: try row("other")).text, "Live reply")
    }

    func testLegacyPinsAndHidesDecodeWithoutLoss() throws {
        let prefs = try JSONDecoder().decode(SidebarPreferences.self, from: Data("{\"hiddenKeys\":[\"agent:main:hidden\"],\"pinnedKeys\":[\"agent:main:kept\"]}".utf8))
        XCTAssertTrue(prefs.chat("agent:main:hidden").hidden)
        XCTAssertTrue(prefs.chat("agent:main:kept").kept)
        XCTAssertTrue(prefs.mergedChats([:])["agent:main:kept"]!.pinned)
    }
    @MainActor func testOnlyExplicitChatsAppearEvenWithUnmarkedProbesAndCategoryMetadata() throws {
        let store = store()
        var rows = try (0..<100).map { try row("agent:main:probe-\($0)", ["category": "Cast"]) }
        rows += [try row(chatKey), try row("agent:main:main"), try row("agent:main:cron:123"), try row("agent:main:worker", ["spawnedBy": chatKey])]
        store.installSessionSnapshotForTesting(rows)
        XCTAssertTrue(store.personalChats.isEmpty, "Even old empty Cast chats must require an explicit keep")
        store.keepPersonalChat(chatKey)
        store.keepPersonalChat("agent:main:main")
        store.keepPersonalChat("agent:main:probe-4")
        XCTAssertEqual(store.personalChats.count, 3)
        XCTAssertFalse(store.manageableChats.contains { $0.key == "agent:main:worker" })
        store.installSessionSnapshotForTesting(rows + [try row("agent:main:new-probe")])
        XCTAssertEqual(store.personalChats.count, 3, "Refresh must not opt in newly discovered sessions")
    }
    @MainActor func testArchiveHideAndUndoPreserveIdentityDraftAndDoNotBounceOnUpdates() throws {
        let store = store()
        store.installSessionSnapshotForTesting([try row(chatKey)])
        store.setDraft("Keep this draft", forSession: chatKey)
        store.cleanupPersonalChat(chatKey, archive: true)
        store.installSessionSnapshotForTesting([try row(chatKey, ["unread": true, "hasActiveRun": true])])
        XCTAssertTrue(store.personalChats.isEmpty)
        XCTAssertEqual(store.manageableChats.first?.sessionId, "same-identity")
        store.undoChatCleanup()
        XCTAssertEqual(store.personalChats.map(\.key), [chatKey])
        XCTAssertEqual(store.draft(forSession: chatKey), "Keep this draft")
        store.cleanupPersonalChat(chatKey, archive: false)
        XCTAssertTrue(store.personalChats.isEmpty)
        store.undoChatCleanup()
        XCTAssertEqual(store.personalChats.count, 1)
    }
    @MainActor func testPinsReorderAndRestoreAcrossColdStore() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let a = chatKey, b = "agent:main:cast-chat-22222222-2222-4222-8222-222222222222"
        let rows = [try row(a), try row(b)]
        let first = store(root: root); first.installSessionSnapshotForTesting(rows)
        first.updatePersonalChat(a) { $0.title = "Cast"; $0.pinned = true; $0.rank = 0 }
        first.updatePersonalChat(b) { $0.title = "Cackles"; $0.pinned = true; $0.rank = 1 }
        first.movePinnedChat(b, by: -1)
        let cold = store(root: root); cold.installSessionSnapshotForTesting(rows)
        XCTAssertEqual(cold.personalChats.map(\.key), [b, a])
        XCTAssertEqual(cold.chatTitle(rows[0]), "Cast")
        cold.cleanupPersonalChat(a, archive: true)
        let next = store(root: root); next.installSessionSnapshotForTesting(rows)
        XCTAssertEqual(next.personalChats.map(\.key), [b])
        next.keepPersonalChat(a)
        XCTAssertEqual(next.personalChats.count, 2)
    }
    func testPendingChangesSurviveOlderSyncAcknowledgment() {
        var prefs = SidebarPreferences()
        prefs.updateChat(chatKey) { $0.hidden = true }
        let sent = prefs.pendingChats!
        prefs.updateChat(chatKey) { $0.hidden = false; $0.pinned = true }
        prefs.receiveChats(sent, sent: sent)
        XCTAssertFalse(prefs.chat(chatKey).hidden)
        XCTAssertTrue(prefs.chat(chatKey).pinned)
        XCTAssertNotNil(prefs.pendingChats?[chatKey])
    }
    @MainActor func testCASConflictMergesOtherDeviceChangesAndReceivesArchive() async throws {
        let store = store(); store.installSessionSnapshotForTesting([try row(chatKey)])
        store.keepPersonalChat(chatKey)
        var writes = 0; var reads = 0
        let remoteKey = "agent:main:other"
        var remote = [String: ChatSidebarPreference]()
        await store.syncChatSidebar { method, params in
            if method == "users.self" { return try self.data(["profile": ["id": "owner"]]) }
            if method == "users.prefs.get" {
                if (params["keys"] as? [String])?.contains(SidebarPreferences.chatPreferenceKey) == true { reads += 1 }
                let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(remote))
                return try self.data(["status": "ok", "entries": [SidebarPreferences.chatPreferenceKey: object]])
            }
            writes += 1
            if writes == 1 { remote[remoteKey] = ChatSidebarPreference(kept: true, pinned: true); return try self.data(["status": "conflict"]) }
            let entries = params["entries"] as! [String: Any]
            let object = entries[SidebarPreferences.chatPreferenceKey] as! [String: Any]
            XCTAssertNotNil(object[remoteKey])
            return try self.data(["status": "ok"])
        }
        XCTAssertEqual(writes, 2); XCTAssertEqual(reads, 2)
        XCTAssertTrue(store.sidebarPreferences.chat(remoteKey).pinned)
        XCTAssertTrue((store.sidebarPreferences.pendingChats ?? [:]).isEmpty)
        remote[chatKey] = ChatSidebarPreference(kept: true, archived: true)
        await store.syncChatSidebar { method, _ in
            if method == "users.self" { return try self.data(["profile": ["id": "owner"]]) }
            let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(remote))
            return try self.data(["status": "ok", "entries": [SidebarPreferences.chatPreferenceKey: object]])
        }
        XCTAssertTrue(store.isChatArchived(chatKey)); XCTAssertFalse(store.personalChats.contains { $0.key == chatKey })
    }
    @MainActor func testAccountSwitchCannotUploadPreviousPreferences() async throws {
        let store = store(); store.keepPersonalChat(chatKey)
        await store.syncChatSidebar { method, _ in
            if method == "users.self" { return try self.data(["profile": ["id": "first"]]) }
            if method == "users.prefs.get" { return try self.data(["status": "ok", "entries": [:]]) }
            return try self.data(["status": "ok"])
        }
        var methods = [String]()
        await store.syncChatSidebar { method, _ in methods.append(method); return try self.data(["profile": ["id": "other"]]) }
        XCTAssertEqual(methods, ["users.self"])
        XCTAssertNotNil(store.chatSidebarSyncNotice)
    }
    @MainActor func testMalformedRemoteLeavesLocalAndPendingChoicesIntact() async throws {
        let store = store(); store.keepPersonalChat(chatKey)
        await store.syncChatSidebar { method, _ in
            if method == "users.self" { return try self.data(["profile": ["id": "owner"]]) }
            XCTAssertEqual(method, "users.prefs.get")
            return try self.data(["status": "ok", "entries": [SidebarPreferences.chatPreferenceKey: "invalid"]])
        }
        XCTAssertTrue(store.sidebarPreferences.chat(chatKey).kept)
        XCTAssertNotNil(store.sidebarPreferences.pendingChats?[chatKey])
        XCTAssertNotNil(store.chatSidebarSyncNotice)
    }
    @MainActor func testOpeningAndCancellingComposerDoesNotCreateChat() throws {
        let store = store(); store.installSessionSnapshotForTesting([try row(chatKey)])
        store.keepPersonalChat(chatKey)
        store.newPersonalChatPresented = true
        store.newPersonalChatPresented = false
        XCTAssertEqual(store.personalChats.map(\.key), [chatKey])
        XCTAssertFalse(store.projectMutationInFlight)
    }
    @MainActor func testKeptChatsSurviveMissingInventoryAndOfflineColdStart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = store(root: root)
        first.installSessionSnapshotForTesting([try row(chatKey, ["displayName": "Cast"])] )
        first.keepPersonalChat(chatKey)
        let cold = store(root: root)
        XCTAssertEqual(cold.personalChats.map(\.key), [chatKey])
        XCTAssertEqual(cold.chatTitle(cold.personalChats[0]), "Cast")
        cold.installSessionSnapshotForTesting(try (0..<100).map { try row("agent:main:recent-\($0)") })
        XCTAssertEqual(cold.personalChats.map(\.key), [chatKey])
    }
    func testCompactFormatAndLegacyHiddenOnlyEntriesDoNotExhaustSync() throws {
        var prefs = SidebarPreferences()
        for index in 0..<100 { prefs.setHidden(true, key: "agent:main:old-probe-\(index)") }
        prefs.setPinned(true, key: chatKey)
        XCTAssertEqual(prefs.mergedChats([:]).count, 1)
        let data = try JSONEncoder().encode(ChatSidebarPreference())
        XCTAssertEqual(String(data: data, encoding: .utf8), "{}")
        XCTAssertEqual(try JSONDecoder().decode(ChatSidebarPreference.self, from: Data("{}".utf8)), ChatSidebarPreference())
        XCTAssertTrue(prefs.isHidden("agent:main:old-probe-1"))
    }
    @MainActor func testArchiveSelectionClearsWithoutOpeningAnotherUnreadChat() throws {
        let store = store(); let second = "agent:main:second"
        store.installSessionSnapshotForTesting([try row(chatKey), try row(second, ["unread": true])])
        store.keepPersonalChat(chatKey); store.keepPersonalChat(second)
        store.selectFromSidebar(chatKey)
        let navigation = store.detailNavigationRequest
        store.cleanupPersonalChat(chatKey, archive: true)
        XCTAssertNil(store.selectedSessionKey)
        XCTAssertEqual(store.detailNavigationRequest, navigation)
        XCTAssertTrue(store.manageableChats.first { $0.key == second }!.isUnread)
    }
    @MainActor func testSyncDoesNotEvictDeliberatelyOpenedHiddenChat() async throws {
        let store = store(); store.installSessionSnapshotForTesting([try row(chatKey)])
        store.keepPersonalChat(chatKey); store.cleanupPersonalChat(chatKey, archive: false)
        store.selectFromSidebar(chatKey)
        let value = store.sidebarPreferences.chat(chatKey)
        await store.syncChatSidebar { method, _ in
            if method == "users.self" { return try self.data(["profile": ["id": "owner"]]) }
            let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode([self.chatKey: value]))
            return try self.data(["status": "ok", "entries": [SidebarPreferences.chatPreferenceKey: object]])
        }
        XCTAssertEqual(store.selectedSessionKey, chatKey)
    }
    @MainActor func testOverflowStillDownloadsRemoteChangesAndRetainsLocalPending() async throws {
        let store = store()
        for i in 0..<200 { store.keepPersonalChat("agent:main:kept-\(i)") }
        let other = "agent:main:another-device"
        await store.syncChatSidebar { method, _ in
            if method == "users.self" { return try self.data(["profile": ["id": "owner"]]) }
            XCTAssertEqual(method, "users.prefs.get", "Oversize upload must not be attempted")
            let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode([other: ChatSidebarPreference(kept: true, pinned: true)]))
            return try self.data(["status": "ok", "entries": [SidebarPreferences.chatPreferenceKey: object]])
        }
        XCTAssertTrue(store.sidebarPreferences.chat(other).pinned)
        XCTAssertEqual(store.sidebarPreferences.pendingChats?.count, 200)
        XCTAssertTrue(store.chatSidebarSyncNotice?.contains("storage is full") == true)
    }

    @MainActor func testChangingConversationClosesUnrelatedSidePaneButPreservesIt() throws {
        let store = store()
        let sideKey = "agent:main:cast-side-dddddddd-dddd-4ddd-8ddd-dddddddddddd"
        store.discoverSideChats([try row(sideKey, ["derivedTitle": "Saved side conversation"])])
        store.resumeSideChat(sideKey)
        XCTAssertTrue(store.isSideChatPresented)
        store.selectedSessionKey = chatKey
        XCTAssertFalse(store.isSideChatPresented)
        XCTAssertEqual(store.savedSideChats.map(\.sessionKey), [sideKey])
        store.resumeSideChat(sideKey)
        XCTAssertTrue(store.isSideChatPresented)
    }

    @MainActor func testLongDiscoveredTitleIsBoundedBeforeSync() async throws {
        let store = store()
        store.installSessionSnapshotForTesting([try row(chatKey, ["displayName": String(repeating: "é", count: 200)])])
        store.keepPersonalChat(chatKey)
        XCTAssertEqual(store.sidebarPreferences.chat(chatKey).title?.count, 100)
        var wrote = false
        await store.syncChatSidebar { method, _ in
            if method == "users.self" { return try self.data(["profile": ["id": "owner"]]) }
            if method == "users.prefs.get" { return try self.data(["status": "ok", "entries": [:]]) }
            wrote = true
            return try self.data(["status": "ok"])
        }
        XCTAssertTrue(wrote)
        XCTAssertNil(store.sidebarPreferences.pendingChats?[chatKey])
    }
    @MainActor func testBackendRestoreUsesIdentityAndPreservesConcurrentRowUpdate() async throws {
        let store = store(), archived = try row(chatKey, ["archived": true])
        store.installSessionSnapshotForTesting([archived])
        try await store.restorePersonalChat(archived) { method, params in
            XCTAssertEqual(method, "sessions.patch")
            XCTAssertEqual(params["expectedSessionId"] as? String, "same-identity")
            XCTAssertEqual(params["archived"] as? Bool, false)
            store.installSessionSnapshotForTesting([try self.row(self.chatKey, ["archived": true, "displayName": "Updated while restoring", "unread": true])])
            return try self.data(["ok": true])
        }
        XCTAssertEqual(store.personalChats.count, 1)
        XCTAssertEqual(store.chatTitle(store.personalChats[0]), "Updated while restoring")
        XCTAssertTrue(store.personalChats[0].isUnread)
        XCTAssertNotEqual(store.personalChats[0].archived, true)
    }
    @MainActor func testBackendRestoreRejectsFalseAckReplacementAndDisconnect() async throws {
        for failure in ["false-ack", "replacement", "disconnect"] {
            let store = store(), archived = try row(chatKey, ["archived": true])
            store.installSessionSnapshotForTesting([archived])
            do {
                try await store.restorePersonalChat(archived) { _, _ in
                    if failure == "replacement" { store.installSessionSnapshotForTesting([try self.row(self.chatKey, ["archived": true, "sessionId": "new-incarnation"])]) }
                    if failure == "disconnect" { store.suspendForBackground() }
                    return try self.data(["ok": failure != "false-ack"])
                }
                XCTFail("Restore must fail: " + failure)
            } catch {}
            XCTAssertTrue(store.personalChats.isEmpty)
            XCTAssertFalse(store.sidebarPreferences.chat(chatKey).kept)
        }
    }

}
