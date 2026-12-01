import Foundation

/// The magic key. `latched`: tapped on, stays on until tapped again. `held`: on while the finger is down.
public enum MagicToggle: String, Codable, Sendable, Equatable, CaseIterable {
    case off, latched, held
    /// Speech is an instruction.
    public var isOn: Bool { self != .off }
}

/// Presentation state for the instruction session.
public struct InstructionStrip: Codable, Sendable, Equatable {
    public enum Phase: String, Codable, Sendable, Equatable {
        /// Nothing to show: the strip is the word row.
        case idle
        /// Instruction mode is on: `transcript` is what was said so far (final words plus the live tail).
        case listening
        /// The keyboard reads the field for the instruction (the cursor visibly moves).
        case reading
        /// The model works on it.
        case running
        /// The result is in the field: offer Undo (and Accept) until the next keystroke.
        case result
        /// Undo restored the text the instruction changed.
        case undone
        /// Nothing changed in the field: `message` says why. Run again with `.run`, or `.dismiss`.
        case failed
    }
    public var revision: Int
    /// The instruction this strip is about; nil while idle.
    public var instructionID: String?
    public var phase: Phase
    public var transcript: String
    /// The part of the field the result replaced (`InstructionScopeName` raw value), on `result` and `undone`.
    public var scope: String?
    /// A short status or error line for the strip ("Rewrote the paragraph.", "The text changed, so nothing was edited.").
    public var message: String?
    public var canUndo: Bool
    /// On `failed`: running the same instruction again could help (false for "nothing to change", "no text"; nil: true).
    public var canRetry: Bool?
    public init(revision: Int = 0, instructionID: String? = nil, phase: Phase = .idle, transcript: String = "",
                scope: String? = nil, message: String? = nil, canUndo: Bool = false, canRetry: Bool? = nil) {
        self.revision = revision; self.instructionID = instructionID; self.phase = phase; self.transcript = transcript
        self.scope = scope; self.message = message; self.canUndo = canUndo; self.canRetry = canRetry
    }
}

/// How a read above the cursor ended.
public enum FieldStop: String, Codable, Sendable, Equatable {
    /// The field's start: nothing above.
    case start
    /// A quote header ("On … wrote:", "-----Original Message-----") or quoted lines: the text above is someone else's.
    case quote
    /// A signature delimiter (`-- `).
    case signature
    /// The read reached `FieldReader.cap` characters.
    case cap
    /// One block (`read_more`) was read; more may follow.
    case block
    /// Not read (no walk): the text above is unknown.
    case unread
}

/// A verified scoped replacement used by the pure field edit planner.
public struct ScopedEdit: Codable, Sendable, Equatable {
    public var id: String
    public var instructionID: String
    public var documentID: String?
    /// When supplied, the adapter must still be editing the draft that was read.
    public var draftID: String?
    public var before: String
    public var after: String
    public var selected: String?
    public var target: String
    public var at: Date
    public var requiresShadowRead: Bool?
    public init(id: String = UUID().uuidString, instructionID: String, documentID: String?, before: String, after: String,
                selected: String? = nil, target: String, at: Date = Date(), draftID: String? = nil, requiresShadowRead: Bool? = nil) {
        self.id = id; self.instructionID = instructionID; self.documentID = documentID; self.draftID = draftID
        self.requiresShadowRead = requiresShadowRead
        self.before = before; self.after = after; self.selected = selected; self.target = target; self.at = at
    }
    /// The scope as the field shows it now.
    public var scopeText: String { selected ?? (before + after) }
    /// A selected replacement collapses after its result; an unselected edit preserves the user caret.
    public var cursorAtEnd: Bool { selected != nil }
}
