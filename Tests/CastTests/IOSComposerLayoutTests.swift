import Foundation
import XCTest

/// This suite is macOS-hosted, so it cannot instantiate the iOS-only
/// TextField branch. Keep a narrow source guard around the modifiers that
/// determine whether the empty field takes the detached VStack's proposal.
final class IOSComposerLayoutTests: XCTestCase {
    func testIOSComposerUsesIntrinsicOneLineHeightAndRetainsMultilineGrowth() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: repositoryRoot.appendingPathComponent("Sources/App/ChatView.swift"),
            encoding: .utf8)
        let start = try XCTUnwrap(
            source.range(of: "private var messageField: some View"))
        let suffix = source[start.lowerBound...]
        let end = try XCTUnwrap(suffix.range(of: "#endif"))
        let composerField = String(suffix[..<end.lowerBound])

        // Keep one intrinsic line, with bounded multiline growth for each typing layout.
        XCTAssertTrue(composerField.contains("TextField(\"Message the fleet…\", text: $editor.text, axis: .vertical)"))
        XCTAssertTrue(composerField.contains(".lineLimit(self.draftLineRange)"))
        let rangeStart = try XCTUnwrap(source.range(of: "private var draftLineRange: ClosedRange<Int> {"))
        let rangeSuffix = source[rangeStart.lowerBound...]
        let rangeEnd = try XCTUnwrap(rangeSuffix.range(of: "private var messageField"))
        let lineRange = String(rangeSuffix[..<rangeEnd.lowerBound])
        XCTAssertTrue(lineRange.contains("ComposerLayout.maximumLines("))
        XCTAssertTrue(lineRange.contains("verticalCompact: self.composerVerticalSizeClass == .compact"))
        XCTAssertTrue(lineRange.contains("regularWidth: self.composerHorizontalSizeClass == .regular"))
        XCTAssertTrue(lineRange.contains("accessibilitySize: self.composerDynamicTypeSize.isAccessibilitySize"))
        XCTAssertTrue(lineRange.contains("return 1...usual"), "Unexpanded drafts must start at one line")
        XCTAssertTrue(composerField.contains(".fixedSize(horizontal: false, vertical: true)"))
        XCTAssertFalse(composerField.contains(".frame(maxHeight:"))
    }
}
