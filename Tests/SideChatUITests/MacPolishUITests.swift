import XCTest

#if os(macOS)
/// Mac window/sidebar parity on the production `ContentView` (offline `--ios-polish-fixture`;
/// the flag name predates the Mac). Menu-bar shortcuts are not covered here: the fixture app
/// has its own `App` and does not install `CastWorkspaceCommands`.
final class MacPolishUITests: XCTestCase {
    private let cast = "agent:main:cast-chat-aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
    private let cackles = "agent:main:cast-chat-bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"

    override func setUp() { continueAfterFailure = false }

    private func launch(extraArguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ios-polish-fixture"] + extraArguments
        app.launch()
        if !self.row(app, self.cast).exists && app.buttons["rail-expand-sidebar"].waitForExistence(timeout: 2) {
            app.buttons["rail-expand-sidebar"].click()
        }
        XCTAssertTrue(self.row(app, self.cast).waitForExistence(timeout: 15), app.debugDescription)
        return app
    }

    private func row(_ app: XCUIApplication, _ key: String) -> XCUIElement {
        app.buttons.matching(identifier: "personal-chat-" + key).firstMatch
    }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func waitGone(_ element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter.wait(for: [gone], timeout: timeout) == .completed
    }

    private func assertSelected(_ app: XCUIApplication, _ key: String, file: StaticString = #filePath, line: UInt = #line) {
        let readout = app.staticTexts["fixture-selected-chat"]
        let matches = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", key), object: readout)
        XCTAssertEqual(XCTWaiter.wait(for: [matches], timeout: 8), .completed,
                       "selected: \(readout.exists ? readout.label : "missing")", file: file, line: line)
    }

    /// P0-7: Results and the new Needs You are reachable and dismiss cleanly.
    func testSidebarDestinationsOpenResultsAndNeedsYouSheets() {
        let app = self.launch()
        defer { app.terminate() }
        app.buttons["sidebar-results"].click()
        let results = self.element(app, "results-sheet")
        XCTAssertTrue(results.waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["results-sheet-done"].click()
        XCTAssertTrue(self.waitGone(results))

        app.buttons["sidebar-needs-you"].click()
        let needsYou = self.element(app, "needs-you-sheet")
        XCTAssertTrue(needsYou.waitForExistence(timeout: 5), app.debugDescription)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(self.waitGone(needsYou), "Esc (Done) must dismiss the Needs You sheet")
    }

    /// P1-2: the old Tools disclosure and Status footer live in one More menu.
    func testMoreMenuHoldsToolsAndStatus() {
        let app = self.launch()
        defer { app.terminate() }
        XCTAssertFalse(app.buttons["Status & updates"].exists, "The status footer folded into More")
        self.element(app, "chats-more-menu").click()
        for title in ["Search", "Tasks", "Activity", "Status & updates"] {
            XCTAssertTrue(app.menuItems[title].waitForExistence(timeout: 3), "More is missing \(title)")
        }
        app.typeKey(.escape, modifierFlags: [])
    }

    /// P0-8: the empty detail offers pinned shortcuts and New chat; a click opens the chat.
    func testEmptyDetailListsPinnedChatsAndOpensOne() {
        let app = self.launch()
        defer { app.terminate() }
        XCTAssertEqual(app.staticTexts["fixture-selected-chat"].label, "none")
        XCTAssertTrue(app.buttons["placeholder-new-chat"].waitForExistence(timeout: 5), app.debugDescription)
        let pinned = app.buttons["placeholder-pinned-" + self.cackles]
        XCTAssertTrue(pinned.exists, app.debugDescription)
        pinned.click()
        self.assertSelected(app, self.cackles)
    }

    /// P1-4: the rail's context menu moves pins, and a still hold opens nothing.
    func testRailContextMenuMovesPinAndStillHoldIsQuiet() {
        let app = self.launch()
        defer { app.terminate() }
        app.buttons["sidebar-collapse-to-rail"].click()
        let rail = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Workspace rail")).firstMatch
        let castPin = rail.buttons["Cast"]
        let cacklesPin = rail.buttons["Cackles"]
        XCTAssertTrue(castPin.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["rail-results"].exists, "The Mac rail carries Results")
        XCTAssertLessThan(castPin.frame.midY, cacklesPin.frame.midY)

        castPin.rightClick()
        XCTAssertTrue(app.menuItems["Unpin"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.menuItems["Choose from Files…"].exists)
        app.menuItems["Move down"].click()
        let moved = NSPredicate { _, _ in castPin.frame.midY > cacklesPin.frame.midY }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: moved, object: app)], timeout: 5), .completed)

        cacklesPin.press(forDuration: 1)
        XCTAssertFalse(app.buttons["Choose from Photos…"].waitForExistence(timeout: 1.5),
                       "A hold without movement must not pop the icon dialog on the Mac")
    }

    func testSidebarMouseDragReordersPinnedRows() {
        let app = self.launch()
        defer { app.terminate() }
        let first = self.row(app, self.cast)
        let second = self.row(app, self.cackles)
        XCTAssertLessThan(first.frame.midY, second.frame.midY)
        first.press(forDuration: 0.05, thenDragTo: second)
        let swapped = NSPredicate { _, _ in first.frame.midY > second.frame.midY }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: swapped, object: app)], timeout: 5), .completed)
    }

    func testRailMouseDragReordersButWheelOnlyScrolls() {
        let app = self.launch(extraArguments: ["--long-rail-fixture"])
        defer { app.terminate() }
        app.buttons["sidebar-collapse-to-rail"].click()
        let rail = self.element(app, "rail-expand-sidebar")
        XCTAssertTrue(rail.waitForExistence(timeout: 5))
        let castPin = app.buttons["Cast"].firstMatch
        let cacklesPin = app.buttons["Cackles"].firstMatch
        XCTAssertLessThan(castPin.frame.midY, cacklesPin.frame.midY)
        castPin.press(forDuration: 0.05, thenDragTo: cacklesPin)
        let moved = NSPredicate { _, _ in castPin.frame.midY > cacklesPin.frame.midY }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: moved, object: app)], timeout: 5), .completed)

        let initialY = castPin.frame.midY
        castPin.scroll(byDeltaX: 0, deltaY: -90)
        let scrolled = NSPredicate { _, _ in castPin.frame.midY < initialY - 3 }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: scrolled, object: app)], timeout: 5), .completed)
        XCTAssertGreaterThan(castPin.frame.midY, cacklesPin.frame.midY)
    }

    /// P1-3: sidebar rows offer the same icon choices as rail pins.
    func testRowContextMenuOffersFilesAndPhotosIcons() {
        let app = self.launch()
        defer { app.terminate() }
        self.row(app, self.cast).rightClick()
        let icon = app.menuItems["Chat icon"]
        XCTAssertTrue(icon.waitForExistence(timeout: 3), app.debugDescription)
        icon.hover()
        XCTAssertTrue(app.menuItems["Choose from Files…"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.menuItems["Choose from Photos…"].exists)
        app.typeKey(.escape, modifierFlags: [])
    }

    /// P1-8: the row "…" stays reachable (tests and VoiceOver find it) without hover.
    func testRowActionsMenuStaysAccessible() {
        let app = self.launch()
        defer { app.terminate() }
        let actions = self.element(app, "personal-actions-" + self.cackles)
        XCTAssertTrue(actions.waitForExistence(timeout: 5), app.debugDescription)
        actions.click()
        XCTAssertTrue(app.menuItems["Rename"].waitForExistence(timeout: 3))
        app.typeKey(.escape, modifierFlags: [])
    }
}
#endif
