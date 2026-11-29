import Foundation
import LegatoComposerDoc
import LegatoVocabulary

/// One finalized Soniox segment heard on the dictation route, in the order it was spoken.
public struct DictationRouteLine: Sendable, Equatable {
    public var sequence: Int
    public var text: String
    public var words: [Word]
    public var recognitionHints: [String]
    /// The segment boundary: `endpoint`, `punctuation`, `gap`, `finalize`, …
    public var reason: String
    /// The same provider update's words after this segment. Finalization and the remaining head must publish together.
    public var remainingTail: String?
    public init(sequence: Int, text: String, words: [Word], reason: String, remainingTail: String? = nil, recognitionHints: [String] = []) {
        self.recognitionHints = recognitionHints
        self.sequence = sequence; self.text = text; self.words = words; self.reason = reason; self.remainingTail = remainingTail
    }
}

/// Receives the typing surface's speech. It never reaches the composer, its Room or its writer.
/// The keyboard session calls `reset` when it closes; a surface switch leaves delivered lines alone.
@MainActor public protocol DictationRouteSink: AnyObject {
    func receive(_ line: DictationRouteLine) async
    /// A take begins (the mic key opened the route): the speech from now on is a take of its own, never part of the
    /// previous take. Every take that began is ended by `finishTake` (stop or abandon), unless the session resets.
    func beginTake()
    func reset() async
    /// The dictation surface is about to be used: warm whatever cleaning needs (connection, prompt cache).
    func warm() async
    /// The route heard speech (a new live tail): a pause timer restarts here.
    func speechActivity()
    /// The route's live tail changed (the words Soniox has not finalized, empty when none).
    func tailChanged(_ text: String)
    /// The take ended (stop): whatever was buffered is cleaned and written now.
    func finishTake() async
    /// The mic key's Stop while the keyboard stays: like `finishTake`, except a sink may keep the take's words pending for
    /// the next start (iPhone staged takes, #313; `DictationSendSetting.pauseSends`). Defaults to `finishTake`.
    func pauseTake() async
    /// The keyboard hid mid-take: the take survives the hide where the sink can keep it for the keyboard's return (iPhone staged
    /// takes, #343). Defaults to `pauseTake`.
    func suspendTake() async
    /// The stream reached a boundary of its own (`finalize`: a requested cut is through; `finished`: the stream ended).
    /// Every segment spoken before it has been received.
    func boundary(_ reason: String)
    /// Diagnostics: the recognizer reported a pause (`endpoint`, or a `gap` between words), whether the activity gate admitted
    /// it as a `boundary` and how long the audio had been quiet when it came. Defaults to nothing.
    func pauseHeard(_ reason: String, admitted: Bool, quietSeconds: Double)
    /// Recent written takes, newest last, sent to Soniox as background text when a take starts.
    var backgroundText: String { get }
    /// Context available before any recognition from the new take.
    func vocabularyTopicContext(since: Date) -> VocabularyTopicContext
}
public extension DictationRouteSink {
    func warm() async {}
    func beginTake() {}
    var backgroundText: String { "" }
    func vocabularyTopicContext(since: Date) -> VocabularyTopicContext { .init() }
    func speechActivity() {}
    func tailChanged(_ text: String) {}
    func finishTake() async {}
    func pauseTake() async { await finishTake() }
    func suspendTake() async { await pauseTake() }
    func boundary(_ reason: String) {}
    func pauseHeard(_ reason: String, admitted: Bool, quietSeconds: Double) {}
}

/// Counts finalized lines and does nothing else (the default for sessions without a keyboard link).
@MainActor public final class DiscardingDictationSink: DictationRouteSink {
    public private(set) var received = 0
    public init() {}
    public func receive(_ line: DictationRouteLine) async { received += 1 }
    public func reset() async {}
}
