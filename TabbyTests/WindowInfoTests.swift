import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import Tabby

/// `WindowInfo` identifies windows by their CoreGraphics id; equality must be
/// id-based so the switcher can de-duplicate windows across enumeration passes.
@Suite("WindowInfo")
struct WindowInfoTests {
    @Test func equalityIsByIDOnly() {
        // Given
        let a = WindowInfo(id: 42, pid: 1, ownerName: "A", title: "x", bounds: .zero)
        let b = WindowInfo(
            id: 42,
            pid: 2,
            ownerName: "B",
            title: "y",
            bounds: CGRect(x: 1, y: 2, width: 3, height: 4),
            isHidden: true,
            isMinimized: true
        )

        // When
        let isEqual = a == b

        // Then
        #expect(isEqual)
    }

    @Test func differentIDsAreNotEqual() {
        // Given
        let a = WindowInfo(id: 1, pid: 1, ownerName: "A", title: "x", bounds: .zero)
        let b = WindowInfo(id: 2, pid: 1, ownerName: "A", title: "x", bounds: .zero)

        // When
        let isEqual = a == b

        // Then
        #expect(isEqual == false)
    }

    @Test func defaultsAreVisibleAndRestored() {
        // Given
        let window = WindowInfo(id: 1, pid: 1, ownerName: "A", title: "x", bounds: .zero)

        // When
        let (hidden, minimized) = (window.isHidden, window.isMinimized)

        // Then
        #expect(hidden == false)
        #expect(minimized == false)
    }
}

/// Covers parsing the batched Accessibility read behind `listWindows()`.
@Suite("AX window attributes")
struct AXWindowAttributesTests {
    private func axError() -> AnyObject {
        var error = AXError.attributeUnsupported
        return AXValueCreate(.axError, &error)!
    }

    @Test func parsesAllThreeAttributes() {
        let values: [AnyObject] = ["AXStandardWindow" as NSString, "Inbox" as NSString, kCFBooleanTrue]

        #expect(AXWindowAttributes(values: values) ==
            AXWindowAttributes(subrole: "AXStandardWindow", title: "Inbox", isMinimized: true))
    }

    @Test func missingAttributesBecomeNilOrFalse() {
        let values: [AnyObject] = [axError(), axError(), axError()]

        #expect(AXWindowAttributes(values: values) ==
            AXWindowAttributes(subrole: nil, title: nil, isMinimized: false))
    }

    @Test func aShortResultIsTreatedAsMissing() {
        #expect(AXWindowAttributes(values: ["AXDialog" as NSString]) ==
            AXWindowAttributes(subrole: "AXDialog", title: nil, isMinimized: false))
    }

    @Test func requestsSubroleTitleAndMinimizedInThatOrder() {
        #expect(AXWindowAttributes.names == ["AXSubrole", "AXTitle", "AXMinimized"])
    }
}
