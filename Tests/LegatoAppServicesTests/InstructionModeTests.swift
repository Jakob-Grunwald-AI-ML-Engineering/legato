import Foundation
import Testing
import LegatoAgent
import LegatoComposerDoc
import LegatoCore
import LegatoKeyboardCore
@testable import LegatoAppServices

@Suite struct SpeechModeRouterTests {
    @Test func aToggleWaitsForItsCutSoEarlierWordsKeepTheirMode() {
        var router = SpeechModeRouter()
        #expect(router.toggle(to: .instruction, cut: true).isEmpty)
        #expect(router.current == .dictation, "Words on their way were spoken before the toggle")
        #expect(router.target == .instruction)
        #expect(router.boundary() == .init(from: .dictation, to: .instruction))
        #expect(router.current == .instruction)
        #expect(router.boundary() == nil, "A boundary no toggle waits for changes nothing")
    }

    @Test func quickTogglesApplyInOrderAndWithoutAStreamAtOnce() {
        var router = SpeechModeRouter()
        router.toggle(to: .instruction, cut: true)
        router.toggle(to: .dictation, cut: true)
        #expect(router.target == .dictation && router.pending.count == 2)
        #expect(router.boundary()?.to == .instruction)
        #expect(router.boundary()?.to == .dictation)
        #expect(router.toggle(to: .instruction, cut: false) == [.init(from: .dictation, to: .instruction)])
        #expect(router.toggle(to: .instruction, cut: true).isEmpty, "Asking for the mode it is heading to does nothing")
        router.toggle(to: .dictation, cut: true)
        #expect(router.flush() == [.init(from: .instruction, to: .dictation)], "A cut that never comes is applied on timeout")
    }
}

@MainActor private final class RecordingDictation: DictationRouteSink {
    var lines: [String] = []
    var tails: [String] = []
    func receive(_ line: DictationRouteLine) async { lines.append(line.text) }
    func reset() async {}
    func tailChanged(_ text: String) { tails.append(text) }
}

@MainActor @Suite struct SpeechModeSinkTests {
    @Test func previewHoldRoutesLateFinalsOnBothSidesOfTheCut() async {
        let dictation = RecordingDictation()
        let sink = SpeechModeSink(dictation: dictation)
        var instructions: [String] = []
        sink.onPreviewInstructionLine = { instructions.append($0.text) }
        func line(_ text: String) -> DictationRouteLine { .init(sequence: 0, text: text, words: [], reason: "finalize") }

        sink.toggle(to: .previewInstruction, cut: true)
        sink.toggle(to: .dictation, cut: true)
        await sink.receive(line("Last part of the draft"))
        sink.boundary("finalize")
        sink.tailChanged("Make it")
        await sink.receive(line("Make it friendlier"))
        sink.boundary("finalize")
        await sink.receive(line("First words after release"))

        #expect(dictation.lines == ["Last part of the draft", "First words after release"])
        #expect(instructions == ["Make it friendlier"])
        #expect(!dictation.tails.contains("Make it"))
    }

    @Test func mixedSpeechIsTaggedPerSegment() async {
        let dictation = RecordingDictation()
        let sink = SpeechModeSink(dictation: dictation)
        var instruction: [String] = [], transitions: [SpeechMode] = []
        sink.onInstructionLine = { instruction.append($0.text) }
        sink.onTransition = { transitions.append($0.to) }
        func line(_ text: String) -> DictationRouteLine { .init(sequence: 0, text: text, words: [], reason: "endpoint") }

        await sink.receive(line("Dear Anna"))
        sink.toggle(to: .instruction, cut: true)
        await sink.receive(line("thanks for the call")) // spoken before the toggle, finalized by the cut
        sink.boundary("finalize")
        await sink.receive(line("make this more formal"))
        sink.tailChanged("and shorter")
        sink.toggle(to: .dictation, cut: true)
        sink.boundary("finalize")
        await sink.receive(line("See you soon"))

        #expect(dictation.lines == ["Dear Anna", "thanks for the call", "See you soon"])
        #expect(instruction == ["make this more formal"])
        #expect(transitions == [.instruction, .dictation])
        #expect(!dictation.tails.contains("and shorter"), "The instruction's live words never reach the field")
        #expect(dictation.tails.last == "", "Entering instruction mode clears the field's speaking head")
    }
}

/// The keyboard's field, in memory: answers reads from a fixed context and lands edits on a string.
@MainActor @Suite struct InstructionSessionTests {
    private func line(_ text: String) -> DictationRouteLine { .init(sequence: 0, text: text, words: [], reason: "endpoint") }

    @Test func theInstructionsWordsGoToTheDraftWhenTheToggleIsReleased() {
        let session = InstructionSession()
        var handed: [String] = []
        session.onDraftInstruction = { handed.append($0) }
        session.begin()
        session.hear(line("make this"))
        session.hearTail("polite")
        #expect(session.strip.phase == .listening && session.strip.transcript == "make this polite")
        #expect(handed.isEmpty, "Nothing is handed on while the toggle is on")
        session.hear(line("polite"))
        session.end()
        #expect(handed == ["make this polite"])
        #expect(session.strip.phase == .idle)
    }

    @Test func nothingSaidOrAResetHandsNothingOn() {
        let session = InstructionSession()
        var handed: [String] = []
        session.onDraftInstruction = { handed.append($0) }
        session.begin(); session.end()
        session.begin(); session.hear(line("never mind")); session.reset(); session.end()
        #expect(handed.isEmpty && session.strip.phase == .idle)
    }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct KeyboardSessionInstructionTests {
    @Test func theMagicToggleRoutesSpeechAwayFromTheField() async throws {
        let composer = MicrophoneHost(microphone: GateMicrophone(), activateAudioSession: {})
        await composer.arm()
        let sink = RecordingSink(), sockets = SocketBox()
        let keyboard = KeyboardSession(microphone: composer, sink: sink, sonioxKey: { "test" },
                                       makeSocket: { sockets.make() }, warmConnection: {})
        keyboard.update(visible: true, surface: .dictation)
        await keyboard.settle()

        try await keyboard.debugDictationLine("hey see you at nine")
        keyboard.magicReported(.held)
        #expect(keyboard.speechMode == .instruction && keyboard.instruction.strip.phase == .listening)
        try await keyboard.debugDictationLine("add punctuation")
        #expect(sink.lines.map(\.text) == ["hey see you at nine"], "Instruction speech never reaches the dictation sink")
        keyboard.magicReported(.held) // the same report again does nothing
        keyboard.magicReported(.off)
        for _ in 0..<400 where keyboard.speechMode == .instruction { try await Task.sleep(for: .milliseconds(5)) }
        #expect(keyboard.speechMode == .dictation && keyboard.instruction.strip.phase == .idle)
    }
}
