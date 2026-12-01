import LegatoMeetings
import Testing

struct SpeakerClusteringTieTests {
    @Test func tiedNearestSpeakersUseTheFirstIndex() {
        let first = [[Float(1), 0], [0.8, 0.6]]
        let neutral = Array(repeating: [Float(0), 0], count: 15)
        let tied = [Float(0.8), -0.6]
        let labels = SpeakerClustering.agglomerate(first + neutral + [tied], threshold: 0.75)

        #expect(labels[0] == labels[1])
        #expect(labels[0] != labels[labels.count - 1])
    }
}
