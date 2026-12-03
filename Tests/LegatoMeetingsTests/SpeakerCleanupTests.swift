import Foundation
import Testing
import LegatoCore
@testable import LegatoMeetings

@Suite struct SpeakerCleanupTests {
    // MARK: Helpers

    /// A timeline where `voices[i]` speaks alone over `spans[i]` (seconds).
    private func timeline(duration: TimeInterval, _ spans: [(voice: Int, from: TimeInterval, to: TimeInterval)], voices: Int) -> SpeakerTimeline {
        var timeline = SpeakerTimeline(clusters: voices, duration: duration)
        for span in spans {
            for frame in SpeakerTimeline.frameIndex(span.from)..<SpeakerTimeline.frameIndex(span.to) {
                timeline.set(1, cluster: span.voice, frame: frame)
            }
        }
        return timeline
    }

    /// Words of 0.4 s each, back to back from `start`.
    private func words(_ texts: [String], from start: TimeInterval) -> [TranscriptWord] {
        texts.enumerated().map { TranscriptWord(text: $0.element, start: start + Double($0.offset) * 0.4, end: start + Double($0.offset + 1) * 0.4) }
    }

    private func segment(_ texts: [String], from start: TimeInterval, speaker: PersonID?, timed: Bool = true) -> MeetingSegment {
        let w = words(texts, from: start)
        return MeetingSegment(text: texts.joined(separator: " "), start: start, end: w.last!.end, speaker: speaker, words: timed ? w : nil)
    }

    private func people(_ count: Int) -> SpeakerDirectory {
        var directory = SpeakerDirectory()
        for _ in 0..<count { directory.add() }
        return directory
    }

    // MARK: Segments on disk

    @Test func segmentsSavedBeforeWordTimesStillLoad() throws {
        let id = UUID()
        let old = #"{"id":"\#(id.uuidString)","stream":"mixed","text":"Hello there","start":1.5,"end":2.5,"speaker":"P1"}"#
        let segment = try JSONDecoder().decode(MeetingSegment.self, from: Data(old.utf8))
        #expect(segment == MeetingSegment(id: id, text: "Hello there", start: 1.5, end: 2.5, speaker: "P1"))
        #expect(segment.words == nil)
        let written = String(decoding: try JSONEncoder().encode(segment), as: UTF8.self)
        #expect(!written.contains("words"), "a segment without word times is written as before")
    }

    @Test func wordTimesRoundTrip() throws {
        let segment = segment(["Hello", "there"], from: 3, speaker: "P2")
        let decoded = try JSONDecoder().decode(MeetingSegment.self, from: try JSONEncoder().encode(segment))
        #expect(decoded == segment)
        #expect(decoded.words?.map(\.start) == [3, 3.4])
    }

    @Test func wordsArePlacedFromTheirStreamTimes() {
        let placed = TranscriptWord.placed(["a", "b"], relative: [(10, 10.2), (10.3, 10.5)], origin: 100)
        #expect(placed == [TranscriptWord(text: "a", start: 100, end: 100.2), TranscriptWord(text: "b", start: 100.3, end: 100.5)])
        #expect(TranscriptWord.placed(["a", "b"], relative: [(10, 10.2), (nil, nil)], origin: 100) == nil, "timed all or none")
    }

    // MARK: Reassignment

    @Test func aBargeInIsSplitOffAndTheFirstPartKeepsTheID() {
        // P1 speaks 0–2 s, P2 barges in at 2–2.8 s; the live engine gave all of it to P1. P2 speaks again later.
        let first = segment(["one", "two", "three", "four", "five", "yes", "but"], from: 0, speaker: "P1")
        let later = segment(["I", "said", "so"], from: 5, speaker: "P2")
        let voices = timeline(duration: 7, [(0, 0, 2), (1, 2, 2.8), (1, 5, 6.2)], voices: 2)
        let result = SpeakerReassignment.apply(voices, user: nil, to: [first, later], directory: people(2))

        #expect(result.segments.count == 3)
        #expect(result.segments[0].id == first.id && result.segments[0].speaker == "P1")
        #expect(result.segments[0].text == "one two three four five")
        #expect(result.segments[0].start == 0 && result.segments[0].end == 2)
        #expect(result.segments[1].id != first.id && result.segments[1].speaker == "P2")
        #expect(result.segments[1].text == "yes but" && result.segments[1].start == 2 && result.segments[1].end == first.end)
        #expect(result.segments[2] == later)
        #expect(result.splitSegments == 1 && result.addedSegments == 1 && result.movedWords == 2)
    }

    @Test func aSegmentWithoutWordTimesMovesWhole() {
        let untimed = segment(["hello", "there"], from: 0, speaker: "P1", timed: false)
        let other = segment(["fine", "thanks"], from: 2, speaker: "P2")
        let p1Elsewhere = segment(["and", "you"], from: 4, speaker: "P1")
        // The untimed segment is voice 1's, like P2's words; P1's other words are voice 0's. P1 is left with two words
        // and joins P2 (smallShareMinimumWords).
        let voices = timeline(duration: 6, [(1, 0, 0.8), (1, 2, 2.8), (0, 4, 4.8)], voices: 2)
        let result = SpeakerReassignment.apply(voices, user: nil, to: [untimed, other, p1Elsewhere], directory: people(2))
        #expect(result.segments.map(\.speaker) == ["P2", "P2", "P2"])
        #expect(result.segments[0].id == untimed.id && result.splitSegments == 0)
    }

    @Test func aRenumberedDuplicateIsMergedIntoTheNamedPerson() {
        // P3 is P1's voice under a new label after a reconnect; the user named P3.
        var directory = people(3)
        directory.rename("P3", to: "Anna")
        let reconnectWords = Array(repeating: "word", count: SpeakerReassignment.minimumDecisiveMergeWords)
        let segments = [
            segment(reconnectWords, from: 0, speaker: "P1"),
            segment(["c", "d"], from: 5, speaker: "P2"),
            segment(["e", "f"], from: 7, speaker: "P3"),
        ]
        let voices = timeline(duration: 9, [(0, 0, segments[0].end), (1, 5, 5.8), (0, 7, 7.8)], voices: 2)
        let result = SpeakerReassignment.apply(voices, user: nil, to: segments, directory: directory)
        // P2's two words are too few to stay someone (smallShareMinimumWords) and join their neighbour.
        #expect(result.merges == [SpeakerDirectory.Merge(from: "P1", into: "P3"), SpeakerDirectory.Merge(from: "P2", into: "P3")])
        #expect(result.segments.map(\.speaker) == ["P3", "P3", "P3"])
        #expect(result.directory.speakers["P3"]?.name == "Anna")
        #expect(result.directory.speakers["P1"] == nil && result.directory.merged["P1"] == "P3")
    }

    @Test func aShortLabelStaysSeparateEvenWhenItSharesTheOwnersCluster() {
        let owner = segment(Array(repeating: "word", count: 15), from: 0, speaker: "P1")
        let interruption = segment(["yes", "exactly", "right"], from: 7, speaker: "P2")
        let voices = timeline(duration: 9, [(0, 0, owner.end), (0, 7, interruption.end)], voices: 1)
        let result = SpeakerReassignment.apply(voices, user: nil, to: [owner, interruption], directory: people(2))
        #expect(result.merges.isEmpty)
        #expect(result.segments.map(\.speaker) == ["P1", "P2"])
    }

    @Test func everyoneOnTheUsersVoiceJoinsMeWhateverTheirWords() {
        // The same short label on the user's voice is the user: no decisive-merge minimum.
        let owner = segment(Array(repeating: "word", count: 15), from: 0, speaker: "P1")
        let interruption = segment(["yes", "exactly", "right"], from: 7, speaker: "P2")
        let voices = timeline(duration: 9, [(0, 0, owner.end), (0, 7, interruption.end)], voices: 1)
        let result = SpeakerReassignment.apply(voices, user: 0, to: [owner, interruption], directory: people(2))
        #expect(result.merges == [SpeakerDirectory.Merge(from: "P2", into: "P1")])
        #expect(result.segments.map(\.speaker) == ["P1", "P1"])
        #expect(result.user == "P1" && result.directory.speakers["P1"]?.name == SpeakerReassignment.userName)

        // A person only partly on the user's voice keeps their own words; those on the user's voice move to Me.
        let remote = segment((0..<10).map { "r\($0)" }, from: 0, speaker: "P1")
        let mine = segment((0..<15).map { "m\($0)" }, from: 5, speaker: "P2")
        let aside = segment(["four", "words", "of", "mine"], from: 12, speaker: "P1")
        let split = timeline(duration: 14, [(1, 0, remote.end), (0, 5, mine.end), (0, 12, aside.end)], voices: 2)
        let partly = SpeakerReassignment.apply(split, user: 0, to: [remote, mine, aside], directory: people(2))
        #expect(partly.segments.map(\.speaker) == ["P1", "P2", "P2"])
        #expect(partly.user == "P2" && partly.directory.speakers["P2"]?.name == SpeakerReassignment.userName)
        #expect(partly.directory.speakers["P1"]?.name == "Speaker 1" && partly.merges.isEmpty)
    }

    @Test func oneOrTwoWordsNeverKeepAPersonHoweverShortTheTranscript() {
        // 16 words: 2 % is under one word, but only people with smallShareMinimumWords are kept by the share. The user's
        // single word and three words of someone else stay.
        let segments = [
            segment((0..<10).map { "a\($0)" }, from: 0, speaker: "P1"),
            segment(["Ja.", "Mhm."], from: 4.5, speaker: "P2"),
            segment(["I", "agree", "fully"], from: 8, speaker: "P3"),
            segment(["Okay."], from: 11, speaker: "P4"),
        ]
        let voices = timeline(duration: 12, [(0, 0, 4), (1, 4.5, 5.3), (2, 8, 9.2), (3, 11, 11.4)], voices: 4)
        let result = SpeakerReassignment.apply(voices, user: 3, to: segments, directory: people(4))
        #expect(result.segments.map(\.speaker) == ["P1", "P1", "P3", "P4"])
        #expect(result.merges == [SpeakerDirectory.Merge(from: "P2", into: "P1")])
        #expect(result.user == "P4" && result.directory.speakers["P4"]?.name == SpeakerReassignment.userName)
    }

    @Test func twoPeopleNamedDifferentlyAreNeverMerged() {
        var directory = people(2)
        directory.rename("P1", to: "Anna")
        directory.rename("P2", to: "Ben")
        let segments = [segment(["a", "b"], from: 0, speaker: "P1"), segment(["c", "d"], from: 2, speaker: "P2")]
        let voices = timeline(duration: 4, [(0, 0, 0.8), (0, 2, 2.8)], voices: 1)
        let result = SpeakerReassignment.apply(voices, user: nil, to: segments, directory: directory)
        #expect(result.merges.isEmpty)
        #expect(result.segments.map(\.speaker) == ["P1", "P2"])
    }

    @Test func aVoiceNobodyHoldsBecomesANewPerson() {
        // The live engine heard two people as P1; the second voice speaks enough words to be someone.
        let count = SpeakerReassignment.minimumWordsForNewPerson
        let first = segment((0...count).map { "a\($0)" }, from: 0, speaker: "P1")
        let second = segment((0..<count).map { "b\($0)" }, from: first.end + 1, speaker: "P1")
        let end = second.end
        let voices = timeline(duration: end + 1, [(0, 0, first.end), (1, second.start, end)], voices: 2)
        let result = SpeakerReassignment.apply(voices, user: nil, to: [first, second], directory: people(1))
        #expect(result.newPeople == ["P2"])
        #expect(result.segments.map(\.speaker) == ["P1", "P2"])
        #expect(result.directory.speakers["P2"]?.name == "Speaker 2")
    }

    @Test func theUsersVoiceIsNamedMeUnlessTheUserNamedIt() {
        let segments = [segment(["a", "b"], from: 0, speaker: "P1"), segment(["c", "d"], from: 2, speaker: "P2")]
        let voices = timeline(duration: 4, [(0, 0, 0.8), (1, 2, 2.8)], voices: 2)
        let unnamed = SpeakerReassignment.apply(voices, user: 1, to: segments, directory: people(2))
        #expect(unnamed.user == "P2" && unnamed.directory.speakers["P2"]?.name == "Me")

        var named = people(2)
        named.rename("P2", to: "Jo")
        let kept = SpeakerReassignment.apply(voices, user: 1, to: segments, directory: named)
        #expect(kept.user == "P2" && kept.directory.speakers["P2"]?.name == "Jo")
    }

    @Test func inAnOverlapTheLiveLabelDecides() {
        // Both voices speak during "maybe": P2's word stays P2's though voice 0 is a little louder there.
        let segments = [
            segment(["a", "b"], from: 0, speaker: "P1"),
            segment(["c", "d"], from: 2, speaker: "P2"),
            segment(["maybe"], from: 4, speaker: "P2"),
        ]
        var voices = timeline(duration: 5, [(0, 0, 0.8), (1, 2, 2.8), (0, 4, 4.4)], voices: 2)
        for frame in SpeakerTimeline.frameIndex(4)..<SpeakerTimeline.frameIndex(4.4) { voices.set(0.8, cluster: 1, frame: frame) }
        let result = SpeakerReassignment.apply(voices, user: nil, to: segments, directory: people(2))
        // P1's two words are too few to stay someone (smallShareMinimumWords) and join P2.
        #expect(result.segments.map(\.speaker) == ["P2", "P2", "P2"])
        #expect(result.merges == [SpeakerDirectory.Merge(from: "P1", into: "P2")])
        #expect(result.movedWords == 0)
    }

    /// Tracks where `spans` are clearly louder on one side (the rest on neither), with `mic` the microphone's voices.
    private func tracks(_ spans: [(from: TimeInterval, to: TimeInterval, side: MeetingSelf.Side)], mic: [Int: Bool],
                        similarity: [[Float]] = []) -> SpeakerReassignment.Evidence {
        SpeakerReassignment.Evidence(
            side: { start, end in spans.first { start < $0.to && end > $0.from }?.side }, micDominant: mic, voiceSimilarity: similarity)
    }

    @Test func aShortChangeOfVoiceInsideASegmentJoinsItsNeighbours() {
        // P1 speaks 0–3.6 s; the diarization hears voice 1 for one word in it, on the same track as the rest.
        let sentence = segment(["one", "two", "three", "four", "five", "six", "seven", "eight", "nine"], from: 0, speaker: "P1")
        let later = segment(["I", "said", "so"], from: 5, speaker: "P2")
        let island = timeline(duration: 7, [(0, 0, 1.2), (1, 1.2, 1.6), (0, 1.6, 3.6), (1, 5, 6.2)], voices: 2)
        let system = tracks([(0, 7, .system)], mic: [0: false, 1: false])
        let result = SpeakerReassignment.apply(island, user: nil, to: [sentence, later], directory: people(2), evidence: system)
        #expect(result.segments.map(\.speaker) == ["P1", "P2"] && result.splitSegments == 0, "the word stays in its sentence")

        // Four words over a second hold: the live engine missed a change of speaker.
        let long = timeline(duration: 7, [(0, 0, 2), (1, 2, 3.6), (1, 5, 6.2)], voices: 2)
        let split = SpeakerReassignment.apply(long, user: nil, to: [sentence, later], directory: people(2), evidence: system)
        #expect(split.segments.map(\.speaker) == ["P1", "P2", "P2"])
        #expect(split.segments[1].text == "six seven eight nine")

        // Without tracks, a clean two-word interjection holds; one the first voice keeps speaking through does not.
        let clean = timeline(duration: 7, [(0, 0, 1.2), (1, 1.2, 2), (0, 2, 3.6), (1, 5, 6.2)], voices: 2)
        let interjection = SpeakerReassignment.apply(clean, user: nil, to: [sentence, later], directory: people(2))
        #expect(interjection.segments.map(\.speaker) == ["P1", "P2", "P1", "P2"])
        var blurred = clean
        for frame in SpeakerTimeline.frameIndex(1.2)..<SpeakerTimeline.frameIndex(2) { blurred.set(0.3, cluster: 0, frame: frame) }
        let kept = SpeakerReassignment.apply(blurred, user: nil, to: [sentence, later], directory: people(2))
        #expect(kept.segments.map(\.speaker) == ["P1", "P2"], "the first voice speaks through it")
    }

    @Test func aBargeInFromTheOtherTrackHoldsEvenAsOneWord() {
        // The user (voice 0, microphone) speaks 0–2.8 s; the other side says one word at 1.2–1.6 s on the system audio.
        let sentence = segment(["one", "two", "three", "yes", "five", "six", "seven"], from: 0, speaker: "P1")
        let later = segment(["I", "said", "so"], from: 5, speaker: "P2")
        let voices = timeline(duration: 7, [(0, 0, 1.2), (1, 1.2, 1.6), (0, 1.6, 2.8), (1, 5, 6.2)], voices: 2)
        let sides = tracks([(0, 1.2, .mic), (1.2, 1.6, .system), (1.6, 2.8, .mic), (5, 6.2, .system)], mic: [0: true, 1: false])
        let result = SpeakerReassignment.apply(voices, user: 0, to: [sentence, later], directory: people(2), evidence: sides)
        #expect(result.segments.map(\.speaker) == ["P1", "P2", "P1", "P2"])
        #expect(result.segments[1].text == "yes" && result.user == "P1")
    }

    @Test func theUsersMicrophoneWordsAreTheUsersWhicheverVoiceTheDiarizationPutFirst() {
        // The live engine gave the user's sentence to P2. The diarization hears voice 1 louder in its middle, but the
        // user's voice too, and the words are loud on the microphone; the last word is microphone noise under silence.
        let theirs = segment(["a", "b", "c", "d", "e", "f"], from: 0, speaker: "P2")
        let mine = segment(["one", "two", "three", "four", "noise"], from: 3, speaker: "P2")
        var voices = timeline(duration: 6, [(1, 0, 2.4), (0, 3, 4.6), (1, 3.8, 4.6)], voices: 2)
        for frame in SpeakerTimeline.frameIndex(3.8)..<SpeakerTimeline.frameIndex(4.6) { voices.set(0.3, cluster: 0, frame: frame) }
        let sides = tracks([(0, 2.4, .system), (3, 5, .mic)], mic: [0: true, 1: false])
        let result = SpeakerReassignment.apply(voices, user: 0, to: [theirs, mine], directory: people(2), evidence: sides)
        #expect(result.segments.map(\.speaker) == ["P2", "P3"] && result.user == "P3")
        #expect(result.segments[1].text == "one two three four noise", "the noise word joins its sentence, unsplit")
    }

    // MARK: People

    @Test func aVoiceThatSoundsLikeAHeldOneIsNotANewPerson() {
        let count = SpeakerReassignment.minimumWordsForNewPerson
        let first = segment((0...count).map { "a\($0)" }, from: 0, speaker: "P1")
        let second = segment((0..<count).map { "b\($0)" }, from: first.end + 1, speaker: "P1")
        let voices = timeline(duration: second.end + 1, [(0, 0, first.end), (1, second.start, second.end)], voices: 2)
        let alike: [[Float]] = [[1, SpeakerReassignment.duplicateSimilarity], [SpeakerReassignment.duplicateSimilarity, 1]]
        let one = SpeakerReassignment.apply(voices, user: nil, to: [first, second], directory: people(1),
                                            evidence: SpeakerReassignment.Evidence(voiceSimilarity: alike))
        #expect(one.newPeople.isEmpty && one.segments.map(\.speaker) == ["P1", "P1"])

        // On different tracks they are two people however alike they sound.
        let twoTracks = SpeakerReassignment.Evidence(micDominant: [0: false, 1: true], voiceSimilarity: alike)
        let two = SpeakerReassignment.apply(voices, user: nil, to: [first, second], directory: people(1), evidence: twoTracks)
        #expect(two.newPeople == ["P2"] && two.segments.map(\.speaker) == ["P1", "P2"])
    }

    @Test func nobodyButMeAndNamedPeopleKeepsFewerThanTheMinimumWords() {
        // Modelled on E58504D0's "Speaker 5": a voice nobody held had enough words for a person of its own when it was
        // made one, but most were one-word islands inside another speaker's sentences that then joined their
        // neighbours, leaving 18 filler words ("Mhm", "Ja") on their own.
        let minimum = SpeakerReassignment.minimumWordsForNewPerson
        let long = segment((0..<1_000).map { "w\($0)" }, from: 0, speaker: "P1")
        let fillers = (0..<6).map { segment(["Mhm", "ja"], from: 410 + Double($0) * 5, speaker: "P1") }
        var spans: [(voice: Int, from: TimeInterval, to: TimeInterval)] = [(0, 0, 400)]
        let islands = (1...minimum - 2 * fillers.count + 1).map { 400 * Double($0) / Double(minimum) }
        for start in islands { spans.append((1, start, start + 0.4)) }
        for filler in fillers { spans.append((1, filler.start, filler.end)) }
        var voices = timeline(duration: 450, spans, voices: 2)
        for start in islands {
            for frame in SpeakerTimeline.frameIndex(start)..<SpeakerTimeline.frameIndex(start + 0.4) { voices.set(0, cluster: 0, frame: frame) }
        }
        let result = SpeakerReassignment.apply(voices, user: nil, to: [long] + fillers, directory: people(1))
        #expect(result.newPeople.isEmpty, "the islands went back to their sentence, the fillers to their neighbour")
        #expect(Set(result.segments.map(\.speaker)) == ["P1"])
        #expect(result.directory.speakers.keys.sorted() == ["P1"])

        // The user and a person the user named keep their few words.
        var named = people(3)
        named.rename("P3", to: "Ben")
        let me = segment(["yes", "go", "on"], from: 420, speaker: "P2")
        let ben = segment(["right"], from: 440, speaker: "P3")
        let kept = SpeakerReassignment.apply(
            timeline(duration: 450, [(0, 0, 400), (1, 420, 421.2), (2, 440, 440.4)], voices: 3), user: 1, to: [long, me, ben],
            directory: named)
        #expect(kept.segments.map(\.speaker) == ["P1", "P2", "P3"])
        #expect(kept.directory.speakers["P2"]?.name == SpeakerReassignment.userName && kept.directory.speakers["P3"]?.name == "Ben")
    }

    /// The user (voice 0) talks under P1, whom the user named "Ercan" at 12–14 s, where Ercan (voice 1) spoke; P2 is
    /// Ercan's voice under another label.
    private func namedAtTheWrongVoice(holder: String? = nil) -> SpeakerReassignment.Result {
        var directory = people(2)
        directory.rename("P1", to: "Ercan", at: SpeakerNameAnchor(start: 12, end: 14))
        if let holder { directory.rename("P2", to: holder) }
        let segments = [
            segment((0..<30).map { "a\($0)" }, from: 0, speaker: "P1"),
            segment((0..<5).map { "b\($0)" }, from: 12, speaker: "P1"),
            segment((0..<25).map { "c\($0)" }, from: 14, speaker: "P2"),
        ]
        let voices = timeline(duration: 25, [(0, 0, 12), (1, 12, 24)], voices: 2)
        return SpeakerReassignment.apply(voices, user: 0, to: segments, directory: directory)
    }

    @Test func aNameFollowsTheVoiceItWasGivenTo() {
        // Ercan is voice 1, where the name was given: P2, Ercan's voice under another label, joins Ercan, and the
        // user's words under the named label go to a new "Me".
        let result = namedAtTheWrongVoice()
        #expect(result.segments.map(\.speaker) == ["P3", "P1", "P1"])
        #expect(result.directory.speakers["P1"]?.name == "Ercan")
        #expect(result.directory.speakers["P1"]?.nameAnchor == SpeakerNameAnchor(start: 12, end: 14))
        #expect(result.merges == [SpeakerDirectory.Merge(from: "P2", into: "P1")])
        #expect(result.directory.speakers["P3"]?.name == SpeakerReassignment.userName && result.user == "P3")
        #expect(result.nameNotes == [SpeakerNameNote(name: "Ercan", kind: .moved)])
        #expect(result.nameNotes.first?.text == "Ercan moved to the voice speaking when it was named.")
    }

    @Test func aNameStaysAndIsFlaggedWhenThatVoiceIsNamedAlready() {
        let result = namedAtTheWrongVoice(holder: "Roman")
        #expect(result.directory.speakers["P1"]?.name == "Ercan" && result.directory.speakers["P2"]?.name == "Roman")
        #expect(result.nameNotes == [SpeakerNameNote(name: "Ercan", kind: .check, reason: .sharedVoice, other: "Roman")])
        #expect(result.nameNotes.first?.text == "Check Ercan: the voice it was named at sounds like Roman's.")
        #expect(SpeakerNameNote(name: "Ercan", kind: .check, reason: .sharedVoice, other: SpeakerReassignment.userName).text
                == "Check Ercan: the voice it was named at sounds like your own.")
        #expect(SpeakerNameNote(name: "Ercan", kind: .check, reason: .sharedVoice).text
                == "Check Ercan: the voice it was named at sounds like another named speaker's.")
        #expect(SpeakerNameNote(name: "Ercan", kind: .check).text == "Check Ercan: the voice changed after processing.")
    }

    @Test func aNamedLabelMixingTheUserAndSomeoneElseKeepsOnlyTheVoiceItWasNamedAt() {
        // UAT 2026-12-03 round 2, meeting 2: the live label P1 holds the user (voice 0) and Rishi (voice 1). The user
        // named it "rishi" at Rishi's turn; most of its words are the user's. The live "Me" (P3) has one word.
        var directory = people(3)
        directory.rename("P1", to: "rishi", at: SpeakerNameAnchor(start: 8, end: 12))
        directory.rename("P3", to: SpeakerReassignment.userName)
        let segments = [
            segment(["Ja."], from: 0, speaker: "P1"),
            segment((0..<14).map { "k\($0)" }, from: 2, speaker: "P2"),
            segment((0..<10).map { "r\($0)" }, from: 8, speaker: "P1"),
            segment((0..<11).map { "m\($0)" }, from: 13, speaker: "P1"),
            segment((0..<12).map { "k\($0)" }, from: 18, speaker: "P2"),
            segment(["Great,"], from: 23, speaker: "P3"),
            segment((0..<14).map { "n\($0)" }, from: 24, speaker: "P1"),
        ]
        let voices = timeline(duration: 30, [(0, 0, 0.4), (2, 2, 7.6), (1, 8, 12), (0, 13, 17.4), (2, 18, 22.8), (0, 23, 29.6)], voices: 3)
        let result = SpeakerReassignment.apply(voices, user: 0, to: segments, directory: directory)
        #expect(result.segments.map(\.speaker) == ["P3", "P2", "P1", "P3", "P2", "P3", "P3"])
        #expect(result.user == "P3" && result.directory.speakers["P1"]?.name == "rishi")
        #expect(result.nameNotes == [SpeakerNameNote(name: "rishi", kind: .moved)])

        // A name given without a turn (older meetings, the iPhone) stays with most of its words, as before.
        var unanchored = directory
        unanchored.rename("P1", to: "rishi")
        let kept = SpeakerReassignment.apply(voices, user: 0, to: segments, directory: unanchored)
        #expect(kept.segments[3].speaker == "P1" && kept.nameNotes.isEmpty)
    }

    /// UAT 2026-12-03 round 2, meeting 4: the live label P1 holds the user and Rishi; the user named it "rishi" at their
    /// own 0.4 s "Ja.". Voice 0 is the user, 1 Rishi, 2 Karen; `merged` puts the user and Rishi on one voice.
    private func namedAtTheUsersOwnLine(user: Int?, merged: Bool = false) -> SpeakerReassignment.Result {
        var directory = people(2)
        directory.rename("P1", to: "rishi", at: SpeakerNameAnchor(start: 0, end: 0.4))
        let segments = [
            segment(["Ja."], from: 0, speaker: "P1"),
            segment((0..<12).map { "k\($0)" }, from: 1, speaker: "P2"),
            segment((0..<9).map { "r\($0)" }, from: 6, speaker: "P1"),
            segment((0..<8).map { "m\($0)" }, from: 10, speaker: "P1"),
            segment((0..<6).map { "r\($0)" }, from: 14, speaker: "P1"),
            segment(["Okay."], from: 17, speaker: "P2"),
            segment((0..<9).map { "m\($0)" }, from: 18, speaker: "P1"),
        ]
        let rishi = merged ? 0 : 1, karen = merged ? 1 : 2
        let voices = timeline(duration: 22, [(0, 0, 0.4), (karen, 1, 5.8), (rishi, 6, 9.6), (0, 10, 13.2), (rishi, 14, 16.4), (0, 17, 21.6)],
                              voices: merged ? 2 : 3)
        return SpeakerReassignment.apply(voices, user: user, to: segments, directory: directory)
    }

    @Test func aNameGivenAtTheUsersOwnLineStaysOnTheOtherVoiceAndIsFlagged() {
        let result = namedAtTheUsersOwnLine(user: 0)
        #expect(result.segments.map(\.speaker) == ["P3", "P2", "P1", "P3", "P1", "P3", "P3"])
        #expect(result.user == "P3" && result.directory.speakers["P3"]?.name == SpeakerReassignment.userName)
        #expect(result.directory.speakers["P1"]?.name == "rishi")
        #expect(result.nameNotes == [SpeakerNameNote(name: "rishi", kind: .check, reason: .ownVoice)])
        #expect(result.nameNotes.first?.text == "Check rishi: it was named on a line in your own voice.")
    }

    @Test func aNameGivenAtATooShortLineIsFlaggedWhenNoUserIsFound() {
        // The diarization heard the user and Rishi as one voice and no user was found: nobody is invented, the name
        // stays, and as the line is too short to tell the voice it is flagged.
        let result = namedAtTheUsersOwnLine(user: nil, merged: true)
        #expect(result.user == nil && !result.segments.contains { $0.speaker == "P3" })
        #expect(result.directory.speakers["P1"]?.name == "rishi")
        #expect(result.nameNotes == [SpeakerNameNote(name: "rishi", kind: .check, reason: .unclear)])
    }

    @Test func aNameLeftWithNoLinesSaysSo() {
        // P1, named "tessa" at the user's own line, holds only the user's voice (0): every line goes to Me.
        var directory = people(2)
        directory.rename("P1", to: "tessa", at: SpeakerNameAnchor(start: 0, end: 1.2))
        let segments = [
            segment(["Ja,", "gut."], from: 0, speaker: "P1"),
            segment((0..<20).map { "o\($0)" }, from: 2, speaker: "P2"),
            segment(["I", "will", "email", "them."], from: 11, speaker: "P1"),
        ]
        let voices = timeline(duration: 13, [(0, 0, 0.8), (1, 2, 10), (0, 11, 12.6)], voices: 2)
        let result = SpeakerReassignment.apply(voices, user: 0, to: segments, directory: directory)
        #expect(!result.segments.contains { $0.speaker == "P1" })
        #expect(result.nameNotes == [SpeakerNameNote(name: "tessa", kind: .check, reason: .ownVoice, noLines: true)])
        #expect(result.nameNotes.first?.text
                == "Check tessa: it was named on a line in your own voice. No lines are left under this name.")
    }

    @Test func withoutTheUserFoundTheLiveMeKeepsItsLines() {
        // The live session gave P3 ("Me") a sentence the diarization put on P1's voice (1), and found no user after.
        var directory = people(3)
        directory.rename("P3", to: SpeakerReassignment.userName)
        let segments = [
            segment((0..<30).map { "s\($0)" }, from: 0, speaker: "P1"),
            segment((0..<12).map { "m\($0)" }, from: 13, speaker: "P3"),
            segment((0..<11).map { "c\($0)" }, from: 19, speaker: "P3"),
            segment((0..<20).map { "r\($0)" }, from: 24, speaker: "P2"),
        ]
        let voices = timeline(duration: 32, [(1, 0, 12), (0, 13, 17.8), (1, 19, 23.4), (2, 24, 32)], voices: 3)
        let result = SpeakerReassignment.apply(voices, user: nil, to: segments, directory: directory)
        #expect(result.segments.map(\.speaker) == ["P1", "P3", "P3", "P2"])
        #expect(result.user == nil)
    }

    @Test func aSpeakerSavedBeforeAnchorsStillLoads() throws {
        let old = #"{"name":"Ercan","colorIndex":2}"#
        let info = try JSONDecoder().decode(SpeakerInfo.self, from: Data(old.utf8))
        #expect(info == SpeakerInfo(name: "Ercan", colorIndex: 2) && info.nameAnchor == nil)
    }

    @Test func aSplitAddsSomeoneNewAndKeepsTheOthers() {
        var directory = people(2)
        directory.rename("P1", to: "Anna")
        directory.merge("P2", into: "P1")
        let added = directory.split(from: "P1")
        #expect(added == "P3", "an id merged away is never given again")
        #expect(directory.speakers["P1"] == SpeakerInfo(name: "Anna", colorIndex: 0))
        #expect(directory.speakers["P3"]?.name == "Speaker 3")
        #expect(directory.isRenamed("P1") && !directory.isRenamed("P3"))
    }

    // MARK: Me and them

    @Test func theLouderTrackDecidesAWord() {
        var mic = TrackEnergy(), system = TrackEnergy()
        let second = 16_000
        // 0–1 s: the user (loud mic, quiet echo); 1–2 s: a remote voice; 2–3 s: both about as loud; 3–4 s: near silence.
        mic.append([Float](repeating: 0.3, count: second) + [Float](repeating: 0.01, count: second)
                   + [Float](repeating: 0.2, count: second) + [Float](repeating: 0.0005, count: second))
        system.append([Float](repeating: 0.01, count: second) + [Float](repeating: 0.3, count: second)
                      + [Float](repeating: 0.2, count: second) + [Float](repeating: 0.0001, count: second))
        func side(_ from: TimeInterval, _ to: TimeInterval) -> MeetingSelf.Side? {
            MeetingSelf.side(micPower: mic.meanPower(from: from, to: to), systemPower: system.meanPower(from: from, to: to))
        }
        #expect(side(0.2, 0.6) == .mic)
        #expect(side(1.2, 1.6) == .system)
        #expect(side(2.2, 2.6) == nil, "neither is clearly louder")
        #expect(side(3.2, 3.6) == nil, "too quiet to tell")
    }

    @Test func theUserIsAMicrophoneVoiceThatMatchesTheProfile() {
        let sides: [MeetingSelf.Side] = Array(repeating: .mic, count: 9) + [.system]
        #expect(MeetingSelf.isMicDominant(sides))
        #expect(!MeetingSelf.isMicDominant(Array(repeating: .mic, count: 3)), "too few words")
        #expect(!MeetingSelf.isMicDominant(Array(repeating: .mic, count: 6) + Array(repeating: .system, count: 4)))

        // Mac with a profile: the microphone voice that matches; a remote voice never, however similar.
        #expect(MeetingSelf.user(sides: [0: .mic, 1: .system, 2: .mic], similarity: [0: 0.2, 1: 0.9, 2: 0.6]) == 2)
        #expect(MeetingSelf.user(sides: [0: .mic, 1: .system], similarity: [0: 0.2]) == 0, "the only microphone voice, even when a profile from another mic scores low")
        // Mac without a profile: only when one voice is the microphone's.
        #expect(MeetingSelf.user(sides: [0: .mic, 1: .system], similarity: nil) == 0)
        #expect(MeetingSelf.user(sides: [0: .mic, 1: .mic], similarity: nil) == nil, "two people in the room")
        #expect(MeetingSelf.user(sides: [0: .mic, 1: .mic], similarity: [0: 0.2, 1: 0.3]) == nil, "two in the room, neither matches")
        // iPhone: the profile alone; without it, nobody.
        #expect(MeetingSelf.user(sides: nil, similarity: [0: 0.3, 1: 0.7]) == 1)
        #expect(MeetingSelf.user(sides: nil, similarity: nil) == nil)
    }

    @Test func whenTheTracksCannotTellTheUsersVoiceTheProfileFindsIt() {
        // Voice 0 is about as loud on both tracks (a call on the speakers echoing into the microphone, or the test VM's
        // leak): the tracks place no voice on the microphone, voice 1 is remote.
        #expect(MeetingSelf.user(sides: [1: .system], similarity: [0: 0.6, 1: 0.2]) == 0)
        #expect(MeetingSelf.user(sides: [1: .system], similarity: [0: 0.3, 1: 0.2]) == nil, "no voice matches")
        #expect(MeetingSelf.user(sides: [1: .system], similarity: nil) == nil, "without a profile nobody can tell")
        #expect(MeetingSelf.user(sides: [1: .system], similarity: [1: 0.9]) == nil, "a remote voice never, however similar")
        #expect(MeetingSelf.isUser(side: nil, similarity: 0.6, alone: true) && !MeetingSelf.isUser(side: nil, similarity: nil, alone: true))
    }

    @Test func withoutTheUserAFillerOnlyPersonIsStillAbsorbed() {
        // UAT of 2026-12-03, meeting 2: no user was found, and "Speaker 3" kept only "Ja." and "Mhm.". Fewer than 2 %
        // of the words (smallShare) without the user still go to the voice they are on, or to their neighbour.
        let first = segment((0..<50).map { "a\($0)" }, from: 0, speaker: "P1")
        let ja = segment(["Ja."], from: 20.5, speaker: "P3")
        let second = segment((0..<50).map { "b\($0)" }, from: 21, speaker: "P2")
        let mhm = segment(["Mhm."], from: 41.5, speaker: "P3")
        let voices = timeline(duration: 42, [(0, 0, 20), (2, 20.5, 20.9), (1, 21, 41), (2, 41.5, 41.9)], voices: 3)
        let result = SpeakerReassignment.apply(voices, user: nil, to: [first, ja, second, mhm], directory: people(3))
        #expect(result.segments.map(\.speaker) == ["P1", "P2", "P2", "P2"])
        #expect(result.directory.speakers.keys.sorted() == ["P1", "P2"] && result.user == nil)
    }

    // MARK: Clustering

    @Test func clusteringGroupsSimilarEmbeddings() {
        func vector(_ angle: Float) -> [Float] { [cos(angle), sin(angle), 0] }
        let a = [vector(0), vector(0.1), vector(0.05)]
        let b = [vector(1.5), vector(1.55)]
        let labels = SpeakerClustering.agglomerate([a[0], b[0], a[1], b[1], a[2]], threshold: 0.8)
        #expect(labels == [0, 1, 0, 1, 0])
        #expect(Set(SpeakerClustering.agglomerate([a[0], b[0]], threshold: -1)) == [0], "a low enough threshold joins everyone")

        let centroids = SpeakerClustering.centroids([a[0], b[0], a[1], b[1], a[2]], labels: labels)
        #expect(SpeakerClustering.nearest(vector(0.02), centroids: centroids)?.label == 0)
        #expect(SpeakerClustering.nearest(vector(0.02), centroids: centroids, excluding: [0])?.label == 1)
    }
}
