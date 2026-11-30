import Foundation
import Observation
import LegatoComposerDoc
import LegatoKeyboardCore

/// Collects a spoken Magic instruction: its words while instruction mode is on (`begin` … `end`), shown as the strip's
/// transcript (the Mac's dictation pill), then handed to `onDraftInstruction` (the Mac draft refines itself with them,
/// `MacComposerDraft.correct`). Nothing reads or edits a field. A host without `onDraftInstruction` drops the words.
@MainActor @Observable public final class InstructionSession {
    /// `listening` with the words so far while an instruction is spoken, else idle.
    public private(set) var strip = InstructionStrip()
    @ObservationIgnored private var words: [Word] = []
    @ObservationIgnored private var tail = ""
    @ObservationIgnored private var listening = false

    public init() {}

    /// The instruction's words so far (final words, then the live tail), as the strip shows them.
    public var transcript: String {
        ([words.map(\.text).joined(separator: " "), tail.trimmingCharacters(in: .whitespacesAndNewlines)]).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Receives the finished instruction's words.
    @ObservationIgnored var onDraftInstruction: (@MainActor (String) -> Void)?

    /// Instruction mode came on: a new instruction starts.
    public func begin() {
        listening = true
        words = []; tail = ""
        update(InstructionStrip(instructionID: UUID().uuidString, phase: .listening))
    }

    public func hear(_ line: DictationRouteLine) {
        let lineWords = line.words.isEmpty ? line.text.split(whereSeparator: \.isWhitespace).map { Word(text: String($0)) } : line.words
        words += lineWords
        tail = ""
        if listening { setTranscript() }
    }
    public func hearTail(_ text: String) {
        tail = text
        if listening { setTranscript() }
    }

    /// Instruction mode went off and every word of it is through: hand it on, unless nothing was said.
    public func end() {
        guard listening else { return }
        listening = false
        tail = ""
        let command = transcript
        words = []
        update(InstructionStrip())
        if !command.isEmpty { onDraftInstruction?(command) }
    }

    /// The session went away or the instruction was discarded: its words are dropped.
    public func reset() {
        listening = false; words = []; tail = ""
        if strip.phase != .idle || strip.instructionID != nil { update(InstructionStrip()) }
    }

    private func setTranscript() {
        var next = strip
        next.transcript = transcript
        update(next)
    }
    private func update(_ value: InstructionStrip) {
        var value = value
        value.revision = strip.revision + 1
        guard value.phase != strip.phase || value.transcript != strip.transcript || value.instructionID != strip.instructionID else { return }
        strip = value
    }

    #if DEBUG || LEGATO_INTERNAL
    public var debugState: [String: Any] {
        ["phase": strip.phase.rawValue, "revision": strip.revision, "transcriptChars": transcript.count, "listening": listening]
    }
    #endif
}
