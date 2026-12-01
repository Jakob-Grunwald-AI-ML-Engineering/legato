import Foundation

/// The contract between the app and the keyboard extension: the App Group, the keys, the Darwin
/// notification names and the timing constants. Every JSON value lives under a `link.*` key; every
/// Darwin note carries no payload (readers always re-read the key).
public enum LinkChannel {
    public static let appGroupID = RuntimeIdentity.current.appGroupID

    /// App Group `UserDefaults` keys.
    public enum Key {
        public static let dictationStatus = "link.dictation.status"
        public static let dictationControlPrefix = "link.dictation.control."
        /// app -> keyboard: `HostState`.
        public static let host = "link.host"
        /// keyboard -> app: `KeyboardRequest`.
        public static let request = "link.request"
        public static let previewHoldStart = "link.previewHoldStart"
        public static let previewHoldEnd = "link.previewHoldEnd"
        /// app -> keyboard: `KeyboardAck`.
        public static let ack = "link.ack"
        /// keyboard -> app: `KeyboardPresence`.
        public static let presence = "link.presence"
        /// Retired payload keys, cleared on host startup for privacy.
        public static let applied = "link.applied"
        /// keyboard -> app: `RefineRequest` (the app acks it on `ack`, and removes it once read).
        public static let refine = "link.refine"
        /// app -> keyboard: `RefineReply` (the keyboard removes it once read).
        public static let refined = "link.refined"
        /// keyboard -> app: one `ChoiceRecord` per key, `link.choice.<uuid>` (the app removes each once read).
        public static let choicePrefix = "link.choice."
        /// app -> keyboard: `LiveDictationSnapshot` (the live send mode's run target).
        public static let dictationLive = "link.dictation.live"
        /// keyboard -> app: `LiveDictationAck`.
        public static let dictationLiveAck = "link.dictation.live.ack"
        /// keyboard -> app: `[LiveDictationNote]`, internal builds' diagnostics (no note follows; the app polls).
        public static let dictationLiveNotes = "link.dictation.live.notes"
    }

    /// Darwin notification names, one per key.
    public enum Note {
        public static let dictationStatus = "\(RuntimeIdentity.current.notificationNamespace).link.dictation.status"
        public static let host = "\(RuntimeIdentity.current.notificationNamespace).link.host"
        public static let request = "\(RuntimeIdentity.current.notificationNamespace).link.request"
        public static let ack = "\(RuntimeIdentity.current.notificationNamespace).link.ack"
        public static let presence = "\(RuntimeIdentity.current.notificationNamespace).link.presence"
        public static let choice = "\(RuntimeIdentity.current.notificationNamespace).link.choice"
        public static let dictationLive = "\(RuntimeIdentity.current.notificationNamespace).link.dictation.live"
    }

    /// The host refreshes `beatAt` this often, only while a run or a lease exists.
    public static let beatInterval: TimeInterval = 1
    /// A beat older than this means the app is not alive for the keyboard.
    public static let beatFreshness: TimeInterval = 2.5
    /// The keyboard refreshes its presence this often while visible.
    public static let presenceInterval: TimeInterval = 1
    /// A presence older than this means the keyboard is not on screen.
    public static let presenceFreshness: TimeInterval = 2
    /// No ack within this long: the keyboard falls back to opening the app.
    public static let ackTimeout: TimeInterval = 0.6
    /// The host publishes state changes at most this often (phase changes go out immediately).
    public static let minPublishInterval: TimeInterval = 0.1
    /// A request older than this is ignored (a leftover in the inbox).
    public static let requestMaxAge: TimeInterval = 10
    /// A choice record older than this is dropped unread (the app was away for a week).
    public static let choiceMaxAge: TimeInterval = 7 * 24 * 3600
}
