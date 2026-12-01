import LegatoMeetings
import SwiftUI

/// Follows live transcript layout while idle. Only a user scroll can change whether following is enabled.
struct LiveTranscriptScrollView<Content: View>: View {
    let isLive: Bool
    @ViewBuilder let content: () -> Content

    @State private var follow = TranscriptFollow()
    @State private var phase: ScrollPhase = .idle
    @State private var position = ScrollPosition()

    private struct Heights: Equatable {
        let viewport: CGFloat
        let content: CGFloat
    }

    var body: some View {
        ScrollView(content: content)
            .scrollPosition($position)
            .onChange(of: isLive, initial: true) { _, live in
                follow = TranscriptFollow()
                if live { scrollToLatestIfFollowing() }
            }
            .onScrollGeometryChange(for: Heights.self) { geometry in
                Heights(viewport: geometry.containerSize.height, content: geometry.contentSize.height)
            } action: { _, _ in
                scrollToLatestIfFollowing()
            }
            .onScrollPhaseChange { old, new, context in
                phase = new
                guard isLive, new == .idle else { return }
                if old == .interacting || old == .decelerating {
                    let geometry = context.geometry
                    follow.scrollSettled(distanceFromBottom: geometry.contentSize.height - geometry.visibleRect.maxY)
                }
                scrollToLatestIfFollowing()
            }
    }

    private func scrollToLatestIfFollowing() {
        guard isLive, phase == .idle, follow.follows else { return }
        position.scrollTo(edge: .bottom)
    }
}
