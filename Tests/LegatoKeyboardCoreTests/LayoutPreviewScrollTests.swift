import Foundation
import Testing
@testable import LegatoKeyboardCore

@Suite struct LayoutPreviewScrollTests {
    @Test func rightSendsRawLeftClearsAndVerticalOnlyScrolls() {
        #expect(PreviewScroll.swipe(dx: 30, dy: 4) == .sendRaw)
        #expect(PreviewScroll.swipe(dx: -30, dy: 4) == .clear)
        #expect(PreviewScroll.swipe(dx: -30, dy: 20) == nil, "a diagonal drag is neither")
        #expect(PreviewScroll.swipe(dx: 10, dy: 0) == nil, "too short")
        #expect(PreviewScroll.swipe(dx: 2, dy: -40) == nil, "up scrolls")
        #expect(PreviewScroll.swipe(dx: 0, dy: 40) == nil, "down scrolls")
    }

    @Test func followingStopsWhenScrolledUpAndResumesAtTheBottomOrWhenIdle() {
        var follow = PreviewFollow()
        #expect(follow.follows)
        follow.scrolled(distanceFromBottom: 60)
        #expect(!follow.follows)
        follow.scrolled(distanceFromBottom: PreviewScroll.bottomTolerance)
        #expect(follow.follows)
        follow.scrolled(distanceFromBottom: 30)
        follow.idleElapsed()
        #expect(follow.follows)
    }

    /// The viewport only culls: a preview whose scroll viewport was never reported (or came back empty) still shimmers and
    /// animates every line (the missing shimmer on the phone, build 8b637615).
    @Test func aMissingViewportNeverCullsEffects() {
        let line = CGRect(x: 0, y: 400, width: 300, height: 20)
        for viewport in [nil, CGRect.null, CGRect.zero, CGRect(x: 0, y: 0, width: 300, height: 0)] as [CGRect?] {
            #expect(PreviewScroll.effectsReach(line: line, viewport: viewport, reach: 10))
            #expect(PreviewScroll.shimmerReaches(line: line, viewport: viewport, reach: 10))
        }
    }

    @Test func aUsableViewportCullsEffectsTightlyAndTheShimmerOnlyWhenClearlyElsewhere() {
        let viewport = CGRect(x: 0, y: 0, width: 300, height: 100)
        let near = CGRect(x: 0, y: 105, width: 300, height: 20)
        let aScrollAway = CGRect(x: 0, y: 150, width: 300, height: 20)
        let farAway = CGRect(x: 0, y: 400, width: 300, height: 20)
        #expect(PreviewScroll.effectsReach(line: near, viewport: viewport, reach: 10))
        #expect(!PreviewScroll.effectsReach(line: aScrollAway, viewport: viewport, reach: 10))
        #expect(PreviewScroll.shimmerReaches(line: aScrollAway, viewport: viewport, reach: 10), "a viewport a scroll behind")
        #expect(!PreviewScroll.shimmerReaches(line: farAway, viewport: viewport, reach: 10))
    }
}
