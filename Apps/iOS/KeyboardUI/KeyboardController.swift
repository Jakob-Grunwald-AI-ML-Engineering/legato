import Foundation
import LegatoCore
import LegatoKeyboardCore
import Observation
import UIKit
import os

/// The keyboard's brain, shared by the extension and the DEBUG harness in the app: shows the link's
/// state, turns the host's dictation text into edits of the document, reports what landed (`link.applied`),
/// keeps the presence beat while visible and decides what the mic key does.
///
/// Every write to the field goes through one queue (`FieldQueue`): the user's keys, deletes, cursor pans and
/// word-row edits, live dictation, typed lines, the host's text, cleanup and Magic. It alone moves the cursor,
/// sends one op at a time and confirms each against the field's report. Only a cursor walk that reads the field
/// for an instruction moves the cursor besides it, while the queue is paused and has nothing in flight.
@MainActor @Observable
final class KeyboardController {
    @ObservationIgnored private var correctionCapture: CorrectionCapture?
    @ObservationIgnored private var correctionPoll: Task<Void, Never>?
    @ObservationIgnored private var styleLog: StyleDiagnosticLog?
    @ObservationIgnored private var styleKey: StyleKeyConfirmation?
    @ObservationIgnored private var lastStyleFinalization: UUID?

    @ObservationIgnored let document: any TextDocument
    @ObservationIgnored private let link: LinkClient
    @ObservationIgnored private let hasFullAccess: @MainActor () -> Bool

    /// Diagnostics hook (the DEBUG harness logs it). Messages carry no user text.
    @ObservationIgnored var trace: (@MainActor (String) -> Void)?
    /// Where the globe key sends its touches (the extension's `UIInputViewController`).
    @ObservationIgnored weak var inputModeTarget: UIInputViewController?
    /// The typing rules and the page the key grid shows.
    @ObservationIgnored private(set) var typing: TypingModel!

    /// The app's last published state.
    private(set) var host: HostState?
    /// Refreshed by the presence beat and before the mic key decides, so freshness checks have a clock.
    private(set) var now = Date()
    private(set) var isVisible = false
    private(set) var returnKeyType: UIReturnKeyType = .default
    private(set) var offersAutoFillSwitch = false
    private(set) var emojiSystemSwitcher = false
    private(set) var keyboardType: UIKeyboardType = .default
    private(set) var autocapitalization: AutoCapitalizationType = .none
    private(set) var enablesReturnKeyAutomatically = false
    private(set) var hasText = false
    /// The field's keyboard appearance as an interface style (`.unspecified`: follow the system).
    private(set) var appearance: UIUserInterfaceStyle = .unspecified
    /// A line above the keys: the Full Access explainer, or the "tap again to open" fallback.
    private(set) var hint: String?
    /// Recovery guidance survives Safari's accessory-field keyboard disappearance/appearance and transient hints.
    private(set) var liveRecoveryNotice: String? {
        didSet { liveRecoveryNoticeAt = Date() }
    }
    @ObservationIgnored private var liveRecoveryNoticeAt = Date.distantPast
    /// Up to three suggestions, best first; the word row shows them as "2 | 1 | 3" (``SuggestionSlots``).
    /// `SuggestionController` fills them.
    var suggestions: [String] = []
    /// The first spelling proposal, if any; emphasis describes its kind, never model confidence.
    var highlightedSuggestionRank: Int?
    /// Whether to show the globe key (`needsInputModeSwitchKey`); set by the extension.
    var showsGlobe = false
    /// The id of the request the mic key's Link carries (the Darwin request uses the same id).
    private(set) var openAppRequestID = UUID().uuidString
    /// The versions of the last dictation that landed in this field (raw, cleaned, refinements), for the
    /// version keys; nil when there is none (a new run, the user typed, another field).
    /// A refine request is waiting for the app.
    /// The texts of the last dictation (raw, cleaned, refinements). Unlike `versions` they survive typing: the
    /// word row's alternatives come from them as long as the dictated words are in the field.
    @ObservationIgnored private(set) var lastDictationTexts: [String] = []
    /// The last dictation's versions, kept while the user types (`versions` is dropped then): undoing the
    /// typing makes a version swap possible again, and the swap is guarded by what the field holds.
    /// The version of the last dictation the field holds, when known.
    var shownVersionIndex: Int? { nil }
    /// The keyboard's own edits, for undo and redo (`EditHistory`); `undoAvailable` and `redoAvailable` mirror it.

    private(set) var undoAvailable = false
    private(set) var redoAvailable = false
    @ObservationIgnored private var lastDocumentID: String?
    /// Fills the word row (completions, predictions, alternatives) and learns from typing.
    @ObservationIgnored private(set) var wordRow: SuggestionController!

    /// Minimised or full keyboard, changed by the dictation key's swipes; restores the last user choice (initially full).
    private(set) var expansion = KeyboardExpansion()
    /// The side of the top row the dictation key sits on (Settings > Keyboard > Dictation key).
    private(set) var dictationKeySide = DictationKeySide.standard
    /// The dictation key's faint swipe hints, for its first few uses.
    private(set) var dictationKeyHints = DictationKeyHints(defaults: nil)
    /// The extension re-sizes its view when the mode changed (`reason` is for the log).
    @ObservationIgnored var onLayoutChange: (@MainActor (_ reason: String) -> Void)?
    @ObservationIgnored private let preferences: () -> KeyboardPreferences

    /// The one writer of the field (see the type's comment), and the field it belongs to.
    @ObservationIgnored private var queue = FieldQueue()
    @ObservationIgnored private var queueDocumentID: String?
    /// A host can reuse documentIdentifier after Send. This identity belongs to one draft,
    /// and is invalidated by an observed external clear before any late cleanup can apply.
    @ObservationIgnored private var draftID = UUID().uuidString
    /// A draft ended while work was pending. Only its explicit cleanup recovery is retained.
    @ObservationIgnored private var endingDraft = false
    @ObservationIgnored private var draftEvidence = FieldQueue.DraftEvidence()

    @ObservationIgnored private var pumping = false
    /// When the queue last stepped: each step is given the time since, so a field that held still while the ticker
    /// slept counts as still (a run that comes after a tap starts at once, not after the quiet wait).
    @ObservationIgnored private var lastStepAt: ContinuousClock.Instant?
    /// Completions of the user's edits (word row, undo, versions) and of instruction edits, by edit id.
    @ObservationIgnored private var editCompletions: [String: (FieldQueue.Event?) -> Void] = [:]
    /// The host-state edit already handed to the queue.
    @ObservationIgnored private var journal = EditJournalFile()
    @ObservationIgnored private var lastJournaledReport: FieldQueue.Report?
    /// Proposes the host's text a few characters at a time; the queue lands it. `ticker` drives both while work is left.
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private(set) var isTornDown = false
    private var forcedOpenAppUntil: Date?
    private var remoteRequestID: String?
    private var pendingRemoteStartID: String?
    #if DEBUG
    @ObservationIgnored var beforeStartWatch: (@MainActor () async -> Void)?
    #endif
    @ObservationIgnored private var heartbeat: Task<Void, Never>?
    @ObservationIgnored private var hintTimeout: Task<Void, Never>?

    init(
        document: any TextDocument, link: LinkClient, hasFullAccess: @escaping @MainActor () -> Bool,
        preferences: @escaping () -> KeyboardPreferences = { .load() },
        expansionPersistence: KeyboardExpansionPersistence? = nil,
        dictationKeyHints: DictationKeyHints = KeyboardPreferences.dictationKeyHints(),
        correctionStore: CorrectionStore? = nil
    ) {
        self.document = document
        self.link = link
        self.hasFullAccess = hasFullAccess
        self.preferences = preferences
        let current = preferences()
        expansion = KeyboardExpansion(persistence: expansionPersistence ?? KeyboardPreferences.expansionPersistence())
        dictationKeySide = current.dictationKeySide
        self.dictationKeyHints = dictationKeyHints
        emojiSystemSwitcher = current.emojiSystemSwitcher
        host = link.readHost()
        if let correctionStore {
            correctionCapture = CorrectionCapture(store: correctionStore)
        } else if let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: LinkChannel.appGroupID) {
            correctionCapture = CorrectionCapture(store: CorrectionStore(root: root))
        }
        typing = TypingModel(controller: self)
        wordRow = SuggestionController(controller: self)
        if let root = evidenceStore?.directory.deletingLastPathComponent() {
            styleLog = KeyboardStyleDiagnostics.makeLog(root: root)
        }
        if styleLog != nil {
            correctionCapture?.onSettled = { [weak self] record in
                guard let self, let field = self.styleField, let id = UUID(uuidString: record.dictationID) else { return }
                // A polled change can also be host autocorrect or another keyboard.
                self.styleLog?.record(takeID: id, action: .hostEdit, context: field.context,
                                      before: record.beforeText, after: record.afterText, eventID: record.id)
            }
            correctionCapture?.onBoundary = { [weak self] id in
                guard let self, let field = self.styleField else { return }
                self.styleLog?.record(takeID: id, action: .boundary, context: field.context)
            }
        }
        KeyboardProcess.register(self)
        recordPreviewLifecycle(.controllerCreated)
    }

    /// The app's Darwin notes reach only a visible keyboard: a hidden controller ignores them anyway, and one UIKit keeps alive
    /// must cost nothing (#342). Appearing catches up by reading the link (`appeared`).
    private func observeLink() {
        guard !link.isObserving else { return }
        link.observeHost { [weak self] in self?.hostDidChange() }
        link.observeDictationStatus { [weak self] in self?.dictationStatusArrived() }
        link.observeLiveDictation { [weak self] in self?.receiveLiveDictation() }
        link.observeInstruction { [weak self] in self?.receiveInstruction() }
    }

    /// Work the process must not be ended under (`KeyboardRecyclePolicy`): a take this keyboard is following, a field edit,
    /// read or instruction in flight, a mic-key start, cleanup still landing, or a word-row write. A typed run blocked on hide is
    /// not owed: it is in History, as when the controller is released. Nor is a staged take kept across a hide (#343) that was
    /// neither stopped nor complete, with no unit on its way to the field: the app pauses it on the hide, and its words are that
    /// run, which any keyboard shows again when it appears, one in a fresh process included
    /// (`LiveDictationSnapshot.isHeldForKeyboard`). A stopped take's preview is shown again only by this controller: owed.
    var holdsWork: Bool {
        if !queue.isIdle || !editCompletions.isEmpty || activeInstructionID != nil || isFieldBusy || pendingRemoteStartID != nil
            || cleanup.isActive || wordRow.isWriting { return true }
        guard let snapshot = liveSnapshot else { return false }
        let ownStaged = snapshot.staged == true && stagedTake.runID == snapshot.runID
        if !isVisible, ownStaged, !snapshot.complete, snapshot.stopped != true, stagedTake.inFlight == nil { return false }
        return !snapshot.complete || (ownStaged && !stagedTake.isFinished)
    }

    var evidenceStore: CorrectionStore? { correctionCapture?.store }

    func evidenceTakeID(before: String, after: String) -> String? {
        correctionCapture?.anchoredTakeID(in: before + after, at: before.count)
    }

    private var styleField: KeyboardPresence.StyleField? {
        guard styleLog != nil, isVisible, !isTornDown, wordRow.learnsHere,
              let id = document.documentID, id == queueDocumentID, let draft = UUID(uuidString: draftID) else { return nil }
        return .init(draftID: draft, context: document.returnKeyType == .send ? .sendField : .unknown)
    }

    /// Both ends must belong to the same delivered dictation. Adjacent host text can have its own style.
    private func styleTake(report: FieldQueue.Report, start: Int, end: Int) -> UUID? {
        guard start >= 0, start <= end, let capture = correctionCapture else { return nil }
        let text = report.before + (report.selected ?? "") + report.after
        guard end <= text.count, let id = capture.anchoredTakeID(in: text, at: start),
              start == end || id == capture.anchoredTakeID(in: text, at: end) else { return nil }
        return UUID(uuidString: id)
    }

    func attachTypedEvidence(_ evidence: TermEvidence) { queue.history.attachEvidence(evidence) }

    var fullAccess: Bool { hasFullAccess() }

    // MARK: Layout

    var mode: KeyboardMode { expansion.mode }

    /// Re-reads the settings and the last layout, which another retained keyboard controller may have changed.
    func refreshPreferences() {
        let current = preferences()
        if emojiSystemSwitcher != current.emojiSystemSwitcher {
            emojiSystemSwitcher = current.emojiSystemSwitcher
            typing?.closeEmojiPanel()
        }
        if dictationKeySide != current.dictationKeySide { dictationKeySide = current.dictationKeySide }
        let previousMode = expansion.mode
        expansion.reload()
        guard previousMode != expansion.mode else { return }
        typing?.closeEmojiPanel()
        onLayoutChange?("restored")
    }

    /// Minimised to full keyboard and back.
    func toggleExpansion() {
        typing.closeEmojiPanel()
        expansion.toggle()
        trace?("expansion mode=\(expansion.mode == .minimised ? "minimised" : "full")")
        onLayoutChange?("toggle")
    }

    /// The dictation key's swipe down (`.minimised`) or up (`.full`); nothing when the keyboard already shows it.
    func setMode(_ mode: KeyboardMode) {
        guard mode != expansion.mode else { return }
        toggleExpansion()
    }

    /// A tap or swipe on the dictation key: counts toward hiding its hints.
    func dictationKeyUsed() {
        guard dictationKeyHints.shows else { return }
        dictationKeyHints.noteUse()
    }

    /// What the keyboard says in the word row's place while it is active: a hint, else the meeting notice or
    /// the dictation status (`dictationStatus`); nil when there is nothing to say.
    var statusText: String? {
        liveRecoveryNotice ?? hint ?? meetingNotice ?? takeStatus
            ?? (cleanup.isActive ? (cleanup.isApplying ? Self.applyingEdits : Self.cleaningUp) : nil) ?? dictationPreview ?? dictationStatus
    }
    static let cleaningUp = "Cleaning up…"
    static let applyingEdits = "Applying edits…"
    /// The row says the take's cleanup is pending or still landing: it shows a spinner too.
    var isCleaningUp: Bool { statusText == Self.cleaningUp || statusText == Self.applyingEdits }

    /// From a live take's stop until its cleanup landed in the field (`CleanupIndicator`).
    private(set) var cleanup = CleanupIndicator()
    @ObservationIgnored private var cleanupExpiry: Task<Void, Never>?
    private func updateCleanup(_ change: (inout CleanupIndicator) -> Void) {
        var next = cleanup
        change(&next)
        guard next != cleanup else { return }
        let wasActive = cleanup.isActive, since = cleanup.since
        cleanup = next
        if next.isActive, next.since != since {
            cleanupExpiry?.cancel()
            cleanupExpiry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(CleanupIndicator.limit))
                guard !Task.isCancelled else { return }
                guard let self, let runID = self.cleanup.runID else { return }
                self.updateCleanup { $0.expire(now: Date()) }
                if !self.cleanup.isActive {
                    self.queue.cancelRun(runID)
                    self.handle(self.queue.drainEvents())
                    self.liveRecoveryDismissed = false
                    self.liveRecoveryNotice = "Edits couldn't finish. Check Legato's History for the take."
                    self.syncRowTakeover()
                }
            }
        }
        if !next.isActive { cleanupExpiry?.cancel(); cleanupExpiry = nil }
        if wasActive != next.isActive {
            trace?("cleanup indicator=\(next.isActive ? 1 : 0)")
            syncRowTakeover()
        }
    }
    /// The user stopped dictating: a live run still being typed has its cleanup to come.
    private func noteStop() {
        // A staged take has no cleanup to come in the field: its remaining units show in the preview and are typed.
        guard let snapshot = liveSnapshot, !snapshot.complete, snapshot.staged != true else { return }
        updateCleanup { $0.stopped(runID: snapshot.runID, at: Date()) }
        // Keys pressed from now on wait for the take's text already heard (#268).
        queue.takeStopped(snapshot.runID)
    }
    func dismissLiveRecovery() {
        liveRecoveryDismissed = true
        liveRecoveryNotice = nil
        syncRowTakeover()
    }

    /// The held take's phase while one is held (`cleaning`, `failed`), else nil.
    private var takePhase: DictationTakePhase? {
        guard let phase = dictationPresentation.dictationTakePhase, phase != .buffering else { return nil }
        return phase
    }
    /// A failed take cleanup: the word row offers Retry and Insert as-is.
    var takeFailed: Bool { takePhase == .failed }
    /// The countdown rim over the word row (after-a-pause mode), host uptime.
    var takeCountdown: (start: Double, deadline: Double)? {
        guard let start = dictationPresentation.dictationCountdownStart, let deadline = dictationPresentation.dictationCountdownDeadline else { return nil }
        return (start, deadline)
    }
    /// The take's cleanup runs, or failed and holds the raw text: the word row says so.
    private var takeStatus: String? {
        switch takePhase {
        case .cleaning: return Self.cleaningUp
        case .failed: return "Couldn't clean up. Text held."
        default: return nil
        }
    }
    func retryTake() { sendDictationControl(.retry) }
    func insertTakeRaw() { sendDictationControl(.insertAsIs) }

    /// While dictating, the words not in the field yet take the word row's place: the one derivation of that text.
    /// A staged take (#312) shows its undelivered units, cleaned text replacing raw in place, then the speaking head, and
    /// goes on after the stop until the last unit is typed. Buffered modes show the take held so far plus the live tail.
    /// Hands the row `Self.listening` when nothing is said yet.
    var dictationPreview: String? {
        if stagedTake.runID != nil, !stagedTake.isFinished {
            if stagedTake.offeredDraft != nil { return composedPreview == nil ? nil : stagedTake.preview }
            let spoken = stagedTake.preview
            // A unit being typed keeps its start: the row anchors on the exit point, so its head is never cut away.
            let leaving = stagedTake.inFlight != nil
            // Cleared words wait out their undo window in the app: the row stays up (the undo chip is on it) with a placeholder.
            let placeholder = routeOpen ? Self.listening : (stagedTake.hasDiscarded ? Self.cleared : nil)
            return spoken.isEmpty ? placeholder : (leaving ? spoken : Self.previewTail(spoken))
        }
        guard routeOpen else { return nil }
        let tail = (dictationPresentation.dictationTail ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let spoken = [(dictationPresentation.dictationTake ?? "").trimmingCharacters(in: .whitespacesAndNewlines), tail].filter { !$0.isEmpty }.joined(separator: " ")
        return spoken.isEmpty ? Self.listening : Self.previewTail(spoken)
    }
    /// The preview's parts for the row's exit and shimmer, offsets into `dictationPreview` without its leading ellipsis.
    /// Nil unless a staged take owns the preview.
    var dictationPreviewLayout: StagedDictation.PreviewLayout? {
        guard stagedTake.runID != nil, !stagedTake.isFinished else { return nil }
        let layout = stagedTake.previewLayout
        if composedPreview != nil { return layout }
        guard !layout.text.isEmpty else { return nil }
        let shown = dictationPreview.map { $0.hasPrefix("…") ? $0.count - 1 : $0.count } ?? layout.text.count
        return layout.dropping(layout.text.count - shown)
    }

    /// Chunk mode's live passes over the open unit (`StagedDictation.openRewrites`): the preview animates each.
    var previewRewrites: Int { stagedTake.openRewrites }

    var composedPreview: StagedDictation.PreviewDraft? {
        guard let draft = stagedTake.offeredDraft, let field = document.documentID, field == liveDocumentID else { return nil }
        return draft
    }

    /// What the preview takes by what it shows: a swipe right or an insert (`previewOffersSend`), a tap or press to compose, a
    /// swipe left. Acting on it also needs Full Access (`canSendPreview`, `canComposePreview`, `canDiscardPreview`): the gestures
    /// reach the app over the link. A gesture the preview takes without it says how to turn it on (`needsFullAccess`, #347).
    var previewOffersSend: Bool {
        guard !isHoldingPreview, !stagedTake.isAwaitingPreview else { return false }
        if stagedTake.offeredDraft != nil { return composedPreview != nil }
        return stagedTake.runID != nil && (!stagedTake.complete || stagedTake.held) && !stagedTake.preview.isEmpty
    }

    var previewOffersCompose: Bool {
        previewOffersSend && !stagedTake.complete && stagedTake.inFlight == nil && stagedTake.previewDraft?.released != true
    }

    var canSendPreview: Bool { fullAccess && previewOffersSend }
    var canComposePreview: Bool { fullAccess && previewOffersCompose }

    /// A preview gesture the preview takes (`offered`) but that cannot act without Full Access: the row says how to turn it on
    /// instead of the gesture doing nothing. True when it did.
    private func needsFullAccess(_ offered: Bool, to action: String) -> Bool {
        guard offered, !fullAccess else { return false }
        trace?("preview gesture needs Full Access")
        show("To \(action), turn on Allow Full Access in Settings > General > Keyboard > Keyboards > Legato.")
        return true
    }

    private var previewAnchor: KeyboardRequest.PreviewAnchor? {
        guard let draft = composedPreview, !draft.sentByHost, let runID = stagedTake.runID, runID == liveSnapshot?.runID else { return nil }
        return .init(runID: runID, unitID: draft.unitID)
    }

    private var previewHold: (request: KeyboardRequest.PreviewHold, documentID: String?)?
    var isHoldingPreview: Bool { previewHold != nil }
    var isPreviewInstructionReady: Bool {
        guard let previewHold else { return false }
        return dictationPresentation.previewInstructionReadyID == previewHold.request.id
    }
    var previewInstructionText: String {
        guard let previewHold, let instruction = dictationPresentation.previewInstruction,
              instruction.holdID == previewHold.request.id else { return "" }
        return Self.previewTail(instruction.text)
    }

    func beginPreviewHold() -> Bool {
        // Without Full Access a press says nothing yet: it may turn into a swipe, which names its own action. A press that ends
        // in place says it (`DictationPreviewView`).
        guard canComposePreview, let runID = stagedTake.runID else { return false }
        endDraftUndo()
        let anchor = previewAnchor
        guard composedPreview == nil || anchor != nil else { return false }
        let hold = KeyboardRequest.PreviewHold(id: UUID().uuidString, runID: runID)
        previewHold = (hold, document.documentID)
        recordPreviewRequest(.beginPreviewHold, id: hold.id, runID: runID, unitID: anchor?.unitID)
        link.send(.beginPreviewHold, id: hold.id, preview: anchor, previewHold: hold)
        return true
    }

    func endPreviewHold(apply: Bool) {
        guard let hold = previewHold else { return }
        previewHold = nil
        let valid = apply && document.documentID == hold.documentID && stagedTake.runID == hold.request.runID
        let command: RequestCommand = valid ? .releasePreviewHold : .cancelPreviewHold
        recordPreviewRequest(command, id: hold.request.id, runID: hold.request.runID, unitID: previewAnchor?.unitID)
        link.send(command, id: UUID().uuidString, previewHold: hold.request)
    }

    /// A quick tap or an accessibility action composes the current draft without separate instructions.
    func composePreviewWithoutInstructions() {
        guard canComposePreview else {
            _ = needsFullAccess(previewOffersCompose, to: "clean up dictation")
            return
        }
        endDraftUndo()
        let anchor = previewAnchor
        guard composedPreview == nil || anchor != nil else { return }
        let id = UUID().uuidString
        recordPreviewRequest(.editPreview, id: id, runID: stagedTake.runID, unitID: anchor?.unitID)
        link.send(.editPreview, id: id, preview: anchor)
    }

    /// A swipe left on the preview clears what is still in it and not yet sent for cleanup: the open unit and the speaking head
    /// (`RequestCommand.discard`), or the composed draft. The app keeps the words for a short undo window (`undoDiscard`), the
    /// keyboard the draft (`draftUndoWindow`). Units already sent for cleanup, ready ones and the one being typed stay.
    var previewOffersDiscard: Bool { previewOffersSend && (composedPreview != nil || stagedTake.hasDiscardable) }
    var canDiscardPreview: Bool { fullAccess && previewOffersDiscard }

    struct PreviewExit: Equatable, Identifiable {
        enum Direction: Equatable { case left, right }
        let id = UUID()
        let text: String
        let direction: Direction
        let reservesUndo: Bool
    }

    private(set) var previewExit: PreviewExit?

    private func showPreviewExit(_ text: String, direction: PreviewExit.Direction) {
        guard !UIAccessibility.isReduceMotionEnabled, !text.isEmpty else { return }
        previewExit = PreviewExit(text: Self.previewTail(text), direction: direction, reservesUndo: canUndoDiscard)
    }

    func finishPreviewExit(_ id: UUID) {
        if previewExit?.id == id { previewExit = nil }
    }

    private var discardablePreviewText: String {
        if let composedPreview { return composedPreview.text }
        guard let layout = dictationPreviewLayout else { return "" }
        let kept = max(layout.leaving.upperBound, layout.kept)
        return String(layout.text.dropFirst(kept)).trimmingCharacters(in: .whitespaces)
    }

    func discardPreview() {
        guard canDiscardPreview else {
            _ = needsFullAccess(previewOffersDiscard, to: "clear dictation")
            return
        }
        endDraftUndo()
        let cleared = discardablePreviewText
        if composedPreview != nil {
            trace?("preview swiped left: discard draft")
            stagedTake.discardPreviewDraft()
            showPreviewExit(cleared, direction: .left)
            startDraftUndo()
            syncRowTakeover()
            return
        }
        showPreviewExit(cleared, direction: .left)
        trace?("preview swiped left: discard")
        stagedTake.clearOpen()
        link.send(.discard, id: UUID().uuidString)
        // If the app never answers (nothing to discard, a slow link) the words come back rather than stay hidden.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.clearAnswerWait)
            self?.stagedTake.endClear()
        }
    }
    /// How long a cleared preview stays hidden without the app's answer: the recognizer's cut can take up to `sendCutWait` (1.5 s). An estimate.
    static let clearAnswerWait = Duration.milliseconds(2000)

    /// The undo chip is offered while cleared words wait out their undo window: a discarded unit in the latest snapshot (the app's
    /// window is open) or a draft swiped away here (`draftUndoWindow`).
    var canUndoDiscard: Bool { stagedTake.runID != nil && stagedTake.hasDiscarded && fullAccess }

    /// The undo puts the cleared words back in the preview as they were: the app reopens its discarded unit, the keyboard shows its
    /// draft again. Nothing is typed.
    func undoDiscard() {
        guard canUndoDiscard else { return }
        if stagedTake.previewDraft?.discarded == true {
            trace?("preview undo discard draft")
            draftUndoWindow?.cancel(); draftUndoWindow = nil
            stagedTake.undoDraftDiscard()
            syncRowTakeover()
            return
        }
        trace?("preview undo discard")
        link.send(.undoDiscard, id: UUID().uuidString)
    }

    /// A draft swiped away waits out its undo window here (`StagedDictation.discardPreviewDraft`); the app never kept it.
    @ObservationIgnored private var draftUndoWindow: Task<Void, Never>?

    private func startDraftUndo() {
        draftUndoWindow?.cancel()
        draftUndoWindow = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(LiveDictationRun.discardUndoSeconds))
            guard !Task.isCancelled else { return }
            self?.endDraftUndo()
        }
    }

    /// The draft's window ends: at its time, at the next preview gesture, or when the keyboard hides. The draft is dropped, the
    /// app hears it was handled and delivery goes on behind it.
    private func endDraftUndo() {
        draftUndoWindow?.cancel(); draftUndoWindow = nil
        guard stagedTake.expireDraftDiscard() else { return }
        trace?("preview draft discard final")
        acknowledgeStaged()
        driveStaged()
        syncRowTakeover()
    }

    /// A swipe right inserts the composed draft or sends the pending speech without cleanup (`RequestCommand.sendRaw`).
    func previewSwiped() {
        guard canSendPreview else {
            _ = needsFullAccess(previewOffersSend, to: "insert dictation")
            return
        }
        endDraftUndo()
        if composedPreview != nil {
            guard !document.isSecureTextEntry, !draftEvidence.isPending else {
                show("Return to the original text field to insert this draft.")
                return
            }
            if stagedTake.hasPreviewContinuation || liveSnapshot?.paused == true, let anchor = previewAnchor {
                stagedTake.resume()
                link.send(.sendRaw, id: UUID().uuidString, preview: anchor)
                return
            }
            stagedTake.resume()
            stagedTake.releasePreview()
            acknowledgeStaged()
            driveStaged()
            syncRowTakeover()
            return
        }
        trace?("preview swiped: send raw")
        sendPreview(.sendRaw)
    }

    /// Held delivery (`holdStaged`) resumes here. An active take also sends pending speech to the app as raw words.
    private func sendPreview(_ command: RequestCommand) {
        if stagedTake.held {
            stagedTake.resume()
            acknowledgeStaged()
            driveStaged()
            syncRowTakeover()
        }
        if !stagedTake.complete { link.send(command, id: UUID().uuidString) }
    }
    static let listening = "Listening…"
    /// The preview's placeholder while cleared words wait out their undo window and nothing else is in it.
    static let cleared = "Cleared"
    /// Only the end of a long text is kept (cut at a word), so the row renders a bounded text and keeps the newest words. The
    /// preview scrolls, so this is generous (about two thousand words); an estimate of what a take ever holds unsent.
    static let previewCharacters = 4000
    static func previewTail(_ text: String) -> String {
        guard text.count > previewCharacters else { return text }
        let tail = text.suffix(previewCharacters)
        guard let space = tail.firstIndex(where: \.isWhitespace) else { return "…" + tail }
        return "…" + tail[tail.index(after: space)...]
    }
    /// The preview area shows the dictation preview: left aligned, scrollable, anchored on its newest words (`DictationPreviewView`).
    var isShowingPreview: Bool { dictationPreview.map { $0 == statusText } ?? false }

    /// A dictation or a Refine is running: the word row is taken over and undo and redo wait.
    var runActive: Bool {
        if pendingRemoteStartID != nil { return true }
        guard let host, now.timeIntervalSince(host.beatAt) < LinkChannel.beatFreshness else { return false }
        return host.phase != .idle || host.preparingRequestID != nil
    }

    /// Tells the word row what has taken it over (status or run), so it pauses and takes up again.
    private func syncRowTakeover() {
        wordRow.setTakeover(status: statusText, running: runActive)
    }

    /// The harness's fixed words (`LegatoHarnessSuggestions`): shown whatever is typed.
    func pinSuggestions(_ words: [String]) { wordRow.pin(words) }

    /// A slot of the word row was tapped (`rank` 0 is the best suggestion).
    func suggestionTapped(rank: Int) { wordRow.tapped(rank: rank) }
    func suggestionTap(rank: Int) -> SuggestionTap? { wordRow.tapIdentity(rank: rank) }
    func suggestionTapped(_ tap: SuggestionTap) { wordRow.tapped(tap) }

    /// While the app records a meeting dictation is blocked, and the keyboard says why instead of offering to
    /// dictate. Believed only while the app keeps beating: an app that died mid-meeting leaves the flag behind.
    var meetingNotice: String? { host?.meetingNotice(now: Date()) }

    private(set) var dictationPresentation = DictationStatus()
    /// The last dictation notice (`dictationNoticeID`) already shown; the first publication seen only sets it.
    @ObservationIgnored private var seenDictationNoticeID: Int?
    /// The presence the app follows: visibility, field and the text before the cursor that the dictated lines are
    /// cleaned against (never from a secure field).
    private func writePresence(notify: Bool) {
        let context = fullAccess && !document.isSecureTextEntry ? typing.contextBefore : nil
        link.writePresence(visible: true, notify: notify, documentID: document.documentID, surface: .typing, contextBefore: context,
                           styleField: draftEvidence.isPending ? nil : styleField)
    }
    /// The host is sending audio somewhere (`dictation` or `agent`): the mic key stops it.
    var routeOpen: Bool { dictationPresentation.audioRoute != .idle }
    @ObservationIgnored private var statusPoll: Task<Void, Never>?
    @ObservationIgnored private var seenFieldCleanupOutcome: CleanupFieldOutcome?
    private let statusLink = UserDefaultsLinkStore().map { DictationStatusLink(store: LinkStore($0)) }
    func sendDictationControl(_ action: DictationControl.Action) {
        guard fullAccess else { show("Allow Full Access to connect to Legato."); return }
        statusLink?.send(.init(action: action))
    }
    private func pollDictationStatus() {
        guard let value = statusLink?.read(), value != dictationPresentation else { return }
        if let id = value.dictationNoticeID, let seen = seenDictationNoticeID, id != seen, let text = value.dictationNotice { show(text) }
        seenDictationNoticeID = value.dictationNoticeID ?? seenDictationNoticeID
        let wasOpen = routeOpen
        dictationPresentation = value
        if let runID = value.speechRunID, let active = value.speechActivity {
            queue.setSpeaking(active, runID: runID)
            pump()
        }
        if let outcome = value.fieldCleanupOutcome, outcome != seenFieldCleanupOutcome {
            seenFieldCleanupOutcome = outcome
            if outcome.runID == liveSnapshot?.runID, document.documentID == liveDocumentID,
               outcome.at >= liveRecoveryNoticeAt {
                // A scoped field result supersedes the earlier transcript region's refusal.
                // Never clear a different take's or a different field's recovery notice.
                liveRecoveryNotice = outcome.status.notice
                liveRecoveryDismissed = outcome.status.notice == nil
                updateCleanup { $0.clear() }
            }
        }
        if wasOpen, !routeOpen { noteStop() }
        syncRowTakeover()
    }
    private func dictationStatusArrived() {
        guard isVisible, !isTornDown else { return }
        pollDictationStatus()
    }
    // MARK: Visibility

    /// The keyboard came on screen: beat presence once a second, and catch up with a run in progress.
    func appeared() {
        guard !isTornDown else { return }
        // UIKit can call `viewWillAppear` again with no disappearance between (an interrupted dismissal, a slow first launch):
        // that is the same appearance, and a take begun meanwhile is this keyboard's.
        let wasVisible = isVisible
        if !wasVisible {
            liveAppearance += 1
            #if DEBUG || LEGATO_INTERNAL
            // A Darwin note can reach a hidden controller before the first visible poll sees the same revision.
            previewDiagnosticCursor = PreviewDiagnosticCursor()
            #endif
        }
        isVisible = true
        observeLink()
        recordPreviewLifecycle(.willAppear)
        statusPoll?.cancel()
        statusPoll = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.pollDictationStatus()
                self.receiveLiveDictation()
                self.driveStaged()
                self.receiveInstruction()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        if !wasVisible { ignorePublishedRun() } else if let published = link.readLiveDictation(), !published.complete {
            noteLive(published, "appear", detail: "again", once: false)
        }
        // A return from the app is a new attempt, even before the previous tap's URL-settle timer.
        openAppRequestID = UUID().uuidString
        refreshPreferences()
        refreshTraits()
        typing.appeared()
        wordRow.appeared()
        writePresence(notify: true)
        trace?("visible value=1")
        heartbeat?.cancel()
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(LinkChannel.presenceInterval))
                guard !Task.isCancelled, let self else { return }
                self.beat()
            }
        }
        correctionPoll?.cancel()
        correctionPoll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, let self else { return }
                self.observeCorrections()
            }
        }
        hostDidChange()
    }

    func disappeared() {
        guard isVisible else { return }
        endPreviewHold(apply: false)
        #if DEBUG || LEGATO_INTERNAL
        endFieldProbe()
        #endif
        correctionPoll?.cancel(); correctionPoll = nil
        isVisible = false
        recordPreviewLifecycle(.didDisappear)
        // A draft swiped away is final once the keyboard hides: the app's receipt says it was handled, so it is not shown again.
        endDraftUndo()
        if let snapshot = liveSnapshot, snapshot.staged == true, stagedTake.runID == snapshot.runID {
            // A staged take survives a hide (#343): its units, the run and following it are kept, and the preview shows them
            // again when the keyboard comes back. Only work in flight to the field stops (`stopStagedDelivery`).
            stopStagedDelivery()
        } else if let snapshot = liveSnapshot, !snapshot.complete || snapshot.version != liveAckedVersion || !queue.isIdle {
            // Safari's Next/Previous accessory can cycle keyboard visibility before the new field reports its ID.
            // Remember only this controller's known interrupted take; an arbitrary old publication is still ignored.
            blockLiveRun(snapshot, reason: .hidden)
        }
        fieldOperationCancelled = true
        if let id = activeInstructionID { link.cancelInstruction(id) }
        // Nothing is left on its way to a field the keyboard no longer sees: pending edits report as dropped.
        resetQueue(reason: "hidden")
        statusPoll?.cancel(); statusPoll = nil
        remoteRequestID = nil
        pendingRemoteStartID = nil
        stopTicker()
        isVisible = false
        sessionSpan.broken()
        wordRow.interruptTyping()
        typing.disappeared()
        heartbeat?.cancel()
        heartbeat = nil
        link.stopObserving()
        link.writePresence(visible: false, notify: true)
        trace?("visible value=0")
    }

    /// The keyboard is going away for good (its view controller is being released): stop listening to the
    /// app and cancel everything that runs, so that a controller kept alive a moment longer by a view or a
    /// pending notification does nothing.
    func tearDown() {
        guard !isTornDown else { return }
        if isVisible { disappeared() }
        isTornDown = true
        recordPreviewLifecycle(.controllerTornDown)
        stopTicker()
        link.stopObserving()
        heartbeat?.cancel()
        hintTimeout?.cancel()
        typing.disappeared()
    }

    private func beat() {
        writePresence(notify: false)
        reloadHost()
    }

    /// The field, its traits or the cursor changed (a new field, another return key, a tap in the text): the
    /// extension's `textDidChange` and `selectionDidChange` both come here.
    /// Opaque host selections can keep the same windows and report no selectedText. Preserve
    /// this external-event provenance before ordinary reconciliation could mistake it for a caret.
    #if DEBUG || LEGATO_INTERNAL
    @ObservationIgnored private var nativeTextChangeCount = 0
    @ObservationIgnored private var nativeSelectionChangeCount = 0
    #endif

    func textDidChange() {
        #if DEBUG || LEGATO_INTERNAL
        nativeTextChangeCount += 1
        traceProbe("text")
        #endif
        observeDraftBoundary()
        if !isFieldBusy, !draftEvidence.isPending {
            let idleMs = lastStepAt.map { Self.milliseconds(ContinuousClock.now - $0) } ?? 0
            observeIdentity()
            queue.observe(currentReport, callback: .text, hasText: document.hasText, elapsedSinceLastStepMs: idleMs)
        }
        documentDidChange(callback: true)
    }

    func selectionDidChange() {
        #if DEBUG || LEGATO_INTERNAL
        nativeSelectionChangeCount += 1
        traceProbe("selection")
        #endif
        observeDraftBoundary()
        if !isFieldBusy, !draftEvidence.isPending {
            let idleMs = lastStepAt.map { Self.milliseconds(ContinuousClock.now - $0) } ?? 0
            observeIdentity()
            queue.observe(currentReport, callback: .selection, hasText: document.hasText, elapsedSinceLastStepMs: idleMs)
        }
        documentDidChange(callback: true)
    }

    /// The bound field reports a new document identity: the same field when its report shows the shadow (Notes and
    /// Safari issue a new identity when a field becomes empty, WhatsApp once with no visible cause; `FieldQueue.observe`).
    /// Then the queue, its history and the take stay; otherwise `syncQueueField` starts over as for a new field.
    private func observeIdentity() {
        guard !draftEvidence.isPending else { return }
        let id = document.documentID
        guard let bound = queueDocumentID, id != nil, id != bound, queue.seeded else { return }
        let observation = queue.observe(currentReport, callback: .identity, hasText: document.hasText)
        handle(queue.drainEvents())
        guard observation != .seam else { return }
        queueDocumentID = id
        if lastDocumentID == bound { lastDocumentID = id }
        if liveDocumentID == bound { liveDocumentID = id }
        var entry = EditJournal.Entry(t: Self.uptimeMs, kind: .field, field: id)
        entry.reason = "identity-kept"
        entry.detail = "\(observation)"
        journal.write(entry)
    }

    func documentDidChange(callback: Bool = false) {
        if let previewHold, previewHold.documentID != document.documentID { endPreviewHold(apply: false) }
        #if DEBUG || LEGATO_INTERNAL
        if probeLease != nil, document.documentID != probeFieldID || document.isSecureTextEntry { endFieldProbe() }
        #endif
        observeDraftBoundary()
        // A walk moves the cursor on purpose: nothing of it is the user's. The queue's own ops come back here too; it
        // reads them from the next report.
        if isFieldBusy {
            if document.selectedText?.isEmpty == false { fieldOperationCancelled = true }
            return
        }
        if isVisible, !pumping { writePresence(notify: false) }
        refreshTraits()
        typing.documentChanged()
        trackContext()
        pump(callback: callback)
    }

    /// A new field starts over (no history, no row); a cursor move or text change the keyboard didn't make
    /// closes the typing group and what was typed so far is learned, and the word row looks at the word there.
    private func trackContext() {
        bindSuggestionField()
        if wordRow.contextChanged() {
            queue.history.cursorMoved()
            wordRow.interruptTyping()
        }
        // Text typed, pasted or moved past by anything but this keyboard (a hardware keyboard, a tap): the session text no
        // longer ends at the cursor, and an instruction must read the field again rather than trust it.
        if !sessionSpan.text.isEmpty, queue.isIdle,
           !OwnEditEcho.isSame(expected: sessionSpan.text, reported: document.contextBefore) {
            sessionSpan.broken()
            trace?("session ended by a change outside the keyboard")
        }
    }

    /// Bind before writing the first key: its UIKit echo belongs to this field too.
    private func bindSuggestionField() {
        let id = document.documentID
        if id != lastDocumentID {
            sessionSpan.broken()
            typing.closeEmojiPanel()
            lastDocumentID = id
            queue.history.clear()
            lastDictationTexts = [] // the dictation belongs to the field it landed in
            syncHistory()
            wordRow.fieldChanged()
        }
    }

    /// Reads the field's traits; only changed values are stored, so the keys redraw only when needed.
    func refreshTraits() {
        offersAutoFillSwitch = AutoFillHandoff.offersAction(contentType: AutoFillContentType.semanticName(for: document.textContentType))
        if returnKeyType != document.returnKeyType { returnKeyType = document.returnKeyType }
        if keyboardType != document.keyboardType { keyboardType = document.keyboardType }
        let capitalization = AutoCapitalizationType(rawValue: document.autocapitalizationType.rawValue) ?? .none
        if autocapitalization != capitalization { autocapitalization = capitalization }
        if enablesReturnKeyAutomatically != document.enablesReturnKeyAutomatically {
            enablesReturnKeyAutomatically = document.enablesReturnKeyAutomatically
        }
        if hasText != document.hasText { hasText = document.hasText }
        let style: UIUserInterfaceStyle =
            switch document.keyboardAppearance {
            case .dark: .dark
            case .light: .light
            default: .unspecified
            }
        if appearance != style { appearance = style }
    }

    // MARK: Host state

    private func reloadHost() {
        now = Date()
        let latest = link.readHost()
        if latest != host { host = latest }
        syncRowTakeover()
    }

    private func hostDidChange() {
        guard !isTornDown else { return }
        reloadHost()
    }

    // MARK: Field queue

    @ObservationIgnored private var draftRecheck: Task<Void, Never>?
    @ObservationIgnored private var blankProbeTask: Task<Void, Never>?
    @ObservationIgnored private var blankProbeTaskID: UUID?
    @ObservationIgnored private var blankProbeLease: UUID?
    @ObservationIgnored private var blankProbeAttempted = false
    @ObservationIgnored private var unverifiedBlankProbeOrigin: FieldQueue.BlankLineProbe?
    @ObservationIgnored private var verifiedBlankProbeReturn: FieldQueue.Report?

    /// Animation-only and bounded cursor-read polling retain their existing cadence.
    /// Active field work checks every 5 ms; confirmations and host settlement remain the queue's responsibility.
    private static let tickInterval = Duration.milliseconds(33)
    private static let activeQueueTickInterval = Duration.milliseconds(5)

    /// The text before the user's cursor as the queue will leave it: what producers (typed lines, host text) plan against.
    private var queueContextBefore: String { queue.seeded ? queue.projectedBefore : shown(document.contextBefore) }

    /// A blank proxy window only ends a draft after it stays empty. A returning window must locate the
    /// same draft before its automation resumes. Run this even during a cursor walk. A proxy with no field bound
    /// (`documentID` nil: Reminders' editor resigns some 400 ms before the keyboard leaves) is no evidence: the draft was not
    /// sent, and a staged take kept across the hide must not end as if it was (`DraftEvidence.Decision.unbound`).
    private func observeDraftBoundary() {
        guard blankProbeLease == nil else { return }
        let report = currentReport, hasText = document.hasText, time = Self.uptimeMs
        let confirmation = queue.draftConfirmationMs
        let decision = draftEvidence.observe(report, hasText: hasText, ownsEmpty: queue.ownsEmptyReport,
                                             nowMs: time, confirmationMs: confirmation, bound: document.documentID != nil)
        switch decision {
        case .unbound:
            // A returning field is observed again; until then nothing is rechecked.
            draftRecheck?.cancel(); draftRecheck = nil
        case .unchanged, .emptiedByKeyboard:
            draftRecheck?.cancel(); draftRecheck = nil
            blankProbeAttempted = false
            unverifiedBlankProbeOrigin = nil
            verifiedBlankProbeReturn = nil
            // The person deleted the field by hand (#347): not a send. The draft, a staged take and its preview go on, and the
            // next unit starts the empty field.
            if decision == .emptiedByKeyboard {
                stagedTake.fieldEmptied()
                trace?("field emptied by the keyboard: draft kept")
            }
        case .pending:
            if !blankProbeAttempted, cursorReadID != nil || isFieldBusy {
                // A previous reader can leave the native caret at a position the queue never verified.
                blankProbeAttempted = true
            }
            let unfinishedTake = liveSnapshot.map { $0.complete && $0.version != liveAckedVersion } ?? false
            let workNeedsEvidence = queue.hasOwnWork || queue.hasOpInFlight || queue.recoveryRequest != nil || unfinishedTake
            let boundOpaqueHold = hasText && !isFieldBusy && cursorReadID == nil && workNeedsEvidence
            let wait = draftEvidence.recheckAfterMs(nowMs: time, confirmationMs: confirmation, includingOpaque: boundOpaqueHold)
            beginBlankLineProbe()
            if hasText, blankProbeTask == nil, unverifiedBlankProbeOrigin != nil || (boundOpaqueHold && wait == 0) {
                preserveUnverifiedDraft()
                return
            }
            if draftRecheck == nil, let wait {
                draftRecheck = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(max(1, Int(wait.rounded(.up)))))
                    guard !Task.isCancelled, let self, !self.isTornDown else { return }
                    self.draftRecheck = nil
                    self.documentDidChange()
                }
            }
        case .resumed:
            draftRecheck?.cancel(); draftRecheck = nil
            let originRestored = unverifiedBlankProbeOrigin?.confirmsOrigin(report) ?? true
            let verifiedByProbe = verifiedBlankProbeReturn == report
            blankProbeAttempted = false
            unverifiedBlankProbeOrigin = nil
            verifiedBlankProbeReturn = nil
            if document.documentID != queueDocumentID || !originRestored || (!verifiedByProbe && !queue.recognizesDraft(report)) {
                preserveUnverifiedDraft()
            }
        case .cleared:
            draftRecheck?.cancel(); draftRecheck = nil
            if unverifiedBlankProbeOrigin != nil, let snapshot = liveSnapshot { blockLiveRun(snapshot, reason: .draftCleared) }
            // The reset releases every tracker. Settle the last observed edit and its blank boundary first.
            if styleField != nil, !hasText, report.before.isEmpty, report.after.isEmpty, report.selected == nil {
                correctionCapture?.recordDiagnosticBoundary()
            }
            // A paused take kept across the send (`forgetLiveRun`) types its next unit into the empty field.
            stagedTake.fieldEmptied()
            finishDraft(reason: .draftCleared)
        }
    }

    private func preserveUnverifiedDraft() {
        if let snapshot = liveSnapshot { blockLiveRun(snapshot, reason: .draftUnverified) }
        finishDraft(reason: .draftUnverified)
    }

    private func beginBlankLineProbe() {
        guard !blankProbeAttempted, blankProbeTask == nil, isVisible, !isTornDown, !isFieldBusy,
              cursorReadID == nil, !queue.paused, queue.hasOwnWork || queue.recoveryRequest != nil,
              let field = document.documentID, field == queueDocumentID, !document.isSecureTextEntry,
              document.selectedText?.isEmpty != false, let probe = queue.blankLineProbe() else { return }
        blankProbeAttempted = true
        let draft = draftID, taskID = UUID()
        blankProbeTaskID = taskID
        blankProbeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.blankProbeTaskID == taskID {
                    self.blankProbeTask = nil
                    self.blankProbeTaskID = nil
                }
            }
            guard self.draftEvidence.isPending, self.draftID == draft, self.document.documentID == field,
                  self.queue.blankLineProbe() == probe, !self.queue.paused, self.cursorReadID == nil,
                  let lease = await self.pauseQueue() else { return }
            defer {
                if self.blankProbeLease == lease { self.blankProbeLease = nil }
                self.resumeQueue(lease)
            }
            guard self.draftEvidence.isPending, self.draftID == draft, self.document.documentID == field,
                  self.queue.blankLineProbe() == probe else { return }
            self.blankProbeLease = lease
            self.fieldOperationCancelled = false

            @MainActor func stillOwnsCaret() -> Bool {
                !Task.isCancelled && self.isVisible && !self.isTornDown && self.draftID == draft
                    && self.document.documentID == field && !self.document.isSecureTextEntry
                    && self.document.selectedText?.isEmpty != false && !self.fieldOperationCancelled
                    && !self.queue.hasUserInput && !self.queue.hasOpInFlight && self.cursorReadID == lease
                    && self.queue.ownsRead
            }
            guard stillOwnsCaret() else { return }
            // Suppress ordinary draft observation while this lease visits the neighboring line.
            self.unverifiedBlankProbeOrigin = probe
            self.journalBlankProbe("attempted", field: field)
            var outcome = "interrupted"
            defer { self.journalBlankProbe(outcome, field: field) }
            self.dispatch(.move(probe.units), reading: true)
            guard await self.verifyBlankProbeWindow(stillOwnsCaret, matching: probe.confirmsLandmark) != nil else {
                if stillOwnsCaret() { outcome = "landmark-unconfirmed" }
                return
            }
            guard stillOwnsCaret() else { return }
            self.dispatch(.move(-probe.units), reading: true)
            if let returned = await self.verifyBlankProbeWindow(stillOwnsCaret, matching: probe.confirmsOrigin) {
                self.verifiedBlankProbeReturn = returned
                outcome = "restored"
            } else if stillOwnsCaret() {
                outcome = "return-unconfirmed"
            }
        }
    }

    private func journalBlankProbe(_ outcome: String, field: String) {
        var entry = EditJournal.Entry(t: Self.uptimeMs, kind: .read, field: field)
        entry.reason = "blank-line-probe"
        entry.detail = outcome
        journal.write(entry)
    }

    private func verifyBlankProbeWindow(_ stillOwnsCaret: @MainActor () -> Bool, matching: (FieldQueue.Report) -> Bool) async -> FieldQueue.Report? {
        // Divide the response budget between the outward and return moves. Typing can cancel on any sample.
        let samples = Int(FieldEditCoordinator.inputResponseTargetMs) / (2 * FieldReader.walkSettleMs)
        var previous: FieldQueue.Report?
        for _ in 0..<samples {
            try? await Task.sleep(for: .milliseconds(FieldReader.walkSettleMs))
            guard stillOwnsCaret() else { return nil }
            let report = currentReport
            if previous == report { return report }
            previous = matching(report) ? report : nil
        }
        return nil
    }

    private func finishDraft(reason: LiveEndReason) {
        let directInput = document.documentID != nil && document.documentID == queueDocumentID && !document.isSecureTextEntry
            ? queue.pendingDirectInput : []
        endingDraft = true
        defer { endingDraft = false }
        fieldOperationCancelled = true
        if let id = activeInstructionID { link.cancelInstruction(id) }
        for instructionID in magicEditIDs.values { link.cancelInstruction(instructionID) }
        // Let the reset deliver each outstanding edit's drop and its committed recovery text.
        forgetLiveRun(reason: reason)
        resetQueue(reason: reason.rawValue)
        draftID = UUID().uuidString
        fieldRead = nil
        sessionSpan.broken()
        for input in directInput { enqueue(input) }
        trace?("field draft ended reason=\(reason.rawValue)")
    }

    private var currentReport: FieldQueue.Report {
        .init(before: shown(document.contextBefore), after: shown(document.contextAfter), selected: document.selectedText)
    }

    /// The queue belongs to the field the keyboard edits now: a new field starts it over (what was pending for the old
    /// one is dropped and reported), and its settings follow the field.
    private func syncQueueField() {
        guard !draftEvidence.isPending else { return }
        observeIdentity()
        bindSuggestionField()
        let id = document.documentID
        if id != queueDocumentID {
            // A take still going that typed nothing yet goes to the field the user is in now, at its caret (as on the Mac).
            var rebound: LiveDictationSnapshot?
            if queueDocumentID != nil {
                if let snapshot = liveSnapshot, liveDocumentID != id {
                    if !liveTypedRunIDs.contains(snapshot.runID), !snapshot.complete { rebound = snapshot } else { blockLiveRun(snapshot, reason: .field) }
                }
                resetQueue(reason: "field")
            }
            draftID = UUID().uuidString
            draftEvidence = .init()
            draftRecheck?.cancel(); draftRecheck = nil
            queueDocumentID = id
            journal.write(.init(t: Self.uptimeMs, kind: .field, field: id))
            if let rebound {
                liveDocumentID = id
                trace?("live run rebound to the focused field")
                // A staged take typed nothing yet: its next unit goes to this field (`driveStaged`).
                if rebound.staged != true { enqueue(rebound) }
            }
        }
        queue.config.movesByCharacters = charactersField != nil && charactersField == id
        queue.config.capitalization = autocapitalization
        queue.config.canReadAround = true
        queue.config.prioritizeSpeech = true
        // Every chunk enters as a fast character burst (`ChunkEntrance`); Reduce Motion writes it whole.
        queue.config.chunkEntrance = !UIAccessibility.isReduceMotionEnabled
    }

    /// Drops everything pending (each edit's owner hears that it was dropped) and forgets the model.
    private func resetQueue(reason: String) {
        draftRecheck?.cancel(); draftRecheck = nil
        draftEvidence = .init()
        blankProbeTask?.cancel(); blankProbeTask = nil; blankProbeTaskID = nil
        blankProbeLease = nil; blankProbeAttempted = false; unverifiedBlankProbeOrigin = nil
        verifiedBlankProbeReturn = nil
        recoveryTask?.cancel(); recoveryTask = nil; recoveryTaskID = nil
        cursorReadID = nil
        styleKey = nil
        correctionCapture?.reset()
        // The field changed or the keyboard went away: nothing more of a take's cleanup lands here.
        updateCleanup { $0.clear() }
        // What was learned about the host goes with the field; a sent or cleared draft is the same field.
        let learned = queue.host.summary
        queue.reset(keepingHost: reason == "draft-cleared")
        var entry = EditJournal.Entry(t: Self.uptimeMs, kind: .reset, field: queueDocumentID)
        entry.reason = reason
        entry.detail = learned
        journal.write(entry)
        handle(queue.drainEvents())
        lastJournaledReport = nil
    }

    private func enqueue(_ input: FieldQueue.Input) {
        syncQueueField()
        armCorrections()
        queue.enqueue(input)
        var entry = EditJournal.Entry(t: Self.uptimeMs, kind: .input, field: queueDocumentID)
        entry.input = input
        journal.write(entry)
    }

    private func enqueue(_ edit: FieldQueue.Edit, user: Bool = false, completion: ((FieldQueue.Event?) -> Void)? = nil) {
        syncQueueField()
        if user { armCorrections() }
        if let completion { editCompletions[edit.id] = completion }
        queue.enqueue(edit, user: user)
        var entry = EditJournal.Entry(t: Self.uptimeMs, kind: .edit, field: queueDocumentID)
        entry.edit = edit; entry.user = user
        journal.write(entry)
    }

    private func enqueue(_ snapshot: LiveDictationSnapshot) {
        syncQueueField()
        queue.enqueue(snapshot)
        var entry = EditJournal.Entry(t: Self.uptimeMs, kind: .live, field: queueDocumentID)
        entry.run = snapshot.runID; entry.snapshot = snapshot
        journal.write(entry)
    }

    private func markRead(_ id: String) {
        syncQueueField()
        queue.markRead(id)
        var entry = EditJournal.Entry(t: Self.uptimeMs, kind: .read, field: queueDocumentID)
        entry.id = id
        journal.write(entry)
    }

    private static var uptimeMs: Double { ProcessInfo.processInfo.systemUptime * 1000 }

    /// What keeps the queue from stepping, journaled when it changes: a take that types nothing is otherwise silent.
    @ObservationIgnored private var lastHold: String?
    private func noteHold(_ reason: String?, detail: String? = nil) {
        guard reason != lastHold else { return }
        lastHold = reason
        var entry = EditJournal.Entry(t: Self.uptimeMs, kind: .hold, field: queueDocumentID)
        entry.reason = reason ?? "released"
        #if DEBUG || LEGATO_INTERNAL
        let probing = probeLease != nil
        #else
        let probing = false
        #endif
        entry.detail = detail ?? "idle=\(queue.isIdle) cursorRead=\(cursorReadID != nil) probe=\(probing) live=\(liveRunning)"
        journal.write(entry)
    }

    /// Steps the queue against the field's report and carries out the op it hands over. Not reentrant (the field's
    /// change notes during an op come back here); paused while a walk reads the field.
    /// `callback`: called for a host callback (`textDidChange`, `selectionDidChange`); the first step's report comes with
    /// it. The ticker's and the queue's own reads are not callbacks (a chunk's check waits for its move's callback).
    private func pump(callback: Bool = false) {
        guard !pumping else { return }
        guard !isTornDown, isVisible, !isFieldBusy, !queue.ownsRead, document.documentID != nil, !document.isSecureTextEntry else {
            noteHold(isTornDown ? "tornDown" : !isVisible ? "hidden" : isReadingField ? "reading" : isNudging ? "nudging"
                     : queue.ownsRead ? "ownsRead" : document.documentID == nil ? "noDocument" : "secure")
            return
        }
        if queue.paused { noteHold("paused") } else if lastHold != "queue" { noteHold(nil) }
        pumping = true
        defer { pumping = false }
        observeDraftBoundary()
        syncQueueField()
        let now = ContinuousClock.now
        var elapsed = lastStepAt.map { Self.milliseconds(now - $0) } ?? 0
        lastStepAt = now
        // A chunk's ops go out back to back within one pump: hops, a delete run, an insert, the hop back.
        for iteration in 0..<16 {
            observeDraftBoundary()
            let report = currentReport
            if let key = styleKey, key.sent, key.expected == report {
                styleKey = nil
                if key.field == styleField { styleLog?.record(key.event) }
            }
            let hostCallback = callback && iteration == 0
            let action = queue.step(report: report, elapsedMs: elapsed, callback: hostCallback,
                                    awaitingDraftEvidence: draftEvidence.isPending)
            elapsed = 0
            let events = queue.drainEvents()
            if hostCallback || report != lastJournaledReport || !events.isEmpty {
                var entry = EditJournal.Entry(t: Self.uptimeMs, kind: .step, field: queueDocumentID)
                entry.report = report
                entry.callback = hostCallback
                entry.awaitingDraftEvidence = draftEvidence.isPending ? true : nil
                entry.action = switch action { case .send: "send"; case .wait: "wait"; case .idle: "idle" }
                journal.write(entry)
                lastJournaledReport = report
            }
            // Waiting for a confirmation between ops is the queue's normal pace: only a held queue is worth a line.
            if case .send = action { noteHold(nil) } else if !queue.isIdle, queue.hasUnverifiedInput {
                noteHold("queue", detail: "unverifiedInput=\(queue.hasUnverifiedInput) paused=\(queue.paused) \(queue.debugState)")
            }
            handle(events)
            guard case .send(let op) = action else { break }
            dispatch(op)
            // Planning a diff can take tens of milliseconds. None of that time was spent in the host: the
            // confirmation clock starts only after the OS received this operation.
            queue.operationDispatched()
            lastStepAt = ContinuousClock.now
        }
        if let open = queue.openRegion { sessionSpan.track(runID: open.runID, anchor: open.anchor, region: open.text) }
        startTickerIfNeeded()
        // A recovery request may replace the one a running task captured while homing.
        // Schedule from pending state as well as its one-shot event.
        beginQueueRecovery()
    }

    /// What the queue reports: acknowledgements, drops and the live run's progress go to their owners.
    /// The sole physical mutation point. Queue steps own writes; field readers borrow the cursor through the same
    /// coordinator and may only move it. The wrappers used by FieldReader never mutate the document themselves.
    private func dispatch(_ op: ShadowOp, reading: Bool = false) {
        if reading {
            guard queue.ownsRead, !draftEvidence.isPending || (blankProbeLease != nil && blankProbeLease == cursorReadID),
                  case .move = op else { return }
        } else {
            guard !queue.ownsRead, queue.hasOpInFlight else { return }
        }
        apply(op)
    }

    private func apply(_ op: ShadowOp) {
        switch op {
        case .move(let units): document.adjustTextPosition(byCharacterOffset: units)
        case .deleteBackward(let count): for _ in 0..<count { document.deleteBackward() }
        case .insert(let text): document.insert(text)
        }
    }

    private func handle(_ events: [FieldQueue.Event]) {
        guard !events.isEmpty else { return }
        journal.write(EditJournal.entries(for: events, t: Self.uptimeMs, field: queueDocumentID))
        for event in events {
            switch event {
            case .sent(let op, let lane):
                if styleKey?.dispatched(op, lane: lane) == false { styleKey = nil }
                if lane != .user, case .insert(let piece) = op, stagedTake.inFlight != nil {
                    // A piece of the staged unit typed into the field: the preview's letters leave in step with it.
                    stagedTake.sent(piece, revealProgress: stagedBegan?.insertsWhole != true)
                    stagedActivity = ContinuousClock.now
                }
                if lane == .user {
                    correctionCapture?.userWrite()
                }
                else {
                    correctionCapture?.ownWrite()
                }
                liveStats.applies += lane == .live ? 1 : 0
                if lane != .user {
                    // The keyboard's own text is no typing: what was typed so far is learned, the tracked context is gone.
                    queue.history.cursorMoved()
                    wordRow.interruptTyping()
                    typing.hostEdited()
                }
            case .confirmed(let waited):
                if waited > 0 { liveStats.waits += 1 }
            case .resync(let kind):
                if kind == .reseeded || kind == .cursorMoved {
                    // The user moved on (or the host changed the field): the typed line stops where it is.
                    sessionSpan.broken()
                }
                if kind == .reseeded { liveStats.drifts += 1; liveStats.lastDrift = kind.rawValue }
                trace?("queue resync=\(kind.rawValue)")
                if kind == .recoveryRequested { beginQueueRecovery() }
            case .applied(let id, _, _):
                if let completion = editCompletions.removeValue(forKey: id) { completion(event) }
            case .dropped(let drop):
                trace?("queue dropped reason=\(drop.reason.rawValue) kind=\(drop.kind?.rawValue ?? "live")")
                if let completion = editCompletions.removeValue(forKey: drop.id) { completion(event) }
                else if drop.reason != .reset, drop.runID != nil || drop.id.hasPrefix("stray:") {
                    if let runID = drop.runID { updateCleanup { $0.failed(runID: runID) } }
                    if let snapshot = liveSnapshot, snapshot.runID == drop.runID, snapshot.complete {
                        // Terminally refused buffered takes leave the outbox too; History retains their text.
                        link.writeLiveDictationAck(.init(runID: snapshot.runID, version: snapshot.version, complete: true, stats: liveStats, delivered: false))
                    }

                    // The take's final text could not stand whole in the field (the user typed or moved since, or the
                    // field did not show it as typed): the field keeps what it has, History holds the take.
                    liveRecoveryDismissed = false
                    liveRecoveryNotice = drop.runID == nil
                        ? "Couldn't safely finish the interrupted edit."
                        : "Dictation edits couldn't finish. Check the field and Legato's History."
                    syncRowTakeover()
                }
            case .liveApplied(let runID, let version, let complete):
                if complete, let snapshot = liveSnapshot, snapshot.runID == runID {
                    correctionCapture?.watch(dictationID: snapshot.evidenceID ?? runID, raw: snapshot.rawText ?? snapshot.text, inserted: snapshot.text)
                    if version != liveAckedVersion, !snapshot.text.isEmpty,
                       let field = styleField, let id = UUID(uuidString: snapshot.evidenceID ?? runID) {
                        styleLog?.record(takeID: id, action: .inserted, context: field.context, after: snapshot.text)
                    }
                }
                updateCleanup { $0.applied(runID: runID, version: version, complete: complete) }
                guard runID == liveSnapshot?.runID, version != liveAckedVersion else { break }
                liveAckedVersion = version
                writeLiveAck(version: version, complete: complete)
            case .regionStarted(let runID, let anchor):
                liveTypedRunIDs.insert(runID)
                liveStats.lastStart = "anchor=\(anchor)"
                writeLiveAck(version: nil, complete: false)
            case .regionClosed(_, let cause):
                liveStats.freezes += 1; liveStats.lastFreeze = cause.rawValue
                if cause != .edit { sessionSpan.broken() }
                trace?("live region closed cause=\(cause.rawValue)")
            }
        }
    }

    private func startTickerIfNeeded() {
        let needed = !queue.isIdle
        guard needed, !isTornDown, isVisible else { return stopTicker() }
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            let clock = ContinuousClock()
            var last = clock.now
            while !Task.isCancelled {
                let interval = self?.queue.isIdle == false ? Self.activeQueueTickInterval : Self.tickInterval
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                let now = clock.now
                let elapsed = Self.milliseconds(now - last)
                last = now
                self.tick(elapsedMs: elapsed)
            }
        }
    }

    private func tick(elapsedMs: Double) {
        cancelRevokedInstructionEdits()
        pump()
        if queue.isIdle { stopTicker() }
    }

    private func stopTicker() {
        ticker?.cancel()
        ticker = nil
    }

    // MARK: Dictation

    /// Read-only: proxy windows must still contain the delivered scope and its unchanged boundaries.
    /// Unreadable, secure, hidden or newly focused fields stop collection. Our queue writes never teach.
    private func observeCorrections() {
        guard isVisible, !isTornDown, !document.isSecureTextEntry, document.documentID == queueDocumentID else {
            correctionCapture?.reset(); return
        }
        guard queue.isIdle, !queue.ownsRead, !queue.paused, !isFieldBusy,
              correctionCapture?.canObserve() == true else { return }
        armCorrections()
        let report = currentReport
        let snapshot = report.before + (report.selected ?? "") + report.after
        correctionCapture?.observeSettled(snapshot)
    }

    private func armCorrections() {
        guard queue.isIdle, !queue.ownsRead, !queue.paused, !isFieldBusy,
              !document.isSecureTextEntry, document.documentID == queueDocumentID else { return }
        let report = currentReport
        let snapshot = report.before + (report.selected ?? "") + report.after
        correctionCapture?.armPending(snapshot: snapshot, platform: "iOS", locale: Locale.current.identifier,
                                      isIdle: queue.isIdle, unmatched: .discard)
    }

    // MARK: Live dictation

    /// The send mode `live`: the app publishes where the run's text should stand (`LiveDictationSnapshot`); the queue
    /// types it at its region's end and lands revisions as minimal edits. A key or a cursor move closes the region and
    /// later words start at the cursor; nothing freezes.
    @ObservationIgnored private var liveSnapshot: LiveDictationSnapshot?
    @ObservationIgnored private var liveSeen: LiveDictationSnapshot?
    @ObservationIgnored private var ignoredLiveRunID: String?
    /// The run published when the keyboard appeared, as it stood then (`ignorePublishedRun`).
    @ObservationIgnored private var ignoredAtAppearance: LiveDictationSnapshot?
    /// Why `blockedLiveRunID` was blocked (diagnostics only).
    @ObservationIgnored private var blockedLiveReason = ""
    @ObservationIgnored private var liveDocumentID: String?
    @ObservationIgnored private var liveStats = LiveDictationStats()
    @ObservationIgnored private var liveAckedVersion: Int?
    @ObservationIgnored private var blockedLiveRunID: String?
    /// Runs that began typing into a field: such a run never follows the user into another field.
    @ObservationIgnored private var liveTypedRunIDs: Set<String> = []
    @ObservationIgnored private var blockedLiveCompleted = false
    @ObservationIgnored private var liveRecoveryDismissed = false
    /// A live run is being typed (the word row says "Listening…" instead of the words).
    private(set) var liveRunning = false

    /// From the 100 ms poll and the app's note: a new snapshot of the run.
    private func receiveLiveDictation() {
        guard !isTornDown else { return }
        guard let snapshot = link.readLiveDictation() else {
            if let followed = liveSnapshot, stagedTake.runID == followed.runID, !stagedTake.isFinished {
                // The app dropped the run unfinished (its keyboard session closed): what the preview still holds of it is stale.
                noteLive(followed, "cleared", detail: "unfinished held=\(stagedTake.held)")
            }
            if liveSeen != nil { liveSeen = nil; liveSnapshot = nil; setLiveRunning(false) }
            // No run is published: the app holds none (it ended or dropped it, a held take past its bound included, or a new app
            // process cleared one it left). Its words are in History; the preview lets it go.
            retireStagedTake(reason: "unpublished")
            return
        }
        #if DEBUG || LEGATO_INTERNAL
        if let preview = previewDiagnosticCursor.changed(in: snapshot) {
            PreviewDiagnostics.keyboard.record(.snapshotReceived, context: .init(preview), keyboard: previewDiagnosticKeyboard,
                                               sampleMemory: true)
        }
        #endif
        // UIKit can retain hidden controllers that still receive Darwin notes. They must not adopt a
        // take or later write its shared receipt from a stale field callback.
        guard isVisible else { return noteLive(snapshot, "hidden-skipped") }
        // The app can end with the keyboard on screen: a run it published stays as it was, so only its beat tells.
        let holdsRun = (stagedTake.runID == snapshot.runID && !stagedTake.isFinished) || liveSnapshot?.runID == snapshot.runID
            || blockedLiveRunID == snapshot.runID
        if holdsRun, letGoIfAbandoned(snapshot, event: "visible") { return }
        guard snapshot != liveSeen else { return }
        // A new take on the same field can supply pending speech to a blank-line recovery. The draft gate
        // still holds all its automatic writes until the old field is recognized or the take is preserved.
        if draftEvidence.isPending, snapshot.runID != liveSnapshot?.runID {
            guard liveSnapshot?.complete != false, let field = document.documentID, field == queueDocumentID else {
                return noteLive(snapshot, "draft-pending", detail: liveSnapshot?.complete == false ? "previous-run-open" : "other-field")
            }
        }
        if snapshot.runID == blockedLiveRunID {
            noteLive(snapshot, "blocked", detail: blockedLiveReason)
            liveSeen = snapshot
            if snapshot.staged == true {
                // Units that become ready after delivery stopped only join the take's record; History holds it.
                stagedTake.receive(snapshot)
                if snapshot.complete, !blockedLiveCompleted {
                    blockedLiveCompleted = true
                    link.writeLiveDictationAck(.init(runID: snapshot.runID, version: snapshot.version, complete: true, stats: liveStats,
                                                     delivered: false, deliveredThrough: stagedTake.handledThrough))
                }
                return
            }
            if snapshot.complete, !blockedLiveCompleted {
                blockedLiveCompleted = true
                link.writeLiveDictationAck(.init(runID: snapshot.runID, version: snapshot.version, complete: true, stats: liveStats, delivered: false))
                if !liveRecoveryDismissed {
                    liveRecoveryNotice = "The full take is in Legato's History."
                    syncRowTakeover()
                }
            }
            return
        }
        if snapshot.runID == ignoredLiveRunID, let seen = ignoredAtAppearance, snapshot.isFollowed(after: seen) {
            // Still spoken after the appearance: the take went on across it, and the person is dictating into it now. Or held
            // since: the keyboard it was spoken under hid after this one appeared (a direct app switch), and the app holds it.
            ignoredLiveRunID = nil; ignoredAtAppearance = nil
            noteLive(snapshot, "adopted", detail: snapshot.isHeldForKeyboard ? "held" : "continued")
        }
        guard snapshot.runID != ignoredLiveRunID else {
            noteLive(snapshot, "ignored", detail: ignoredAtAppearance?.runID == snapshot.runID ? "appear" : "forgot")
            liveSeen = snapshot
            if snapshot.complete {
                // A cleared draft retires its publication, never authorizes a cleanup read of its successor.
                link.writeLiveDictationAck(.init(runID: snapshot.runID, version: snapshot.version, complete: true, stats: liveStats, delivered: false))
            }
            return
        }
        if snapshot.staged == true, let current = stagedTake.runID, current != snapshot.runID, !stagedTake.held, stagedTake.hasUndelivered {
            if composedPreview != nil { return }
            // The take before still has units to type. A finished one is typed first (the next poll takes this snapshot); one
            // whose end was never seen cannot be waited for: what is left of it stays in History.
            if stagedTake.complete {
                let since = stagedWaitingSince ?? ContinuousClock.now
                stagedWaitingSince = since
                if Self.milliseconds(ContinuousClock.now - since) < StagedDictation.stallMs {
                    noteLive(snapshot, "waiting-previous")
                    return driveStaged()
                }
            }
            holdStaged()
        }
        stagedWaitingSince = nil
        liveSeen = snapshot
        blockedLiveRunID = nil; blockedLiveCompleted = false
        let newRun = snapshot.runID != liveSnapshot?.runID
        if newRun {
            dismissLiveRecovery()
            liveStats = LiveDictationStats(); liveAckedVersion = nil
            liveDocumentID = document.documentID
            trace?("live run start")
        }
        liveSnapshot = snapshot
        setLiveRunning(!snapshot.complete)
        if snapshot.staged == true {
            stagedTake.receive(snapshot)
            if newRun, let receipt = link.readLiveDictationAck(), receipt.runID == snapshot.runID {
                // An earlier appearance of the keyboard followed this run: what it typed is not typed again.
                stagedTake.adopt(receipt)
                noteLive(snapshot, "adopted", detail: "receipt through=\(receipt.deliveredThrough.map(String.init) ?? "none") held=\(stagedTake.held)")
            }
            if !stagedTake.preview.isEmpty {
                noteLive(snapshot, "preview-received")
                notePreviewSelection()
            }
            syncRowTakeover()
        }
        if !draftEvidence.isPending, document.documentID != liveDocumentID {
            // A late final or cleanup belongs to the field the take started in: it is recovered from History. A take
            // still going that typed nothing yet goes to the field the user is in now.
            guard stagedTake.previewDraft == nil, !liveTypedRunIDs.contains(snapshot.runID), !snapshot.complete else {
                return blockLiveRun(snapshot, reason: .field)
            }
            liveDocumentID = document.documentID
        }
        if snapshot.complete, let id = UUID(uuidString: snapshot.evidenceID ?? snapshot.runID),
           id != lastStyleFinalization, let field = styleField, !draftEvidence.isPending,
           !snapshot.text.isEmpty, liveDocumentID == document.documentID {
            lastStyleFinalization = id
            // Complete snapshots may be revised. The take ID is stable across retries and appearances.
            styleLog?.record(takeID: id, action: .finalized, eventID: id)
            if snapshot.staged != true, snapshot.segments.contains(where: \.cleaned), let raw = snapshot.rawText {
                styleLog?.record(takeID: id, action: .cleanup, context: field.context, before: raw, after: snapshot.text)
            }
        }
        if snapshot.staged == true { return driveStaged() }
        guard isVisible, !document.isSecureTextEntry else { return }
        updateCleanup { $0.received(snapshot, at: Date()) }
        enqueue(snapshot)
        if dictationPresentation.speechRunID == snapshot.runID, let active = dictationPresentation.speechActivity {
            queue.setSpeaking(active, runID: snapshot.runID)
        }
        pump()
    }

    // MARK: Staged delivery (#312)

    /// The staged take: its preview, the unit to type next and what recovery holds (`StagedDictation`). Observed: the word row
    /// shows `dictationPreview`.
    private(set) var stagedTake = StagedDictation()
    /// The unit in the queue now, for the stall bound (`StagedDictation.isStalled`).
    @ObservationIgnored private var stagedBegan: (editID: String, insertsWhole: Bool)?
    /// When the in-flight unit began or its latest piece went into the field: the stall bound counts from here, so a long
    /// typewriter burst is never cut short.
    @ObservationIgnored private var stagedActivity = ContinuousClock.now
    /// Since when a finished take has waited for the one before it to be typed (bounded the same way).
    @ObservationIgnored private var stagedWaitingSince: ContinuousClock.Instant?

    /// Types the next ready unit into the field, once, at the caret, through the queue: one entrance burst, one check, one
    /// undo step. One unit at a time, in order; it never edits typed text. Called from each snapshot and the 100 ms poll.
    private func driveStaged() {
        guard let runID = stagedTake.runID else { return }
        let following = runID == liveSnapshot?.runID
        guard following || stagedTake.previewDraft?.released == true else { return }
        if stagedTake.isFinished { return acknowledgeStaged() }
        if let began = stagedBegan, stagedTake.isStalled(inFlightMs: Self.milliseconds(ContinuousClock.now - stagedActivity),
                                                         unverifiedInput: queue.hasUnverifiedInput) {
            // The queue holds the unit (it cannot verify the field) or never confirmed it: the unit leaves the queue and it and
            // the rest of the take go back into the preview as pending (`holdStaged`), so the next take is not blocked behind it.
            trace?("staged unit stalled")
            stagedBegan = nil
            queue.cancelEdit(began.editID)
            handle(queue.drainEvents())
            editCompletions[began.editID] = nil
            return holdStaged()
        }
        guard !stagedTake.held, let unit = stagedTake.nextReady else { return }
        guard isVisible, !isTornDown, !document.isSecureTextEntry, let documentID = document.documentID, !draftEvidence.isPending else { return }
        if documentID != liveDocumentID {
            // A take that typed here stays with this field: the rest is held. One that typed nothing follows the user.
            guard unit.editPreview != true, !liveTypedRunIDs.contains(runID) else { return holdStaged() }
            liveDocumentID = documentID
        }
        syncQueueField()
        // The queue puts the separator and capital on the words when the unit starts, from the field it then shows: keys the
        // person types before it goes are in that text (the proxy's view now may not be, or may be blind after a move).
        let fallback = stagedTake.context(proxyBefore: currentReport.before)
        stagedTake.begin(unit.id, typed: unit.text)
        liveTypedRunIDs.insert(runID)
        let origin = draftID
        var edit = FieldQueue.Edit(kind: .typist, target: unit.text, atCursor: true, requiresVerifiedInsertion: true, isSpeech: true)
        // A composed draft (tap to clean, #323) gets its separator from the field like any unit; its letters stay as the preview
        // showed them, so no capital is added.
        edit.unit = .init(text: unit.text, capitalization: unit.editPreview == true ? .none : autocapitalization, contextFallback: fallback)
        stagedBegan = (edit.id, ChunkEntrance.insertsStagedTextWhole(unit.text))
        stagedActivity = ContinuousClock.now
        enqueue(edit) { [weak self] event in
            self?.stagedUnitFinished(runID: runID, unit: unit, origin: origin, event: event)
        }
        pump()
    }

    private func stagedUnitFinished(runID: String, unit: LiveSegment, origin: String, event: FieldQueue.Event?) {
        guard stagedTake.runID == runID, stagedTake.inFlight == unit.id else { return }
        let insertsWhole = stagedBegan?.insertsWhole == true
        stagedBegan = nil
        let typed: String
        switch event {
        case .applied(_, _, let text)?:
            typed = text.result
        case .dropped(let drop)? where StagedDictation.landed(drop, report: currentReport):
            // The check failed (a key or tap in between) but the words are in the field: delivered, never typed or kept again.
            trace?("staged unit landed despite a failed check")
            typed = drop.text
        default:
            // The insert did not stand (the field changed, a selection, the draft or the keyboard went away, no verified
            // check): this unit and the rest are held, not inserted blind. A repeat is the person's choice (a tap or swipe on the preview).
            trace?("staged unit dropped")
            return holdStaged()
        }
        let expected = currentReport.before
        if insertsWhole, origin == draftID { showPreviewExit(unit.text, direction: .right) }
        stagedTake.delivered(unit.id, typed: typed)
        let sourceID = liveSnapshot.flatMap { $0.runID == runID ? $0.evidenceID : nil } ?? runID
        if let field = styleField, origin == draftID, let id = UUID(uuidString: sourceID) {
            styleLog?.record(takeID: id, action: .inserted, context: field.context, after: typed)
        }
        correctionCapture?.watch(dictationID: sourceID, raw: unit.raw ?? unit.previewSource ?? unit.text,
                                 inserted: typed.trimmingCharacters(in: .whitespacesAndNewlines))
        liveStats.applies += 1
        // One undo step per unit; the guard is the context after it when the proxy shows it.
        queue.history.record(removed: "", inserted: typed, at: Date(), contextBefore: expected)
        syncHistory()
        typing.ownEdit(contextBefore: expected)
        syncRowTakeover()
        acknowledgeStaged()
        driveStaged()
    }

    /// Delivery stops: nothing more is typed, and the units not in the field go back into the preview as pending (cleaned where it
    /// landed, else raw). The person moves the caret and taps or swipes right to send them again (`resumeStaged`). History holds it all.
    private func holdStaged() {
        stagedTake.hold()
        trace?("staged held")
        liveRecoveryDismissed = false
        acknowledgeStaged()
        syncRowTakeover()
    }

    /// The app no longer holds the staged take this keyboard shows: it ended or dropped the run, or its process is gone. What the
    /// preview still holds of it is stale (a tap, swipe or clear would reach no run) and its words are in History, so the preview lets
    /// it go. A unit on its way to the field finishes first (the next poll retires the rest), and a draft the person released to
    /// the field is still typed.
    private func retireStagedTake(reason: String) {
        guard stagedTake.runID != nil, !stagedTake.isFinished, stagedTake.inFlight == nil, stagedTake.previewDraft?.released != true else { return }
        trace?("staged take retired reason=\(reason)")
        stagedTake = StagedDictation()
        stagedWaitingSince = nil
        syncRowTakeover()
    }

    /// The keyboard hid during a staged take: only work in flight to the field stops (#343). A unit mid-burst (typewriter
    /// entrance) cannot finish, since the queue is reset next: it and the rest are held, pending in the preview for the person's
    /// tap or swipe. Nothing else of the take changes.
    private func stopStagedDelivery() {
        guard stagedTake.inFlight != nil else { return }
        noteStagedInterruption()
        holdStaged()
    }

    /// A unit mid-burst when delivery stops: the burst's first pieces, if typed, stay in the field as a short fragment. Noted here,
    /// since nothing else sees it.
    private func noteStagedInterruption() {
        if let unit = stagedTake.inFlight { trace?("staged unit interrupted unit=\(unit): typed fragment may remain") }
    }

    /// What the field shows of the take, for the app: the last unit typed, and the end once nothing is left.
    /// `ended`: the keyboard stops following the run, so a paused manual take is not resumed under it (`LiveDictationAck.ended`).
    private enum LiveEndReason: String {
        case hidden, field
        case draftCleared = "draft-cleared"
        case draftUnverified = "draft-unverified"
        case probeEnded = "probe-ended"
        case debugForget = "debug-forget"
    }

    private func acknowledgeStaged(ending: LiveEndReason? = nil) {
        guard let snapshot = liveSnapshot, snapshot.runID == stagedTake.runID else { return }
        if let ending {
            noteLive(snapshot, "ending", detail: "\(ending.rawValue) fieldMatch=\(liveDocumentID != nil && liveDocumentID == document.documentID) draftPending=\(draftEvidence.isPending)")
        }
        let finished = stagedTake.isFinished || stagedTake.held
        if stagedTake.isFinished { liveAckedVersion = snapshot.version }
        link.writeLiveDictationAck(.init(runID: snapshot.runID, version: snapshot.version, complete: snapshot.complete && finished, stats: liveStats,
                                         delivered: !stagedTake.held, deliveredThrough: stagedTake.handledThrough, ended: ending == nil ? nil : true))
    }

    /// The run stops here: what it typed stays, nothing more of it is typed, and the take is recovered from History.
    private func blockLiveRun(_ snapshot: LiveDictationSnapshot, reason: LiveEndReason) {
        blockedLiveReason = reason.rawValue
        if snapshot.staged == true {
            // The take is in History; the units already typed stay where they are.
            blockedLiveRunID = snapshot.runID
            blockedLiveCompleted = snapshot.complete
            if stagedTake.runID == snapshot.runID {
                noteStagedInterruption()
                holdStaged()
                acknowledgeStaged(ending: reason)
            }
            liveSnapshot = nil
            setLiveRunning(false)
            return
        }
        let pending = !snapshot.complete || snapshot.version != liveAckedVersion
        blockedLiveRunID = snapshot.runID
        blockedLiveCompleted = snapshot.complete
        updateCleanup { $0.clear() }
        queue.cancelRun(snapshot.runID)
        handle(queue.drainEvents())
        liveSnapshot = nil
        setLiveRunning(false)
        guard pending else { return }
        liveRecoveryDismissed = false
        liveRecoveryNotice = snapshot.complete ? "The full take is in Legato's History." : "Finish dictating; the take will be in Legato's History."
        syncRowTakeover()
    }

    #if DEBUG
    /// Debug harness: the field is cleared; the live run typed into it is no longer this keyboard's to edit.
    func debugForgetLiveRun() { forgetLiveRun(reason: .debugForget) }
    #endif

    /// The live run is no longer this keyboard's to edit: what it typed stays, and nothing more of it is typed.
    private func forgetLiveRun(reason: LiveEndReason) {
        updateCleanup { $0.clear() }
        if let snapshot = liveSnapshot, snapshot.paused == true, stagedTake.runID == snapshot.runID {
            // A manual take that is paused (#313) keeps its words pending: the draft was cleared (sent), not the words. They go in
            // at the caret when the person sends them, and a new start continues the same run.
            holdStaged()
            queue.cancelRun(snapshot.runID); handle(queue.drainEvents())
            return
        }
        if let runID = liveSnapshot?.runID {
            // A staged take that is cleared with the draft (sent) ends here: what is not in the field is in History only.
            // Nothing more of it is typed, so the preview does not keep its rest either (no tap or swipe could send it).
            if stagedTake.runID == runID { holdStaged(); acknowledgeStaged(ending: reason); retireStagedTake(reason: reason.rawValue) }
            queue.cancelRun(runID); handle(queue.drainEvents())
        }
        if let runID = liveSnapshot?.runID { ignoredLiveRunID = runID; ignoredAtAppearance = nil }
        liveSnapshot = nil; liveSeen = nil
        setLiveRunning(false)
    }

    /// An older publication belongs to its previous appearance. If the app kept capturing, a later version
    /// can establish that the take is still active (`LiveDictationSnapshot.continues`). This controller's own staged take, kept
    /// across its hide (#343), is followed on, ended or not, until every unit is in the field. So is a run the app holds for the
    /// keyboard (`LiveDictationSnapshot.isHeldForKeyboard`): a controller that never saw it (a recreated view, a new process after
    /// a recycle) shows it at once. Only this appearing, visible controller decides; a hidden one never adopts a run.
    /// An open run whose app is gone (`LiveDictationSnapshot.isAbandoned`) is neither shown nor followed, this controller's own
    /// staged take included: nothing would act on its preview.
    private func ignorePublishedRun() {
        guard let published = link.readLiveDictation() else {
            ignoredLiveRunID = nil; ignoredAtAppearance = nil
            // Before the first frame, not at the first poll: a run the app withdrew while the keyboard was away is not shown.
            retireStagedTake(reason: "unpublished")
            return
        }
        reloadHost()
        if letGoIfAbandoned(published, event: "appear") { return }
        let ownStaged = stagedTake.runID == published.runID && !stagedTake.isFinished
        let held = published.isHeldForKeyboard
        let following = held || (published.runID == liveSnapshot?.runID && (!published.complete || ownStaged))
        if !published.complete {
            let decision = held ? "held" : following ? "following" : "ignored"
            noteLive(published, "appear", detail: "\(decision) \(published.isCapturing ? "capturing" : published.paused == true ? "paused" : "stopped")",
                     once: false)
        }
        guard !following else {
            if ignoredLiveRunID == published.runID { ignoredLiveRunID = nil; ignoredAtAppearance = nil }
            return
        }
        ignoredLiveRunID = published.runID
        ignoredAtAppearance = published
    }

    /// An open run whose app is gone (`LiveDictationSnapshot.isAbandoned`, the app's beat older than `LinkChannel.beatFreshness`) is
    /// neither shown nor followed, this controller's own staged take included: nothing would act on its preview, and its words are
    /// in History. Checked as the keyboard appears (`ignorePublishedRun`) and on every visible poll (`receiveLiveDictation`), so a
    /// take whose app ends while the keyboard is on screen leaves the preview too. The beat is read again before deciding: a missed
    /// note must not make a live app look gone. True when the run is let go.
    private func letGoIfAbandoned(_ published: LiveDictationSnapshot, event: String) -> Bool {
        guard published.isAbandoned(host: host, now: Date()) else { return false }
        reloadHost()
        guard published.isAbandoned(host: host, now: now) else { return false }
        noteLive(published, event, detail: "abandoned \(published.paused == true ? "paused" : "open")", once: false)
        if stagedTake.runID == published.runID { retireStagedTake(reason: "abandoned") }
        if blockedLiveRunID == published.runID { blockedLiveRunID = nil }
        if liveSnapshot?.runID == published.runID { liveSnapshot = nil; liveSeen = nil; setLiveRunning(false) }
        ignoredLiveRunID = published.runID
        ignoredAtAppearance = published
        return true
    }

    /// Keyboard-side diagnostics (`LiveDictationNote`, the app logs `live2.kbd`): why a run is not shown or followed, and when the
    /// preview first shows its words. Once per run, event and detail (`once`), never per snapshot.
    private let liveControllerID = UUID()
    @ObservationIgnored private var liveAppearance = 0
    @ObservationIgnored private var notedLive: Set<String> = []
    #if DEBUG || LEGATO_INTERNAL
    @ObservationIgnored private var previewDiagnosticCursor = PreviewDiagnosticCursor()
    #endif

    private var previewDiagnosticKeyboard: PreviewDiagnostics.Keyboard {
        .init(controller: liveControllerID, appearance: liveAppearance, visible: isVisible)
    }

    func recordPreviewLifecycle(_ event: PreviewDiagnostics.Event) {
        #if DEBUG || LEGATO_INTERNAL
        let context = liveSnapshot?.previewDiagnosticRevision().map(PreviewDiagnostics.Context.init)
            ?? .init(runID: liveSnapshot?.runID, revision: liveSnapshot?.version)
        PreviewDiagnostics.keyboard.record(event, context: context, keyboard: previewDiagnosticKeyboard, sampleMemory: true, census: true)
        #endif
    }

    /// The preview should show text but evidently does not (`PreviewRow`'s check). Counted for the recycle policy in every build
    /// that checks; written to the diagnostics at a bounded rate.
    func recordPreviewBlank(_ blank: PreviewDiagnostics.PreviewBlank) {
        guard isVisible, !isTornDown, KeyboardProcess.notePreviewBlank() else { return }
        #if DEBUG || LEGATO_INTERNAL
        let context = liveSnapshot?.previewDiagnosticRevision().map(PreviewDiagnostics.Context.init)
            ?? .init(runID: liveSnapshot?.runID, revision: liveSnapshot?.version)
        PreviewDiagnostics.keyboard.record(.previewBlank, context: context, keyboard: previewDiagnosticKeyboard, sampleMemory: true,
                                           census: true, blank: blank)
        #endif
    }

    /// The preview drew waiting words without the shimmer (or without a viewport): at most one entry every
    /// `previewShimmerRecordInterval` seconds, the counts in it cover the rest.
    func recordPreviewShimmer(_ shimmer: PreviewDiagnostics.PreviewShimmer) {
        guard isVisible, !isTornDown else { return }
        #if DEBUG || LEGATO_INTERNAL
        let now = Date()
        if let last = lastPreviewShimmerRecord, now.timeIntervalSince(last) < Self.previewShimmerRecordInterval { return }
        lastPreviewShimmerRecord = now
        let context = liveSnapshot?.previewDiagnosticRevision().map(PreviewDiagnostics.Context.init)
            ?? .init(runID: liveSnapshot?.runID, revision: liveSnapshot?.version)
        PreviewDiagnostics.keyboard.record(.shimmerMissing, context: context, keyboard: previewDiagnosticKeyboard, shimmer: shimmer)
        #endif
    }
    @ObservationIgnored private var lastPreviewShimmerRecord: Date?
    private static let previewShimmerRecordInterval: TimeInterval = 10

    /// Whether the keyboard's views are on screen, for the blank-preview check: the input view controller's view and the hosting
    /// view inside it. Nil outside the extension (the harness has no input view controller).
    var hostViewState: (inWindow: Bool, alpha: Double, hidden: Bool, hostAlpha: Double?, hostHidden: Bool?, window: UIWindow?)? {
        guard let view = inputModeTarget?.viewIfLoaded else { return nil }
        let host = view.subviews.first
        return (view.window != nil, Double(view.alpha), view.isHidden, host.map { Double($0.alpha) }, host?.isHidden, view.window)
    }

    private func recordPreviewRequest(_ command: RequestCommand, id: String, runID: String?, unitID: Int?) {
        #if DEBUG || LEGATO_INTERNAL
        let revision = liveSnapshot?.runID == runID ? liveSnapshot?.version : nil
        let context = PreviewDiagnostics.Context(runID: runID, revision: revision, unitID: unitID,
                                                 operationID: UUID(uuidString: id), inputCharacters: stagedTake.preview.count)
        PreviewDiagnostics.keyboard.record(.requestIssued, context: context, keyboard: previewDiagnosticKeyboard, command: command,
                                           sampleMemory: true)
        #endif
    }

    /// `unitID`: the composed draft's unit; nil for a chunk pass's rewrite of the open unit (`previewRewrites`).
    func beginPreviewTransition(unitID: Int?, original: String, target: String) -> PreviewTransitionDiagnostic {
        #if DEBUG || LEGATO_INTERNAL
        let preview = unitID.flatMap { liveSnapshot?.previewDiagnosticRevision(unitID: $0) }
        let context = preview.map(PreviewDiagnostics.Context.init) ?? .init(runID: liveSnapshot?.runID, revision: liveSnapshot?.version,
            unitID: unitID, inputCharacters: original.count, resultCharacters: target.count)
        let transition = PreviewTransitionDiagnostic(id: UUID(), context: context)
        PreviewDiagnostics.keyboard.record(.transitionStarted, context: context, keyboard: previewDiagnosticKeyboard,
                                           transitionID: transition.id, sampleMemory: true)
        return transition
        #else
        return PreviewTransitionDiagnostic(id: UUID(), context: .init())
        #endif
    }

    func endPreviewTransition(_ transition: PreviewTransitionDiagnostic, outcome: PreviewTransitionOutcome) {
        #if DEBUG || LEGATO_INTERNAL
        PreviewDiagnostics.keyboard.record(.transitionEnded, context: transition.context, keyboard: previewDiagnosticKeyboard,
                                           transitionID: transition.id, outcome: outcome, sampleMemory: true)
        #endif
    }

    func previewTransitionMounted(_ transition: PreviewTransitionDiagnostic) {
        #if DEBUG || LEGATO_INTERNAL
        PreviewDiagnostics.keyboard.record(.transitionMounted, context: transition.context, keyboard: previewDiagnosticKeyboard,
                                           transitionID: transition.id, sampleMemory: true)
        #endif
    }

    func notePreviewPresentation(_ mounted: Bool) {
        #if DEBUG || LEGATO_INTERNAL
        guard let snapshot = liveSnapshot else { return }
        noteLive(snapshot, mounted ? "preview-mounted" : "preview-unmounted", once: false)
        #endif
    }

    func notePreviewSelection() {
        #if DEBUG || LEGATO_INTERNAL
        guard let snapshot = liveSnapshot else { return }
        let selection = isShowingPreview ? "preview" : statusText == nil ? "empty" : "status"
        noteLive(snapshot, "preview-selection", detail: selection)
        #endif
    }
    private func noteLive(_ snapshot: LiveDictationSnapshot, _ event: String, detail: String? = nil, once: Bool = true) {
        #if DEBUG || LEGATO_INTERNAL
        if once {
            let key = "\(liveAppearance)|\(snapshot.runID)|\(event)|\(detail ?? "")"
            guard !notedLive.contains(key) else { return }
            if notedLive.count > 64 { notedLive.removeAll() }
            notedLive.insert(key)
        }
        trace?("live note \(event) \(detail ?? "") run=\(snapshot.runID.prefix(8)) v=\(snapshot.version)")
        let identity = "controller=\(liveControllerID.uuidString.prefix(8)) appearance=\(liveAppearance) visible=\(isVisible)"
        link.writeLiveDictationNote(.init(runID: snapshot.runID, event: event, detail: "\(identity) \(detail ?? "")", version: snapshot.version))
        #endif
    }

    private func setLiveRunning(_ value: Bool) {
        guard liveRunning != value else { return }
        liveRunning = value
        syncRowTakeover()
    }

    private func writeLiveAck(version: Int?, complete: Bool) {
        guard let runID = liveSnapshot?.runID else { return }
        link.writeLiveDictationAck(.init(runID: runID, version: version, complete: complete, stats: liveStats, delivered: version == nil ? nil : true))
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }

    /// Before a walk moves the cursor to read the field: the queue pauses, lands the op in flight and brings the caret
    /// back to the user's cursor (bounded). The walk then has the cursor to itself; `resumeQueue` lets the queue go on.
    @ObservationIgnored private var cursorReadID: UUID?
    private func pauseQueue(limit: Duration = .milliseconds(FieldEditCoordinator.inputResponseTargetMs)) async -> UUID? {
        let clock = ContinuousClock(), start = clock.now, fieldID = document.documentID
        // Magic and mismatch recovery may both need the cursor. A failed waiter never releases the current owner's lease.
        while cursorReadID != nil || queue.paused || isFieldBusy {
            guard !Task.isCancelled, !(activeInstructionID != nil && shouldCancelFieldOperation), !isTornDown, isVisible, document.documentID == fieldID,
                  clock.now - start < limit else { return nil }
            try? await Task.sleep(for: Self.tickInterval)
        }
        guard !Task.isCancelled, !(activeInstructionID != nil && shouldCancelFieldOperation), !isTornDown, isVisible, document.documentID == fieldID else { return nil }
        let id = UUID()
        cursorReadID = id
        queue.paused = true
        pump()
        while !queue.isHome, !isTornDown, isVisible, !Task.isCancelled,
              !(activeInstructionID != nil && shouldCancelFieldOperation), document.documentID == fieldID, clock.now - start < limit {
            try? await Task.sleep(for: Self.tickInterval)
            pump()
        }
        guard cursorReadID == id, document.documentID == fieldID, !Task.isCancelled, isVisible,
              !(activeInstructionID != nil && shouldCancelFieldOperation), queue.acquireRead() else {
            resumeQueue(id)
            trace?("queue pause timed out or cancelled")
            return nil
        }
        return id
    }

    /// Before a read for an instruction: the keyboard's own writes on their way (a cleanup landing) go in first, so the
    /// read shows them (bounded; the edit is placed through anything later, `FieldQueue.markRead`).
    private func landOwnWork(limit: Duration = .seconds(3)) async {
        let clock = ContinuousClock(), start = clock.now, fieldID = document.documentID
        pump()
        while queue.hasOwnWork, !isTornDown, isVisible, !Task.isCancelled,
              !shouldCancelFieldOperation, document.documentID == fieldID, clock.now - start < limit {
            try? await Task.sleep(for: Self.tickInterval)
            pump()
        }
        if queue.hasOwnWork { trace?("own work before read timed out") }
    }

    /// Live snapshots and field reads arrive on separate notifications. A final revision may
    /// arrive while homing yields, so never keep its writer paused behind the reader's lease.
    private func pauseQueueAfterOwnWork(limit: Duration = .seconds(3)) async -> UUID? {
        let start = ContinuousClock.now, fieldID = document.documentID
        while ContinuousClock.now - start < limit {
            receiveLiveDictation()
            guard !Task.isCancelled, !shouldCancelFieldOperation, isVisible, !isTornDown,
                  document.documentID == fieldID, !queue.hasUnverifiedInput else { return nil }
            await landOwnWork(limit: max(.zero, limit - (ContinuousClock.now - start)))
            guard !queue.hasOwnWork, !Task.isCancelled, !shouldCancelFieldOperation,
                  document.documentID == fieldID, !queue.hasUnverifiedInput else { return nil }
            let remaining = max(.zero, limit - (ContinuousClock.now - start))
            guard let lease = await pauseQueue(limit: min(remaining, .milliseconds(FieldEditCoordinator.inputResponseTargetMs))) else { return nil }
            receiveLiveDictation()
            if !queue.hasOwnWork { return lease }
            resumeQueue(lease)
        }
        return nil
    }

    private func resumeQueue(_ id: UUID) {
        guard cursorReadID == id else { return }
        cursorReadID = nil
        queue.releaseRead()
        queue.paused = false
        pump()
    }

    @ObservationIgnored private var recoveryTask: Task<Void, Never>?
    @ObservationIgnored private var recoveryTaskID: UUID?

    /// A mismatch gets one bounded look around, under the queue's own cursor lease. Reading is separate from
    /// changing: only shared policy may turn its evidence into new minimal edits after restoration was verified.
    private func beginQueueRecovery() {
        guard recoveryTask == nil, isVisible, !isTornDown, !queue.hasUnverifiedInput, !draftEvidence.isPending,
              let request = queue.recoveryRequest else { return }
        let taskID = UUID(), fieldID = document.documentID
        recoveryTaskID = taskID
        recoveryTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.recoveryTaskID == taskID {
                    self.recoveryTask = nil; self.recoveryTaskID = nil
                    // A newer request may have replaced this task's request during pauseQueue.
                    self.beginQueueRecovery()
                }
            }
            guard let lease = await self.pauseQueue() else {
                guard !self.draftEvidence.isPending else { return }
                self.queue.completeRecovery(request, report: nil, restored: false)
                self.handle(self.queue.drainEvents())
                return
            }
            defer { self.resumeQueue(lease) }
            self.observeDraftBoundary()
            guard self.document.documentID == fieldID, self.queue.recoveryRequest?.id == request.id,
                  self.queue.recoveryRevision == request.revision, self.isVisible, !self.draftEvidence.isPending,
                  !Task.isCancelled else { return }
            let origin = self.currentReport
            // Unknown empty windows provide no safe cursor position to explore. A selection is the user's, too.
            guard origin.selected == nil, !origin.before.isEmpty || !origin.after.isEmpty else {
                self.queue.completeRecovery(request, report: nil, restored: false)
                self.handle(self.queue.drainEvents()); return
            }
            let policy = FieldRecovery()
            let knownAmbiguity = self.queue.recoveryHasKnownAmbiguity
            if !knownAmbiguity, !request.needsRead, policy.canResolve(request, text: origin.before + origin.after) {
                self.queue.completeRecovery(request, report: origin, restored: true)
                self.handle(self.queue.drainEvents()); return
            }
            let speechRevision = self.queue.speechRevision
            self.isReadingField = true
            self.fieldOperationCancelled = false
            self.syncRowTakeover()
            defer { self.isReadingField = false; self.syncRowTakeover() }
            let clock = ContinuousClock(), start = clock.now
            let windows = DocumentWindows(self.document, cancelled: { [weak self] in
                guard let self else { return true }
                return Task.isCancelled || !self.isVisible || self.isTornDown || self.document.documentID != fieldID
                    || self.fieldOperationCancelled || self.queue.recoveryRevision != request.revision || self.draftEvidence.isPending
                    || (self.queue.isSpeaking && self.queue.speechRevision != speechRevision)
                    || Self.milliseconds(clock.now - start) >= FieldRecovery.budgetMs
            }, canMove: { [weak self] in
                // A cancelled read still restores its cursor; a switched field must never receive the old restoration.
                self?.isVisible == true && self?.isTornDown == false && self?.document.documentID == fieldID && self?.queue.ownsRead == true
                    && self?.document.selectedText?.isEmpty != false && self?.draftEvidence.isPending == false
            }, move: { [weak self] units in self?.dispatch(.move(units), reading: true) })
            var reader = self.reader(for: fieldID)
            reader.cap = knownAmbiguity ? FieldRecovery.lookAroundChars : FieldRecovery.nearbyLimit(for: request)
            reader.blockLimit = reader.cap
            reader.maxRereads = 3
            var up = await reader.readUp(windows, known: "", limit: .cap)
            guard !self.draftEvidence.isPending else { return }
            if self.queue.isSpeaking, self.queue.speechRevision != speechRevision {
                // FieldReader cancellation restores before returning. The next queue observation still verifies
                // its position; no edit is sent on the strength of a cancelled read.
                let returned = self.currentReport
                if returned.selected == nil, FieldMatch.confirms(expectedBefore: origin.before, expectedAfter: origin.after,
                                                                 reportedBefore: returned.before, reportedAfter: returned.after) {
                    self.queue.deferRecovery(request)
                } else {
                    self.queue.completeRecovery(request, report: nil, restored: false)
                    self.handle(self.queue.drainEvents())
                }
                return
            }
            var down: Result<FieldReader.Result, FieldReader.Failure>
            if case .success(let above) = up, !windows.isCancelled {
                // The upward read may have learned Safari's grapheme/paragraph units. Its downward half must use
                // the same units when it moves and restores, rather than guessing UTF-16 again.
                if let collapses = above.collapsesBreaks { reader.collapsesBreaks = collapses }
                if let characters = above.movesByCharacters { reader.movesByCharacters = characters }
                if !knownAmbiguity, !request.needsRead, policy.canResolve(request, text: above.text + origin.after) {
                    let returned = self.currentReport
                    if FieldMatch.confirms(expectedBefore: origin.before, expectedAfter: origin.after,
                                           reportedBefore: returned.before, reportedAfter: returned.after) {
                        self.learn(above, field: fieldID)
                        self.queue.completeRecovery(request, report: .init(before: above.text, after: origin.after), restored: true)
                        self.handle(self.queue.drainEvents()); return
                    }
                }
                down = await reader.readDown(windows, known: "", room: reader.cap)
            } else { down = .failure(.cancelled) }
            if case .success(let above) = up, case .success(let below) = down, !windows.isCancelled,
               reader.cap < FieldRecovery.lookAroundChars,
               !policy.canResolve(request, text: above.text + below.text) {
                // Nearby evidence did not suffice. Expand once within the same total budget; the shorter first
                // attempt must not turn a previously recoverable distant target into a false refusal.
                reader.cap = FieldRecovery.lookAroundChars; reader.blockLimit = reader.cap
                up = await reader.readUp(windows, known: "", limit: .cap)
                if case .success(let expanded) = up, !windows.isCancelled {
                    if let collapses = expanded.collapsesBreaks { reader.collapsesBreaks = collapses }
                    if let characters = expanded.movesByCharacters { reader.movesByCharacters = characters }
                    down = await reader.readDown(windows, known: "", room: reader.cap)
                } else { down = .failure(.cancelled) }
            }
            if self.queue.isSpeaking, self.queue.speechRevision != speechRevision {
                let returned = self.currentReport
                if returned.selected == nil, FieldMatch.confirms(expectedBefore: origin.before, expectedAfter: origin.after,
                                                                 reportedBefore: returned.before, reportedAfter: returned.after) {
                    self.queue.deferRecovery(request)
                } else {
                    self.queue.completeRecovery(request, report: nil, restored: false)
                    self.handle(self.queue.drainEvents())
                }
                return
            }
            guard !self.draftEvidence.isPending else { return }
            let report = self.currentReport
            let restored = !windows.isCancelled && self.document.documentID == fieldID && report.selected == nil
                && FieldMatch.confirms(expectedBefore: origin.before, expectedAfter: origin.after,
                                       reportedBefore: report.before, reportedAfter: report.after)
            if case .success(let above) = up, case .success(let below) = down, restored {
                self.learn(above, field: fieldID)
                self.learn(below, field: fieldID)
                let evidence = FieldQueue.Report(before: above.text, after: below.text)
                let complete = above.stop == .start && !above.moreRemains && below.stop == .start && !below.moreRemains
                self.queue.completeRecovery(request, report: evidence, restored: true, completeDocument: complete)
            } else {
                self.queue.completeRecovery(request, report: nil, restored: false)
            }
            self.handle(self.queue.drainEvents())
        }
    }

    // MARK: Field reads and edits for the app's instructions

    /// The keyboard walks the field for an instruction: the cursor moves visibly. A key cancels the walk; it lands
    /// once the walk put the cursor back.
    private(set) var isReadingField = false
    /// The queue is paused and something else moves the cursor (a walk, the read's nudge): no reaction to change notes.
    private var isFieldBusy: Bool { isReadingField || isNudging || blankProbeLease != nil }
    @ObservationIgnored private var activeInstructionID: String?
    @ObservationIgnored private var fieldOperationCancelled = false
    private var shouldCancelFieldOperation: Bool {
        fieldOperationCancelled || draftEvidence.isPending || (activeInstructionID.map { link.instructionCancelled($0) } ?? false)
    }
    private func completeFieldOperation() { activeInstructionID = nil }
    @ObservationIgnored private var isNudging = false
    /// The field (document) that shows each paragraph break as "\n\n" but counts it as one unit (`FieldReader`).
    @ObservationIgnored private var collapsingField: String?

    /// The field (document) that moves the cursor one unit per character, an emoji included (`FieldReader`).
    @ObservationIgnored private var charactersField: String?

    /// A reader that knows what earlier reads found out about this field.
    private func reader(for field: String?) -> FieldReader {
        FieldReader(settleMilliseconds: FieldReader.walkSettleMs, collapsesBreaks: field != nil && collapsingField == field ? true : nil,
                    movesByCharacters: field != nil && charactersField == field ? true : nil)
    }

    private func learn(_ read: FieldReader.Result, field: String?) {
        if let collapses = read.collapsesBreaks { if collapses { collapsingField = field } else if collapsingField == field { collapsingField = nil } }
        if let characters = read.movesByCharacters { if characters { charactersField = field } else if charactersField == field { charactersField = nil } }
    }

    /// The host's window as instructions count it: one line break per paragraph break in a `<p>` field.
    private func shown(_ window: String) -> String {
        collapsingField != nil && collapsingField == document.documentID ? FieldReader.collapsed(window) : window
    }

    /// Makes the host report the field as it is now, before a read (the queue is paused). Safari keeps the context it
    /// last reported to the keyboard when text comes in another way (a hardware keyboard, a paste): the windows then
    /// show text that is no longer there. A move of one character and back makes it report afresh; each move is given
    /// the settle gap (the proxy shows a move before the host applied it). Not with a selection (a move would collapse it).
    @discardableResult private func refreshContext() async -> Bool {
        guard queue.ownsRead, isVisible, !isTornDown, !queue.hasUnverifiedInput,
              !shouldCancelFieldOperation, !Task.isCancelled else { return false }
        guard document.selectedText?.isEmpty != false else { return true }
        let id = document.documentID
        let origin = (before: shown(document.contextBefore), after: shown(document.contextAfter))
        guard id != nil else { return false }
        // An empty report offers no safe position to probe. In particular, never perform a blind back/forward pair.
        guard let character = origin.before.last ?? origin.after.first else { return true }
        isNudging = true
        defer { isNudging = false }
        let backward = !origin.before.isEmpty
        let units = charactersField == id ? 1 : String(character).utf16.count
        let step = backward ? -units : units
        let moved = (before: backward ? String(origin.before.dropLast()) : origin.before + String(character),
                     after: backward ? String(character) + origin.after : String(origin.after.dropFirst()))
        func settle() async { await Task.detached { try? await Task.sleep(for: .milliseconds(FieldReader.walkSettleMs)) }.value }
        func shows(_ window: (before: String, after: String)) -> Bool {
            FieldMatch.confirms(expectedBefore: window.before, expectedAfter: window.after,
                                reportedBefore: shown(document.contextBefore), reportedAfter: shown(document.contextAfter))
        }
        dispatch(.move(step), reading: true)
        var landed = false
        for _ in 0..<6 {
            await settle()
            guard isVisible, !isTornDown, document.documentID == id else { return false }
            if shows(moved) { landed = true; break }
        }
        guard landed else { return false }
        dispatch(.move(-step), reading: true)
        for _ in 0..<6 {
            await settle()
            guard isVisible, !isTornDown, document.documentID == id else { return false }
            if shows(origin) { return true }
        }
        return false
    }
    /// The text Legato typed in this appearance that still ends at the cursor: the instruction scope `session`.
    @ObservationIgnored private var sessionSpan = SessionSpan()
    /// What the last read showed for an instruction, so `read_more` continues from it.
    @ObservationIgnored private var fieldRead: (instructionID: String, documentID: String?, reply: FieldReadReply)?
    @ObservationIgnored private var serving = false

    /// The app's notes and the poll: a read to serve, an edit to land.
    private func receiveInstruction() {
        guard !isTornDown else { return }
        guard isVisible, !serving, !draftEvidence.isPending else { return }
        #if DEBUG || LEGATO_INTERNAL
        if let request = link.takeFieldProbe() {
            serving = true
            Task { [weak self] in
                await self?.serveFieldProbe(request)
                self?.serving = false
                self?.receiveInstruction()
            }
            return
        }
        // The explicit development lease suspends every normal reader and writer.
        if probeLease != nil { return }
        #endif
        // One at a time: a read never walks while an edit's ops are still landing, and the other way round.
        if let request = link.takeReadRequest() {
            serving = true
            Task { [weak self] in
                await self?.serveRead(request)
                self?.serving = false
                self?.receiveInstruction()
            }
        } else if let edit = link.takeInstructionEdit() {
            serving = true
            Task { [weak self] in
                await self?.landInstructionEdit(edit)
                self?.serving = false
                self?.receiveInstruction()
            }
        }
    }

    #if DEBUG || LEGATO_INTERNAL
    @ObservationIgnored private var probeLease: UUID?
    @ObservationIgnored private var probeSessionID: String?
    @ObservationIgnored private var probeFieldID: String?
    @ObservationIgnored private var probeExpiry: Task<Void, Never>?
    /// Writes allowed: the field was empty at `begin` or its window held `FieldProbeRequest.marker`.
    @ObservationIgnored private var probeWritable = false
    /// Host callbacks during one move or write, with the proxy as each one saw it.
    @ObservationIgnored private var probeTrace: [FieldProbeObservation]?
    @ObservationIgnored private var probeTraceStart = 0.0

    private func probeObservation(since start: Double, event: String? = nil) -> FieldProbeObservation {
        let secure = document.isSecureTextEntry
        return FieldProbeObservation(elapsedMs: Self.uptimeMs - start, uptimeMs: Self.uptimeMs,
            before: secure ? "" : document.contextBefore, after: secure ? "" : document.contextAfter,
            selected: secure ? nil : document.selectedText, hasText: document.hasText,
            fieldID: document.documentID, secure: secure,
            nativeTextChangeCount: nativeTextChangeCount, nativeSelectionChangeCount: nativeSelectionChangeCount,
            event: event)
    }

    private func traceProbe(_ event: String) {
        guard probeTrace != nil else { return }
        probeTrace?.append(probeObservation(since: probeTraceStart, event: event))
    }

    /// Abandonment timeout is an operational safety policy, not a host latency measurement.
    private func refreshProbeExpiry() {
        probeExpiry?.cancel()
        let lease = probeLease
        probeExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(120))
            guard !Task.isCancelled, let self, self.probeLease == lease else { return }
            self.endFieldProbe()
        }
    }

    /// Leave the caret exactly where the operator put it; discard stale plans and seed from host truth.
    private func endFieldProbe() {
        guard probeLease != nil else { return }
        probeExpiry?.cancel(); probeExpiry = nil
        probeLease = nil; probeSessionID = nil; probeFieldID = nil; probeWritable = false; probeTrace = nil
        isReadingField = false
        fieldOperationCancelled = true
        forgetLiveRun(reason: .probeEnded)
        resetQueue(reason: "probe-ended")
        queue.observe(currentReport, callback: .selection)
        sessionSpan.broken(); fieldRead = nil
        if isVisible { documentDidChange() }
    }

    private func serveFieldProbe(_ request: FieldProbeRequest) async {
        let start = Self.uptimeMs
        func reply(_ error: String? = nil, _ observations: [FieldProbeObservation] = []) {
            link.writeFieldProbe(FieldProbeReply(request: request, active: probeLease != nil,
                ownsLease: probeLease != nil && queue.ownsRead && cursorReadID == probeLease,
                fieldID: document.documentID, error: error, observations: observations))
        }
        func observation(_ event: String? = nil) -> FieldProbeObservation { probeObservation(since: start, event: event) }
        guard (0...10_000).contains(request.milliseconds), request.delta != Int.min,
              Date().timeIntervalSince(request.at) <= LinkChannel.requestMaxAge else {
            return reply("Invalid or expired probe operation.")
        }
        guard isVisible, !isTornDown, document.documentID != nil, !document.isSecureTextEntry else {
            endFieldProbe()
            return reply("Probe requires a visible nonsecure field.")
        }
        if request.action == .begin {
            guard probeLease == nil else { return reply("A probe session already owns the field. End it first.") }
            guard !routeOpen, !liveRunning, queue.isIdle, !queue.hasUserInput,
                  !isFieldBusy, cursorReadID == nil else {
                return reply("Stop dictation and let pending field work finish before beginning a raw probe.")
            }
            syncQueueField()
            guard let lease = await pauseQueue() else { return reply("The queue could not grant an exclusive probe lease.") }
            probeLease = lease; probeSessionID = request.sessionID; probeFieldID = document.documentID
            probeWritable = !document.hasText
                || (document.contextBefore + document.contextAfter).contains(FieldProbeRequest.marker)
            isReadingField = true
            fieldOperationCancelled = false
            refreshProbeExpiry()
            return reply(nil, [observation()])
        }
        guard probeLease != nil, probeSessionID == request.sessionID,
              document.documentID == probeFieldID, cursorReadID == probeLease, queue.ownsRead else {
            if probeSessionID == request.sessionID { endFieldProbe() }
            return reply("The probe session is absent or its field/keyboard changed. Begin again.")
        }
        refreshProbeExpiry()
        switch request.action {
        case .begin: break // handled above
        case .end:
            let final = observation()
            endFieldProbe()
            reply(nil, [final])
        case .read, .status:
            reply(nil, [observation()])
        case .move, .pause, .delete, .insert, .burst:
            if request.writes, !probeWritable {
                return reply("Writes need a synthetic field: empty at begin, or showing \(FieldProbeRequest.marker) in its window.")
            }
            // Every call goes out back to back, with no wait in between; callbacks and silent window changes are
            // recorded until the settle time ends.
            let acting = request.action != .pause
            probeTraceStart = start
            probeTrace = acting ? [] : nil
            defer { probeTrace = nil }
            switch request.action {
            case .move: dispatch(.move(request.delta), reading: true)
            case .delete: apply(.deleteBackward(request.count ?? 0))
            case .insert: if let text = request.text { apply(.insert(text)) }
            case .burst:
                if request.delta != 0 { dispatch(.move(request.delta), reading: true) }
                if let count = request.count, count > 0 { apply(.deleteBackward(count)) }
                if let text = request.text { apply(.insert(text)) }
                if let back = request.back, back != 0 { dispatch(.move(back), reading: true) }
            default: break
            }
            var samples = acting ? [observation("sent")] : []
            if request.milliseconds > 0 {
                let deadline = start + Double(request.milliseconds)
                var last = samples.last
                while Self.uptimeMs < deadline, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(acting ? 5 : request.milliseconds))
                    guard acting else { break }
                    let now = observation("window")
                    if let seen = probeTrace, !seen.isEmpty { samples += seen; probeTrace = []; last = seen.last }
                    if let previous = last, (now.before, now.after, now.selected) != (previous.before, previous.after, previous.selected) {
                        samples.append(now); last = now
                    }
                }
            }
            guard !Task.isCancelled, isVisible, document.documentID == probeFieldID,
                  probeSessionID == request.sessionID, cursorReadID == probeLease, queue.ownsRead,
                  !document.isSecureTextEntry else {
                endFieldProbe()
                return reply("The field changed during the probe operation.")
            }
            samples += probeTrace ?? []
            if request.action == .pause || request.milliseconds > 0 { samples.append(observation("settled")) }
            reply(nil, samples)
        }
    }
    #endif

    /// Reads the field for the app (`link.read`). The context comes from what is known without moving the cursor (the
    /// windows around it, the session's text) and walks up only when no session text exists and the field shows more.
    /// `toCap` walks up and then down (below the cursor only the host's window is known until then), to the cap in all.
    private func serveRead(_ request: FieldReadRequest) async {
        activeInstructionID = request.instructionID; fieldOperationCancelled = false
        defer { completeFieldOperation() }
        guard Date().timeIntervalSince(request.at) <= LinkChannel.requestMaxAge, let documentID = document.documentID, !document.isSecureTextEntry else {
            return link.writeReadReply(FieldReadReply(id: request.id, state: .failed, error: "No text field to read."))
        }
        guard !queue.hasUnverifiedInput else {
            return link.writeReadReply(FieldReadReply(id: request.id, state: .failed,
                error: "This app did not confirm the cursor or text context. Nothing was moved or edited."))
        }
        // The keyboard's own writes on their way land first; then the queue lands the op in flight and brings the caret
        // home, and the read has the cursor to itself until it ends. That can take longer than the app waits for a first
        // answer: it hears that the read is under way.
        if !queue.isHome || queue.hasOwnWork { link.writeReadReply(FieldReadReply(id: request.id, state: .reading)) }
        let needsOwnWork = request.kind == .context || request.kind == .contextInPlace || request.kind == .cleanup
        let lease = needsOwnWork ? await pauseQueueAfterOwnWork() : await pauseQueue()
        guard let readLease = lease else {
            return link.writeReadReply(FieldReadReply(id: request.id, state: .failed, error: "The field is busy. Try again in a moment."))
        }
        defer { resumeQueue(readLease) }
        if request.kind == .cleanup {
            // The queue owns the known document and all pending words. Never walk or nudge a
            // host during automatic cleanup; a busy/unconfirmed field stays as typed.
            guard !queue.hasOwnWork, queue.seeded, queue.isHome,
                  FieldMatch.confirms(expectedBefore: queue.expectedBefore, expectedAfter: queue.expectedAfter,
                                      reportedBefore: shown(document.contextBefore), reportedAfter: shown(document.contextAfter)),
                  document.selectedText?.isEmpty != false else {
                return link.writeReadReply(FieldReadReply(id: request.id, state: .failed, error: "The field is not ready for cleanup."))
            }
            markRead(request.instructionID)
            return link.writeReadReply(FieldReadReply(id: request.id, state: .done,
                above: queue.expectedBefore, below: queue.expectedAfter, documentID: documentID, draftID: draftID))
        }
        guard await refreshContext() else {
            return link.writeReadReply(FieldReadReply(id: request.id, state: .failed,
                error: "This app did not confirm the cursor position. Nothing was edited."))
        }
        guard document.documentID == documentID else {
            return link.writeReadReply(FieldReadReply(id: request.id, state: .failed, error: "No text field to read."))
        }
        guard !link.instructionCancelled(request.instructionID) else {
            return link.writeReadReply(FieldReadReply(id: request.id, state: .failed, error: "This instruction was cancelled."))
        }
        // The edit that comes back finds its scope through the changes made from now on (`FieldQueue.markRead`).
        if request.kind == .context || request.kind == .contextInPlace { markRead(request.instructionID) }
        let before = shown(document.contextBefore), after = shown(document.contextAfter)
        let selection = document.selectedText.flatMap { $0.isEmpty ? nil : $0 }
        #if DEBUG
        WindowProbe.log("read kind=\(request.kind.rawValue) selected=\(WindowProbe.show(document.selectedText)) before=\(WindowProbe.show(before)) after=\(WindowProbe.show(after))")
        #endif
        // Below the cursor: the host's window, unverified (whether the field ends there is known only after a walk down).
        let below = String(after.prefix(FieldReader.defaultCap))
        var reply = FieldReadReply(id: request.id, state: .done, below: below, selection: selection,
                                   stopBelow: after.isEmpty ? .start : .unread, moreBelow: !after.isEmpty, documentID: documentID)
        switch request.kind {
        case .cleanup: return // handled from the confirmed queue snapshot above
        case .context, .contextInPlace:
            if selection != nil {
                // A walk would collapse the selection: only the windows around it, and only the selection is edited.
                reply.above = before; reply.stop = .unread; reply.moreAbove = !before.isEmpty
            } else if !sessionSpan.text.isEmpty, OwnEditEcho.isSame(expected: sessionSpan.text, reported: before) {
                let session = sessionSpan.text
                reply.above = before.count > session.count ? before : session
                reply.sessionLength = session.count
                let atStart = sessionSpan.startsField && reply.above == session
                reply.stop = atStart ? .start : .unread; reply.moreAbove = !atStart
            } else if before.isEmpty {
                reply.stop = .start
            } else if request.kind == .contextInPlace {
                // No walk: a selection the host does not report would be lost. Only the window, trusted from its start.
                reply.above = String(FieldReader.trusted(before: before)); reply.stop = .unread; reply.moreAbove = true
            } else {
                guard let read = await walk(request, run: { reader, proxy in await reader.readUp(proxy, known: "", limit: .cap) }) else { return }
                reply.above = read.text; reply.stop = read.stop; reply.moreAbove = read.moreRemains
            }
        case .more, .toCap:
            guard let last = fieldRead, last.instructionID == request.instructionID, last.documentID == documentID else {
                return link.writeReadReply(FieldReadReply(id: request.id, state: .failed, error: "The text changed while it was read."))
            }
            reply = last.reply; reply.id = request.id
            guard selection == nil else { return link.writeReadReply(reply) }
            // A stop that is not the cap's or a block's ends the text the user is working on: nothing more there to read.
            let openAbove = reply.moreAbove && [.unread, .block].contains(reply.stop)
            let openBelow = request.kind == .toCap && reply.moreBelow && [.unread, .block].contains(reply.stopBelow ?? .unread)
            if openAbove {
                let known = reply.above
                guard let read = await walk(request, run: { reader, proxy in
                    await reader.readUp(proxy, known: known, limit: request.kind == .more ? .block : .cap)
                }) else { return }
                reply.above = read.text; reply.stop = read.stop; reply.moreAbove = read.moreRemains
            }
            let room = FieldReader.defaultCap - reply.above.count
            if openBelow, room > reply.below.count {
                let known = reply.below
                guard let read = await walk(request, run: { reader, proxy in await reader.readDown(proxy, known: known, room: room) }) else { return }
                reply.below = read.text; reply.stopBelow = read.stop; reply.moreBelow = read.moreRemains
            }
        }
        guard !link.instructionCancelled(request.instructionID), document.documentID == documentID else {
            return link.writeReadReply(FieldReadReply(id: request.id, state: .failed, error: "This instruction was cancelled or the field changed."))
        }
        fieldRead = (request.instructionID, documentID, reply)
        trace?("instruction read kind=\(request.kind.rawValue) above=\(reply.above.count) stop=\(reply.stop.rawValue) below=\(reply.below.count) stopBelow=\(reply.stopBelow?.rawValue ?? "unread") session=\(reply.sessionLength)")
        link.writeReadReply(reply)
    }

    /// The self-verifying walk (`FieldReader`), with the strip's "reading" state; a failure is answered (no partial text).
    private func walk(_ request: FieldReadRequest,
                      run: (FieldReader, any FieldWindowProxy) async -> Result<FieldReader.Result, FieldReader.Failure>) async -> FieldReader.Result? {
        link.writeReadReply(FieldReadReply(id: request.id, state: .reading))
        isReadingField = true
        syncRowTakeover()
        let started = Date()
        #if DEBUG
        let windows: any FieldWindowProxy = WindowProbe.enabled ? WindowProbe(DocumentWindows(document, cancelled: { [weak self] in self?.shouldCancelFieldOperation == true }, canMove: { [weak self] in self?.isVisible == true && self?.isTornDown == false && self?.queue.ownsRead == true }, move: { [weak self] units in self?.dispatch(.move(units), reading: true) })) : DocumentWindows(document, cancelled: { [weak self] in self?.shouldCancelFieldOperation == true }, canMove: { [weak self] in self?.isVisible == true && self?.isTornDown == false && self?.queue.ownsRead == true }, move: { [weak self] units in self?.dispatch(.move(units), reading: true) })
        #else
        let windows: any FieldWindowProxy = DocumentWindows(document, cancelled: { [weak self] in self?.shouldCancelFieldOperation == true }, canMove: { [weak self] in self?.isVisible == true && self?.isTornDown == false && self?.queue.ownsRead == true }, move: { [weak self] units in self?.dispatch(.move(units), reading: true) })
        #endif
        let field = document.documentID
        let result = await run(reader(for: field), windows)
        if case .success(let read) = result { learn(read, field: field) }
        isReadingField = false
        // The cursor is back where it was: the keyboard catches up with the field once.
        documentDidChange()
        syncRowTakeover()
        switch result {
        case .success(let read):
            trace?("instruction walk ok added=\(read.added) steps=\(read.steps) rereads=\(read.rereads) ms=\(Int(Date().timeIntervalSince(started) * 1000))")
            return read
        case .failure(let failure):
            trace?("instruction walk failed reason=\(String(describing: failure)) ms=\(Int(Date().timeIntervalSince(started) * 1000))")
            var reply = FieldReadReply(id: request.id, state: .failed, error: failure.message)
            reply.lasting = failure.isLasting
            link.writeReadReply(reply)
            return nil
        }
    }

    /// Lands an instruction's result (or its undo) through the queue as minimal character edits of exactly the scope,
    /// wherever that text is now (the user may have typed or moved meanwhile; the queue finds it again). Text that is
    /// gone or changed is not edited: the ack says why, and the app keeps the original and the rewrite in History.
    private func landInstructionEdit(_ edit: ScopedEdit) async {
        activeInstructionID = edit.instructionID; fieldOperationCancelled = false
        defer { completeFieldOperation() }
        guard let documentID = document.documentID, edit.documentID == nil || edit.documentID == documentID, !document.isSecureTextEntry else {
            return link.writeInstructionEditAck(ScopedEditAck(id: edit.id, applied: false, reason: "The text field changed, so nothing was edited."))
        }
        observeDraftBoundary()
        guard !queue.hasUnverifiedInput else {
            return link.writeInstructionEditAck(ScopedEditAck(id: edit.id, applied: false,
                reason: "This app did not confirm the cursor or text context. Nothing was moved or edited."))
        }
        guard edit.draftID == nil || edit.draftID == draftID else {
            return link.writeInstructionEditAck(ScopedEditAck(id: edit.id, applied: false, reason: "The draft was sent or cleared, so nothing was edited."))
        }
        guard !link.instructionCancelled(edit.instructionID) else {
            return link.writeInstructionEditAck(ScopedEditAck(id: edit.id, applied: false, reason: "The instruction was cancelled before editing."))
        }
        let queued = FieldQueue.Edit(id: edit.id, kind: .magic, before: edit.before, after: edit.after, selected: edit.selected,
                                     target: edit.target, cursorAtEnd: edit.cursorAtEnd, readID: edit.instructionID,
                                     requiresShadowRead: edit.requiresShadowRead)
        let started = Date()
        let outcome: FieldQueue.Event? = await withCheckedContinuation { continuation in
            magicEditIDs[edit.id] = edit.instructionID
            enqueue(queued, completion: { continuation.resume(returning: $0) })
            pump()
            // A queue that never answers (the keyboard went away mid-edit answers with a drop) is bounded by the
            // app's own wait; a later answer is ignored.
        }
        magicEditIDs[edit.id] = nil
        queue.forgetRead(edit.instructionID)
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        typing.hostEdited()
        fieldRead = nil
        switch outcome {
        case .applied(_, let cursor, let text)?:
            let newBefore = String(decoding: Array(text.result.utf16.prefix(cursor)), as: UTF16.self)
            if edit.selected == nil { sessionSpan.edited(before: edit.before, newBefore: newBefore) } else { sessionSpan.broken() }
            var forward = queued
            forward.readID = nil
            forward.requiresShadowRead = nil
            forward.target = text.result
            if edit.selected != nil {
                forward.before = edit.scopeText; forward.after = ""; forward.selected = nil
            }
            let inverse = FieldQueue.Edit(kind: .undo, before: newBefore,
                after: String(decoding: Array(text.result.utf16.dropFirst(cursor)), as: UTF16.self),
                target: text.original, cursorAtEnd: false)
            queue.history.recordScoped(forward: forward, inverse: inverse)
            syncHistory()

            trace?("instruction edit applied ms=\(ms) chars=\(edit.scopeText.count)->\(edit.target.count)")
            link.writeInstructionEditAck(ScopedEditAck(id: edit.id, applied: true, cursor: cursor, confirmedText: text.result))
        case .dropped(let drop)?:
            sessionSpan.broken()
            trace?("instruction edit dropped reason=\(drop.reason.rawValue) ms=\(ms)")
            let unplaceable: Bool? = drop.reason == .unplaceable ? true : nil
            let reason = switch drop.reason {
            case .changed, .userEdited: "The text changed, so the edit was not made. The original and rewrite are available in History."
            case .selectionChanged: "The selection changed, so nothing was edited."
            case .unplaceable: "The text could not be found again, so the edit was not made. The original and rewrite are available in History."
            case .reset: "The text field went away. The original and rewrite are available in History. Check the text."
            }
            // Preserve both the observed partial and the resolved cleanup target for recovery.
            let partial = drop.partial == edit.scopeText ? nil : drop.partial
            let recoveryTarget = drop.shadowCommitted ? drop.text : nil
            link.writeInstructionEditAck(ScopedEditAck(id: edit.id, applied: false, reason: reason, partial: partial,
                                                       stopped: partial != nil || recoveryTarget != nil ? true : nil,
                                                       unplaceable: unplaceable, recoveryTarget: recoveryTarget))
        default:
            link.writeInstructionEditAck(ScopedEditAck(id: edit.id, applied: false, reason: "The instruction was cancelled. The original and rewrite are available in History."))
        }
        documentDidChange()
    }

    /// Instruction edits on their way, by edit id (their instruction ids): a cancelled instruction's edit leaves the queue.
    @ObservationIgnored private var magicEditIDs: [String: String] = [:]

    private func cancelRevokedInstructionEdits() {
        for (editID, instructionID) in magicEditIDs where link.instructionCancelled(instructionID) {
            magicEditIDs[editID] = nil
            queue.cancelEdit(editID)
            handle(queue.drainEvents())
            if let completion = editCompletions.removeValue(forKey: editID) {
                completion(nil)
            }
        }
    }

    // MARK: Cursor control

    /// A key, a pan or a word-row tap while a walk reads the field: the walk stops (and puts the cursor back), the
    /// instruction is cancelled, and the input lands after it. Nothing waits for more than that.
    private func userPreemptsFieldRead() {
        #if DEBUG || LEGATO_INTERNAL
        endFieldProbe()
        #endif
        guard isReadingField || isNudging || cursorReadID != nil else { return }
        fieldOperationCancelled = true
        if let id = activeInstructionID { link.cancelInstruction(id) }
    }

    func cursorPanBegan() {
        userPreemptsFieldRead()
        queue.history.cursorMoved()
        wordRow.cursorPanBegan()
        syncHistory()
    }

    /// The public keyboard proxy exposes insertion offsets, not host line rectangles: the queue moves the cursor by
    /// characters within the text it knows (a selection collapses first).
    func moveCursor(by characters: Int) {
        guard characters != 0 else { return }
        userPreemptsFieldRead()
        enqueue(.move(characters))
        pump()
    }

    func cursorPanEnded() { pump() }

    // MARK: Typing

    /// A Return holds no clear back (`ClearWatch.returnTyped`): in a chat app it sends and empties the field.
    /// `contextBefore`: the text before the cursor as the typing model tracks it (the field's own report lags).
    /// The key goes to the queue's front: it lands at the user's cursor behind at most the op in flight (a word the
    /// dictation was revealing is finished in front of it). Returns false: the key itself is all that was typed.
    @discardableResult
    func type(_ text: String, contextBefore: String? = nil) -> Bool {
        userPreemptsFieldRead()
        beforeUserEdit()
        let before = contextBefore ?? typing.contextBefore
        let selected = document.selectedText
        prepareStyleKey(.insert(text), replacing: selected ?? "", with: text, before: before)
        enqueue(.insert(text))
        if let selected, !selected.isEmpty {
            queue.history.record(removed: selected, inserted: text, at: Date(), contextBefore: before + text) // the key replaced the selection
            wordRow.interruptTyping()
        } else {
            queue.history.typed(text, at: Date(), contextBefore: before + text)
            wordRow.typed(text, before: before)
        }
        syncHistory()
        wordRow.keystroke(contextBefore: before + text)
        pump()
        return false
    }

    func deleteBackward(contextBefore: String? = nil) {
        userPreemptsFieldRead()
        beforeUserEdit()
        let before = contextBefore ?? typing.contextBefore
        let selected = document.selectedText
        let deletesSelection = selected?.isEmpty == false
        let remaining = deletesSelection ? before : String(before.dropLast())
        prepareStyleKey(.deleteBackward(1), replacing: selected ?? before.last.map(String.init) ?? "", with: "", before: before)
        enqueue(.deleteBackward)
        if let selected, deletesSelection {
            queue.history.record(removed: selected, inserted: "", at: Date(), contextBefore: before)
            wordRow.interruptTyping()
        } else if let last = before.last {
            queue.history.deleted(String(last), at: Date(), contextBefore: remaining)
            wordRow.deletedTyped()
        }
        syncHistory()
        wordRow.keystroke(contextBefore: remaining)
        pump()
    }

    private func prepareStyleKey(_ op: ShadowOp, replacing old: String, with new: String, before: String) {
        styleKey = nil
        guard styleLog != nil, StyleDiagnosticEvent.containsEmoji(old) || StyleDiagnosticEvent.containsEmoji(new),
              let field = styleField, queue.isIdle, !draftEvidence.isPending else { return }
        armCorrections()
        let report = currentReport
        guard report.before == before else { return }
        let start = report.before.count - (report.selected == nil ? old.count : 0)
        guard let takeID = styleTake(report: report, start: start, end: start + old.count) else { return }
        let expected = FieldQueue.Report(before: String(report.before.prefix(start)) + new, after: report.after)
        styleKey = .init(field: field, operation: op, expected: expected,
                         event: .init(takeID: takeID, platform: .iOS, action: .typed, context: field.context, before: old, after: new))
    }

    /// One edit of the word row (a completion or a swap), or of undo and redo: the span around the cursor becomes
    /// `edit.insert`, as minimal character edits through the queue, ahead of later keys. `removed` is the text the edit
    /// takes out, for the history; `asTyping` marks a completion, which the row follows up with predictions and which
    /// counts as typed text. `record: false` is for undo and redo, which move the history themselves.
    func applyEdit(_ edit: WordEdit, removed: String, asTyping: Bool, record: Bool = true, evidence: [TermEvidence] = [], retract: Bool = false) {
        userPreemptsFieldRead()
        beforeUserEdit()
        let before = typing.contextBefore
        let after = document.contextAfter
        let moved = before + String(after.prefix(edit.forward))
        let expected = String(moved.dropLast(edit.deleteCount)) + edit.insert
        let old = String(moved.suffix(edit.deleteCount))
        let oldAfter = String(after.prefix(edit.forward))
        guard old.count == edit.deleteCount, oldAfter.count <= old.count else {
            show("The word changed, so nothing was edited."); return
        }
        if asTyping { wordRow.beginCompletion(deleting: edit.deleteCount) }
        else { wordRow.interruptTyping() }
        let queued = FieldQueue.Edit(kind: record ? .word : .undo, before: shown(String(old.dropLast(oldAfter.count))),
                                     after: shown(oldAfter), target: shown(edit.insert))
        let field = styleField
        var styleID: UUID?
        if field != nil, (record || retract), document.selectedText == nil, before == document.contextBefore {
            armCorrections()
            let end = before.count + oldAfter.count
            styleID = styleTake(report: currentReport, start: end - old.count, end: end)
        }
        enqueue(queued, user: true) { [weak self] outcome in
            guard let self else { return }
            guard case .applied? = outcome else {
                if !record { self.queue.history.clear(); self.syncHistory() }
                self.show("The text changed, so nothing was edited.")
                return
            }
            if let styleID, let field, field == self.styleField, case .applied(_, _, let confirmed)? = outcome {
                self.styleLog?.record(takeID: styleID, action: record ? .suggestion : .undo, context: field.context,
                                      before: confirmed.original, after: confirmed.result)
            }
            if asTyping { self.wordRow.completed(with: edit.insert) }
            self.wordRow.willApplyOwnEdit(expectedContextBefore: expected)
            if record { self.queue.history.record(removed: removed, inserted: edit.insert, at: Date(), contextBefore: expected) }
            for action in evidence {
                if record { self.queue.history.attachEvidence(action) }
                self.wordRow.updateEvidence(action, retract: retract)
            }
            self.syncHistory()
            self.typing.ownEdit(contextBefore: expected)
            if asTyping || !record { self.wordRow.keystroke(contextBefore: expected) }
        }
        pump()
    }

    // MARK: Undo and redo

    /// The dictation key's swipes left and right undo and redo the keyboard's own edits; not while a run is active.
    var canUndo: Bool { undoAvailable && !runActive }
    var canRedo: Bool { redoAvailable && !runActive }

    private func syncHistory() {
        if undoAvailable != queue.history.canUndo { undoAvailable = queue.history.canUndo }
        if redoAvailable != queue.history.canRedo { redoAvailable = queue.history.canRedo }
    }

    func undo() {
        guard canUndo else { return }
        userPreemptsFieldRead()
        prepareHistoryStep(discardingTyped: true)
        let evidence = queue.history.undoEvidence
        guard let step = queue.history.undo(contextBefore: typing.contextBefore) else { return historyRefused() }
        syncHistory()
        run(step, undoing: true, evidence: evidence)
    }

    func redo() {
        guard canRedo else { return }
        userPreemptsFieldRead()
        prepareHistoryStep(discardingTyped: false)
        let evidence = queue.history.redoEvidence
        guard let step = queue.history.redo(contextBefore: typing.contextBefore) else { return historyRefused() }
        syncHistory()
        run(step, undoing: false, evidence: evidence)
    }

    /// Undoing typing drops the typing buffer (what is taken back is not learned); a redo has nothing typed to lose.
    private func prepareHistoryStep(discardingTyped: Bool) {
        if discardingTyped { wordRow.discardTyping() } else { wordRow.interruptTyping() }
    }

    /// The field changed behind the keyboard's back: the guard cleared the history.
    private func historyRefused() {
        syncHistory()
        show("The text changed, so there is nothing to undo.")
    }

    private func run(_ step: EditHistory.Step, undoing: Bool, evidence: [TermEvidence]) {
        switch step {
        case .edit(let edit):
            applyEdit(edit, removed: "", asTyping: false, record: false, evidence: evidence, retract: undoing)
        case .scoped(var edit):
            edit.id = UUID().uuidString
            enqueue(edit, completion: { [weak self] event in
                guard let self else { return }
                if case .applied = event {} else {
                    if undoing { self.queue.history.revertUndo() } else { self.queue.history.revertRedo() }
                }
                self.syncHistory()
            })
            pump()
        case .version:
            if undoing { queue.history.revertUndo() } else { queue.history.revertRedo() }
            syncHistory()
        }
    }

    private func beforeUserEdit() {
        dismissLiveRecovery()
    }

    // MARK: Mic key

    /// Whether the app is listening right now, rather than preparing resources or starting capture.
    var isCapturing: Bool {
        if routeOpen { return true }
        guard let host, now.timeIntervalSince(host.beatAt) < LinkChannel.beatFreshness else { return false }
        return host.phase == .listening
    }

    /// What tapping the mic key does now.
    var micMode: MicKeyMode {
        if routeOpen { return .remote(.stop) }
        if pendingRemoteStartID != nil, hasFullAccess() { return .remote(.stop) }
        if let until = forcedOpenAppUntil, until > now, hasFullAccess() { return .openApp }
        return MicKeyMode.resolve(host: host, now: now, fullAccess: hasFullAccess())
    }

    /// What the open-app key asks of the app: to arm the microphone, not to dictate (the app is in front
    /// of the host app's field then). The dictation starts with the next tap, back in the host app.
    var openAppCommand: RequestCommand { MicKeyMode.openApp.request ?? .arm }

    /// The mic key was tapped. In `.openApp` mode the key is a `Link` that opens the app by itself; this
    /// sends the same request over the link, for an app that is already running.
    func micTapped() {
        if routeOpen { noteStop(); sendDictationControl(.stop); return }
        reloadHost()
        let mode = micMode
        switch mode {
        case .needsFullAccess:
            trace?("mic mode=needsFullAccess")
            show("Turn on Allow Full Access for Legato in Settings > General > Keyboard to dictate.")
        case .openApp:
            trace?("mic mode=openApp")
            let id = openAppRequestID
            link.send(openAppCommand, id: id)
            Task { [weak self] in
                let result = await self?.link.awaitAck(id: id, timeout: LinkChannel.ackTimeout)
                self?.trace?("ack result=\(result?.rawValue ?? "timeout")")
            }
            // The Link reads its URL as the tap lands; a fresh id is for the next tap.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.openAppRequestID == id else { return }
                self.openAppRequestID = UUID().uuidString
            }
        case .remote(let action):
            trace?("mic mode=remote-\(action == .start ? "start" : "stop")")
            if action == .stop { noteStop() }
            let id = UUID().uuidString
            remoteRequestID = id
            pendingRemoteStartID = action == .start ? id : nil
            syncRowTakeover()
            Task { await sendRemote(action, id: id) }
        }
    }

    /// Asks the running app; without an ack in time (or an ack of `hop`) the key becomes an open-app
    /// key for a few seconds, because opening the app takes a real tap on the Link.
    private func sendRemote(_ action: RemoteAction, id: String) async {
        guard remoteRequestID == id else { return }
        link.send(action == .start ? .start : .stop, id: id)
        let result = await link.awaitAck(id: id, timeout: LinkChannel.ackTimeout)
        guard remoteRequestID == id, isVisible else { return }
        trace?("ack result=\(result?.rawValue ?? "timeout")")
        guard result != .accepted else {
            // "Accepted" is the app taking the request on; a start can still fail afterwards (the system
            // refused the microphone), and then the app answers the same request again with `hop`.
            if action == .start { await watchForFailedStart(id: id) }
            return
        }
        pendingRemoteStartID = nil
        needsAppOpened()
    }

    /// Watches a start the app accepted until the run is listening, or the app says it could not start.
    private func watchForFailedStart(id: String) async {
        #if DEBUG
        await beforeStartWatch?()
        #endif
        var missingHostSince: ContinuousClock.Instant?
        while remoteRequestID == id, isVisible {
            if let ack = link.readAck(), ack.id == id, ack.result == .hop {
                trace?("ack result=hop-after-accept")
                pendingRemoteStartID = nil
                needsAppOpened()
                return
            }
            reloadHost()
            if let host {
                missingHostSince = nil
                if now.timeIntervalSince(host.beatAt) >= LinkChannel.beatFreshness {
                    pendingRemoteStartID = nil
                    needsAppOpened()
                    return
                }
                if let completion = host.startCompletion, completion.requestIDs.contains(id) {
                    pendingRemoteStartID = nil
                    syncRowTakeover()
                    if completion.needsForeground { needsAppOpened() }
                    return
                }
                if host.phase == .listening {
                    pendingRemoteStartID = nil
                    syncRowTakeover()
                    return
                }
            } else {
                let instant = ContinuousClock.now
                if missingHostSince == nil { missingHostSince = instant }
                if let missingHostSince, instant - missingHostSince >= .seconds(LinkChannel.beatFreshness) {
                    pendingRemoteStartID = nil
                    needsAppOpened()
                    return
                }
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    /// The app can't dictate from where it is: the mic key becomes an open-app key for a few seconds.
    private func needsAppOpened() {
        reloadHost()
        forcedOpenAppUntil = now.addingTimeInterval(5)
        openAppRequestID = UUID().uuidString
        show("Legato needs to open. Tap the mic again.")
    }

    // MARK: Status

    /// The top bar's dictation line: the live text while a `.hold` run listens (nothing is typed then),
    /// "Listening…" otherwise, "Cleaning up…" while a run with cleanup finishes.
    var dictationStatus: String? {
        if pendingRemoteStartID != nil, host?.phase != .starting, host?.phase != .listening { return "Preparing dictation…" }
        guard let host, now.timeIntervalSince(host.beatAt) < LinkChannel.beatFreshness else { return nil }
        if host.preparingRequestID != nil { return "Preparing dictation…" }
        switch host.phase {
        case .starting:
            return "Starting dictation…"
        case .listening:
            return "Listening…"
        case .finishing:
            return "Cleaning up…"
        case .idle:
            return nil
        }
    }

    /// Local palette by default; the configured system control receives its own UIKit touches.
    func emojiTapped() {
        guard !emojiSystemSwitcher else { return }
        typing.openEmojiPanel()
    }

    private func show(_ text: String) {
        hint = text
        syncRowTakeover()
        hintTimeout?.cancel()
        hintTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.hint = nil
            self?.syncRowTakeover()
        }
    }
}

/// The field's windows for `FieldReader`, over the keyboard's document.
#if DEBUG
/// Debug: logs every window the walk reads and every move (`defaults write <keyboard bundle> LegatoWindowProbe -bool YES`;
/// synthetic text only, on a simulator).
@MainActor private final class WindowProbe: FieldWindowProxy {
    static var enabled: Bool { UserDefaults.standard.bool(forKey: "LegatoWindowProbe") }
    private static let logger = Logger(subsystem: "de.gruenwald.legato", category: "probe")
    static func log(_ message: String) { guard enabled else { return }; logger.debug("\(message, privacy: .public)") }
    static func show(_ text: String?) -> String {
        guard let text else { return "nil" }
        let escaped = text.unicodeScalars.map { s -> String in
            switch s { case "\n": "<NL>"; case "\u{2029}": "<PS>"; case "\u{2028}": "<LS>"; case "\u{FFFC}": "<OBJ>"; case "\u{A0}": "<NBSP>"
            default: s.value < 32 ? String(format: "<%02X>", s.value) : String(s) }
        }.joined()
        return "\(text.utf16.count)|\(escaped)|"
    }
    private let base: any FieldWindowProxy
    init(_ base: any FieldWindowProxy) { self.base = base }
    var windowBefore: String { let w = base.windowBefore; Self.log("  before=\(Self.show(w))"); return w }
    var windowAfter: String { let w = base.windowAfter; Self.log("  after=\(Self.show(w))"); return w }
    var isCancelled: Bool { base.isCancelled }
    func move(by units: Int) { Self.log("  move \(units)"); base.move(by: units) }
    func pause(milliseconds: Int) async { await base.pause(milliseconds: milliseconds) }
}
#endif

/// The field's windows as instructions count them (`KeyboardController.shown`).
@MainActor private final class ShownWindows: FieldWindowProxy {
    private let document: any TextDocument
    private let documentID: String?
    private let shown: (String) -> String
    private let cancelled: () -> Bool
    private let canMove: () -> Bool
    private let dispatchMove: (Int) -> Void
    var isCancelled: Bool { cancelled() }
    init(_ document: any TextDocument, shown: @escaping (String) -> String, cancelled: @escaping () -> Bool, canMove: @escaping () -> Bool, move: @escaping (Int) -> Void) {
        self.document = document; self.documentID = document.documentID; self.shown = shown
        self.cancelled = cancelled; self.canMove = canMove; self.dispatchMove = move
    }
    var windowBefore: String { document.documentID == documentID ? shown(document.contextBefore) : "" }
    var windowAfter: String { document.documentID == documentID ? shown(document.contextAfter) : "" }
    func move(by units: Int) {
        guard canMove(), document.documentID == documentID else { return }
        dispatchMove(units)
    }
    func pause(milliseconds: Int) async {
        // Restoration still needs real host turns when the requesting task was cancelled.
        await Task.detached { try? await Task.sleep(for: .milliseconds(max(milliseconds, FieldReader.walkSettleMs))) }.value
    }
}

@MainActor private final class DocumentWindows: FieldWindowProxy {
    private let document: any TextDocument
    private let documentID: String?
    private let cancelled: () -> Bool
    private let canMove: () -> Bool
    private let dispatchMove: (Int) -> Void
    var isCancelled: Bool { cancelled() }
    init(_ document: any TextDocument, cancelled: @escaping () -> Bool, canMove: @escaping () -> Bool, move: @escaping (Int) -> Void) {
        self.document = document; self.documentID = document.documentID
        self.cancelled = cancelled; self.canMove = canMove; self.dispatchMove = move
    }
    var windowBefore: String { document.documentID == documentID ? document.contextBefore : "" }
    var windowAfter: String { document.documentID == documentID ? document.contextAfter : "" }
    func move(by units: Int) {
        guard canMove(), document.documentID == documentID else { return }
        dispatchMove(units)
    }
    func pause(milliseconds: Int) async {
        // Restoration still needs real host turns when the requesting task was cancelled.
        await Task.detached { try? await Task.sleep(for: .milliseconds(max(milliseconds, FieldReader.walkSettleMs))) }.value
    }
}
