import Foundation
import SwiftUI
import XCTest
@testable import Cast

/// What the model sheet is allowed to claim, and when it lets a request through.
final class SessionModelSheetStateTests: XCTestCase {
    private let levels = [
        ThinkingOption(id: "low", label: "Low"),
        ThinkingOption(id: "high", label: "High"),
    ]

    private func choice(
        _ id: String,
        provider: String = "openai",
        available: Bool? = true,
        levels: [ThinkingOption]? = nil,
        thinkingDefault: String? = nil) -> GatewayModelChoice
    {
        GatewayModelChoice(
            id: id, name: id.uppercased(), provider: provider, available: available,
            thinkingLevels: levels, thinkingDefault: thinkingDefault)
    }

    func testCurrentModelMatchesBareIdOrReferenceAndRespectsProvider() {
        let choices = [choice("astra", provider: "other"), choice("astra")]
        XCTAssertEqual(
            SessionModelSheetState.choice(matching: "astra", provider: "openai", in: choices)?.reference,
            "openai/astra")
        XCTAssertEqual(
            SessionModelSheetState.choice(matching: "openai/astra", provider: nil, in: choices)?.reference,
            "openai/astra")
        XCTAssertNil(SessionModelSheetState.choice(matching: nil, provider: nil, in: choices))
        XCTAssertNil(SessionModelSheetState.choice(matching: "", provider: nil, in: choices))
    }

    func testUnreportedValuesAreLabelledNotGuessed() {
        let state = SessionModelSheetState()
        XCTAssertEqual(state.currentModelLabel, "Not reported")
        XCTAssertEqual(state.currentReasoningLabel, "Not reported")
        XCTAssertNil(state.lastReplyLabel)
        XCTAssertNil(state.requestedLabel)
        XCTAssertFalse(state.lastReplyDiffers)
    }

    func testReasoningShowsOverrideBeforeDefault() {
        var state = SessionModelSheetState(
            sessionModel: "astra", thinkingOverride: "high", thinkingDefault: "low",
            choices: [choice("astra", levels: levels)])
        XCTAssertEqual(state.currentReasoningLabel, "High")
        state.thinkingOverride = nil
        XCTAssertEqual(state.currentReasoningLabel, "Model default · Low")
    }

    func testLastReplyIsReportedSeparatelyAndFlaggedOnlyWhenDifferent() {
        var state = SessionModelSheetState(
            sessionModel: "openai/astra", lastResponseModel: "astra", lastResponseProvider: "openai")
        XCTAssertEqual(state.lastReplyLabel, "openai/astra")
        XCTAssertFalse(state.lastReplyDiffers)
        XCTAssertEqual(state.summaryFootnote, "Cast shows only what the gateway reports.")

        state.lastResponseModel = "fallback-mini"
        XCTAssertTrue(state.lastReplyDiffers)
        XCTAssertTrue(state.summaryFootnote.contains("gateway fallback"))

        state.isConnected = false
        XCTAssertTrue(state.summaryFootnote.hasPrefix("Offline"))
    }

    func testRequestedModelIsNamedFromTheCatalogWhenKnown() {
        var state = SessionModelSheetState(pendingReference: "openai/astra", choices: [choice("astra")])
        XCTAssertEqual(state.requestedLabel, "ASTRA")
        state.choices = []
        XCTAssertEqual(state.requestedLabel, "openai/astra")
    }

    func testChangingModelCarriesEffortOnlyWhenSupported() {
        let withLevels = choice("astra", levels: levels)
        XCTAssertEqual(SessionModelSheetState.carriedEffort("high", to: withLevels), "high")
        XCTAssertEqual(SessionModelSheetState.carriedEffort("max", to: withLevels), "")
        XCTAssertEqual(SessionModelSheetState.carriedEffort("high", to: choice("plain")), "")
        XCTAssertEqual(SessionModelSheetState.carriedEffort(nil, to: withLevels), "")
        XCTAssertEqual(SessionModelSheetState.carriedEffort("high", to: nil), "")
    }

    func testModelWithoutLevelsExplainsTheMissingControl() {
        let state = SessionModelSheetState(
            choices: [choice("plain")], selectedReference: "openai/plain")
        XCTAssertTrue(state.effortOptions.isEmpty)
        XCTAssertEqual(state.reasoningUnavailableNote, "PLAIN does not report adjustable reasoning levels.")
        XCTAssertNil(SessionModelSheetState().reasoningUnavailableNote)
    }

    func testDefaultEffortLabelNamesTheDefaultLevelWhenReported() {
        var state = SessionModelSheetState(
            choices: [choice("astra", levels: levels, thinkingDefault: "low")],
            selectedReference: "openai/astra")
        XCTAssertEqual(state.defaultEffortLabel, "Default (Low)")
        state.choices = [choice("astra", levels: levels)]
        XCTAssertEqual(state.defaultEffortLabel, "Default")
    }

    func testApplyIsBlockedWithOneStatedReason() {
        let astra = choice("astra", levels: levels)
        let down = choice("down", available: false)
        var state = SessionModelSheetState(
            sessionModel: "astra", sessionProvider: "openai",
            choices: [astra, down, choice("nova")],
            selectedReference: "openai/astra")

        XCTAssertEqual(state.applyBlocker, "Already set for this conversation.")
        XCTAssertFalse(state.canApply)

        state.selectedReference = ""
        XCTAssertEqual(state.applyBlocker, "Choose a model.")

        state.selectedReference = "openai/down"
        XCTAssertEqual(state.applyBlocker, "DOWN is unavailable right now.")

        state.selectedReference = "openai/astra"
        state.selectedEffort = "max"
        XCTAssertEqual(state.applyBlocker, "Choose a reasoning level this model supports.")

        state.selectedEffort = "high"
        XCTAssertNil(state.applyBlocker)
        XCTAssertTrue(state.canApply)

        state.isSaving = true
        XCTAssertFalse(state.canApply)
        XCTAssertEqual(state.applyTitle, "Saving…")
        state.isSaving = false

        state.isConnected = false
        XCTAssertEqual(state.applyBlocker, "Reconnect to change this conversation’s model.")
        state.isConnected = true
        state.supportsControls = false
        XCTAssertTrue(state.applyBlocker?.contains("does not advertise model controls") == true)
    }

    func testChangeDetectionCoversModelAndReasoning() {
        let astra = choice("astra", levels: levels)
        var state = SessionModelSheetState(
            sessionModel: "astra", sessionProvider: "openai", thinkingOverride: "high",
            choices: [astra, choice("nova")],
            selectedReference: "openai/astra", selectedEffort: "high")
        XCTAssertFalse(state.hasChanges)

        // Returning to the model default clears an override, which is a real change.
        state.selectedEffort = ""
        XCTAssertTrue(state.hasChanges)

        state.selectedEffort = "high"
        state.selectedReference = "openai/nova"
        XCTAssertTrue(state.hasChanges)
    }

    func testChipLabelDropsProviderAndNeverInventsAModel() {
        XCTAssertEqual(ComposerModelStatus(model: "openai/gpt-6-astra", isConnected: true).chipLabel, "gpt-6-astra")
        XCTAssertEqual(ComposerModelStatus(model: " claude-opus-5 ", isConnected: false).chipLabel, "claude-opus-5")
        XCTAssertEqual(ComposerModelStatus(model: nil, isConnected: true).chipLabel, "Model")
        XCTAssertEqual(ComposerModelStatus(model: "  ", isConnected: true).chipLabel, "Model")
        // The descriptive label used for accessibility is unchanged.
        XCTAssertEqual(ComposerModelStatus(model: "openai/gpt-6-astra", isConnected: true).label,
                       "Model: openai/gpt-6-astra")
    }
}

/// An import is attached only after it really succeeded, in the draft it was started for.
@MainActor
final class ComposerImportQueueTests: XCTestCase {
    /// Reference-typed so the delivery closures record outcomes without capturing a `var`.
    private final class Outcomes {
        var delivered: [String] = []
        var discarded = 0
    }

    private struct Failure: LocalizedError {
        var errorDescription: String? { "Cast could not read that file." }
    }

    private let sessionA = ChatStore.AttachmentDraftTarget(
        workspaceID: "w", gatewayURL: URL(string: "wss://example.invalid")!, sessionKey: "agent:main:a")
    private let sessionB = ChatStore.AttachmentDraftTarget(
        workspaceID: "w", gatewayURL: URL(string: "wss://example.invalid")!, sessionKey: "agent:main:b")

    private func attachment(_ name: String = "note.txt") -> PreparedAttachment {
        PreparedAttachment(type: "file", mimeType: "text/plain", fileName: name, data: Data("x".utf8))
    }

    private func settle(_ queue: ComposerImportQueue, until done: @MainActor () -> Bool) async {
        for _ in 0 ..< 400 where !done() {
            try? await Task.sleep(for: .milliseconds(5))
        }
        _ = queue
    }

    func testSuccessDeliversOnceAndRemovesTheTile() async {
        let queue = ComposerImportQueue()
        let outcomes = Outcomes()
        let expected = self.attachment()
        let id = queue.enqueue(
            title: "note.txt", symbol: "doc", target: self.sessionA,
            work: { expected },
            deliver: { outcomes.delivered.append($0.fileName) })
        XCTAssertTrue(queue.isPreparing(id))
        XCTAssertEqual(queue.items(for: self.sessionA).map(\.title), ["note.txt"])

        await self.settle(queue) { queue.items.isEmpty }
        XCTAssertEqual(outcomes.delivered, ["note.txt"])
        XCTAssertTrue(queue.items.isEmpty)
    }

    func testFailureStaysVisibleWithItsReasonUntilDismissed() async {
        let queue = ComposerImportQueue()
        let outcomes = Outcomes()
        let id = queue.enqueue(
            title: "broken.bin", symbol: "doc", target: self.sessionA,
            work: { throw Failure() },
            deliver: { outcomes.delivered.append($0.fileName) })

        await self.settle(queue) { !queue.isPreparing(id) }
        XCTAssertTrue(outcomes.delivered.isEmpty)
        XCTAssertEqual(queue.items.first?.phase, .failed("Cast could not read that file."))

        queue.cancel(id)
        XCTAssertTrue(queue.items.isEmpty)
    }

    func testCancelledImportIsDiscardedAndNeverAttached() async {
        let queue = ComposerImportQueue()
        let outcomes = Outcomes()
        let expected = self.attachment()
        let id = queue.enqueue(
            title: "slow.mov", symbol: "doc", target: self.sessionA,
            work: {
                // Finishes despite cancellation, as a copy that is already on disk would.
                try? await Task.sleep(for: .milliseconds(40))
                return expected
            },
            deliver: { outcomes.delivered.append($0.fileName) },
            discard: { _ in outcomes.discarded += 1 })

        queue.cancel(id)
        XCTAssertTrue(queue.items.isEmpty, "Cancel removes the tile immediately")

        await self.settle(queue) { outcomes.discarded > 0 }
        XCTAssertTrue(outcomes.delivered.isEmpty)
        XCTAssertEqual(outcomes.discarded, 1)
        XCTAssertTrue(queue.items.isEmpty)
    }

    func testTilesAreScopedToTheDraftTheyWereStartedFor() {
        let queue = ComposerImportQueue()
        let a = queue.begin(title: "for A", symbol: "doc", target: self.sessionA)
        queue.report("The clipboard has no image.", title: "Paste Image", symbol: "doc.on.clipboard", target: self.sessionB)

        XCTAssertEqual(queue.items(for: self.sessionA).map(\.title), ["for A"])
        XCTAssertEqual(queue.items(for: self.sessionB).map(\.title), ["Paste Image"])

        // Clearing failures never removes work that is still running, in any conversation.
        queue.clearFailures(for: self.sessionA)
        queue.clearFailures(for: self.sessionB)
        XCTAssertTrue(queue.isPreparing(a))
        XCTAssertTrue(queue.items(for: self.sessionB).isEmpty)
    }

    func testProgressTitleAppliesOnlyWhilePreparing() {
        let queue = ComposerImportQueue()
        let id = queue.begin(title: "3 photos and videos", symbol: "photo", target: self.sessionA)
        queue.retitle(id, "Preparing 2 of 3")
        XCTAssertEqual(queue.items.first?.title, "Preparing 2 of 3")

        queue.fail(id, message: "That image format could not be decoded.")
        queue.retitle(id, "Preparing 3 of 3")
        XCTAssertEqual(queue.items.first?.title, "Preparing 2 of 3")
        XCTAssertFalse(queue.isPreparing(id))
    }

    func testWorkAttachedAfterCancellationIsCancelled() async {
        let queue = ComposerImportQueue()
        let id = queue.begin(title: "photo", symbol: "photo", target: self.sessionA)
        queue.cancel(id)
        let task = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        queue.attach(task, to: id)
        XCTAssertTrue(task.isCancelled)
    }

    func testThumbnailDecoderRejectsNonImages() {
        XCTAssertNil(ComposerThumbnailDecoder.thumbnail(from: Data(), maxPixelSize: 224))
        XCTAssertNil(ComposerThumbnailDecoder.thumbnail(from: Data("not an image".utf8), maxPixelSize: 224))
    }
}

/// The suite is macOS-hosted and cannot instantiate the iOS composer, so these keep a narrow
/// source guard on the properties of it that protect the operator.
final class IOSComposerStructureTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func testComposerHasOneAddEntryAndOnlySupportedSources() throws {
        let chat = try self.source("Sources/App/ChatView.swift")
        // One add entry per platform: the iOS `addMenu` and the Mac `macAddMenu`.
        XCTAssertEqual(chat.components(separatedBy: "accessibilityIdentifier(\"composer-add-menu\")").count, 3)
        let mac = try XCTUnwrap(chat.range(of: "private var macAddMenu: some View"))
        let macEnd = try XCTUnwrap(chat[mac.upperBound...].range(of: "accessibilityIdentifier(\"composer-add-menu\")"))
        let macMenu = String(chat[mac.upperBound ..< macEnd.lowerBound])
        for supported in ["Files…", "Paste Image", "Attach a Window…", "Deliver Replies Externally"] {
            XCTAssertTrue(macMenu.contains(supported), supported)
        }
        let start = try XCTUnwrap(chat.range(of: "private var addMenu: some View"))
        let end = try XCTUnwrap(chat[start.upperBound...].range(of: "accessibilityIdentifier(\"composer-add-menu\")"))
        let menu = String(chat[start.upperBound ..< end.lowerBound])
        for supported in ["Photos & Videos", "Files", "Paste Image", "Deliver Replies Externally"] {
            XCTAssertTrue(menu.contains(supported), supported)
        }
        for unsupported in ["Camera", "Connector", "Skill", "Project"] {
            XCTAssertFalse(menu.contains(unsupported), "\(unsupported) has no implementation behind it")
        }
    }

    func testExternalDeliveryStillRequiresConfirmationAndIsVisibleWhenOn() throws {
        let chat = try self.source("Sources/App/ChatView.swift")
        XCTAssertTrue(chat.contains("if self.model.deliverExternally {\n            self.confirmingDelivery = true"))
        XCTAssertTrue(chat.contains("Button(\"Deliver externally\", role: .destructive) { self.performSend(deliver: true) }"))
        XCTAssertTrue(chat.contains("deliversExternally: self.model.deliverExternally"))
        let tray = try self.source("Sources/App/ComposerAttachmentTray.swift")
        XCTAssertTrue(tray.contains("if self.deliversExternally {"))
        XCTAssertTrue(tray.contains("External delivery on"))
    }

    func testImportsBindToTheDraftCapturedBeforeThePickerOpens() throws {
        let chat = try self.source("Sources/App/ChatView.swift")
        XCTAssertTrue(chat.contains("self.photoTarget = self.store.attachmentDraftTarget\n                    self.showingPhotos = true"))
        XCTAssertTrue(chat.contains("self.importTarget = self.store.attachmentDraftTarget\n                    self.importing = true"))
        XCTAssertTrue(chat.contains("let target = self.photoTarget ?? self.store.attachmentDraftTarget"))
    }

    func testModelSheetUsesTheSessionKeyItWasOpenedWith() throws {
        let sheet = try self.source("Sources/App/SessionModelSettingsView.swift")
        XCTAssertTrue(sheet.contains("changeSessionModel(key: self.sessionKey, reference: reference, effort: effort)"))
        XCTAssertTrue(sheet.contains("loadModelChoices(for: self.sessionKey)"))
        XCTAssertFalse(sheet.contains("changeSessionModel(key: self.store.selectedSessionKey"))
    }
}

/// The orange workspace preview: reply-owned activity, the quiet composer opt-in, the
/// writing rail and the brand palette's measured contrast.
final class OrangeWorkspacePreviewTests: XCTestCase {
    private let base: Double = 1_784_600_000_000

    private func text(_ text: String, role: String = "assistant", id: String, offset: Double = 0, model: String? = nil) -> ChatMessage {
        ChatMessage(
            id: id, role: role,
            blocks: [ChatContentBlock(type: "text", text: text, thinking: nil, name: nil, mimeType: nil, fileName: nil)],
            timestamp: self.base + offset, responseModel: model)
    }

    private func tool(_ name: String, callID: String, id: String, offset: Double = 0, args: [String: Any?] = [:]) -> ChatMessage {
        ChatMessage(
            id: id, role: "assistant",
            blocks: [ChatContentBlock(
                type: "toolCall", text: nil, thinking: nil, name: name, mimeType: nil, fileName: nil,
                id: callID, arguments: AnyCodable(args.mapValues { AnyCodable($0) }))],
            timestamp: self.base + offset)
    }

    private func toolResult(id: String, role: String = "toolResult") -> ChatMessage {
        ChatMessage(
            id: id, role: role,
            blocks: [ChatContentBlock(type: "toolResult", text: "ok", thinking: nil, name: nil, mimeType: nil, fileName: nil)],
            timestamp: self.base)
    }

    func testQuietApprovalMatchesItsChatAcrossGatewayKeyForms() throws {
        let approval = try JSONDecoder().decode(ExecApproval.self, from: Data(
            #"{"id":"a1","request":{"sessionKey":"main"}}"#.utf8))
        XCTAssertTrue(approval.belongs(to: "agent:main:main"))
        XCTAssertFalse(approval.belongs(to: "agent:main:other"))
        XCTAssertFalse(approval.belongs(to: nil))
    }

    // MARK: Reply activity

    func testDisplayedTurnMatchesWholeHistoryAcrossAnchorsAndInvisibleUserRows() {
        let rows = [
            self.tool("Read", callID: "a", id: "tool0"),
            self.text("No prior prompt", id: "a0"),
            self.text("First prompt", role: "user", id: "u1"),
            self.text("Checking", id: "a1"),
            self.tool("bash", callID: "b", id: "tool1", args: ["command": "date"]),
            self.toolResult(id: "r1", role: "user"),
            self.text("Done", id: "a2"),
            self.tool("Read", callID: "c", id: "tool2"),
            self.text("Next prompt", role: "user", id: "u2"),
            self.text("No tools", id: "a3")
        ]
        let full = ReplyActivityIndex.build(from: rows)
        for id in ["a0", "a1", "a2", "a3", "missing"] {
            let range = ReplyActivityIndex.turnRange(containing: id, in: rows)
            let turn = range.map { ReplyActivityIndex.build(from: Array(rows[$0])) }
            XCTAssertEqual(turn?.activity(id: id), full.activity(id: id))
        }
        XCTAssertEqual(full.activity(id: "a2")?.records.count, 2)
    }

    func testActivityBelongsOnlyToItsOwnTurnAndAnchorsOnTheFinalReply() throws {
        let index = ReplyActivityIndex.build(from: [
            self.text("Fix the build", role: "user", id: "u1"),
            self.text("Looking.", id: "a1", offset: 1000),
            self.tool("bash", callID: "c1", id: "t1", offset: 2000, args: ["command": "make test"]),
            self.toolResult(id: "r1"),
            self.tool("Edit", callID: "c2", id: "t2", offset: 3000, args: ["file_path": "/src/a.swift"]),
            self.text("Fixed.", id: "a2", offset: 65_000, model: "gpt-6-astra"),
            self.text("Thanks", role: "user", id: "u2", offset: 70_000),
            self.tool("Read", callID: "c3", id: "t3", offset: 71_000),
            self.text("Here it is.", id: "a3", offset: 72_000),
        ])
        let first = try XCTUnwrap(index.activity(id: "a2"))
        XCTAssertEqual(first.records.map(\.id), ["c1", "c2"], "Only calls from this turn")
        XCTAssertEqual(first.records.map(\.summary), ["make test", "/src/a.swift"])
        XCTAssertEqual(first.records.first?.displayName, "Bash")
        XCTAssertEqual(first.promptExcerpt, "Fix the build")
        XCTAssertEqual(first.models, ["gpt-6-astra"])
        XCTAssertEqual(first.elapsed ?? -1, 65, accuracy: 0.001)
        XCTAssertEqual(first.stepSummary, "2 tool steps")
        XCTAssertNil(index.activity(id: "a1"), "Interim text in a turn is not the anchor")

        let second = try XCTUnwrap(index.activity(id: "a3"))
        XCTAssertEqual(second.records.map(\.id), ["c3"])
        XCTAssertEqual(second.promptExcerpt, "Thanks")
        XCTAssertTrue(second.models.isEmpty, "No model is claimed when none was reported")
        XCTAssertEqual(index.activity(inGroupMessageIDs: ["a1", "a2"])?.id, "a2")
    }

    func testTurnsWithoutRecordedToolsHaveNoActivity() {
        let index = ReplyActivityIndex.build(from: [
            self.text("Hi", role: "user", id: "u1"),
            self.text("Hello!", id: "a1"),
        ])
        XCTAssertNil(index.activity(id: "a1"))
        XCTAssertNil(index.activity(inGroupMessageIDs: ["a1"]))
        XCTAssertEqual(index, .empty)
    }

    func testBodylessUserToolResultsDoNotSplitTheTurn() throws {
        let index = ReplyActivityIndex.build(from: [
            self.text("Run it", role: "user", id: "u1"),
            self.tool("Bash", callID: "c1", id: "t1"),
            self.toolResult(id: "r1", role: "user"),
            self.text("Done.", id: "a1"),
        ])
        let activity = try XCTUnwrap(index.activity(id: "a1"))
        XCTAssertEqual(activity.records.map(\.id), ["c1"])
        XCTAssertEqual(activity.promptMessageID, "u1")
    }

    func testDuplicateCallIDsAreListedOnceAndMissingTimestampsOmitElapsed() throws {
        let replay = ChatMessage(
            id: "t2", role: "assistant",
            blocks: [ChatContentBlock(type: "toolCall", text: nil, thinking: nil, name: "Bash", mimeType: nil, fileName: nil, id: "c1")],
            timestamp: nil)
        let reply = ChatMessage(
            id: "a1", role: "assistant",
            blocks: [ChatContentBlock(type: "text", text: "Done", thinking: nil, name: nil, mimeType: nil, fileName: nil)],
            timestamp: nil)
        let index = ReplyActivityIndex.build(from: [
            self.text("Go", role: "user", id: "u1"),
            self.tool("Bash", callID: "c1", id: "t1"),
            replay,
            reply,
        ])
        let activity = try XCTUnwrap(index.activity(id: "a1"))
        XCTAssertEqual(activity.records.count, 1)
        XCTAssertNil(activity.elapsed, "Elapsed is shown only when both ends carry timestamps")
    }

    func testAnswersOnlyFilterKeepsTheActivityAnchorVisible() throws {
        let messages = [
            self.text("Fix it", role: "user", id: "u1"),
            self.text("Looking.", id: "a1"),
            self.tool("Bash", callID: "c1", id: "t1"),
            self.text("Fixed.", id: "a2"),
        ]
        let anchor = try XCTUnwrap(ReplyActivityIndex.build(from: messages).activity(id: "a2"))
        let visibleIDs = TranscriptBuilder.answers(from: messages).map(\.id)
        XCTAssertTrue(visibleIDs.contains(anchor.id), "Hiding agent work must not hide the way into its activity")
    }

    // MARK: Composer opt-in

    private func isolatedDefaults() -> UserDefaults {
        let name = "cast.tests.orange.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    func testFreshInstallStartsQuietAndExistingInstallKeepsModelControls() {
        let fresh = self.isolatedDefaults()
        XCTAssertFalse(ComposerPreferences.migrate(defaults: fresh))
        XCTAssertEqual(fresh.object(forKey: ComposerPreferences.showsModelControlsKey) as? Bool, false)

        let existing = self.isolatedDefaults()
        existing.set(Data(), forKey: "cast.workspaceProfiles.v2")
        XCTAssertTrue(ComposerPreferences.migrate(defaults: existing))
        // Later prior-use writes never flip a resolved choice.
        fresh.set("w", forKey: "cast.selectedWorkspace")
        XCTAssertFalse(ComposerPreferences.migrate(defaults: fresh))
    }

    func testExplicitModelControlChoiceIsNeverRewritten() {
        let defaults = self.isolatedDefaults()
        defaults.set(true, forKey: ComposerPreferences.showsModelControlsKey)
        XCTAssertTrue(ComposerPreferences.migrate(defaults: defaults))
        defaults.set(false, forKey: ComposerPreferences.showsModelControlsKey)
        defaults.set("w", forKey: "cast.selectedWorkspace")
        XCTAssertFalse(ComposerPreferences.migrate(defaults: defaults))
    }

    func testPendingModelChangeStaysVisibleWhenControlsAreOff() {
        XCTAssertFalse(ComposerPreferences.showsInlineControl(optedIn: false, hasPendingChange: false))
        XCTAssertTrue(ComposerPreferences.showsInlineControl(optedIn: false, hasPendingChange: true))
        XCTAssertTrue(ComposerPreferences.showsInlineControl(optedIn: true, hasPendingChange: false))
    }

    func testComposerLineLimitsFollowLayout() {
        XCTAssertEqual(ComposerLayout.maximumLines(verticalCompact: true, regularWidth: true, accessibilitySize: false), 2)
        XCTAssertEqual(ComposerLayout.maximumLines(verticalCompact: false, regularWidth: false, accessibilitySize: false), 5)
        XCTAssertEqual(ComposerLayout.maximumLines(verticalCompact: false, regularWidth: false, accessibilitySize: true), 3)
        XCTAssertEqual(ComposerLayout.maximumLines(verticalCompact: false, regularWidth: true, accessibilitySize: false), 10)
        XCTAssertEqual(ComposerLayout.maximumLines(verticalCompact: false, regularWidth: true, accessibilitySize: true), 5)
    }

    // MARK: Rail, sidebar order, brand

    func testRailShowsOnlyOnWideCollapsedLayoutsAndOnlyExpansionEndsWritingMode() {
        XCTAssertTrue(WorkspaceRailState.showsRail(eligible: true, visibility: .detailOnly))
        XCTAssertFalse(WorkspaceRailState.showsRail(eligible: false, visibility: .detailOnly))
        XCTAssertFalse(WorkspaceRailState.showsRail(eligible: true, visibility: .all))
        XCTAssertEqual(WorkspaceRailState.persistedValue(current: true, visibility: .all), false)
        XCTAssertNil(WorkspaceRailState.persistedValue(current: true, visibility: .doubleColumn))
        XCTAssertNil(WorkspaceRailState.persistedValue(current: false, visibility: .detailOnly),
                     "A system auto-collapse must not persist writing mode")
        XCTAssertNil(WorkspaceRailState.persistedValue(current: true, visibility: .automatic))
    }

    func testAppIconsMatchPersonalTitlesWithoutProjectMetadata() {
        for (title, asset) in [("Cast", "CastMark"), ("Cackles", "RailCackles"), ("RunPR", "RailRunPR"),
                               ("Paper Pal", "RailPaperPal"), ("  hype LAB ", "RailHypeLab")] {
            XCTAssertEqual(ChatArtwork.asset(category: nil, title: title), asset)
        }
        XCTAssertEqual(ChatArtwork.asset(category: "General", title: "RunPR"), "RailRunPR")
        XCTAssertEqual(ChatArtwork.asset(category: "Cackles", title: "Ship an update"), "RailCackles")
        XCTAssertNil(ChatArtwork.asset(category: nil, title: "Forecast"))
        XCTAssertNil(ChatArtwork.asset(category: nil, title: "Social"))
    }

    func testRailMonograms() {
        XCTAssertEqual(WorkspaceRail.monogram(for: "Cast release"), "CR")
        XCTAssertEqual(WorkspaceRail.monogram(for: "runpr"), "R")
        XCTAssertEqual(WorkspaceRail.monogram(for: "  "), "#")
    }

    func testRecentOrderSortsOnlyByRealActivityAndKeepsNameOrderOtherwise() {
        func row(_ key: String, _ updated: Double?) -> SessionRow {
            SessionRow(key: key, kind: "direct", displayName: key, derivedTitle: nil, lastMessagePreview: nil,
                       channel: nil, updatedAt: updated, unread: nil, pinned: nil,
                       hasActiveRun: nil, model: nil, status: nil, abortedLastRun: nil)
        }
        let rows = [row("a", 1_000), row("b", nil), row("c", 3_000), row("d", nil)]
        XCTAssertEqual(PersonalChatOrder.ordered(rows, by: .name).map(\.key), ["a", "b", "c", "d"])
        XCTAssertEqual(PersonalChatOrder.ordered(rows, by: .recent).map(\.key), ["c", "a", "b", "d"])
        XCTAssertEqual(PersonalChatOrder.sectionTitle(.recent, hasPinned: true), "Recent")
        XCTAssertEqual(PersonalChatOrder.sectionTitle(.name, hasPinned: true), "Other chats")
        XCTAssertEqual(PersonalChatOrder.sectionTitle(.name, hasPinned: false), "Your chats")
    }

    func testBrandAccentMeetsTextContrastInEveryAppearance() {
        let white = CastBrand.RGB(red: 1, green: 1, blue: 1)
        let black = CastBrand.RGB(red: 0, green: 0, blue: 0)
        XCTAssertGreaterThanOrEqual(CastBrand.contrast(CastBrand.light, white), 4.5)
        XCTAssertGreaterThanOrEqual(CastBrand.contrast(CastBrand.lightHighContrast, white), 7)
        XCTAssertGreaterThanOrEqual(CastBrand.contrast(CastBrand.dark, black), 4.5)
        XCTAssertGreaterThanOrEqual(CastBrand.contrast(CastBrand.darkHighContrast, black), 7)
        // Send-button glyphs on the solid accent.
        XCTAssertGreaterThanOrEqual(CastBrand.contrast(CastBrand.light, CastBrand.onLight), 4.5)
        XCTAssertGreaterThanOrEqual(CastBrand.contrast(CastBrand.dark, CastBrand.onDark), 4.5)
    }
}
