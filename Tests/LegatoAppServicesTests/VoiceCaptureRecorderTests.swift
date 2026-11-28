import Foundation
import Synchronization
import Testing
import LegatoAudio
import LegatoSoniox
@testable import LegatoAppServices
@testable import LegatoVoiceIdentity

/// The guided recording under a slow, busy app: its clock is the recorded audio, and only missing audio ends it.
@Suite struct VoiceCaptureRecorderTests {
    final class WallClock: Sendable {
        private let seconds = Mutex(1000.0)
        func advance(_ by: Double) { seconds.withLock { $0 += by } }
        var read: @Sendable () -> Double { { self.seconds.withLock { $0 } } }
    }
    private func chunk(_ seconds: Double) -> [Float] { (0..<Int(seconds * 16000)).map { sin(Float($0) * 0.09) * 0.14 } }
    private func quiet(_ seconds: Double) -> [Float] { [Float](repeating: 0.0005, count: Int(seconds * 16000)) }
    /// The engine heard all of `sentence`, spread over the `seconds` before `endMs`.
    private func heard(_ sentence: String, endingAt endMs: Double, over seconds: Double) -> VoiceHeardUpdate {
        let words = sentence.split(separator: " ")
        let step = seconds * 1000 / Double(words.count)
        return VoiceHeardUpdate(tokens: words.enumerated().map { index, word in
            let start = endMs - seconds * 1000 + Double(index) * step
            return VoiceHeardToken(text: " " + word, startMs: start, endMs: start + step, isFinal: true)
        })
    }

    @Test func aRecordingDeliveredLateAndInBurstsFinishesWithEverySample() {
        let script = VoiceReadingScript.firstSetup(language: "en")
        let clock = WallClock()
        let recorder = VoiceCaptureRecorder(script: script, stallSeconds: 6, clock: clock.read)
        var fed = 0, bursts = 0
        // The app gets to the audio late: each 5 s of audio (3.5 s read, a pause) arrives as one burst, 8 s of wall
        // time after the last, and the sheet shows a new sentence only then. The engine's words arrive with the burst.
        // The recording neither stalls nor loses audio.
        while recorder.snapshot().state == .running {
            clock.advance(5.5)
            #expect(recorder.snapshot().state == .running)
            clock.advance(2.5)
            let snapshot = recorder.snapshot()
            recorder.markShown(step: snapshot.stepIndex)
            let prompt = script.steps[snapshot.stepIndex].prompt ?? ""
            for (index, samples) in [chunk(3.5), quiet(1.5)].enumerated() {
                fed += samples.count
                guard recorder.append(samples) else { break }
                if index == 0 { recorder.hear(heard(prompt, endingAt: Double(fed) / 16, over: 3)) }
            }
            bursts += 1
            #expect(bursts < 100)
        }
        #expect(recorder.snapshot().state == .finished)
        let result = recorder.result()
        #expect(result.intervals.count == script.steps.count)
        // Every sample up to the end of the last step is in the recording; each step starts when it was shown.
        #expect(result.samples.count == Int((result.intervals.last!.endMs * 16).rounded()))
        #expect(fed - result.samples.count < 16000)
        #expect(zip(result.intervals, result.intervals.dropFirst()).allSatisfy { $0.endMs <= $1.startMs })
        #expect(bursts == script.sentenceCount)
    }

    @Test func onlyMissingAudioOrAnEndedMicrophoneInterrupts() {
        let script = VoiceReadingScript.setting(language: "en", cursor: 0)
        let clock = WallClock()
        let recorder = VoiceCaptureRecorder(script: script, stallSeconds: 6, clock: clock.read)
        recorder.append(chunk(2))
        clock.advance(5.9)
        #expect(recorder.snapshot().state == .running)
        recorder.append(chunk(0.1))
        clock.advance(6.1)
        #expect(recorder.snapshot().state == .stalled)
        let ended = VoiceCaptureRecorder(script: script, clock: clock.read)
        ended.append(chunk(1))
        ended.markEnded()
        #expect(ended.snapshot().state == .ended)
    }

    @Test func nextSentenceReachesTheScheduleFromAnyThread() {
        let script = VoiceReadingScript.setting(language: "en", cursor: 0)
        let recorder = VoiceCaptureRecorder(script: script)
        recorder.append(chunk(2))
        recorder.requestAdvance(step: 0)
        recorder.append(chunk(0.1))
        let snapshot = recorder.snapshot()
        #expect(snapshot.stepIndex == 1 && snapshot.state == .running)
        #expect(recorder.result().intervals.first?.prompt == script.steps.first?.prompt)
    }

    /// The engine is lost: the sheet gets the reason once, sentences wait for Next sentence, and a short silence after
    /// speech brings up the hint.
    @Test func withoutTheEngineTheSheetSaysWhyAndSentencesWaitForNextSentence() {
        let script = VoiceReadingScript.firstSetup(language: "en")
        let recorder = VoiceCaptureRecorder(script: script)
        recorder.append(chunk(3))
        #expect(recorder.snapshot().notFollowing == nil && recorder.snapshot().wordProgress == 0)
        recorder.followAlongLost(reason: "Soniox credits are exhausted.")
        recorder.followAlongLost(reason: "Soniox connection failed. Check your internet connection.")
        recorder.hear(heard(script.steps[0].prompt ?? "", endingAt: 3000, over: 3))
        recorder.append(quiet(1))
        var snapshot = recorder.snapshot()
        #expect(snapshot.notFollowing == "Soniox credits are exhausted." && snapshot.wordProgress == nil && snapshot.hint == nil)
        recorder.append(quiet(30))
        snapshot = recorder.snapshot()
        #expect(snapshot.stepIndex == 0 && snapshot.state == .running && snapshot.hint == .finishWithPause)
        recorder.requestAdvance(step: 0); recorder.append(quiet(0.1))
        #expect(recorder.snapshot().stepIndex == 1 && recorder.result().intervals.first?.prompt == script.steps.first?.prompt)
        let note = VoiceSetupCopy.notFollowing(snapshot.notFollowing ?? "")
        #expect(note.contains("can't follow along") && note.contains("credits") && note.contains("Next sentence"))
    }

    /// Two sentences read, then nobody presses Next sentence: the cap keeps both and the one being read, and says so.
    @Test func aRecordingStoppedByItsCapKeepsWhatWasRead() {
        let script = VoiceReadingScript.firstSetup(language: "en")
        let recorder = VoiceCaptureRecorder(script: script)
        var fed = 0
        for step in 0..<2 {
            recorder.markShown(step: step)
            recorder.append(chunk(5)); fed += 80_000
            recorder.hear(heard(script.steps[step].prompt ?? "", endingAt: Double(fed) / 16, over: 4))
            recorder.append(quiet(1)); fed += 16_000
        }
        recorder.markShown(step: 2)
        recorder.append(chunk(5))
        var appended = 0
        while recorder.append(quiet(1)) { appended += 1; #expect(appended < 1000) }
        #expect(recorder.snapshot().state == .overrun)
        let result = recorder.result()
        #expect(result.overrun && result.readSentences == [1, 2, 3] && result.readingSeconds > VoiceIdentityService.minimumReadingSeconds)
        // The profile counts only the heard words' audio: the two followed sentences, not the third nobody answered.
        #expect(result.enrollment.map(\.count) == [1, 1, 0])
        #expect(result.enrollmentSeconds > VoiceIdentityService.minimumReadingSeconds && result.enrollmentSeconds < 9)
        let message = VoiceSetupCopy.recordedAtCap(minutes: 4, sentences: result.readSentences, of: script.sentenceCount)
        #expect(message.contains("4 minutes") && message.contains("sentences 1, 2 and 3 of \(script.sentenceCount)"))
    }

    @Test func aRecordingThatNeverFinishesOverrunsWithAClearMessage() {
        let script = VoiceReadingScript.firstSetup(language: "en")
        let recorder = VoiceCaptureRecorder(script: script)
        // Nobody reads: the first sentence waits, and the recording stops at its cap instead of running on.
        var appended = 0
        while recorder.append(quiet(1)) { appended += 1; #expect(appended < 1000) }
        #expect(recorder.snapshot().state == .overrun && recorder.snapshot().hint == .readAloud)
        #expect(recorder.result().readingSeconds == 0)
        let message = VoiceEnrollmentController.failure(VoiceEnrollmentController.EnrollmentError.tooLong(minutes: 4), firstSetup: true, name: "Alone")
        #expect(message.contains("4 minutes"))
    }

    /// The note names the actual cause, in dictation's words: no key, a rejected key, exhausted credits, no connection,
    /// or a connection that answered and then dropped.
    @Test func theFollowAlongNoteNamesTheCause() {
        let noKey = VoiceSetupCopy.followAlongCause(.missingKey, connected: false)
        let offline = VoiceSetupCopy.followAlongCause(.network, connected: false)
        let credits = VoiceSetupCopy.followAlongCause(.provider(402), connected: true)
        let lost = VoiceSetupCopy.followAlongCause(.network, connected: true)
        #expect(noKey == SonioxError.missingKey.localizedDescription && noKey.contains("API key"))
        #expect(offline == SonioxError.network.localizedDescription && !offline.contains("key"))
        #expect(credits == SonioxError.provider(402).localizedDescription && credits.contains("credits"))
        #expect(VoiceSetupCopy.followAlongCause(.provider(401), connected: false).contains("invalid"))
        #expect(lost == VoiceSetupCopy.connectionLost && lost.contains("lost") && !lost.contains("key"))
        #expect(Set([noKey, offline, credits, lost]).count == 4)
        #expect(VoiceSetupCopy.notFollowing(offline).contains("internet connection"))
    }

    /// During a quiet pause the sheet counts pauses, while reading it counts sentences.
    @Test func theStepLabelShowsThePauseDuringAPause() {
        let script = VoiceReadingScript.setting(language: "en", cursor: 0)
        var guide = VoiceGuide(title: "Car", isFirstSetup: false, phase: .reading, status: "", sentence: 2,
                               sentenceCount: script.sentenceCount, pause: 0, pauseCount: script.pauseCount)
        #expect(guide.stepLabel == "Sentence 2 of \(script.sentenceCount)" && script.pauseCount == 2)
        guide.phase = .quiet; guide.pause = 1
        #expect(guide.stepLabel == "Quiet pause 1 of 2")
        var schedule = VoiceCaptureSchedule(script: script)
        while schedule.currentStep?.prompt != nil {
            schedule.consume(chunk(2)); schedule.requestAdvance(step: schedule.stepIndex); schedule.consume(quiet(0.05))
            schedule.markShown(step: schedule.stepIndex)
        }
        #expect(schedule.pause == 1 && schedule.sentence >= 1)
    }

    /// The model download is mentioned only before the first setup.
    @Test func theVoiceTextMentionsTheDownloadOnlyBeforeSetup() {
        #expect(VoiceSetupCopy.about(hasProfile: false).contains("First setup downloads a model."))
        #expect(!VoiceSetupCopy.about(hasProfile: true).contains("downloads"))
        #expect(VoiceSetupCopy.about(hasProfile: true).contains("Soniox"))
    }

    /// The first setup's recording has one name everywhere: its row, its folder and its export.
    @MainActor @Test func aSetupRecordingHasOneName() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voice-name-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = VoiceIdentityService(root: root)
        let sidecar = VoiceRecordingSidecar(kind: .setup, situationID: VoiceSituation.alone.id, situationName: VoiceSituation.alone.name,
                                            route: VoiceInputRoute(kind: "builtIn", name: "iPhone Microphone"), language: "en", intervals: [])
        let folder = try service.recordings.save(samples: quiet(1), sidecar: sidecar)
        let entry = try #require(service.recordings.list().first)
        let export = VoiceEnrollmentController(service: service).export(entry)
        #expect(sidecar.title == "Setup")
        #expect(VoiceSetupCopy.recordingTitle(entry) == "Setup · iPhone Microphone")
        #expect(folder.lastPathComponent.contains("Setup") && !folder.lastPathComponent.contains("Alone"))
        #expect(export.name.contains("Setup") && !export.name.contains("Alone"))
        let setting = VoiceRecordingSidecar(kind: .setting, situationID: "car", situationName: "Car", route: .unknown, language: "en", intervals: [])
        #expect(setting.title == "Car" && setting.fileLabel.contains(" Car "))
    }

    @Test func aMissingMicrophoneSaysWhatHappened() {
        let message = VoiceEnrollmentController.failure(AutomaticInputError.noUsableInput, firstSetup: true, name: "Alone")
        #expect(message == VoiceSetupCopy.noMicrophone && !message.contains("Record"))
    }
}
