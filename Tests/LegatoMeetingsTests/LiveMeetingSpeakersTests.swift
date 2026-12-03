import Foundation
import Testing
@testable import LegatoMeetings

struct LiveMeetingSpeakersTests {
    @Test func aVoiceThatCloselyMatchesTwoDifferentSpeakersRemainsSeparate() {
        var directory = SpeakerDirectory()
        var tracker = LiveMeetingSpeakers.Tracker(settings: LiveMeetingSpeakers(minimumSimilarity: 0.65, minimumLead: 0.1) { _ in [] })
        let frame = [Float](repeating: 0.2, count: LiveMeetingSpeakers.frameSamples)
        for _ in 0..<120 { tracker.append(frame) }

        // The two known speakers are 0.6 apart. The new voice scores about 0.89 against both.
        let voices: [[Float]] = [[1, 0], [0.6, 0.8], [0.8944, 0.4472]]
        for (index, vector) in voices.enumerated() {
            let person = directory.add()
            let start = Double(index * 4)
            let excerpts = tracker.excerpts(for: person, in: start..<(start + 4))
            #expect(excerpts.count == 2)
            for excerpt in excerpts {
                let evidence = LiveMeetingSpeakers.Evidence(range: excerpt.range, vector: vector)
                #expect(tracker.record(evidence, for: person, directory: directory) == nil)
            }
        }
    }

    @Test func theRingTellsWhichTrackASpanIsLoudOn() {
        var tracker = LiveMeetingSpeakers.Tracker(settings: nil)
        let frame = [Float](repeating: 0, count: LiveMeetingSpeakers.frameSamples)
        func levels(mic: Float, system: Float) -> MeetingMixer.Levels { [.mic: Array(repeating: mic, count: 5), .system: Array(repeating: system, count: 5)] }
        // 0–1 s the user (loud on the microphone), 1–2 s a remote voice (loud on the system audio).
        for _ in 0..<10 { tracker.append(frame, levels: levels(mic: 0.04, system: 0.0001)) }
        for _ in 0..<10 { tracker.append(frame, levels: levels(mic: 0.0001, system: 0.04)) }
        func segment(_ start: TimeInterval, _ end: TimeInterval) -> MeetingSegment {
            MeetingSegment(text: "a few words here", start: start, end: end)
        }
        #expect(tracker.side(of: segment(0.1, 0.9)) == .mic)
        #expect(tracker.side(of: segment(1.1, 1.9)) == .system)
        #expect(tracker.side(of: segment(1.5, 2.5)) == nil, "not heard yet")
        for _ in 0..<590 { tracker.append(frame, levels: levels(mic: 0, system: 0)) }
        #expect(tracker.side(of: segment(0.1, 0.9)) == nil, "gone from the ring")
    }

    @Test func theUserIsTheMicrophoneUnlessAMatchedProfileSaysThereIsCompany() {
        var user = LiveMeetingSpeakers.LiveUser()
        user.record(label: "1", side: .mic, words: 6)
        user.record(label: "2", side: .system, words: 9)
        #expect(user.isUser(label: "1", side: .mic) && user.isUser(label: "2", side: .mic), "without a profile the track decides")
        #expect(user.isUser(label: "1", side: nil), "a label that is mostly the user keeps its quieter segments with the user")
        #expect(!user.isUser(label: "2", side: nil) && !user.isUser(label: "1", side: .system))

        // Someone else in the room: label 3's microphone speech does not match the profile, twice.
        user.score(0.2, label: "3")
        #expect(!user.isRoomVoice("3") && user.isUser(label: "3", side: .mic), "one low score is not enough")
        user.score(0.25, label: "3")
        #expect(user.isRoomVoice("3") && !user.isUser(label: "3", side: .mic), "a second low score makes it someone else")
        user.score(0.7, label: "1")
        #expect(user.isUser(label: "1", side: .mic), "a label that matches stays the user's")
        #expect(!user.isUser(label: "2", side: .mic), "with company on the microphone, an unmatched label is not")
        #expect(user.wantsScore("1", side: .mic) && !user.wantsScore("2", side: .system), "one more of its excerpts may be compared")
    }

    @Test func withTheUserAboutAsLoudOnBothTracksTheProfileDecides() {
        // The user's voice reaches the system audio as loud as the microphone (a call on the speakers, the test VM's
        // leak): no segment of theirs is on a side.
        var user = LiveMeetingSpeakers.LiveUser()
        user.record(label: "1", side: nil, words: 8)
        user.record(label: "2", side: .system, words: 9)
        #expect(!user.isUser(label: "1", side: nil), "not yet compared")
        #expect(user.wantsScore("1", side: nil))
        user.score(0.6, label: "1")
        #expect(user.isUser(label: "1", side: nil), "one matching comparison is enough")
        user.score(0.3, label: "4")
        #expect(!user.isUser(label: "4", side: nil), "a label that does not match")
        #expect(!user.isUser(label: "2", side: .system))
    }

    @Test func aSystemSideSentenceIsComparedUntilTheTracksPlaceTheUser() {
        // The user's voice leaks onto the system audio: a new label's one sentence is loud there.
        var user = LiveMeetingSpeakers.LiveUser()
        let sentence = UUID()
        user.record(label: "5", side: .system, words: 11)
        #expect(user.wantsSegmentScore("5", side: .system), "no label is the microphone's yet")
        user.score(0.6, label: "5", segments: [sentence])
        #expect(user.isUser(label: "5", side: .system, segment: sentence), "the profile decides it")
        #expect(!user.isUser(label: "5", side: .system), "not compared on its own")

        // Once a label is mostly the microphone's, the tracks rule system speech out, and it costs no comparison.
        user.record(label: "1", side: .mic, words: 6)
        #expect(!user.wantsSegmentScore("5", side: .system))
        #expect(!user.isUser(label: "5", side: .system, segment: sentence))
    }
}

