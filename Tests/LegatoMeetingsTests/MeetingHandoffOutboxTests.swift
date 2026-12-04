import Foundation
import Testing
@testable import LegatoMeetings

@Suite struct MeetingHandoffOutboxTests {
    func snapshot(_ meeting: Meeting, _ texts: [String]) -> MeetingSnapshot {
        MeetingSnapshot(meeting: meeting, segments: texts.enumerated().map {
            MeetingSegment(stream: .mixed, text: $1, start: Double($0), end: Double($0) + 1)
        }, volatile: [:], mutedStreams: [], engineErrors: [:], isPaused: false)
    }

    func drain(_ outbox: inout MeetingHandoff.Outbox, _ link: String) -> [String] {
        var sent: [String] = []
        while let item = outbox.next(for: link) {
            switch item {
            case .stopped(let id): sent.append("stopped \(id.uuidString.prefix(4))")
            case .finalized(let handoff): sent.append("final \(handoff.meeting.id.uuidString.prefix(4))")
            case .live(let snapshot, let includeSegments): sent.append("live \(snapshot.segments.count) \(includeSegments)")
            }
            outbox.sent(item, on: link)
        }
        return sent
    }

    @Test func eachMacGetsTheLatestStateAndOneAcknowledgementClearsTheMeeting() {
        let meeting = Meeting(title: "Standup", date: Date(timeIntervalSince1970: 1))
        let tag = meeting.id.uuidString.prefix(4)
        var outbox = MeetingHandoff.Outbox()
        let tracked = outbox.track(meeting.id)
        #expect(tracked)
        outbox.connect("a")
        outbox.publish(snapshot(meeting, ["one"]))
        var sent = drain(&outbox, "a")
        #expect(sent == ["live 1 true"])
        outbox.publish(snapshot(meeting, ["one", "two"]))
        // A Mac that connects late gets the current transcript once, not each earlier step.
        outbox.connect("b")
        sent = drain(&outbox, "a")
        #expect(sent == ["live 2 true"])
        sent = drain(&outbox, "b")
        #expect(sent == ["live 2 true"])

        outbox.stop(meeting.id)
        let final = MeetingHandoff.Finalized(meeting: meeting, segments: [], summaries: [])
        let owed = outbox.publish(final)
        #expect(owed)
        sent = drain(&outbox, "a")
        #expect(sent == ["stopped \(tag)", "final \(tag)"])

        // Reconnecting resends what is still owed, but not the delivered stop.
        outbox.connect("a")
        sent = drain(&outbox, "a")
        #expect(sent == ["final \(tag)"])

        let first = outbox.acknowledge(meeting.id)
        #expect(first)
        #expect(outbox.unreceived.isEmpty)
        sent = drain(&outbox, "b")
        #expect(sent.isEmpty)
        let late = outbox.publish(final), again = outbox.acknowledge(meeting.id)
        #expect(!late && !again)
    }

    @Test func untrackedMeetingsAreNeverOwed() {
        let meeting = Meeting(title: "Elsewhere", date: Date(timeIntervalSince1970: 1))
        var outbox = MeetingHandoff.Outbox()
        outbox.connect("a")
        outbox.stop(meeting.id)
        let owed = outbox.publish(MeetingHandoff.Finalized(meeting: meeting, segments: [], summaries: []))
        #expect(!owed)
        #expect(outbox.next(for: "a") == nil)
        #expect(outbox.next(for: "unknown") == nil)
    }
}
