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

    /// What the iPhone owes the Macs it streams to. One shared queue; each link remembers what it sent, so a Mac that
    /// connects late gets the newest state rather than a replay. A meeting stays unreceived until any Mac acknowledges
    /// it; iCloud covers the others.
    public struct Outbox: Sendable {
        public enum Item: Sendable {
            case stopped(UUID)
            case finalized(Finalized)
            case live(MeetingSnapshot, includeSegments: Bool)

            public var message: Message {
                switch self {
                case .stopped(let id): .stopped(id)
                case .finalized(let handoff): .finalized(handoff)
                case .live(let snapshot, let includeSegments): .live(Live(snapshot, includeSegments: includeSegments))
                }
            }
        }

        private struct Progress: Sendable {
            var snapshot: MeetingSnapshot?
            var stops: Set<UUID> = []
            var finals: Set<UUID> = []
        }

        public private(set) var unreceived: Set<UUID>
        private var snapshot: MeetingSnapshot?
        private var stops: [UUID] = []
        private var finished: [UUID: Finalized] = [:]
        private var links: [String: Progress] = [:]

        public init(unreceived: Set<UUID> = []) {
            self.unreceived = unreceived
        }

        /// Returns whether `id` was new.
        public mutating func track(_ id: UUID) -> Bool {
            unreceived.insert(id).inserted
        }

        public mutating func publish(_ snapshot: MeetingSnapshot) {
            self.snapshot = snapshot
        }

        public mutating func stop(_ id: UUID) {
            if snapshot?.meeting.id == id { snapshot = nil }
            guard unreceived.contains(id), !stops.contains(id) else { return }
            stops.append(id)
        }

        /// Returns whether the meeting is still owed to a Mac.
        @discardableResult
        public mutating func publish(_ handoff: Finalized) -> Bool {
            guard unreceived.contains(handoff.meeting.id) else { return false }
            finished[handoff.meeting.id] = handoff
            return true
        }

        /// A Mac stored the meeting. Returns whether it was still unreceived.
        public mutating func acknowledge(_ id: UUID) -> Bool {
            guard unreceived.remove(id) != nil else { return false }
            finished[id] = nil
            stops.removeAll { $0 == id }
            for key in links.keys {
                links[key]?.stops.remove(id)
                links[key]?.finals.remove(id)
            }
            return true
        }

        /// A link opened (again). The live transcript and owed meetings go again; delivered stops do not.
        public mutating func connect(_ link: String) {
            var progress = links[link] ?? Progress()
            progress.snapshot = nil
            progress.finals = []
            links[link] = progress
        }

        public mutating func forget(_ link: String) {
            links[link] = nil
        }

        /// The next message for `link`: stops first, then finished meetings, then the live transcript.
        public func next(for link: String) -> Item? {
            guard let progress = links[link] else { return nil }
            if let id = stops.first(where: { !progress.stops.contains($0) }) { return .stopped(id) }
            if let id = finished.keys.sorted(by: { $0.uuidString < $1.uuidString }).first(where: { !progress.finals.contains($0) }),
               let handoff = finished[id] {
                return .finalized(handoff)
            }
            if let snapshot, snapshot != progress.snapshot {
                let sent = progress.snapshot
                return .live(snapshot, includeSegments: sent?.meeting.id != snapshot.meeting.id || sent?.segments != snapshot.segments)
            }
            return nil
        }

        /// `item` was written to `link`.
        public mutating func sent(_ item: Item, on link: String) {
            guard links[link] != nil else { return }
            switch item {
            case .stopped(let id) where unreceived.contains(id): links[link]?.stops.insert(id)
            case .finalized(let handoff) where unreceived.contains(handoff.meeting.id): links[link]?.finals.insert(handoff.meeting.id)
            case .live(let snapshot, _): links[link]?.snapshot = snapshot
            default: break
            }
        }
    }
}
