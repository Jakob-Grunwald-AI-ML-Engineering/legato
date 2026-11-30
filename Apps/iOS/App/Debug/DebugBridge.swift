#if LEGATO_INTERNAL
import Foundation
import LegatoDevHarness
import LegatoAgent
import LegatoAppServices
import LegatoKeyboardCore
import UIKit

@MainActor enum DebugBridge {
    static var root: URL {
        return URL.cachesDirectory.appending(path: "debug-bridge", directoryHint: .isDirectory)
    }
    private static let harness = DevHarness(root: root)
    private static var started = false
    static func start() {
        guard !started else { return }
        #if !DEBUG
        guard UserDefaults.standard.bool(forKey: "LegatoDebugBridge") else { return }
        #endif
        started = true
        KeyboardProbe.register(harness)
        DebugClipboard.register(harness)
        DebugHistory.register(harness)
        harness.register("meeting-state") { _ in await AppController.shared.meetings.diagnostics() }
        harness.register("state") { _ in
            #if DEBUG
            return AppController.shared.microphone.debugState
            #else
            return ["status": AppController.shared.microphone.status]
            #endif
        }
        #if DEBUG
        DebugLearningExport.register(harness)
        #if canImport(llama)
        LocalCleanupBench.register(harness)
        LocalCleanupCoreML.register(harness)
        #endif
        DebugVoiceBench.register(harness)
        harness.register("dictation-vocabulary") { _ in
            ["terms": await AppController.shared.keyboardSession.debugRecognitionTerms()]
        }
        harness.register("microphone-interrupt") { _ in
            await AppController.shared.microphone.interruptMicrophoneForDiagnostics()
            return AppController.shared.microphone.debugState
        }
        harness.register("microphone-arm") { _ in
            await AppController.shared.readyMicrophone()
            return AppController.shared.microphone.debugState
        }
        harness.register("microphone-release") { _ in
            await AppController.shared.releaseMicrophone()
            return AppController.shared.microphone.debugState
        }
        // The keyboard mic key's gate on the current surface (the typing surface has no mic key yet).
        harness.register("keyboard-tap") { _ in
            _ = await AppController.shared.keyboardSession.tap()
            return AppController.shared.microphone.debugState
        }
        // ABC dictation route without speech: a finalized line (or live partial) enters where Soniox lines do.
        harness.register("dictation-debug-line") { command in
            guard command.args.count == 1 else { throw Usage.invalid }
            try await AppController.shared.keyboardSession.debugDictationLine(command.args[0])
            return AppController.shared.microphone.debugState
        }
        harness.register("dictation-debug-tail") { command in
            guard command.args.count <= 1 else { throw Usage.invalid }
            try AppController.shared.keyboardSession.debugDictationTail(command.args.first ?? "")
            return AppController.shared.microphone.debugState
        }
        // A pause in speech (the recognizer's endpoint), no microphone: a manual run cleans its open unit ahead.
        harness.register("dictation-debug-endpoint") { _ in
            try AppController.shared.keyboardSession.debugDictationEndpoint()
            return AppController.shared.dictation.takeState
        }
        // Ends the take as the keyboard's mic key does (no microphone): the held take is cleaned and typed now.
        harness.register("dictation-debug-stop") { _ in
            harness.cancelOperations(commands: ["dictation-debug-replay"])
            await AppController.shared.keyboardSession.cancelDebugDictationReplay()
            try AppController.shared.keyboardSession.debugDictationStop()
            return AppController.shared.dictation.takeState
        }
        // A recorded Soniox token timeline (a file in the bridge directory, put there with `ctl.sh put`) replaces the
        // microphone: `<file> [speed] [pcm-file]`. Returns at once; `control.done` follows when the take is written.
        harness.register("dictation-debug-replay") { command in
            guard (1...3).contains(command.args.count),
                  let speed = command.args.count >= 2 ? Double(command.args[1]) : 1, speed > 0, speed.isFinite else { throw Usage.invalid }
            let timeline = try DictationReplayTimeline.parse(DictationReplayTimeline.readFile(command.args[0], in: root, maximumBytes: DictationReplayTimeline.maximumTimelineBytes))
            let pcm = try command.args.count == 3 ? DictationReplayPCM(DictationReplayTimeline.readFile(command.args[2], in: root, maximumBytes: DictationReplayPCM.maximumBytes)) : nil
            return try harness.acceptOperation(command, reserve: {
                guard harness.pendingOperationCommands.contains("dictation-debug-replay") == false else { throw Usage.busy }
            }) {
                try await AppController.shared.keyboardSession.debugDictationReplay(timeline, speed: speed, pcm: pcm)
                var state = AppController.shared.dictation.takeState
                state["frames"] = timeline.frames.count; state["seconds"] = timeline.duration
                if let pcm { state["pcmSeconds"] = pcm.duration }
                return state
            }
        }
        harness.register("dictation-debug-replay-cancel") { _ in
            harness.cancelOperations(commands: ["dictation-debug-replay"])
            await AppController.shared.keyboardSession.cancelDebugDictationReplay()
            return AppController.shared.dictation.takeState
        }
        // The "Send dictation" setting (App Group), so a run does not depend on what the phone was left on.
        harness.register("dictation-debug-mode") { command in
            guard command.args.count == 1, let mode = DictationSendSetting.Mode(rawValue: command.args[0]) else { throw Usage.invalid }
            AppGroup.defaults.set(mode.rawValue, forKey: DictationSendSetting.modeKey)
            return AppController.shared.dictation.takeState
        }
        // The "Send to field" setting of "As you speak" (App Group): `manual` (tap) or `sentence` (chunk mode: cleans in the preview, sends at the tap).
        harness.register("dictation-debug-live-send") { command in
            guard command.args.count == 1, let send = DictationSendSetting.LiveSend(rawValue: command.args[0]) else { throw Usage.invalid }
            AppGroup.defaults.set(send.rawValue, forKey: DictationSendSetting.liveSendKey)
            return AppController.shared.dictation.takeState
        }
        // The preview's tap, as the keyboard sends it: a staged take sends its words so far (no keyboard needed).
        harness.register("dictation-debug-send") { _ in
            await AppController.shared.keyboardSession.sendNow()
            return AppController.shared.dictation.takeState
        }
        // The preview's swipe right: the words so far are sent as spoken, uncleaned.
        harness.register("dictation-debug-send-raw") { _ in
            await AppController.shared.keyboardSession.sendRawNow()
            return AppController.shared.dictation.takeState
        }
        // The preview's swipe left: the words still in it are dropped, kept for the undo window.
        harness.register("dictation-debug-discard") { _ in
            await AppController.shared.keyboardSession.discardNow()
            return AppController.shared.dictation.takeState
        }
        harness.register("dictation-debug-undo-discard") { _ in
            await AppController.shared.keyboardSession.undoDiscardNow()
            return AppController.shared.dictation.takeState
        }
        // The cleanup model of the sentence/line cleanup (App Group): `haiku` or `sonnet`.
        harness.register("dictation-debug-model") { command in
            guard command.args.count == 1, let model = ModelChoice(settingValue: command.args[0]) else { throw Usage.invalid }
            AppGroup.defaults.set(model.settingValue, forKey: DictationSendSetting.cleanupModelKey)
            return AppController.shared.dictation.takeState
        }
        harness.register("keyboard-state") { _ in AppController.shared.keyboardSession.diagnostics }
        harness.register("dictation-state") { _ in AppController.shared.dictation.takeState }
        // Instruction mode without the magic key: the toggle as the keyboard would set it (`off`, `latched`, `held`).
        // Speech then comes from `dictation-debug-replay` (an instruction fixture) or `dictation-debug-line`; `off` runs it.
        harness.register("instruction-mode") { command in
            guard command.args.count == 1, let toggle = MagicToggle(rawValue: command.args[0]) else { throw Usage.invalid }
            try AppController.shared.keyboardSession.debugMagic(toggle)
            return instructionState()
        }
        // A typed instruction runs as a spoken one would (begin, words, end): `instruction-debug <text>`.
        harness.register("instruction-debug") { command in
            guard !command.args.isEmpty else { throw Usage.invalid }
            AppController.shared.keyboardSession.instruction.debugInstruction(command.args.joined(separator: " "))
            return instructionState()
        }
        // The strip's taps: `run`, `undo`, `accept`, `dismiss`.
        harness.register("instruction-intent") { command in
            guard command.args.count == 1, let action = InstructionIntent.Action(rawValue: command.args[0]) else { throw Usage.invalid }
            let session = AppController.shared.keyboardSession
            session.handle(InstructionIntent(action: action, instructionID: session.instruction.strip.instructionID))
            return instructionState()
        }
        harness.register("instruction-state") { _ in instructionState() }
        // The next N take cleanups (default 1) fail twice, so the failed state is reachable without network faults.
        harness.register("dictation-debug-fail-take") { command in
            guard command.args.count <= 1, let count = command.args.first.map({ Int($0) }) ?? 1, count >= 0 else { throw Usage.invalid }
            AppController.shared.dictation.debugFailTakes = count
            return AppController.shared.dictation.takeState
        }
        // Scripted streaming cleaner for the next take cleanups: `<chunkMs> [failAfterChunks]` (first stream only fails),
        // `<chunkMs> reply <text>` (every take streams that text), or `off`.
        harness.register("dictation-debug-stream") { command in
            if command.args == ["off"] { AppController.shared.dictation.debugStreamCleaner = nil; return AppController.shared.dictation.takeState }
            if command.args.count >= 3, command.args[1] == "reply", let ms = Int(command.args[0]), ms >= 0 {
                AppController.shared.dictation.debugStreamCleaner = DebugStreamingCleaner(chunkMilliseconds: ms, reply: command.args[2...].joined(separator: " "))
                return AppController.shared.dictation.takeState
            }
            guard (1...2).contains(command.args.count), let ms = Int(command.args[0]), ms >= 0 else { throw Usage.invalid }
            let fail = command.args.count == 2 ? Int(command.args[1]) : nil
            if command.args.count == 2, fail == nil { throw Usage.invalid }
            AppController.shared.dictation.debugStreamCleaner = DebugStreamingCleaner(chunkMilliseconds: ms, failAfterChunks: fail)
            return AppController.shared.dictation.takeState
        }
        // The keyboard's Retry / Insert as-is buttons act through the link; these act on the host directly.
        harness.register("dictation-retry") { _ in
            await AppController.shared.dictation.retry()
            return AppController.shared.dictation.takeState
        }
        harness.register("dictation-insert-raw") { _ in
            await AppController.shared.dictation.insertRaw()
            return AppController.shared.dictation.takeState
        }
        harness.register("composer-import-keys") { command in
            guard command.args == ["credentials.json"] else { throw Usage.invalid }
            return try DebugCredentialImport.importDebugKeys(file: root.appending(path: "credentials.json"))
        }
        #endif
        harness.register("toggle") { _ in _ = await AppController.shared.toggle(); return ["status": AppController.shared.notice] }
        harness.register("stop") { _ in await AppController.shared.stopIfRunning(); return ["status": AppController.shared.microphone.status] }
        harness.register("say") { command in
            guard let parsed = LegatoDevHarness.DebugMessages.parse(command.args, takesChoices: false) else { throw Usage.invalid }
            DebugMessages.shared.say(id: command.id, text: parsed.text); return nil
        }
        harness.register("ask") { command in
            guard let parsed = LegatoDevHarness.DebugMessages.parse(command.args, takesChoices: true) else { throw Usage.invalid }
            DebugMessages.shared.ask(id: command.id, text: parsed.text, choices: parsed.choices, timeout: parsed.timeout, sound: parsed.sound)
            return ["waitFor": "reply"]
        }
        harness.register("status") { command in DebugMessages.shared.setStatus(command.args.first); return nil }
        harness.register("block") { command in DebugMessages.shared.setBlocking(command.args.first == "on"); return nil }
        harness.register("clear") { _ in DebugMessages.shared.clear(); return nil }
        harness.register("foreground") { _ in UIApplication.shared.open(URL(string: "legato://open")!); return nil }
        harness.register("background") { _ in  return nil }
        #if DEBUG
        harness.register("harness-type") { _ in
            let model = KeyboardHarnessModel.shared
            model.run("harness-type")
            return ["text": model.document.text]
        }
        harness.register("harness-status") { _ in
            let model = KeyboardHarnessModel.shared
            return ["text": model.document.text, "status": model.controller.dictationStatus ?? "Ready"]
        }
        // The in-app keyboard (the real KeyboardController over a text view): what the field and the keys show.
        harness.register("harness-state") { _ in KeyboardHarnessModel.shared.state }
        harness.register("harness-preview-tap") { _ in KeyboardHarnessModel.shared.press { $0.composePreviewWithoutInstructions() } }
        harness.register("harness-preview-swipe") { _ in KeyboardHarnessModel.shared.press { $0.previewSwiped() } }
        // The preview's swipe left and its undo chip.
        harness.register("harness-preview-clear") { _ in KeyboardHarnessModel.shared.press { $0.discardPreview() } }
        harness.register("harness-preview-undo") { _ in KeyboardHarnessModel.shared.press { $0.undoDiscard() } }
        // The keyboard comes on screen / leaves it, as the extension's viewWillAppear / viewDidDisappear.
        harness.register("harness-visible") { _ in KeyboardHarnessModel.shared.setVisible(true) }
        harness.register("harness-hidden") { _ in KeyboardHarnessModel.shared.setVisible(false) }
        // A fresh keyboard controller replaces the hidden one (a recreated view controller, a new process after a recycle).
        harness.register("harness-recreate") { _ in KeyboardHarnessModel.shared.recreate() }
        // The take's Retry / Insert as-is buttons: the keyboard's intents over the link.
        harness.register("harness-retry") { _ in KeyboardHarnessModel.shared.press { $0.retryTake() } }
        harness.register("harness-insert-raw") { _ in KeyboardHarnessModel.shared.press { $0.insertTakeRaw() } }
        harness.register("harness-clear") { _ in KeyboardHarnessModel.shared.clearDocument() }
        // The field's text, set at once (synthetic fixtures; `\n` is a line break): `harness-text <text>`.
        harness.register("harness-text") { command in
            guard !command.args.isEmpty else { throw Usage.invalid }
            return KeyboardHarnessModel.shared.setDocument(command.args.joined(separator: " "))
        }
        // A key of the in-app keyboard, pressed as the user would: `harness-key <character>|space|delete|return`.
        harness.register("harness-key") { command in
            guard command.args.count == 1, let key = command.args.first, !key.isEmpty else { throw Usage.invalid }
            return KeyboardHarnessModel.shared.pressKey(key)
        }
        // A tap in the field: the cursor goes to this UTF-16 offset.
        harness.register("harness-cursor") { command in
            guard command.args.count == 1, let offset = Int(command.args[0]), offset >= 0 else { throw Usage.invalid }
            return KeyboardHarnessModel.shared.moveCursor(to: offset)
        }
        #endif
        harness.start()
    }
    #if DEBUG
    /// The instruction's state for the bridge: counts and phases, never the field's text.
    private static func instructionState() -> [String: Any] {
        var state = AppController.shared.keyboardSession.instruction.debugState
        state["speechMode"] = AppController.shared.keyboardSession.speechMode.rawValue
        return state
    }
    #endif
    static func emit(id: String, event: String, _ fields: [String: Any] = [:]) { harness.emit(id: id, event: event, fields) }
    enum Usage: Error { case invalid, busy }
}
#endif
