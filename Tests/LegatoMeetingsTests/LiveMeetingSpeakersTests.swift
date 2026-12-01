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
}
