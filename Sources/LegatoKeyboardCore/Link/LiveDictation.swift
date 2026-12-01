import Foundation

/// One piece of a live run's target text, in speaking order. A finished segment (`final`) holds the raw words,
/// or its cleanup unit's cleaned text once cleanup landed (`cleaned`); the one non-final segment is the speaking head.
public struct LiveSegment: Codable, Equatable, Sendable {
    /// Counts from 0 within the run; the head carries the id its sentence gets once it is final.
    public var id: Int
    public var text: String
    public var cleaned: Bool
    public var final: Bool
    /// Set on the segments of a cleaned unit of several segments: the id of the unit's first segment. That one holds
    /// the unit's cleaned text, the others are empty.
    public var unit: Int?
    /// The segment's raw words, on the segments of a cleaned unit of several segments: the keyboard falls back to them
    /// for a unit it can no longer edit whole (part of it is frozen).
    public var raw: String?
    /// Staged takes only (`LiveDictationSnapshot.staged`): the segment is a cleanup unit and its text is final, cleaned or
    /// (cleanup failed or ran out of time) the raw words. A segment that is not ready shows its raw words in the preview.
    public var ready: Bool?
    /// Staged takes only: the unit is closed, sent for cleanup. The open unit (still collecting words) is not; only a closed
    /// unit that is not ready is "thinking". Nil (older snapshots) counts as closed.
    public var closed: Bool?
    /// Staged takes only: the person swiped the unit away from the preview and its undo window is open (`RequestCommand.discard`).
    /// The unit is closed and not ready, its text kept for the undo; the keyboard hides it and waits. When the window ends it
    /// becomes empty text and ready (nothing to type). Nil: not discarded.
    public var discarded: Bool?
    /// Cleanup of this unit returns to the keyboard preview. Only an explicit swipe may insert it.
    public var editPreview: Bool?
    /// What the person saw before a rolling draft was composed again.
    public var previewSource: String?
    /// The tap request or spoken-instruction hold that composed this unit, for matching preview diagnostics.
    public var previewOperationID: UUID?
    /// A swipe explicitly released this composed unit for insertion.
    public var previewReleased: Bool?
    /// Staged takes, chunk mode: the characters of `text` being cleaned now (a pass over the open unit in flight, or what a tap
    /// or the stop still cleans of a closed one). The preview shimmers only these: on the open unit, and on a closed unit that
    /// is not ready instead of all of it (empty: none). Nil: the open unit is still, a closed unit that is not ready waits whole.
    public var cleaning: Range<Int>?
    /// Progress rendered only in the keyboard preview. The accepted text above continues to own delivery and history.
    public struct CleanupPreview: Codable, Equatable, Sendable {
        public let text: String
        public let waiting: Range<Int>
    }
    public var cleanupPreview: CleanupPreview?

    public init(id: Int, text: String, cleaned: Bool = false, final: Bool, unit: Int? = nil, raw: String? = nil, ready: Bool? = nil,
                closed: Bool? = nil, discarded: Bool? = nil, editPreview: Bool? = nil,
                previewSource: String? = nil, previewReleased: Bool? = nil, previewOperationID: UUID? = nil, cleaning: Range<Int>? = nil) {
        self.id = id; self.text = text; self.cleaned = cleaned; self.final = final; self.unit = unit; self.raw = raw; self.ready = ready
        self.closed = closed; self.discarded = discarded; self.editPreview = editPreview
        self.previewSource = previewSource; self.previewReleased = previewReleased; self.previewOperationID = previewOperationID
        self.cleaning = cleaning
    }

    var previewOriginal: String { previewSource ?? raw ?? text }

    /// Pieces of a take's text joined as a reader expects: trimmed, a space between them, none before closing
    /// punctuation or a line break and none after an opening mark ("from" and ", like" join as "from, like").
    public static func joined(_ pieces: some Sequence<String>) -> String {
        var text = ""
        for piece in pieces {
            let piece = piece.trimmingCharacters(in: .whitespaces)
            guard let first = piece.first else { continue }
            if spaced(text.last, first) { text += " " }
            text += piece
        }
        return text
    }

    /// Whether a space goes between text ending in `last` and a piece starting with `first`: `FieldInsertion` owns the rule
    /// (the join between segments here and the join with the field's text are one fact).
    public static func spaced(_ last: Character?, _ first: Character) -> Bool {
        !FieldInsertion.separator(before: String(first), after: last).isEmpty
    }
}

/// app -> keyboard (`link.dictation.live`): where a live run's text should stand now. The whole target is
/// republished on every change (`version` counts up within `runID`); the keyboard diffs it against the field it
/// typed and owns all edits, so only the words that differ are touched.
public struct LiveDictationSnapshot: Codable, Equatable, Sendable {
    /// Buffered transports use a sequence-based run ID. The history UUID identifies their speech across retries.
    public var evidenceID: String?
    public var runID: String
    public var version: Int
    /// Assembled once by the producer; adapters never reconstruct punctuation or spacing.
    public var text: String
    public var segments: [LiveSegment]
    /// The take ended: every word is final. Cleanup may still land later (a higher `version`).
    public var complete: Bool
    /// The take was stopped (by any route: mic key, Action Button, bridge) and is ending: its final words and cleanup
    /// are still to come (`complete`). The keyboard holds the user's keys until then (bounded). Nil from older apps.
    public var stopped: Bool?
    /// Original ASR words, independent of cleanup's segment grouping; retained for correction evidence.
    public var rawText: String?
    /// A cleanup pass asks for the field's text with this id (`FieldShadow`): the keyboard answers from its shadow once
    /// this version's words are typed, without a field read. Nil: no pass asked.
    public var shadowAsk: String?
    /// iPhone staged delivery (#312): the segments are the run's cleanup units in speaking order (`LiveSegment.ready` marks the
    /// ones whose text is final) and the speaking head. The keyboard shows them in its preview and types each ready unit into
    /// the field once, in order; it never edits typed text. Nil: the snapshot is the whole text the keyboard types and edits.
    public var staged: Bool?
    /// A manual staged take (#313) whose mic key was pressed to pause: nothing is listening, the words wait in the preview and
    /// a send or the next start goes on with this run. Nil: not paused.
    public var paused: Bool?
    public init(runID: String, version: Int, segments: [LiveSegment], complete: Bool = false, stopped: Bool? = nil, rawText: String? = nil,
                shadowAsk: String? = nil, staged: Bool? = nil, paused: Bool? = nil) {
        self.runID = runID; self.version = version; self.segments = segments; self.complete = complete; self.stopped = stopped
        self.rawText = rawText ?? LiveSegment.joined(segments.map { $0.raw ?? $0.text }); self.text = LiveSegment.joined(segments.map(\.text))
        self.shadowAsk = shadowAsk; self.staged = staged; self.paused = paused
    }
    private enum CodingKeys: String, CodingKey { case runID, evidenceID, version, text, segments, complete, stopped, rawText, shadowAsk, staged, paused }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        runID = try values.decode(String.self, forKey: .runID)
        evidenceID = try values.decodeIfPresent(String.self, forKey: .evidenceID)
        version = try values.decode(Int.self, forKey: .version)
        segments = try values.decode([LiveSegment].self, forKey: .segments)
        text = try values.decodeIfPresent(String.self, forKey: .text) ?? LiveSegment.joined(segments.map(\.text))
        complete = try values.decode(Bool.self, forKey: .complete)
        stopped = try values.decodeIfPresent(Bool.self, forKey: .stopped)
        rawText = try values.decodeIfPresent(String.self, forKey: .rawText)
        shadowAsk = try values.decodeIfPresent(String.self, forKey: .shadowAsk)
        staged = try values.decodeIfPresent(Bool.self, forKey: .staged)
        paused = try values.decodeIfPresent(Bool.self, forKey: .paused)
    }
}

extension LiveDictationSnapshot {
    /// The take is still being spoken into: not stopped, complete or paused.
    public var isCapturing: Bool { !complete && stopped != true && paused != true }

    /// A staged run paused with words waiting (a manual Stop, #313, or the keyboard's hide, #343): the app holds it for the keyboard,
    /// and any keyboard that appears shows it in its preview, a fresh controller or process included. The app ends the run
    /// (`complete`) once it stops holding it (`KeyboardSession.keyboardHoldLimit`), so while the app runs a paused publication is
    /// never a stale one. Its words are the app's: a hidden keyboard owes nothing for it (`KeyboardRecyclePolicy`).
    /// An app that stopped running leaves it behind: the keyboard checks `isAbandoned`, and a new app process clears it (`HostLink`).
    public var isHeldForKeyboard: Bool { staged == true && paused == true && !complete }

    /// An open run whose app is not beating (`HostState.isLive`): its process is gone (iOS ends it when Full Access changes, or under
    /// memory pressure) or cannot act. Nothing will speak into, send or end the run, and its words are in History (checkpointed as
    /// they came): a keyboard neither shows nor follows it, one already on screen when the app ended included (it checks on each
    /// poll). A complete run needs no app; it is never abandoned.
    public func isAbandoned(host: HostState?, now: Date) -> Bool {
        !complete && !(host?.isLive(now: now) ?? false)
    }

    /// The keyboard leaves the run published when it appears (`seen`) alone unless it is the keyboard's own staged take, kept
    /// across the hide, or a run the app holds for the keyboard (`isHeldForKeyboard`, #343): any other belongs to an earlier
    /// appearance. A later
    /// version of the same run that is still being spoken shows the app kept the take going across the appearance (it never saw
    /// the keyboard go, or the keyboard's view was recreated mid-take): the person is speaking into it now, so the keyboard follows it.
    public func continues(_ seen: LiveDictationSnapshot) -> Bool {
        runID == seen.runID && version > seen.version && isCapturing
    }

    /// A run the keyboard on screen left alone when it appeared (`seen`) that it follows after all: one that `continues`, or a later
    /// version the app holds for the keyboard (`isHeldForKeyboard`). On a direct switch between apps the next app's keyboard appears
    /// before the last one hides, while the run is still being spoken into; the app holds it only once no keyboard session is open,
    /// which is that hand-over, and the keyboard on screen shows it as one appearing then would. A run that ended, or that was
    /// stopped and is ending, stays left alone.
    public func isFollowed(after seen: LiveDictationSnapshot) -> Bool {
        continues(seen) || (runID == seen.runID && version > seen.version && isHeldForKeyboard)
    }
}

/// keyboard -> app (`link.dictation.live.notes`, internal builds): why the keyboard does not show or follow a run, and when its
/// preview first shows words. Reasons and versions only, never text. The last `LiveDictationLink.noteLimit` stay; the app logs each once.
public struct LiveDictationNote: Codable, Equatable, Sendable {
    public var id: String
    public var runID: String
    public var event: String
    public var detail: String?
    public var version: Int?
    public var at: Date
    public init(id: String = UUID().uuidString, runID: String, event: String, detail: String? = nil, version: Int? = nil, at: Date = Date()) {
        self.id = id; self.runID = runID; self.event = event; self.detail = detail; self.version = version; self.at = at
    }
}

/// The field as a cleanup pass sees it (`LiveDictationSnapshot.shadowAsk`): the Mac's field editor answers the ask with it.
/// The iPhone keyboard no longer answers (staged delivery, #312).
public struct FieldShadow: Codable, Sendable, Equatable {
    public var id: String
    public var runID: String
    /// The text before the user's caret and after it.
    public var above: String
    public var below: String
    /// Where the run's text starts and ends in `above + below` (characters), when the shadow knows. A pass edits only
    /// that text: the user's text after it is never sent as part of the passage (#299 device run 4).
    public var takeStart: Int?
    public var takeEnd: Int?
    public var documentID: String?
    public var draftID: String?
    /// Why no text was given (an unverified selection, another field); nil when it was.
    public var refused: String?
    /// When the keyboard sent it.
    public var at: Date
    public init(id: String, runID: String, above: String = "", below: String = "", takeStart: Int? = nil, takeEnd: Int? = nil,
                documentID: String? = nil, draftID: String? = nil, refused: String? = nil, at: Date = Date()) {
        self.id = id; self.runID = runID; self.above = above; self.below = below; self.takeStart = takeStart; self.takeEnd = takeEnd
        self.documentID = documentID; self.draftID = draftID; self.refused = refused; self.at = at
    }
}

/// What the keyboard did so far in a run: counts and characters only, never text.
public struct LiveDictationStats: Codable, Equatable, Sendable {
    /// Edit ops sent to the field (one at a time through the edit queue).
    public var applies = 0
    /// Edits that changed text already in the field (each a diff of one or more ops).
    public var rewrites = 0
    /// Times the queue waited for the field to confirm an op, and waits that ran out (each froze the run).
    public var waits = 0
    public var confirmTimeouts = 0
    /// Snapshots dropped undiffed because a newer one arrived while the queue was busy.
    public var coalesced = 0
    public var insertedChars = 0
    public var deletedChars = 0
    public var freezes = 0
    /// The last freeze, by cause (`keystroke`, `cursor`, `selection`, `drift`, `field`).
    public var lastFreeze: String?
    public var drifts = 0
    /// How the last drift looked (lengths and character kinds, no text).
    public var lastDrift: String?
    /// What the last region was anchored to when it began typing (lengths and kinds, no text).
    public var lastStart: String?
    public init() {}
}

/// keyboard -> app (`link.dictation.live.ack`): the run's `version` the field fully shows (or `nil` while only
/// stats changed). Cleanup may wait for an explicitly delivered complete version before reading its field.
public struct LiveDictationAck: Codable, Equatable, Sendable {
    public var runID: String
    public var version: Int?
    /// The applied version was the complete take.
    public var complete: Bool
    /// True only when this version landed; false is a terminal receipt for a blocked or dropped run.
    /// Nil is a legacy/statistics receipt and supplies no delivery evidence.
    public var delivered: Bool?
    public var stats: LiveDictationStats
    /// Segment ids where a new piece of the run starts in the field: the user typed or moved the caret between it and
    /// the words before (a list item per line). Cleanup takes the pieces apart (`LiveDictationRun.split`).
    public var pieces: [Int]?
    /// Staged takes: the id of the last segment the keyboard typed into the field (segments go in order, so every earlier one
    /// is in). Nil: none yet, or not a staged take.
    public var deliveredThrough: Int?
    /// Staged takes: the keyboard no longer follows this run (it went to another field, the draft was cleared mid-take): nothing more
    /// of it is typed or shown. A manual take that is paused never resumes such a run; its next start is a new one (#313).
    public var ended: Bool?
    public init(runID: String, version: Int?, complete: Bool = false, stats: LiveDictationStats, pieces: [Int]? = nil, delivered: Bool? = nil,
                deliveredThrough: Int? = nil, ended: Bool? = nil) {
        self.runID = runID; self.version = version; self.complete = complete; self.stats = stats; self.pieces = pieces; self.delivered = delivered
        self.deliveredThrough = deliveredThrough; self.ended = ended
    }
}

public struct LiveDictationLink: Sendable {
    public let store: LinkStore
    public init(store: LinkStore) { self.store = store }
    public func publish(_ value: LiveDictationSnapshot) { store.write(value, forKey: LinkChannel.Key.dictationLive) }
    public func clear() { store.remove(forKey: LinkChannel.Key.dictationLive) }
    public func read() -> LiveDictationSnapshot? { store.read(LiveDictationSnapshot.self, forKey: LinkChannel.Key.dictationLive) }
    public func acknowledge(_ ack: LiveDictationAck) { store.write(ack, forKey: LinkChannel.Key.dictationLiveAck) }
    public func acknowledged() -> LiveDictationAck? { store.read(LiveDictationAck.self, forKey: LinkChannel.Key.dictationLiveAck) }

    /// How many keyboard notes the link keeps (the app reads them every 100 ms while it runs).
    public static let noteLimit = 16
    public func note(_ value: LiveDictationNote) {
        store.write(Array((notes() + [value]).suffix(Self.noteLimit)), forKey: LinkChannel.Key.dictationLiveNotes)
    }
    public func notes() -> [LiveDictationNote] { store.read([LiveDictationNote].self, forKey: LinkChannel.Key.dictationLiveNotes) ?? [] }
}

/// The app's model of one live run: the finished segments and the speaking head, as the target the keyboard
/// should show. Every change that alters the target bumps `version`.
///
/// Cleanup works on *units*, not on single segments: the endpointer cuts at every speaking pause ("Um.", "so, uh,
/// the plan"), so consecutive segments are grouped until the unit ends a sentence (`.`, `?`, `!`, `…`) with at least
/// `minUnitWords` words, ends in a line break, or reaches `maxUnitWords`. `flush()` closes the open unit at the
/// take's end. A closed unit is cleaned whole; an empty cleaned text drops its words.
///
/// Cleaned units are held back while the take runs: the target is the raw finals and the head, so the field only
/// changes at its live end. `finish()` puts every cleaned unit in at once (one diff); a cleanup that lands after the
/// end goes in when it lands.
///
/// A sentence the segmenter cut short (a forced split at 25 words or 8 s) is not finished: its words stay in the
/// speaking head until the segment that really ends it arrives.
///
/// A *staged* run (iPhone, #312) publishes its units instead: each unit is a segment that is `ready` once its cleanup
/// landed (or failed: the raw words stand), at once and not at the end. The keyboard shows the units that are not typed yet
/// in its preview and types each ready one into the field once, in order. An admitted pause or the stop closes the open unit
/// early (`flush()`); `finish()` makes every unit ready. A *manual* staged run (#313) never closes a unit by itself: the open
/// unit grows across sentences, pauses and any length, and only `flush()` (the user's send, the stop) closes it.
public struct LiveDictationRun: Sendable, Equatable {
    /// A unit ends a sentence only with this many words; shorter ones ("Um.", "Yeah.", "I think.") join the next.
    public static let minUnitWords = 6
    /// A unit closes at this many words even without a sentence end.
    public static let maxUnitWords = 40

    public let runID: String
    public private(set) var version = 0
    public private(set) var complete = false
    private var finals: [LiveSegment] = []
    /// Cleanup units as ranges of `finals`; the last is open while `openUnit`.
    private var units: [Range<Int>] = []
    private var openUnit = false
    /// Cleaned text by unit index, shown from `finish()` on.
    private var cleaned: [Int: String] = [:]
    /// The whole take cleaned in one call (`setWhole`): it replaces the finals before `end` and their units.
    private var whole: Whole?
    private struct Whole: Sendable, Equatable { var end: Int; var text: String }
    private var keys: [Int: Int] = [:]
    private var head = ""
    /// Cut-short parts of the sentence being spoken, with the keys of their segments.
    private var open: [String] = []
    private var openKeys: [Int] = []
    /// Finals (by index, which is the segment id) where the keyboard started a new piece (`split`).
    public private(set) var pieceStarts: Set<Int> = []
    /// Units a split closed, still to be cleaned (`drainSplitUnits`).
    private var splitClosed: [SplitUnit] = []
    private struct SplitUnit: Sendable, Equatable { var key: Int; var text: String }
    /// The user split the run into pieces: no whole-take pass joins them again.
    public var isSplit: Bool { !pieceStarts.isEmpty }

    /// Units are published as they are cleaned (see the type's note).
    public let staged: Bool
    /// Units (by index) whose text is final in a staged run: cleaned, or cleanup failed and the raw words stand.
    private var ready: Set<Int> = []
    /// Closed units (by index) the person discarded and whose undo window is open: kept as raw text, never cleaned or ready.
    private var discarded: Set<Int> = []
    /// Final segment IDs stay stable when a preview is split or regrouped.
    private var discardedFinals: Set<Int> = []
    public var retainedSpeech: String {
        LiveSegment.joined(finals.filter { !discardedFinals.contains($0.id) }.map(\.text))
    }
    /// First segment ids, which stay stable if a unit elsewhere in the run splits.
    private struct PreviewComposition: Sendable, Equatable {
        let source: String?
        let operationID: UUID?
    }
    private var previewCompositions: [Int: PreviewComposition] = [:]
    private var releasedPreviews: Set<Int> = []
    public var hasDiscarded: Bool { !discarded.isEmpty }

    /// Only `flush()` closes a unit: `addFinal` never does (not at a sentence end, not at `maxUnitWords`). Fixed for the run.
    public let manual: Bool
    /// Chunk mode (`DictationSendSetting.LiveSend.sentence`, staged runs): `addFinal` never closes a unit either; the pipeline's
    /// passes show the open unit's cleaned text ahead (`setOpenPreview`), and only `flush()` closes it, as in a manual run.
    public let chunked: Bool

    public init(runID: String = UUID().uuidString, staged: Bool = false, manual: Bool = false, chunked: Bool = false) {
        self.runID = runID; self.staged = staged; self.manual = manual; self.chunked = chunked && !manual
    }

    /// The cleanup pass waiting for the field's text (`LiveDictationSnapshot.shadowAsk`).
    public private(set) var shadowAsk: String?
    /// A cleanup pass asks for the field's text as the keyboard's shadow has it, with the next version.
    public mutating func askShadow(_ id: String) {
        shadowAsk = id
        version += 1
    }

    public var snapshot: LiveDictationSnapshot {
        if staged { return stagedSnapshot }
        var segments = finals
        if complete {
            if let whole {
                for i in 0..<whole.end {
                    segments[i].raw = finals[i].text
                    segments[i].text = i == 0 ? whole.text : ""
                    segments[i].cleaned = true; segments[i].unit = 0
                }
                if whole.end == 1 { segments[0].raw = nil; segments[0].unit = nil }
            }
            for (index, text) in cleaned where units[index].lowerBound >= (whole?.end ?? 0) {
                let range = units[index]
                if range.count == 1 {
                    segments[range.lowerBound].text = text; segments[range.lowerBound].cleaned = true
                    continue
                }
                for i in range {
                    segments[i].raw = finals[i].text
                    segments[i].text = i == range.lowerBound ? text : ""
                    segments[i].cleaned = true; segments[i].unit = range.lowerBound
                }
            }
        }
        let speaking = LiveSegment.joined(open + [head])
        if !speaking.isEmpty { segments.append(.init(id: finals.count, text: speaking, final: false)) }
        return .init(runID: runID, version: version, segments: segments, complete: complete, stopped: stopped && !complete ? true : nil,
                     rawText: complete ? LiveSegment.joined(finals.map(\.text)) : nil, shadowAsk: shadowAsk)
    }
    /// The units in speaking order (the open one too, not ready), then the speaking head.
    private var stagedSnapshot: LiveDictationSnapshot {
        var segments = units.indices.map { index in
            let id = units[index].lowerBound
            let preview = previewCompositions[id]
            let editing = preview != nil
            return LiveSegment(id: id, text: discarded.contains(index) ? rawText(index) : shownText(index), cleaned: cleaned[index] != nil,
                               final: true, raw: editing ? rawText(index) : nil, ready: ready.contains(index),
                               closed: !(openUnit && index == units.count - 1), discarded: discarded.contains(index) ? true : nil,
                               editPreview: editing ? true : nil, previewSource: preview?.source,
                               previewReleased: releasedPreviews.contains(id) ? true : nil, previewOperationID: preview?.operationID)
        }
        if let shown = openShownText, let last = segments.indices.last { segments[last].text = shown }
        if !cleaning.isEmpty {
            var start = 0
            for index in units.indices {
                let raw = rawText(index)
                defer { start += Self.wordCount(raw) }
                guard let mark = cleaning[start], !ready.contains(index), !discarded.contains(index) else { continue }
                if segments[index].closed == true, let shown = mark.shown { segments[index].text = shown }
                segments[index].cleaning = Self.characters(of: segments[index].text, skip: mark.skip,
                                                           tail: start + Self.wordCount(raw) - mark.end)
            }
        }
        for index in units.indices where !ready.contains(index) && !discarded.contains(index) {
            let isOpen = openUnit && index == units.count - 1
            segments[index].cleanupPreview = isOpen
                ? openCleanupPreview?.render(over: rawText(index))
                : closedCleanupPreviews[units[index]]
        }
        let speaking = LiveSegment.joined(open + [head])
        if !speaking.isEmpty { segments.append(.init(id: finals.count, text: speaking, final: false)) }
        return .init(runID: runID, version: version, segments: segments, complete: complete, stopped: stopped && !complete ? true : nil,
                     rawText: complete ? LiveSegment.joined(finals.map(\.text)) : nil, staged: true, paused: paused && !complete ? true : nil)
    }
    public var isEmpty: Bool { finals.isEmpty && head.isEmpty && open.isEmpty }
    public var finalCount: Int { finals.count }
    /// Words are still being spoken (a head or cut-short parts): their final segment is still to come.
    public var isSpeaking: Bool { !head.isEmpty || !open.isEmpty }
    public var unitCount: Int { units.count }

    /// A segment in speaking order; `key` names it. Its words leave the head. `closes` false: the segmenter cut the
    /// sentence short, so the words wait with the head. Returns the unit's text when this segment closes its unit (the
    /// text to clean, under this `key`), else nil. After `finish()` (a late segment) every segment closes its unit.
    @discardableResult
    public mutating func addFinal(key: Int, text: String, closes: Bool = true, holdsForPreview: Bool = false) -> String? {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, keys[key] == nil, !openKeys.contains(key) else { return nil }
        head = ""
        guard closes else {
            open.append(text); openKeys.append(key)
            version += 1
            return nil
        }
        let sentence = LiveSegment.joined(open + [text])
        // A new piece starts here: the open unit ends before it.
        if pieceStarts.contains(finals.count) { closeOpenUnit(before: finals.count) }
        for k in openKeys + [key] { keys[k] = finals.count }
        finals.append(.init(id: finals.count, text: sentence, final: true))
        open = []; openKeys = []
        version += 1
        if openUnit, let last = units.last { units[units.count - 1] = last.lowerBound..<finals.count }
        else { units.append((finals.count - 1)..<finals.count); openUnit = true }
        let unit = rawText(units.count - 1)
        guard complete || (!manual && !chunked && !holdsForPreview && Self.endsUnit(unit)) else { return nil }
        openUnit = false
        return unit
    }

    /// Closes the open unit (the take ends): its text and the key of its last segment, the cleanup's key. Nil when
    /// no unit is open. The target does not change.
    public mutating func flush() -> (key: Int, text: String)? {
        guard openUnit else { return nil }
        if let start = openWords?.start { cleaning[start] = nil }
        openCleanupPreview = nil
        openUnit = false
        openPreview = nil
        return peekOpenUnit()
    }

    @discardableResult
    /// `source`: the text the preview showed for the unit when it is not its raw words (chunk mode's cleaned text,
    /// `openShownText`); the draft's transition starts from it.
    public mutating func markForPreview(key: Int, operationID: UUID? = nil, source: String? = nil) -> Bool {
        guard staged, let unit = unitIndex(ofKey: key) else { return false }
        let id = units[unit].lowerBound
        guard previewCompositions[id] == nil else { return false }
        previewCompositions[id] = PreviewComposition(source: source, operationID: operationID)
        version += 1
        return true
    }

    public func isMarkedForPreview(key: Int) -> Bool {
        unitIndex(ofKey: key).map { previewCompositions[units[$0].lowerBound] != nil } ?? false
    }

    public func hasPendingPreview(after handledThrough: Int?) -> Bool {
        previewCompositions.keys.contains { $0 > (handledThrough ?? -1) && !releasedPreviews.contains($0) }
    }

    /// Replaces the draft and the finalized speech after it with one unit. The original ASR segments
    /// remain intact for History, and speech arriving after this cut starts a new unit.
    public mutating func extendPreview(_ anchor: KeyboardRequest.PreviewAnchor, release: Bool,
                                       allowsUnchangedSource: Bool = false, operationID: UUID? = nil) -> (key: Int, text: String)? {
        let id = anchor.unitID
        guard staged, anchor.runID == runID, let previous = previewCompositions[id], !releasedPreviews.contains(id),
              let first = units.firstIndex(where: { $0.lowerBound == id }), ready.contains(first),
              let last = units.indices.last, release || allowsUnchangedSource || first < last,
              let key = closingKey(last) else { return nil }
        let source = LiveSegment.joined((first...last).map(shownText))
        let end = units[last].upperBound
        units.replaceSubrange(first...last, with: [id..<end])
        openUnit = false
        openCleanupPreview = nil
        closedCleanupPreviews = closedCleanupPreviews.filter { $0.key.lowerBound < id }
        cleaned = cleaned.filter { $0.key < first }
        cleaned[first] = source
        ready = ready.filter { $0 < first }
        discarded = discarded.filter { $0 < first }
        previewCompositions = previewCompositions.filter { $0.key < id }
        previewCompositions[id] = PreviewComposition(source: source, operationID: release ? previous.operationID : operationID)
        if release {
            ready.insert(first)
            releasedPreviews.insert(id)
        }
        version += 1
        return (key, source)
    }

    /// The person discarded the unit `key` belongs to (just flushed, never sent for cleanup): its text stays for the undo and it
    /// is not ready. Staged runs only. True when the target changed.
    @discardableResult
    public mutating func discard(key: Int) -> Bool {
        guard staged, let unit = unitIndex(ofKey: key), !ready.contains(unit), !discarded.contains(unit) else { return false }
        closedCleanupPreviews[units[unit]] = nil
        discarded.insert(unit); version += 1
        return true
    }

    /// How long a discard can be taken back (`restoreDiscarded`), in the app and for a draft the keyboard keeps. An estimate, to be
    /// tuned on the phone.
    public static let discardUndoSeconds = 4.0

    /// The undo reverses the swipe: the discarded words are the open unit's again, as they were before it, still pending in the
    /// preview and never sent for cleanup by the undo. Everything spoken since joins them, as if no swipe had happened: the units
    /// from the first discarded one on become the one open unit (raw words; a cleanup of one of them, landed or on its way, no
    /// longer counts, since its unit's range changed). None of them is in the field: delivery waits behind a discarded unit.
    /// The next send, pause boundary or stop closes it as usual. True when the target changed.
    @discardableResult
    public mutating func restoreDiscarded() -> Bool {
        guard staged, let first = discarded.min() else { return false }
        let start = units[first].lowerBound
        units.replaceSubrange(first..., with: [start..<finals.count])
        openUnit = true
        openCleanupPreview = nil
        closedCleanupPreviews = closedCleanupPreviews.filter { $0.key.lowerBound < start }
        cleaned = cleaned.filter { $0.key < first }
        ready = ready.filter { $0 < first }
        discarded = []
        previewCompositions = previewCompositions.filter { $0.key < start }
        releasedPreviews = releasedPreviews.filter { $0 < start }
        if let reopened = openWords?.start { cleaning = cleaning.filter { $0.key < reopened } }
        version += 1
        return true
    }

    /// The undo window ended: every discarded unit becomes empty text and ready (nothing to type). True when the target changed.
    @discardableResult
    public mutating func expireDiscarded() -> Bool {
        guard !discarded.isEmpty else { return false }
        for unit in discarded {
            discardedFinals.formUnion(finals[units[unit]].map(\.id))
            cleaned[unit] = ""; ready.insert(unit)
        }
        discarded = []
        version += 1
        return true
    }

    /// What `flush()` would return, without closing the unit: the open unit's cleanup key and raw text (a speculative cleanup
    /// reads it). Nil when no unit is open.
    public func peekOpen() -> (key: Int, text: String)? { openUnit ? peekOpenUnit() : nil }
    private func peekOpenUnit() -> (key: Int, text: String)? {
        guard let key = closingKey(units.count - 1) else { return nil }
        return (key, rawText(units.count - 1))
    }
    /// The cleanup key of a unit: the key of its last segment.
    private func closingKey(_ unit: Int) -> Int? {
        guard units.indices.contains(unit) else { return nil }
        return keys.filter { $0.value == units[unit].upperBound - 1 }.map(\.key).max()
    }

    /// The keyboard started a new piece of the run at segment `index` (the user typed or moved between it and the words
    /// before): a unit never spans the split, so each piece is cleaned on its own. The open unit closes before it (now,
    /// or when that segment becomes final); the closed part is cleaned (`drainSplitUnits`). A unit already closed (the
    /// stop closed it before the keyboard's report came) is cut in two and both parts are cleaned again; its cleanup,
    /// landed or on its way, no longer counts, and neither does a whole-take pass over the split. True when it was new.
    @discardableResult
    public mutating func split(before index: Int) -> Bool {
        guard index > 0, !pieceStarts.contains(index) else { return false }
        pieceStarts.insert(index)
        guard index < finals.count, let unit = units.firstIndex(where: { $0.lowerBound < index && index < $0.upperBound }) else { return true }
        if openUnit, unit == units.count - 1 { closeOpenUnit(before: index); return true }
        let range = units[unit]
        closedCleanupPreviews[range] = nil
        units[unit] = range.lowerBound..<index
        units.insert(index..<range.upperBound, at: unit + 1)
        // Cleaned text by unit index: the later units move up one; the cut unit's cleanup fits neither part. Nothing is
        // published for the cut itself (the field keeps what it shows): the parts' cleanups change the target when they land.
        cleaned = Dictionary(uniqueKeysWithValues: cleaned.compactMap { k, text in k == unit ? nil : (k > unit ? k + 1 : k, text) })
        discarded = Set(discarded.map { $0 > unit ? $0 + 1 : $0 })
        if let whole, index < whole.end { self.whole = nil }
        for part in [unit, unit + 1] {
            guard let key = keys.filter({ $0.value == units[part].upperBound - 1 }).map(\.key).max() else { continue }
            splitClosed.append(SplitUnit(key: key, text: rawText(part)))
        }
        return true
    }

    // MARK: Chunk mode

    /// The open unit's raw words: where they start among the run's raw words (whitespace-separated words of the finals, in
    /// order) and their text. Nil when no unit is open.
    public var openWords: (start: Int, text: String)? {
        guard openUnit, let range = units.last else { return nil }
        return (finals[..<range.lowerBound].reduce(0) { $0 + Self.wordCount($1.text) }, rawText(units.count - 1))
    }

    /// Where the raw words of the unit `key` belongs to start among the run's raw words.
    public func wordStart(key: Int) -> Int? {
        unitIndex(ofKey: key).map { unit in finals[..<units[unit].lowerBound].reduce(0) { $0 + Self.wordCount($1.text) } }
    }

    /// Chunk mode: words being cleaned now, which the preview shimmers (`LiveSegment.cleaning`). Per unit, keyed by its first raw
    /// word (run positions): the unit's shown words after the first `skip` (the frozen sentences), through raw word `end` (words
    /// said after it are not in the pass and stay still). `shown`: what a closed unit shows meanwhile (the text the preview
    /// showed when a tap or the stop closed it); the open unit shows its usual text. A unit that is ready or discarded never
    /// shimmers; `flush()` drops the open unit's mark.
    public struct Cleaning: Sendable, Equatable {
        public var skip: Int
        public var end: Int
        public var shown: String?
        public init(skip: Int, end: Int, shown: String? = nil) { self.skip = skip; self.end = end; self.shown = shown }
    }
    private var cleaning: [Int: Cleaning] = [:]

    /// Marks (or, nil, clears) the words of the unit starting at raw word `start` being cleaned now. True when it changed.
    @discardableResult
    public mutating func setCleaning(start: Int, _ mark: Cleaning?) -> Bool {
        guard staged, cleaning[start] != mark else { return false }
        cleaning[start] = mark
        if mark == nil, openWords?.start == start { openCleanupPreview = nil }
        version += 1
        return true
    }
    public func cleaningMark(start: Int) -> Cleaning? { cleaning[start] }

    /// A preview prefix covers some of the unit's source words. The remaining words in the pass shimmer.
    public struct CleanupProgress: Sendable, Equatable {
        let prefix: String
        let consumed: Int
        let end: Int

        public init(prefix: String, consumed: Int, end: Int) {
            self.prefix = prefix
            self.consumed = consumed
            self.end = end
        }

        fileprivate func render(over raw: String) -> LiveSegment.CleanupPreview {
            let waitingAndTail = LiveDictationRun.dropWords(consumed, from: raw)
            let (waiting, tail) = LiveDictationRun.splitWords(waitingAndTail, after: end - consumed)
            let beforeTail = LiveSegment.joined([prefix, waiting])
            let text = LiveSegment.joined([beforeTail, tail])
            let waitingStart = beforeTail.count - waiting.count
            return .init(text: text, waiting: waitingStart..<beforeTail.count)
        }
    }

    private var openCleanupPreview: CleanupProgress?
    private var closedCleanupPreviews: [Range<Int>: LiveSegment.CleanupPreview] = [:]

    /// The open chunk can grow while its pass streams. Closing or splitting the unit clears this overlay.
    public mutating func setOpenCleanupPreview(start: Int, _ progress: CleanupProgress?) -> Bool {
        guard staged, let open = openWords, open.start == start, openCleanupPreview != progress,
              progress.map({ $0.end <= Self.wordCount(open.text) }) ?? true else { return false }
        openCleanupPreview = progress
        version += 1
        return true
    }

    /// The closed unit shows progress while it waits. Its accepted text and ready state are unaffected.
    public mutating func setClosedCleanupPreview(key: Int, source: String, _ progress: CleanupProgress?) -> Bool {
        guard staged, let index = unitIndex(ofKey: key), !ready.contains(index), !discarded.contains(index),
              !openUnit || index != units.count - 1 else { return false }
        let range = units[index]
        let preview = progress?.render(over: source)
        guard closedCleanupPreviews[range] != preview else { return false }
        closedCleanupPreviews[range] = preview
        version += 1
        return true
    }

    /// The characters of `text` from its word `skip` through its last word but `tail` (the raw words said after a pass's end
    /// close the shown text verbatim). Empty when no word is left.
    public static func characters(of text: String, skip: Int, tail: Int) -> Range<Int> {
        var words: [Range<Int>] = []
        var offset = 0, start: Int?
        for character in text {
            if character.isWhitespace {
                if let begun = start { words.append(begun..<offset); start = nil }
            } else if start == nil { start = offset }
            offset += 1
        }
        if let begun = start { words.append(begun..<offset) }
        let last = words.count - max(0, tail)
        guard skip >= 0, skip < last else { return 0..<0 }
        return words[skip].lowerBound..<words[last - 1].upperBound
    }

    /// What the open unit shows instead of its raw words (chunk mode): `text` stands for the raw words `start..<end`, and the
    /// raw words after `end` follow it. It applies only while the open unit starts at `start`; `flush()` drops it.
    private struct OpenPreview: Sendable, Equatable { var start: Int; var end: Int; var text: String }
    private var openPreview: OpenPreview?

    /// What the preview shows for the open unit when a chunk pass's text stands in for its first raw words: that text, then the
    /// raw words after them. Nil otherwise (the open unit shows its raw words).
    public var openShownText: String? {
        guard openUnit, let preview = openPreview, let openRaw = openWords, preview.start == openRaw.start, !discarded.contains(units.count - 1),
              previewCompositions[units[units.count - 1].lowerBound] == nil else { return nil }
        return LiveSegment.joined([preview.text, Self.dropWords(preview.end - openRaw.start, from: openRaw.text)])
    }

    /// Chunk mode: the cleaned text of the open unit's first raw words (`start..<end`, run positions) shows in their place.
    /// Nil shows the raw words. True when the target changed.
    @discardableResult
    public mutating func setOpenPreview(start: Int, end: Int, text: String?) -> Bool {
        let next = text.map { OpenPreview(start: start, end: end, text: $0.trimmingCharacters(in: .whitespaces)) }
        guard staged, next != openPreview else { return false }
        openPreview = next
        version += 1
        return true
    }

    static func wordCount(_ text: String) -> Int { text.split(whereSeparator: \.isWhitespace).count }

    /// `text` without its first `count` words (and the whitespace after them).
    public static func dropWords(_ count: Int, from text: String) -> String { splitWords(text, after: count).rest }

    /// `text` cut before its word `count`: the words before (trimmed) and the rest (trimmed).
    static func splitWords(_ text: String, after count: Int) -> (first: String, rest: String) {
        guard count > 0 else { return ("", text.trimmingCharacters(in: .whitespaces)) }
        var seen = 0
        var index = text.startIndex
        var inWord = false
        while index < text.endIndex {
            let blank = text[index].isWhitespace
            if !blank, !inWord {
                if seen == count { break }
                seen += 1
            }
            inWord = !blank
            index = text.index(after: index)
        }
        return (String(text[..<index]).trimmingCharacters(in: .whitespacesAndNewlines),
                String(text[index...]).trimmingCharacters(in: .whitespaces))
    }

    /// The segments (by index) of the unit `key` belongs to, nil for none: a cleanup sent for another range is stale.
    public func unitRange(key: Int) -> Range<Int>? { unitIndex(ofKey: key).map { units[$0] } }

    /// Units closed by a split since the last call: (key of its last segment, raw text) to clean.
    public mutating func drainSplitUnits() -> [(key: Int, text: String)] {
        defer { splitClosed = [] }
        return splitClosed.map { ($0.key, $0.text) }
    }

    private mutating func closeOpenUnit(before index: Int) {
        guard openUnit, let range = units.last, range.lowerBound < index, index <= range.upperBound else { return }
        openCleanupPreview = nil
        units[units.count - 1] = range.lowerBound..<index
        if index < range.upperBound { units.append(index..<range.upperBound) } else { openUnit = false }
        guard let key = keys.filter({ $0.value == index - 1 }).map(\.key).max() else { return }
        let closed = units.count - (index < range.upperBound ? 2 : 1)
        splitClosed.append(SplitUnit(key: key, text: rawText(closed)))
    }

    /// Whether a unit's raw text is a whole unit: a sentence end with enough words, a line break, or the word cap.
    static func endsUnit(_ text: String) -> Bool {
        let words = text.split(whereSeparator: \.isWhitespace).count
        if words >= maxUnitWords { return true }
        if let last = text.trimmingCharacters(in: .whitespaces).last, last.isNewline { return true }
        return words >= minUnitWords && !text.trimmingCharacters(in: .whitespaces).isEmpty && SentenceStart.endsSentence(text)
    }

    private func unitIndex(ofKey key: Int) -> Int? {
        guard let index = keys[key] else { return nil }
        return units.firstIndex { $0.contains(index) }
    }
    private func rawText(_ unit: Int) -> String { LiveSegment.joined(finals[units[unit]].map(\.text)) }
    /// What a unit stands for in the text around it (a later unit's cleanup context): a discarded unit stands for nothing.
    private func shownText(_ unit: Int) -> String { discarded.contains(unit) ? "" : cleaned[unit] ?? rawText(unit) }

    /// The raw words of every final so far, and how many finals and words that is: what `setWhole` replaces.
    public var wholeRaw: (finals: Int, words: Int, text: String) {
        let text = LiveSegment.joined(finals.map(\.text))
        return (finals.count, text.split(whereSeparator: \.isWhitespace).count, text)
    }

    /// The whole take, cleaned in one call at its end: replaces the first `finals` finals (all units within them)
    /// once the take is complete. An empty text drops them. False for no finals or a count that no longer fits.
    @discardableResult
    public mutating func setWhole(_ text: String, finals count: Int) -> Bool {
        guard count > 0, count <= finals.count, units.allSatisfy({ $0.upperBound <= count || $0.lowerBound >= count }) else { return false }
        whole = Whole(end: count, text: text.trimmingCharacters(in: .whitespaces))
        if complete { version += 1 }
        return true
    }

    /// How many segments the unit `key` belongs to holds (0: no such unit).
    public func unitSegments(key: Int) -> Int { unitIndex(ofKey: key).map { units[$0].count } ?? 0 }

    /// The cleaned text of the unit `key` belongs to (empty: the unit's words are dropped); it shows from `finish()`
    /// on (at once after it). True when the target changed now: false while the take runs, and for no such unit or
    /// the same text.
    @discardableResult
    public mutating func setCleaned(key: Int, text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard let unit = unitIndex(ofKey: key) else { return false }
        let shown = shownText(unit)
        // A staged unit is published the moment its cleanup lands (or its raw words stand), and not changed again.
        if staged, ready.contains(unit) { return false }
        cleaned[unit] = text
        if staged {
            closedCleanupPreviews[units[unit]] = nil
            ready.insert(unit); version += 1
            return true
        }
        // A unit the whole take's cleanup covers is shown by that.
        guard complete, shown != text, units[unit].lowerBound >= (whole?.end ?? 0) else { return false }
        version += 1
        return true
    }

    /// Cleanup of the unit `key` belongs to failed or ran out of time: its raw words stand as its final text (cleanup only
    /// tidies, so raw is a valid result). Staged runs only. True when the target changed.
    @discardableResult
    public mutating func setRaw(key: Int) -> Bool {
        guard staged, let unit = unitIndex(ofKey: key), !ready.contains(unit) else { return false }
        closedCleanupPreviews[units[unit]] = nil
        ready.insert(unit); version += 1
        return true
    }

    /// The run's units before the one `key` belongs to, cleaned where cleanup landed, joined like the field
    /// will show them.
    public func text(before key: Int) -> String {
        guard let unit = unitIndex(ofKey: key) else { return "" }
        return LiveSegment.joined((0..<unit).map(shownText))
    }

    /// The speaking head (the non-final words); empty when none.
    public mutating func setHead(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !complete, text != head else { return }
        head = text
        version += 1
    }

    /// A manual run whose mic key paused it (#313): see `LiveDictationSnapshot.paused`. Published, so the keyboard knows.
    public private(set) var paused = false
    public mutating func setPaused(_ value: Bool) {
        guard !complete, paused != value else { return }
        paused = value
        version += 1
    }

    /// The take was stopped and is ending (its final words and cleanup to come): the keyboard holds the user's keys.
    public private(set) var stopped = false
    /// True when this stopped the run now (a new version to publish).
    @discardableResult
    public mutating func stop() -> Bool {
        guard !complete, !stopped else { return false }
        stopped = true
        version += 1
        return true
    }

    /// The take ended: the cleaned units go into the target. Words still speaking stay as the keyboard showed
    /// them; a segment that arrives late (`addFinal`) still lands in this run, and so does a late cleanup.
    public mutating func finish() {
        guard !complete else { return }
        complete = true
        // A discard is final once the take ends, whatever is left of its undo window.
        expireDiscarded()
        // Staged: a unit still in cleanup at the end stands raw (the stop waited for it, bounded).
        if staged { ready.formUnion(units.indices) }
        version += 1
    }
}
