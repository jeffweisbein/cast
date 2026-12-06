import SwiftUI
import XCTest
@testable import Cast

/// ⌘1…⌘9 select pinned chats on the Mac. The mapping is pure so the menu, the empty-detail
/// hints and any future surface agree on which digit opens which chat.
final class PinnedShortcutTests: XCTestCase {
    func testDigitsCoverTheFirstNinePinsOnly() {
        XCTAssertEqual(PinnedShortcut.digit(forIndex: 0), "1")
        XCTAssertEqual(PinnedShortcut.digit(forIndex: 8), "9")
        XCTAssertNil(PinnedShortcut.digit(forIndex: 9), "A tenth pin must not claim ⌘0 or ⌘10")
        XCTAssertNil(PinnedShortcut.digit(forIndex: -1))
        XCTAssertEqual(PinnedShortcut.keyEquivalent(forIndex: 1), KeyEquivalent("2"))
        XCTAssertNil(PinnedShortcut.keyEquivalent(forIndex: 9))
        XCTAssertEqual(PinnedShortcut.label(forIndex: 2), "⌘3")
        XCTAssertNil(PinnedShortcut.label(forIndex: 12))
    }

    func testTargetsKeepPinnedOrderAndCapAtNine() {
        let keys = (1...12).map { "agent:main:chat-\($0)" }
        let targets = PinnedShortcut.targets(keys)
        XCTAssertEqual(targets.count, 9)
        XCTAssertEqual(targets.first, "agent:main:chat-1")
        XCTAssertEqual(targets.last, "agent:main:chat-9", "Never re-sorted; the rail order is the shortcut order")
    }

    func testAliasedKeysForOneConversationCountOnce() {
        // "main" and "agent:main:main" are the same conversation (SessionKeyMatcher).
        XCTAssertEqual(PinnedShortcut.targets(["main", "agent:main:main", "agent:main:other"]),
                       ["main", "agent:main:other"])
        XCTAssertEqual(PinnedShortcut.target(forDigit: "2", in: ["main", "agent:main:main", "agent:main:other"]),
                       "agent:main:other", "A duplicate must not shift later pins' digits")
    }

    func testDigitSelectsTheMatchingPin() {
        let keys = ["agent:main:a", "agent:main:b", "agent:main:c"]
        XCTAssertEqual(PinnedShortcut.target(forDigit: "1", in: keys), "agent:main:a")
        XCTAssertEqual(PinnedShortcut.target(forDigit: "3", in: keys), "agent:main:c")
        XCTAssertNil(PinnedShortcut.target(forDigit: "4", in: keys), "Fewer pins than the digit: nothing to open")
        XCTAssertNil(PinnedShortcut.target(forDigit: "0", in: keys))
        XCTAssertNil(PinnedShortcut.target(forDigit: "x", in: keys))
        XCTAssertNil(PinnedShortcut.target(forDigit: "1", in: []))
    }
}
