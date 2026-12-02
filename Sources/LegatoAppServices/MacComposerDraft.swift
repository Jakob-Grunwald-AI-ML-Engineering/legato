import Foundation
import LegatoCore
import LegatoVocabulary
import Observation
import LegatoAgent
import LegatoKeyboardCore

/// A desktop draft owns its text until Insert hands it to History and delivery, or Discard clears it. A correction
/// replaces only the draft captured when Magic was pressed. Speech arriving afterwards appends.
///
/// "Clean as I speak" (`DictationSendSetting.macCleansAsYouSpeak`, chunk mode as on the iPhone, `LiveChunkDriver`): the raw words
/// since the last Magic are the open unit; each pass shows its cleaned text in their place as soon as it lands, and the words a
/// pass is cleaning shimmer (`previewLayout`). Nothing is inserted on its own: Insert takes exactly the text shown. Magic cleans
/// the whole draft once more from the raw words of the unit; a spoken instruction refines it the same way, and the background
/// passes' versions are dropped.
@MainActor @Observable public final class MacComposerDraft: DictationRouteSink {
    /// The draft's text before the open unit: what Magic or an instruction last made of it.
    private var base = ""
    /// The raw final words since the last Magic (the open unit in chunk mode).
    private var additions = ""
    private var tail = ""
    /// Chunk mode: the cleaned text standing for the first `end` raw words of `additions`, and the words a pass cleans now.
    private struct ChunkShown: Equatable { var end: Int; var text: String }
    private var chunkShown: ChunkShown?
    private var chunkMark: LiveDictationRun.Cleaning?
    /// The open unit as the draft shows it: a pass's cleaned text in place of its raw words, then the raw words said since.
    private var shownAdditions: String {
        guard let chunkShown else { return additions }
        return LiveSegment.joined([chunkShown.text, LiveDictationRun.dropWords(chunkShown.end, from: additions)])
    }
    public var text: String { LiveSegment.joined([base, shownAdditions, tail]) }
    public var isEmpty: Bool { text.isEmpty }
    /// The draft's text with the characters a chunk pass is cleaning now (`waiting`, shimmered; the shared marks owner).
    public var previewLayout: StagedDictation.PreviewLayout {
        var layout = StagedDictation.PreviewLayout()
        layout.text = text
        let shown = shownAdditions
        guard let chunkMark, !shown.isEmpty else { return layout }
        let lead = LiveSegment.joined([base, shown]).count - shown.count
        let range = LiveDictationRun.characters(of: shown, skip: chunkMark.skip,
                                                tail: LiveChunkDriver.wordCount(additions) - chunkMark.end)
        if !range.isEmpty { layout.waiting = [(lead + range.lowerBound)..<(lead + range.upperBound)] }
        return layout
    }
    public private(set) var isCorrecting = false
    public internal(set) var isInserting = false
    public enum Dismissal: Equatable { case insert, discard }
    public internal(set) var dismissal: Dismissal?
    public struct VisualRevision {
        public let id: Int
        public let source: String
        public let result: String
        /// A chunk pass landed (calm: the changed words crossfade), not a Magic rewrite of the whole draft.
        public var pass = false
    }
    public private(set) var visualRevision: VisualRevision?
    public internal(set) var message: String?
    private var discarded: String?
    public var canUndoDiscard: Bool { discarded != nil }
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var correction: Task<Void, Never>?
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var visualID = 0
    @ObservationIgnored public private(set) var documentID = UUID()
    @ObservationIgnored var recognitionHints: Set<String> = []
    @ObservationIgnored public private(set) var original = ""
    @ObservationIgnored var acceptingSpeech = false
    /// Chunk mode for this take, read when it starts (`beginSpeech`).
    @ObservationIgnored public private(set) var cleansAsYouSpeak = false
    @ObservationIgnored var needsFreshBoundary = false
    @ObservationIgnored var recentContext: () -> String = { "" }
    public var backgroundText: String { recentContext() }
    @ObservationIgnored var topicContext: (Date) -> VocabularyTopicContext = { _ in .init() }
    public func vocabularyTopicContext(since: Date) -> VocabularyTopicContext { topicContext(since) }
    @ObservationIgnored var onCut: ((Bool) -> Void)?
    /// Cleans one chunk pass's window (`DictationPipeline.cleanDraftChunk`); nil: no passes.
    @ObservationIgnored var cleanChunk: (@MainActor (_ lineID: String, _ raw: String, _ before: String, _ earlier: [String]) async -> DictationCleanedLine?)?
    /// Why no chunk pass may start or show now (an instruction is being spoken, a private field), nil when one may.
    @ObservationIgnored var passesHeld: @MainActor () -> String? = { nil }
    /// Counts and timings, never text.
    @ObservationIgnored var diagnostics: (@MainActor (_ event: String, _ fields: [String: Any]) -> Void)?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let styleDiagnostics: StyleDiagnosticLog?
    @ObservationIgnored private lazy var chunks = LiveChunkDriver(host: chunkHost(), longPause: chunkLongPause)
    /// `LiveChunking.longPause`; tests that count passes set it out of reach.
    private let chunkLongPause: Duration
    /// Names the open unit: a new one starts with each Magic, discard and new draft.
    @ObservationIgnored private var unitGeneration = 0
    private var chunkOwner: String { "\(documentID.uuidString)-\(unitGeneration)" }

    public init(defaults: UserDefaults = .standard, styleDiagnostics: StyleDiagnosticLog? = nil,
                chunkLongPause: Duration = LiveChunking.longPause) {
        self.defaults = defaults
        self.chunkLongPause = chunkLongPause
        self.styleDiagnostics = styleDiagnostics
    }

    public func receive(_ line: DictationRouteLine) async {
        guard acceptingSpeech else { return }
        recognitionHints.formUnion(line.recognitionHints)
        additions = LiveSegment.joined([additions, line.text])
        original = LiveSegment.joined([original, line.text])
        tail = line.remainingTail ?? ""
        if cleansAsYouSpeak { chunks.onWords(); chunks.restartLongPause() }
    }
    public func tailChanged(_ text: String) {
        guard acceptingSpeech else { return }
        tail = text
        // Words still being spoken: no long pause yet.
        if cleansAsYouSpeak, !text.isEmpty { chunks.restartLongPause() }
    }
    public func boundary(_ reason: String) {
        if reason == "finalize" || reason == "finished" { onCut?(true) }
        if reason == "endpoint", acceptingSpeech, cleansAsYouSpeak {
            chunks.restartLongPause()
            chunks.onWords(endpoint: true)
        }
    }
    /// A send, its acknowledgement and its timeout can finish in any order, even during a subsequent cut.
    /// `cutWait`: `DictationPipeline.sendCutWait`; tests that deliver the boundary pass a hang guard.
    func finalizeForMagic(cutWait: Duration = DictationPipeline.sendCutWait,
                          request: @escaping @MainActor () async -> Bool) async -> Bool {
        guard onCut == nil else { return false }
        return await withCheckedContinuation { continuation in
            var pending: CheckedContinuation<Bool, Never>? = continuation
            let finish: @MainActor (Bool) -> Void = { [self] success in
                guard let continuation = pending else { return }
                pending = nil
                onCut = nil
                continuation.resume(returning: success)
            }
            onCut = finish
            Task { if !(await request()) { finish(false) } }
            Task {
                try? await Task.sleep(for: cutWait)
                finish(false)
            }
        }
    }

    public func reset() async { acceptingSpeech = false; tail = ""; chunks.cancelLongPause() }

    /// A take starts adding speech to the draft; it reads "Clean as I speak" now.
    func beginSpeech() {
        acceptingSpeech = true
        cleansAsYouSpeak = cleanChunk != nil && DictationSendSetting.macCleansAsYouSpeak(in: defaults)
    }

    /// The take stopped (the draft stays; nothing is inserted): its last words join the draft and, in chunk mode, a pass cleans
    /// the words no pass saw.
    func finishSpeech() {
        sealTail()
        acceptingSpeech = false
        guard cleansAsYouSpeak else { return }
        chunks.cancelLongPause()
        chunks.pass()
    }

    func sealTail() {
        additions = LiveSegment.joined([additions, tail])
        original = LiveSegment.joined([original, tail])
        tail = ""
    }

    /// Magic (`instructions` nil) or a spoken instruction: the whole draft is cleaned once more, its open unit from its raw words
    /// (a pass's version is dropped); meanwhile the draft shows what it showed, all of it shimmering, and stays so on failure.
    func correct(using pipeline: DictationPipeline, instructions: String?) {
        guard !isCorrecting, dismissal == nil else { return }
        guard pipeline.keepsTakes() else { message = "Magic is unavailable in a password field."; return }
        let source = LiveSegment.joined([base, additions])
        guard !source.isEmpty else { return }
        base = LiveSegment.joined([base, shownAdditions])
        additions = ""
        closeUnit()
        message = nil
        isCorrecting = true
        revision += 1
        let generation = revision
        let shown = base
        correction = Task {
            do {
                let requestID = UUID()
                let result = try await pipeline.cleanDraft(source, instructions: instructions, takeID: documentID, requestID: requestID,
                                                           styleDiagnostics: styleDiagnostics)
                guard revision == generation else { return }
                let originalText = LiveSegment.joined([shown, shownAdditions, tail])
                let rewrittenText = LiveSegment.joined([result, shownAdditions, tail])
                if originalText != rewrittenText { showRevision(from: originalText, to: rewrittenText) }
                if pipeline.keepsTakes() {
                    styleDiagnostics?.record(takeID: documentID, action: .magic, before: source, after: result,
                                             instruction: instructions, requestID: requestID)
                }
                base = result
            } catch {
                guard revision == generation else { return }
                message = "Magic failed. Try again."
            }
            isCorrecting = false
            correction = nil
        }
    }

    private func showRevision(from source: String, to result: String, pass: Bool = false) {
        visualID += 1
        visualRevision = .init(id: visualID, source: source, result: result, pass: pass)
    }

    /// A new open unit: the chunk state, the shown pass and its shimmer are dropped (a pass still running lands nowhere).
    private func closeUnit() {
        unitGeneration += 1
        chunks.reset()
        chunkShown = nil
        chunkMark = nil
    }

    func startNewDestination() {
        expireUndo()
        documentID = UUID()
        closeUnit()
        original = ""
        recognitionHints.removeAll()
        message = nil
        dismissal = nil
        visualRevision = nil
    }
    private func expireUndo() {
        expiry?.cancel()
        expiry = nil
        discarded = nil
        discardedOriginal = ""
    }
    func settleCorrection() async { await correction?.value }

    /// A hint that clears itself after `hintSeconds` unless another message replaced it: the app does not watch which
    /// field has focus, so a "click a field" hint must not outlive the click.
    func showHint(_ hint: String) {
        message = hint
        hintExpiry?.cancel()
        hintExpiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(Self.hintSeconds)) } catch { return }
            guard let self, message == hint else { return }
            message = nil
        }
    }
    static let hintSeconds: Double = 4
    @ObservationIgnored private var hintExpiry: Task<Void, Never>?
    private var discardedOriginal = ""
    func discard() {
        let saved = text
        let raw = LiveSegment.joined([original, tail])
        dismissal = .discard
        acceptingSpeech = false
        clear()
        guard !saved.isEmpty else { return }
        discarded = saved
        discardedOriginal = raw
    }

    /// The menu gets its whole undo window after capture has been released.
    func startUndoWindow() {
        guard canUndoDiscard else { return }
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(DictationPipeline.discardUndoSeconds)) } catch { return }
            self?.expireUndo()
        }
    }
    func undo() {
        guard let discarded, isEmpty, !isInserting else { return }
        base = discarded
        original = discardedOriginal
        dismissal = nil
        expireUndo()
    }
    func clear() {
        expireUndo()
        onCut?(false)
        revision += 1
        correction?.cancel()
        correction = nil
        visualRevision = nil
        closeUnit()
        base = ""; additions = ""; tail = ""; original = ""; discardedOriginal = ""
        isCorrecting = false; message = nil
    }

    // MARK: Chunk mode

    private func chunkHost() -> LiveChunkDriver.Host {
        LiveChunkDriver.Host(
            current: { [weak self] in
                guard let self, self.cleansAsYouSpeak, self.dismissal == nil else { return nil }
                return (self.chunkOwner, self.additions.isEmpty ? nil : LiveChunkDriver.Open(start: 0, text: self.additions))
            },
            blocked: { [weak self] in
                guard let self else { return nil }
                if self.onCut != nil { return "sendCut" }
                return self.passesHeld()
            },
            holdsLanding: { [weak self] in self?.passesHeld() },
            before: { [weak self] in self?.base ?? "" },
            clean: { [weak self] raw, start, before, earlier in
                let clean = self?.cleanChunk, lineID = "\(self?.chunkOwner ?? "")-chunk-\(start)"
                return { _ in await clean?(lineID, raw, before, earlier) ?? nil }
            },
            cleaning: { [weak self] owner, _, mark in
                guard let self, owner == self.chunkOwner else { return }
                self.chunkMark = mark
            },
            show: { [weak self] owner, _, shown in
                guard let self, owner == self.chunkOwner else { return }
                let before = self.text
                self.chunkMark = nil
                self.chunkShown = shown.map { ChunkShown(end: $0.end, text: $0.text) }
                if self.text != before { self.showRevision(from: before, to: self.text, pass: true) }
            },
            log: { [weak self] event, fields in self?.diagnostics?(event, fields) })
    }
}
