import Foundation

/// The material received by the Mac. Audio, notes and diagnostic logs stay on the recording device.
public enum MeetingHandoff {
    public struct Live: Codable, Sendable {
        public let meeting: Meeting
        /// A replacement transcript on reconnect or when finalized segments changed. Nil carries only live state.
        public let segments: [MeetingSegment]?
        public let interim: String

        public init(_ snapshot: MeetingSnapshot, includeSegments: Bool) {
            meeting = snapshot.meeting
            segments = includeSegments ? snapshot.segments : nil
            interim = snapshot.volatile[.mixed] ?? ""
        }
    }

    public struct Finalized: Codable, Sendable {
        public let meeting: Meeting
        public let segments: [MeetingSegment]
        public let summaries: [MeetingStore.Summary]
    }

    public enum Message: Codable, Sendable {
        case live(Live)
        case finalized(Finalized)
        case stopped(UUID)
        case received(UUID)
    }
}
