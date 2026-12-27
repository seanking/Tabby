import Testing
@testable import Tabby

/// Covers the wrap-around selection logic shared by Tab/Shift+Tab and the arrow
/// keys (`SwitcherController.nextIndex`).
@Suite("Selection navigation")
struct NavigationTests {
    @Test func forwardAdvances() {
        // Given
        let index = 0

        // When
        let next = SwitcherController.nextIndex(from: index, reverse: false, count: 3)

        // Then
        #expect(next == 1)
    }

    @Test func forwardWrapsPastEnd() {
        // Given
        let index = 2

        // When
        let next = SwitcherController.nextIndex(from: index, reverse: false, count: 3)

        // Then
        #expect(next == 0)
    }

    @Test func reverseDecrements() {
        // Given
        let index = 2

        // When
        let next = SwitcherController.nextIndex(from: index, reverse: true, count: 3)

        // Then
        #expect(next == 1)
    }

    @Test func reverseWrapsBeforeStart() {
        // Given
        let index = 0

        // When
        let next = SwitcherController.nextIndex(from: index, reverse: true, count: 3)

        // Then
        #expect(next == 2)
    }

    @Test func emptyListReturnsZero() {
        // Given
        let count = 0

        // When
        let next = SwitcherController.nextIndex(from: 0, reverse: false, count: count)

        // Then
        #expect(next == 0)
    }

    @Test func singleItemStaysPut() {
        // Given
        let count = 1

        // When
        let forward = SwitcherController.nextIndex(from: 0, reverse: false, count: count)
        let reverse = SwitcherController.nextIndex(from: 0, reverse: true, count: count)

        // Then
        #expect(forward == 0)
        #expect(reverse == 0)
    }
}

/// Covers the per-switch timing record behind the "Performance" log lines.
@Suite("Switch timeline")
struct SwitchTimelineTests {
    @Test func keepsFirstOccurrenceOfAMilestone() {
        // Given
        var timeline = SwitchTimeline(style: "thumbnails", windowCount: 3)

        // When
        timeline.record(.firstThumbnail, at: .milliseconds(120))
        timeline.record(.firstThumbnail, at: .milliseconds(300))

        // Then
        #expect(timeline.offset(.firstThumbnail) == .milliseconds(120))
    }

    @Test func summaryListsReachedMilestonesInPipelineOrder() {
        // Given
        var timeline = SwitchTimeline(style: "thumbnails", windowCount: 12)

        // When: recorded out of order, and `visible` never reached
        timeline.record(.shown, at: .milliseconds(405))
        timeline.record(.listed, at: .milliseconds(8))
        timeline.record(.presented, at: .milliseconds(400.4))
        timeline.record(.thumbnailsDone, at: .milliseconds(610))
        timeline.captured = 11
        timeline.requested = 12

        // Then
        #expect(timeline.summary ==
            "thumbnails, 12 windows: listed 8ms, presented 400ms, shown 405ms, thumbnailsDone 610ms (11/12 captured)")
    }

    @Test func summaryAppendsFilledAtOpenAndNote() {
        // Given
        var timeline = SwitchTimeline(style: "thumbnails", windowCount: 4)

        // When
        timeline.record(.shown, at: .milliseconds(410))
        timeline.filledAtShown = 3
        timeline.note = "capture at activation, 4 concurrent"

        // Then
        #expect(timeline.summary ==
            "thumbnails, 4 windows: shown 410ms [3/4 filled at open] {capture at activation, 4 concurrent}")
    }

    @Test func summaryWithNoMilestones() {
        #expect(SwitchTimeline(style: "list", windowCount: 2).summary == "list, 2 windows: no milestones")
    }
}
