import Foundation
import Testing
import LegatoCore
@testable import LegatoMeetings

@Suite struct MeetingStoreTests {
    func meeting(_ title: String, at t: TimeInterval) -> Meeting {
        Meeting(title: title, date: Date(timeIntervalSince1970: t))
    }

    func seg(_ text: String, _ start: TimeInterval) -> MeetingSegment {
        MeetingSegment(stream: .mic, text: text, start: start, end: start + 1)
    }

    @Test func createThenReadBack() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let m = meeting("Sync", at: 1)
        try await store.create(m)
        #expect(try await store.meeting(id: m.id) == m)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(m.id.uuidString).appendingPathComponent("meeting.json").path))
    }

    @Test func unknownMeetingIsNil() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try await MeetingStore(root: root).meeting(id: UUID()) == nil)
    }

    @Test func finalPhoneMeetingReplacesLiveCopyAndPreservesEditsAcrossDuplicateDelivery() async throws {
        let phoneRoot = tempRoot(), macRoot = tempRoot()
        defer {
            try? FileManager.default.removeItem(at: phoneRoot)
            try? FileManager.default.removeItem(at: macRoot)
        }
        let phone = MeetingStore(root: phoneRoot), mac = MeetingStore(root: macRoot)
        var m = meeting("Phone meeting", at: 1)
        m.state = .recording
        let live = MeetingHandoff.Live(MeetingSnapshot(meeting: m, segments: [seg("draft", 0)],
            volatile: [.mixed: "interim"], mutedStreams: [], engineErrors: [:], isPaused: false), includeSegments: true)
        #expect(try await mac.importLiveHandoff(live))
        #expect(try await mac.segments(for: m.id).map(\.text) == ["draft"])

        m.state = .finished
        try await phone.create(m)
        try await phone.appendSegment(seg("final", 0), to: m.id)
        try await phone.saveSummary("Phone summary", backendID: "test", for: m.id)
        let final = try #require(try await phone.finalizedHandoff(for: m.id))
        #expect(try await mac.importFinalizedHandoff(final))
        _ = try await mac.updateMetadata(id: m.id, MeetingMetadata(title: "Renamed on Mac"))

        #expect(try await mac.importFinalizedHandoff(final) == false)
        #expect(try await mac.importLiveHandoff(live) == false)
        #expect(try await mac.meetings().map(\.title) == ["Renamed on Mac"])
        #expect(try await mac.segments(for: m.id).map(\.text) == ["final"])
        #expect(try await mac.summaries(for: m.id).map(\.text) == ["Phone summary"])
    }

    @Test func meetingsListNewestFirst() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let a = meeting("a", at: 1), b = meeting("b", at: 3), c = meeting("c", at: 2)
        for m in [a, b, c] { try await store.create(m) }
        #expect(try await store.meetings().map(\.title) == ["b", "c", "a"])
    }

    @Test func updateReplacesMeeting() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        var m = meeting("Sync", at: 1)
        try await store.create(m)
        m.state = .finished
        m.duration = 90
        try await store.update(m)
        #expect(try await store.meeting(id: m.id) == m)
    }

    @Test func segmentsSurviveAReopenInTheMiddleOfAMeeting() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let m = meeting("Sync", at: 1)
        let first = MeetingStore(root: root)
        try await first.create(m)
        let a = seg("one", 1), b = seg("two", 5)
        try await first.appendSegment(a, to: m.id)
        try await first.appendSegment(b, to: m.id)

        let reopened = MeetingStore(root: root)
        #expect(try await reopened.segments(for: m.id) == [a, b])
        let c = seg("three", 9)
        try await reopened.appendSegment(c, to: m.id)
        #expect(try await reopened.segments(for: m.id) == [a, b, c])
    }

    @Test func segmentsComeBackOrderedByStart() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let m = meeting("Sync", at: 1)
        try await store.create(m)
        for s in [seg("late", 9), seg("early", 1), seg("mid", 5)] { try await store.appendSegment(s, to: m.id) }
        #expect(try await store.segments(for: m.id).map(\.text) == ["early", "mid", "late"])
    }

    @Test func replaceSegmentsRewritesThem() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let m = meeting("Sync", at: 1)
        try await store.create(m)
        try await store.appendSegment(seg("old", 1), to: m.id)
        let fresh = [seg("new", 2)]
        try await store.replaceSegments(fresh, for: m.id)
        #expect(try await store.segments(for: m.id) == fresh)
    }

    @Test func segmentsOfAMeetingWithNoneAreEmpty() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let m = meeting("Sync", at: 1)
        try await store.create(m)
        #expect(try await store.segments(for: m.id).isEmpty)
    }

    private func permissions(_ url: URL) throws -> Int {
        try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    #if os(macOS)
    @Test func theMeetingsRootAndFoldersAreOwnerOnly() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // A root an earlier version created with the default permissions is tightened too.
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let store = MeetingStore(root: root)
        let m = meeting("Sync", at: 1)
        try await store.create(m)
        try await store.saveSummary("## Summary", backendID: "fm", for: m.id)

        #expect(try permissions(root) == 0o700)
        #expect(try permissions(await store.folder(for: m.id)) == 0o700)
        #expect(try permissions(await store.folder(for: m.id).appendingPathComponent("meeting.json")) == 0o600)
        #expect(try permissions(await store.summaryURL(for: m.id, backendID: "fm")) == 0o600)
    }

    @Test func theSegmentFilesAreOwnerOnlyWhetherAppendedOrRewritten() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let id = UUID()
        try await store.appendSegment(seg("one", 1), to: id)
        #expect(try permissions(await store.segmentsURL(for: id)) == 0o600, "appended")
        try await store.replaceSegments([seg("two", 2)], for: id)
        #expect(try permissions(await store.segmentsURL(for: id)) == 0o600, "rewritten")
    }

    @Test func aNewRootIsOwnerOnlyEvenWhenItsParentIsMissing() async throws {
        let parent = tempRoot()
        defer { try? FileManager.default.removeItem(at: parent) }
        let root = parent.appendingPathComponent("Legato/Meetings")
        let store = MeetingStore(root: root)
        let folder = try await store.createFolder(for: UUID())
        #expect(try permissions(root) == 0o700)
        #expect(try permissions(folder) == 0o700)
    }
    #endif

    @Test func updateMergesOntoWhatIsOnDisk() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let m = meeting("Sync", at: 1)
        try await store.create(m)
        var renamed = m
        renamed.title = "Renamed"
        try await store.update(renamed)

        let merged = try await store.update(id: m.id) { $0.duration = 42 }
        #expect(merged?.title == "Renamed" && merged?.duration == 42)
        #expect(try await store.meeting(id: m.id) == merged)
        #expect(try await store.update(id: UUID()) { $0.duration = 1 } == nil)
    }

    // MARK: Old data

    @Test func meetingsSavedBeforeTheRedesignDecodeWithDefaults() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let id = UUID()
        let folder = try await store.createFolder(for: id)
        let json = """
            {"id": "\(id.uuidString)", "title": "Old", "date": 1000, "duration": 60, "engineID": "e",
             "mutedRanges": [{"stream": "mic", "start": 1, "end": 2}], "state": "finished"}
            """
        try Data(json.utf8).write(to: folder.appendingPathComponent("meeting.json"))
        let m = try #require(try await store.meeting(id: id))
        #expect(m.speakers.isEmpty && m.pausedRanges.isEmpty && m.locale == nil)
        #expect(m.sections == nil && m.completedSteps.isEmpty, "no sections of its own: the settings' default ticks")
        #expect(m.mutedRanges == [MutedRange(stream: .mic, start: 1, end: 2)])
    }

    @Test func theNewMeetingFieldsRoundTrip() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        var m = meeting("New", at: 1)
        m.speakers = ["P1": SpeakerInfo(name: "You", colorIndex: 0), "P2": SpeakerInfo(name: "Alice", colorIndex: 1)]
        m.pausedRanges = [PausedRange(start: 120, end: 150)]
        m.locale = "de-DE"
        m.sections = ["decisions", "open-questions"]
        m.completedSteps = [.audio, .summary]
        m.gaps = [TranscriptGap(start: 30, end: 61)]
        m.summaryFailure = "No Claude API key"
        try await store.create(m)
        #expect(try await store.meeting(id: m.id) == m)
    }

    @Test func segmentsSavedBeforeSpeakersExistedDecodeWithoutOne() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let id = UUID()
        let folder = try await store.createFolder(for: id)
        let line = """
            {"id": "\(UUID().uuidString)", "stream": "system", "text": "Hi", "start": 1, "end": 2, "origin": "live", "echo": false}
            """
        try Data((line + "\n").utf8).write(to: folder.appendingPathComponent("segments.jsonl"))
        let segments = try await store.segments(for: id)
        #expect(segments.count == 1 && segments[0].speaker == nil && segments[0].stream == .system)
    }

    @Test func aSegmentsSpeakerRoundTrips() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let m = meeting("S", at: 1)
        try await store.create(m)
        let s = MeetingSegment(stream: .mixed, text: "x", start: 1, end: 2, speaker: "P3")
        try await store.appendSegment(s, to: m.id)
        #expect(try await store.segments(for: m.id) == [s])
    }

    // MARK: Notes

    @Test func notesAreSavedAndReadBack() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let m = meeting("N", at: 1)
        try await store.create(m)
        #expect(try await store.notes(for: m.id) == nil)
        try await store.saveNotes("- ask about budget", for: m.id)
        #expect(try await store.notes(for: m.id) == "- ask about budget")
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(m.id.uuidString).appendingPathComponent("notes.md").path))
    }

    @Test func emptyNotesAreNoNotes() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let m = meeting("N", at: 1)
        try await store.create(m)
        try await store.saveNotes("x", for: m.id)
        try await store.saveNotes("  \n", for: m.id)
        #expect(try await store.notes(for: m.id) == nil)
    }

    #if os(macOS)
    @Test func notesAreOwnerOnly() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let m = meeting("N", at: 1)
        try await store.create(m)
        try await store.saveNotes("private", for: m.id)
        let folder = await store.folder(for: m.id)
        #expect(try permissions(folder.appendingPathComponent("notes.md")) == 0o600)
    }

    @Test func summariesLiveInAPrivateFolder() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let m = meeting("S", at: 1)
        try await store.create(m)
        try await store.saveSummary("## Summary", backendID: "fm", sections: ["summary"], for: m.id)
        let folder = await store.folder(for: m.id).appendingPathComponent("summaries")
        #expect(try permissions(folder) == 0o700)
        #expect(try permissions(folder.appendingPathComponent("fm.md")) == 0o600)
    }
    #endif

    // MARK: Summaries: one per backend

    @Test func aSummaryIsSavedPerBackendWithTheSectionsItWasWrittenWith() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let m = meeting("S", at: 1)
        try await store.create(m)
        try await store.saveSummary("A", backendID: "mlx/qwen 3", sections: ["summary", "decisions"], for: m.id)
        try await store.saveSummary("B", backendID: "claude", sections: ["brainstorm"], for: m.id)
        let url = await store.summaryURL(for: m.id, backendID: "mlx/qwen 3")
        #expect(url.path.hasSuffix("\(m.id.uuidString)/summaries/mlx-qwen-3.md"))
        #expect(try String(decoding: Data(contentsOf: url), as: UTF8.self) == "A", "the file is the summary as written")

        let all = try await store.summaries(for: m.id)
        #expect(Set(all.map { "\($0.backendID)=\($0.text)" }) == ["mlx-qwen-3=A", "claude=B"])
        #expect(all.first { $0.backendID == "mlx-qwen-3" }?.sections == ["summary", "decisions"])
        #expect(all.first { $0.backendID == "claude" }?.sections == ["brainstorm"])

        // Written again with other sections: still one summary for the backend.
        try await store.saveSummary("A2", backendID: "mlx/qwen 3", sections: ["open-questions"], for: m.id)
        let again = try await store.summaries(for: m.id).filter { $0.backendID == "mlx-qwen-3" }
        #expect(again.map(\.text) == ["A2"])
        #expect(again.first?.sections == ["open-questions"])
    }

    // MARK: Stale summaries

    private func setModified(_ url: URL, secondsAgo: TimeInterval) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -secondsAgo)], ofItemAtPath: url.path)
    }

    @Test func aNotesEditAfterASummaryMarksItStale() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let m = meeting("S", at: 1)
        try await store.create(m)
        try await store.saveNotes("first", for: m.id)
        try await store.saveSummary("S", backendID: "fm", for: m.id)
        try setModified(await store.notesURL(for: m.id), secondsAgo: 100)
        try setModified(await store.summaryURL(for: m.id, backendID: "fm"), secondsAgo: 50)
        #expect(try await store.summaries(for: m.id).first?.isStale == false)

        try await store.saveNotes("first, edited", for: m.id)  // now: after the summary
        #expect(try await store.summaries(for: m.id).first?.isStale == true)

        // Regenerating brings it up to date.
        try await store.saveSummary("S2", backendID: "fm", for: m.id)
        #expect(try await store.summaries(for: m.id).first?.isStale == false)
    }

    @Test func savingTheSameNotesAgainDoesNotMakeASummaryStale() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let m = meeting("S", at: 1)
        try await store.create(m)
        try await store.saveNotes("same", for: m.id)
        try await store.saveSummary("S", backendID: "fm", for: m.id)
        try setModified(await store.notesURL(for: m.id), secondsAgo: 100)
        try setModified(await store.summaryURL(for: m.id, backendID: "fm"), secondsAgo: 50)
        try await store.saveNotes("same", for: m.id)
        #expect(try await store.summaries(for: m.id).first?.isStale == false)
    }

    @Test func clearingTheNotesAfterASummaryMarksItStale() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let m = meeting("S", at: 1)
        try await store.create(m)
        try await store.saveNotes("first", for: m.id)
        try await store.saveSummary("S", backendID: "fm", for: m.id)
        try setModified(await store.notesURL(for: m.id), secondsAgo: 100)
        try setModified(await store.summaryURL(for: m.id, backendID: "fm"), secondsAgo: 50)

        try await store.saveNotes("", for: m.id)  // the user deleted every note: the summary still has them
        #expect(try await store.notes(for: m.id) == nil)
        #expect(try await store.summaries(for: m.id).first?.isStale == true)
    }

    @Test func savingNotesAfterTheMeetingWasDiscardedDoesNotBringItsFolderBack() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let m = meeting("Gone", at: 1)
        try await store.create(m)
        try await store.saveNotes("first", for: m.id)
        try await store.deleteMeeting(id: m.id)

        // The window's 600 ms notes debounce can fire after Discard.
        try await store.saveNotes("typed just before Discard", for: m.id)
        #expect(!FileManager.default.fileExists(atPath: await store.folder(for: m.id).path), "no ghost folder")
        #expect(try await store.meetings().isEmpty)
        #expect(try await store.notes(for: m.id) == nil)
    }

    @Test func clearingNotesThatWereNeverThereLeavesTheSummaryFresh() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let m = meeting("S", at: 1)
        try await store.create(m)
        try await store.saveSummary("S", backendID: "fm", for: m.id)
        try await store.saveNotes("  ", for: m.id)
        #expect(try await store.summaries(for: m.id).first?.isStale == false)
    }

    @Test func aSummaryOfAMeetingWithoutNotesIsNeverStale() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let m = meeting("S", at: 1)
        try await store.create(m)
        try await store.saveSummary("S", backendID: "fm", for: m.id)
        #expect(try await store.summaries(for: m.id).first?.isStale == false)
    }

    // MARK: Discard

    @Test func deletingAMeetingRemovesItsFolderAndWhatIsCachedForIt() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let keep = meeting("Keep", at: 1), drop = meeting("Drop", at: 2)
        try await store.create(keep)
        try await store.create(drop)
        try await store.appendSegment(seg("x", 1), to: drop.id)
        try await store.saveNotes("n", for: drop.id)

        try await store.deleteMeeting(id: drop.id)
        #expect(try await store.meeting(id: drop.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: await store.folder(for: drop.id).path))
        #expect(try await store.meetings().map(\.title) == ["Keep"])
        #expect(try await store.segments(for: drop.id).isEmpty)
        try await store.deleteMeeting(id: drop.id)  // already gone: not an error
    }
}
