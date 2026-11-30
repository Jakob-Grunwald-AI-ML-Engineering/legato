import Foundation
import Testing
import LegatoVoiceIdentity
@testable import LegatoSoniox

@Suite(.timeLimit(.minutes(1))) struct VoiceFilterReplayTests {
    private func token(_ text: String, _ start: Double?, _ end: Double?) -> SonioxToken {
        SonioxToken(text: text, isFinal: true, startMs: start, endMs: end)
    }

    @Test func scoreCountsWordsByTheIntervalHoldingTheirMidpoint() {
        let intervals = [VoiceRecordingInterval(kind: .reading, startMs: 0, endMs: 1000, prompt: "Hello wonder."),
                         VoiceRecordingInterval(kind: .quiet, startMs: 1400, endMs: 3000)]
        let decisions: [VoiceFilterReplay.Decision] = [
            .init(token: token(" Hello", 0, 400), admitted: true),
            .init(token: token(" won", 500, 700), admitted: true),
            .init(token: token("der.", 700, 900), admitted: false),
            .init(token: token(" gap", 1200, 1300), admitted: true),
            .init(token: token(" TV", 1500, 1800), admitted: true),
            .init(token: token(" noise", 1900, 2200), admitted: false),
            .init(token: token(" untimed", nil, nil), admitted: true),
        ]
        let score = VoiceReplayScore(decisions: decisions, intervals: intervals)
        #expect(score.ownWords == 2 && score.ownAdmitted == 1 && score.ownPartial == 1)
        #expect(score.backgroundWords == 2 && score.backgroundAdmitted == 1 && score.backgroundPartial == 0)
        #expect(score.unlabelledWords == 2)
        let doubled = score + score
        #expect(doubled.ownWords == 4 && doubled.backgroundAdmitted == 2 && doubled.unlabelledWords == 4)
    }

    /// A TV talking over the reading is not the reader: with the reader's spans known, a reading-interval word outside
    /// them counts apart, so withholding it is not a lost own word.
    @Test func wordsOverTheReadingOutsideTheReadersSpansCountApart() {
        let intervals = [VoiceRecordingInterval(kind: .reading, startMs: 0, endMs: 3000, prompt: "Hello wonder.")]
        let spans = [VoiceRecordingInterval(kind: .reading, startMs: 0, endMs: 1100, prompt: "Hello wonder.")]
        let decisions: [VoiceFilterReplay.Decision] = [
            .init(token: token(" Hello", 0, 400), admitted: true),
            .init(token: token(" wonder.", 500, 950), admitted: true),
            .init(token: token(" konnichiwa", 1600, 2100), admitted: false),
            .init(token: token(" news", 2300, 2700), admitted: true),
        ]
        let score = VoiceReplayScore(decisions: decisions, intervals: intervals, readerSpans: spans)
        #expect(score.ownWords == 2 && score.ownAdmitted == 2)
        #expect(score.otherWhileReadingWords == 2 && score.otherWhileReadingAdmitted == 1)
        let unsplit = VoiceReplayScore(decisions: decisions, intervals: intervals)
        #expect(unsplit.ownWords == 4 && unsplit.otherWhileReadingWords == 0)
    }

    /// Loud audio stands for the user and matches; quiet audio stands for the TV and does not. The production filter
    /// with the standard policy lets the user's words through and, the TV starting after a pause, withholds every TV
    /// word.
    @Test func replayRunsTheProductionFilterOverCachedTokens() async throws {
        var samples = [Float](repeating: 0.5, count: 10 * 16000)
        samples += [Float](repeating: 0.1, count: 10 * 16000)
        var responses: [VoiceFilterReplay.Response] = []
        for index in 0..<18 {
            let start = 500.0 + Double(index) * 500
            responses.append(.init(t: (start + 600) / 1000, tokens: [token(" mine", start, start + 400)]))
        }
        for index in 0..<16 {
            let start = 11_000.0 + Double(index) * 500
            responses.append(.init(t: (start + 600) / 1000, tokens: [token(" tv", start, start + 400)]))
        }
        responses.append(.init(t: 20, tokens: [SonioxToken(text: "<end>", isFinal: true)], finished: true))
        let decisions = await VoiceFilterReplay.run(samples: samples, responses: responses) { window in
            window.reduce(0) { $0 + abs($1) } / Float(window.count) > 0.3 ? 0.9 : 0.05
        }
        #expect(decisions.count == 34)
        let intervals = [VoiceRecordingInterval(kind: .reading, startMs: 0, endMs: 10_000, prompt: "…"),
                         VoiceRecordingInterval(kind: .quiet, startMs: 11_000, endMs: 20_000)]
        let score = VoiceReplayScore(decisions: decisions, intervals: intervals)
        #expect(score.ownWords == 18 && score.ownAdmitted == 18)
        #expect(score.backgroundWords == 16 && score.backgroundAdmitted == 0)
        // The cache's file shape round-trips.
        let cache = VoiceFilterReplay.TokenCache(model: "stt-rt-v6", responses: responses)
        #expect(try VoiceFilterReplay.TokenCache.decode(cache.encoded()) == cache)
    }

    /// A kept recording saved with the engine's words carries `tokens.json`; the replay reads it instead of
    /// transcribing, even with `--transcribe`, and asks for a live stream only for a recording without it.
    @Test func tokensSavedWithAKeptRecordingRoundTripAndTheReplayPrefersThem() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voice-tokens-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VoiceRecordingStore(root: root)
        let cache = VoiceFilterReplay.TokenCache(model: "stt-rt-v6", responses: [
            .init(t: 0.6, tokens: [token(" Please", 40, 250), SonioxToken(text: " re", isFinal: false, startMs: 260, endMs: 290)]),
            .init(t: 1.2, tokens: [token(" remind", 260, 600), SonioxToken(text: "<end>", isFinal: true)]),
            .init(t: 1.4, tokens: [], finished: true),
        ])
        let sidecar = VoiceRecordingSidecar(kind: .setup, situationID: "alone", situationName: "Alone", route: .unknown, language: "en",
                                            intervals: [.init(kind: .reading, startMs: 0, endMs: 1000, prompt: "Please remind me.")])
        let kept = try store.save(samples: [Float](repeating: 0, count: 16000), sidecar: sidecar, tokens: cache.encoded())
        let without = try store.save(samples: [Float](repeating: 0, count: 16000), sidecar: VoiceRecordingSidecar(
            kind: .setting, situationID: "car", situationName: "Car", route: .unknown, language: "en", intervals: []))
        #expect(try VoiceFilterReplay.TokenCache.load(in: kept) == cache)
        #expect(try VoiceFilterReplay.tokenSource(in: kept, transcribe: true) == .cached(cache))
        #expect(try VoiceFilterReplay.tokenSource(in: kept, transcribe: false) == .cached(cache))
        #expect(try VoiceFilterReplay.tokenSource(in: without, transcribe: true) == .transcribe)
        #expect(try VoiceFilterReplay.tokenSource(in: without, transcribe: false) == .missing)
    }

    /// Rebuilding a profile reads a kept recording as setup did: with its saved `tokens.json`, only the padded words
    /// that read each sentence (a TV word before the reading and the TV in the quiet pause are left out); without it,
    /// each whole reading interval.
    @Test func aKeptRecordingsReadingPartsComeFromItsSavedWords() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voice-parts-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = "Please remind me tomorrow morning.", second = "The garden looks lovely today."
        let sidecar = VoiceRecordingSidecar(kind: .setting, situationID: "tv", situationName: "Home with TV on", route: .unknown, language: "en",
                                            intervals: [.init(kind: .reading, startMs: 0, endMs: 4000, prompt: first),
                                                        .init(kind: .quiet, startMs: 4000, endMs: 7000),
                                                        .init(kind: .reading, startMs: 7000, endMs: 11_000, prompt: second)])
        let cache = VoiceFilterReplay.TokenCache(model: "stt-rt-v6", responses: [
            .init(t: 0.8, tokens: [token(" weather", 300, 700)]),
            .init(t: 3.2, tokens: [token(" Please", 1000, 1300), token(" remind", 1350, 1700), token(" me", 1750, 1850),
                                   token(" tomorrow", 1900, 2400), token(" morning.", 2450, 3000), SonioxToken(text: "<end>", isFinal: true)]),
            .init(t: 5.6, tokens: [token(" football", 5000, 5500)]),
            .init(t: 7.8, tokens: [token(" The", 7300, 7450), SonioxToken(text: " gar", isFinal: false, startMs: 7500, endMs: 7700)]),
            .init(t: 9.4, tokens: [token(" garden", 7500, 7900), token(" looks", 7950, 8200), token(" lovely", 8250, 8700),
                                   token(" today.", 8750, 9200), SonioxToken(text: "<end>", isFinal: true)]),
            .init(t: 11, tokens: [], finished: true),
        ])
        let store = VoiceRecordingStore(root: root)
        let samples = [Float](repeating: 0.1, count: 11 * 16000)
        let folder = try store.save(samples: samples, sidecar: sidecar, tokens: cache.encoded())
        let heard = try #require(try VoiceFilterReplay.TokenCache.heard(in: folder))

        let parts = sidecar.enrollmentParts(heard: heard)
        #expect(parts == [[.init(kind: .reading, startMs: 850, endMs: 3150, prompt: first)],
                          [.init(kind: .reading, startMs: 7150, endMs: 9350, prompt: second)]])
        #expect(VoiceCaptureSchedule.audio(of: parts, in: samples).map(\.count) == [2300 * 16, 2200 * 16])
        // Without saved words the engine did not follow: whole reading intervals, as setup counts them.
        #expect(sidecar.enrollmentParts(heard: nil) == [[sidecar.intervals[0]], [sidecar.intervals[2]]])
        let other = try store.save(samples: samples, sidecar: VoiceRecordingSidecar(kind: .setting, situationID: "car", situationName: "Car", route: .unknown,
                                                                                    language: "en", intervals: sidecar.intervals))
        #expect(try VoiceFilterReplay.TokenCache.heard(in: other) == nil)
    }

    /// A Soniox answer as the word check reads it: word pieces with times, the markers as an endpoint.
    @Test func sonioxAnswersBecomeWordEvents() {
        let update = VoiceHeardUpdate(soniox: [token(" Please", 40, 250), SonioxToken(text: " re", isFinal: false, startMs: 260),
                                               SonioxToken(text: "<end>", isFinal: true)])
        #expect(update.endpoint && update.tokens.map(\.text) == [" Please", " re"] && update.tokens.map(\.isFinal) == [true, false])
        #expect(!VoiceHeardUpdate(soniox: [token(" a", 0, 10)]).endpoint)
        #expect(VoiceHeardUpdate(soniox: [], finished: true).endpoint)
    }
}
