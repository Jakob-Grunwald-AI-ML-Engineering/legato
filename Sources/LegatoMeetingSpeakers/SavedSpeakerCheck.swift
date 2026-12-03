import Foundation
import LegatoMeetings

/// A speaker check as saved: the transcript and people it was applied to, and the result now in the store.
public struct SavedSpeakerCheck: Sendable {
    /// The meeting as saved, with the new people and the `speakers` step done.
    public var meeting: Meeting
    /// The latest segments the check was applied to (word times filled from the log), and the people before it.
    public var segments: [MeetingSegment]
    public var directory: SpeakerDirectory
    public var result: SpeakerReassignment.Result
}

public extension SpeakerAnalysis {
    /// Applies the check to the meeting's latest segments and people (a rename or merge made while the analysis ran is
    /// kept by the apply rules) and saves both, marking the `speakers` step done. The after-stop chain and
    /// `legato meetings speakers --rerun` both save through this. Returns nil when the meeting no longer exists.
    func save(to store: MeetingStore, id: UUID) async throws -> SavedSpeakerCheck? {
        guard let current = try await store.meeting(id: id) else { return nil }
        let folder = await store.folder(for: id)
        let latest = try await store.segments(for: id)
        let directory = SpeakerDirectory(meeting: current)
        let (segments, result) = await Task.detached(priority: .utility) {
            var latest = latest
            RoomLogWords.fill(&latest, folder: folder)
            return (latest, apply(to: latest, directory: directory))
        }.value
        try await store.replaceSegments(result.segments, for: id)
        let saved = result.directory
        let notes = result.nameNotes
        guard let meeting = try await store.update(id: id, { m in
            saved.save(into: &m)
            m.nameNotes = notes
            m.completedSteps.insert(.speakers)
        }) else { return nil }
        return SavedSpeakerCheck(meeting: meeting, segments: segments, directory: directory, result: result)
    }
}
