import Foundation

/// The scrollable dictation preview's rules (`TopRowLayout.preview`). Every number is an ESTIMATE to tune on the phone.
public enum PreviewScroll {
    /// Within this many points of the end the preview counts as scrolled to the bottom.
    public static let bottomTolerance = 4.0
    /// After the person scrolls up into older text and stops, the preview follows the newest words again after this long.
    public static let idleResumeSeconds = 3.0
    /// Above the first line, under the keyboard's rounded corner (`WordRowLayout.previewInset` clears it sideways).
    public static let topPadding = 4.0
    /// The soft fade at the top edge while older text is above.
    public static let topFadeHeight = 8.0
    /// The undo chip's height; the text keeps clear of it while it shows.
    public static let undoChipHeight = 28.0
    /// The least travel, in points, that is a swipe.
    public static let swipeDistance = 20.0

    public enum Swipe: Sendable, Equatable {
        /// Right: send what is said as spoken (no cleanup).
        case sendRaw
        /// Left: clear what is still in the preview.
        case clear
    }

    /// What a drag that has travelled (`dx`, `dy`) means, if anything: a horizontal-dominant swipe (`|dx| > 2|dy|`) right sends
    /// raw, left clears. Vertical drags only scroll, so neither ever competes with the scroll view.
    public static func swipe(dx: Double, dy: Double) -> Swipe? {
        guard abs(dx) >= swipeDistance, abs(dx) > 2 * abs(dy) else { return nil }
        return dx > 0 ? .sendRaw : .clear
    }

    /// Whether a preview line (`line`, in the text's coordinates) gets its drawing effects: the scroll view's visible bounds
    /// (`viewport`, the same coordinates), widened by `reach`, only cull. Without a usable viewport (none reported yet, empty or
    /// not finite) every line counts as in view, so a missing viewport never takes an effect away.
    public static func effectsReach(line: CGRect, viewport: CGRect?, reach: Double) -> Bool {
        guard let viewport, usable(viewport) else { return true }
        return viewport.insetBy(dx: -reach, dy: -reach).intersects(line)
    }

    /// Whether a line's waiting words shimmer. The shimmer is cheap, so only a usable viewport that is clearly elsewhere culls it:
    /// a whole viewport's height away, so a viewport a scroll behind still shimmers every line on screen.
    public static func shimmerReaches(line: CGRect, viewport: CGRect?, reach: Double) -> Bool {
        guard let viewport, usable(viewport) else { return true }
        return effectsReach(line: line, viewport: viewport, reach: reach + viewport.height)
    }

    static func usable(_ viewport: CGRect) -> Bool {
        !viewport.isNull && !viewport.isInfinite && !viewport.isEmpty
            && [viewport.minX, viewport.minY, viewport.width, viewport.height].allSatisfy(\.isFinite)
    }
}

/// Whether the preview follows its newest words as the text grows: it stops when the person scrolls up and resumes when they
/// come back to the bottom (`scrolled`) or after `PreviewScroll.idleResumeSeconds` without scrolling (`idleElapsed`).
public struct PreviewFollow: Sendable, Equatable {
    public private(set) var follows = true

    public init() {}

    public static func isAtBottom(distance: Double) -> Bool { distance <= PreviewScroll.bottomTolerance }

    /// The person scrolled and the end is now `distanceFromBottom` points away.
    public mutating func scrolled(distanceFromBottom: Double) { follows = Self.isAtBottom(distance: distanceFromBottom) }

    public mutating func idleElapsed() { follows = true }
}
