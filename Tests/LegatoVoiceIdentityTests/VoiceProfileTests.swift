import Foundation
import Testing
@testable import LegatoVoiceIdentity

@Suite struct VoiceProfileTests {
    private func temporaryRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("voice-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func unit(_ values: [Float]) -> [Float] {
        let norm = sqrt(values.reduce(0) { $0 + $1 * $1 }); return values.map { $0 / norm }
    }
    private func profile(_ situation: String, _ route: VoiceInputRoute, _ embedding: [Float] = [1, 0], revision: String = "r") -> VoiceProfile {
        VoiceProfile(situationID: situation, situationName: situation, route: route, embedding: embedding, date: Date(), revision: revision)
    }

    @Test func legacyProfileMigratesToAloneOnUnknownRouteOnce() async throws {
        let root = try temporaryRoot()
        let embedding = (0..<192).map { Float($0) / 192 }
        try JSONSerialization.data(withJSONObject: ["revision": VoiceIdentityService.modelRevision, "embedding": embedding])
            .write(to: root.appendingPathComponent("profile.json"))
        #expect(VoiceIdentityService.hasStoredProfile(at: root))
        let set = try await VoiceIdentityService(root: root).profileSet()
        #expect(set.profiles.count == 1)
        #expect(set.profiles[0].situationID == VoiceSituation.alone.id && set.profiles[0].route == .unknown)
        #expect(set.profiles[0].embedding == embedding && set.profiles[0].revision == VoiceIdentityService.modelRevision)
        #expect(set.matchable(revision: VoiceIdentityService.modelRevision).count == 1)
        // Rewritten as the profile set; the old file is gone, and a fresh service reads the same voice.
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("profile.json").path))
        #expect(VoiceIdentityService.hasStoredProfile(at: root))
        let reloaded = try await VoiceIdentityService(root: root).profileSet()
        #expect(reloaded.profiles.map(\.embedding) == [embedding] && reloaded.profiles.map(\.route) == [.unknown])
        #expect(abs(reloaded.profiles[0].date.timeIntervalSince(set.profiles[0].date)) < 1)
    }

    @Test func bestScoreIsTheMaximumCosineOverProfiles() {
        let office = unit([1, 0, 0]), car = unit([0, 1, 0]), tv = unit([1, 1, 0])
        let vector = unit([0.2, 1, 0])
        let score = VoiceProfileSet.bestScore(vector, among: [office, car, tv])
        let expected = zip(car, vector).reduce(Float(0)) { $0 + $1.0 * $1.1 }
        #expect(score == expected)
        #expect(VoiceProfileSet.bestScore(vector, among: []) == nil)
        // Vectors of another size are never compared.
        #expect(VoiceProfileSet.bestScore(vector, among: [[1, 0]]) == nil)
    }

    @Test func aRecordingUnlikeEverySavedProfileSoundsDifferent() {
        let me = unit([1, 0.1, 0]), meOnAirPods = unit([0.25, 1, 0])
        let set = VoiceProfileSet(profiles: [profile("alone", .unknown, me), profile("office", .unknown, meOnAirPods)])
        func score(_ vector: [Float]) -> Float { VoiceProfileSet.bestScore(vector, among: [me, meOnAirPods])! }
        // Somebody else: unlike both profiles.
        let other = unit([-0.1, 0.05, 1])
        #expect(score(other) < VoiceProfileSet.differentVoiceScore && set.soundsDifferent(other, route: .unknown, revision: "r"))
        // Another person in the room scored 0.11–0.29 against the user's profiles: asks.
        let roommate = unit([0.29, -0.2, 0.94])
        #expect(score(roommate) > 0.2 && score(roommate) < 0.3)
        #expect(set.soundsDifferent(roommate, route: .unknown, revision: "r"))
        // The user on another microphone (0.66–0.79 measured) does not, and only the best match counts.
        let crossMic = unit([0.7, 0.2, 0.68])
        #expect(score(crossMic) >= 0.66 && score(crossMic) < 0.8)
        #expect(!set.soundsDifferent(crossMic, route: .unknown, revision: "r"))
        #expect(!set.soundsDifferent(unit([0.9, 0.2, 0.3]), route: .unknown, revision: "r"))
        // Nothing to compare against (the first setup, or profiles of another model revision): never asks.
        #expect(!VoiceProfileSet().soundsDifferent(other, route: .unknown, revision: "r"))
        #expect(!set.soundsDifferent(other, route: .unknown, revision: "newer"))
        #expect(VoiceProfileSet.differentVoiceScore > 0.29 && VoiceProfileSet.differentVoiceScore < 0.66)
    }

    @Test func onTheSameMicrophoneADifferentVoiceIsCheckedMoreStrictly() {
        let builtIn = VoiceInputRoute(kind: "builtIn", name: "MacBook Pro Microphone")
        let airPods = VoiceInputRoute(kind: "bluetooth", name: "AirPods Pro")
        let me = unit([1, 0.1, 0])
        let set = VoiceProfileSet(profiles: [profile("alone", builtIn, me)])
        // Someone else on the same microphone: about 0.39 (other voices measured 0.01–0.37) asks.
        let other = unit([0.3, 0.95, 0])
        #expect(VoiceProfileSet.bestScore(other, among: [me])! < VoiceProfileSet.differentVoiceScoreSameRoute)
        #expect(set.soundsDifferent(other, route: builtIn, revision: "r"))
        // The user's least similar setting (whispering, 0.68 measured; here about 0.71) does not, nor the user again.
        let whisper = unit([0.62, 0.75, 0])
        #expect(VoiceProfileSet.bestScore(whisper, among: [me])! < 0.75)
        #expect(!set.soundsDifferent(whisper, route: builtIn, revision: "r"))
        #expect(!set.soundsDifferent(unit([0.95, 0.2, 0.05]), route: builtIn, revision: "r"))
        // On a microphone with no profile yet, only the lenient cross-microphone threshold applies: a score between
        // the two thresholds asks on the same microphone but not on another.
        let between = unit([0.35, 0.92, 0])
        let betweenScore = VoiceProfileSet.bestScore(between, among: [me])!
        #expect(betweenScore >= VoiceProfileSet.differentVoiceScore && betweenScore < VoiceProfileSet.differentVoiceScoreSameRoute)
        #expect(set.soundsDifferent(between, route: builtIn, revision: "r"))
        #expect(!set.soundsDifferent(between, route: airPods, revision: "r"))
    }

    @Test func matchableSkipsOtherRevisionsSizesAndNonFiniteVectors() {
        let good = [Float](repeating: 0.1, count: 192)
        var bad = good; bad[3] = .nan
        let set = VoiceProfileSet(profiles: [profile("a", .unknown, good), profile("b", .unknown, good, revision: "old"),
                                             profile("c", .unknown, [1, 0]), profile("d", .unknown, bad)])
        #expect(set.matchable(revision: "r") == [good])
    }

    @Test func sameSettingAndRouteReplacesOtherRouteAdds() {
        let builtIn = VoiceInputRoute(kind: "builtIn", name: "iPhone Microphone")
        let builtInRenamed = VoiceInputRoute(kind: "builtIn", name: "MacBook Pro Microphone")
        let airPods = VoiceInputRoute(kind: "bluetooth", name: "AirPods Pro")
        var set = VoiceProfileSet()
        set.upsert(profile("office", builtIn, [1, 0]))
        set.upsert(profile("office", airPods, [0, 1]))
        set.upsert(profile("car", builtIn, [1, 0]))
        #expect(set.profiles.count == 3)
        set.upsert(profile("office", builtInRenamed, [0.6, 0.8]))
        set.upsert(profile("office", VoiceInputRoute(kind: "bluetooth", name: "airpods pro "), [0.8, 0.6]))
        #expect(set.profiles.count == 3)
        #expect(set.profiles.filter { $0.situationID == "office" }.map(\.embedding) == [[0.6, 0.8], [0.8, 0.6]])
        set.upsert(profile("office", VoiceInputRoute(kind: "bluetooth", name: "AirPods Max"), [1, 0]))
        #expect(set.profiles.count == 4)
    }

    @Test func customSettingsAreUniqueAndOnlyTheyCanBeDeletedWithTheirProfiles() throws {
        var set = VoiceProfileSet()
        #expect(set.situations.map(\.name) == ["Alone", "Office", "Train", "Car", "Home with TV on", "Whispering"])
        let added = set.addSituation(named: "  Café ")
        let cafe = try #require(added)
        #expect(cafe.name == "Café" && cafe.isCustom)
        #expect(set.addSituation(named: "café") == nil)
        #expect(set.addSituation(named: "office") == nil)
        #expect(set.addSituation(named: "   ") == nil)
        set.upsert(profile(cafe.id, .unknown))
        set.upsert(profile("office", .unknown))
        set.removeSituation(id: "office")
        #expect(set.profiles.count == 2)
        set.removeSituation(id: cafe.id)
        #expect(set.profiles.map(\.situationID) == ["office"])
        #expect(set.situations.count == VoiceSituation.suggested.count)
    }

    @Test func sidecarAndWAVRoundTrip() throws {
        let root = try temporaryRoot()
        let store = VoiceRecordingStore(root: root.appendingPathComponent("Recordings"))
        let samples: [Float] = (0..<16000).map { sin(Float($0) / 20) * 0.5 }
        let sidecar = VoiceRecordingSidecar(kind: .setting, situationID: "tv", situationName: "Home with TV on",
                                            route: VoiceInputRoute(kind: "bluetooth", name: "AirPods Pro"),
                                            date: Date(timeIntervalSince1970: 1_800_000_000), language: "de",
                                            intervals: [.init(kind: .reading, startMs: 0, endMs: 600, prompt: "Hallo Welt."),
                                                        .init(kind: .quiet, startMs: 700, endMs: 1000)])
        let folder = try store.save(samples: samples, sidecar: sidecar)
        let entries = store.list()
        #expect(entries.count == 1)
        #expect(entries[0].sidecar == sidecar && entries[0].folder.lastPathComponent == folder.lastPathComponent)
        #expect(abs(entries[0].seconds - 1) < 0.001)
        let decoded = try VoiceWAV.decode(Data(contentsOf: folder.appendingPathComponent(VoiceRecordingStore.audioName)))
        #expect(decoded.sampleRate == 16000 && decoded.samples.count == samples.count)
        #expect(zip(decoded.samples, samples).allSatisfy { abs($0 - $1) < 0.0001 })
        let archive = try store.archive([folder], name: "voice-test-\(UUID().uuidString)")
        #expect(try Data(contentsOf: archive).prefix(2) == Data("PK".utf8))
        try? FileManager.default.removeItem(at: archive)
        try store.deleteAll()
        #expect(store.list().isEmpty)
    }

    @Test func scriptsPlanAMinuteOfSetupAndFortySecondsWithTwoQuietPauses() {
        for language in ["en", "de"] {
            let setup = VoiceReadingScript.firstSetup(language: language)
            #expect(setup.steps.allSatisfy { $0.prompt != nil })
            #expect(abs(setup.plannedSeconds - VoiceReadingScript.setupReadingSeconds) <= 5)
            let first = VoiceReadingScript.setting(language: language, cursor: 0)
            let reading = first.steps.filter { $0.prompt != nil }.reduce(0) { $0 + $1.seconds }
            #expect(abs(reading - VoiceReadingScript.settingReadingSeconds) <= 5)
            #expect(first.steps.filter { $0.prompt == nil }.map(\.seconds) == [10, 10])
            #expect(first.steps.first?.prompt != nil && first.steps.last?.prompt != nil)
            // Reading steps run on past their estimate before moving on by themselves; quiet steps do not.
            #expect(first.steps.allSatisfy {
                $0.maximumSeconds == ($0.prompt == nil ? $0.seconds : $0.seconds * VoiceReadingScript.readingTolerance)
            })
        }
        #expect(VoiceReadingPrompts.language(preferred: ["de-DE", "en"]) == "de")
        #expect(VoiceReadingPrompts.language(preferred: ["en-GB"]) == "en")
        #expect(VoiceReadingPrompts.language(preferred: ["fr-FR"]) == "en")
    }

    @Test func successiveSettingRecordingsReadOtherSentencesThanEachOtherAndTheSetup() {
        for language in ["en", "de"] {
            let setup = Set(VoiceReadingScript.firstSetup(language: language).steps.compactMap(\.prompt))
            let pool = VoiceReadingPrompts.rotation(language: language).count
            var cursor = 0, seen = Set<String>(), read = 0
            // Alone again, Car, a custom setting…: each starts where the last one stopped, until the pool comes round.
            while read + 6 <= pool {
                let script = VoiceReadingScript.setting(language: language, cursor: cursor)
                let prompts = script.steps.compactMap(\.prompt)
                #expect(Set(prompts).isDisjoint(with: setup))
                #expect(Set(prompts).isDisjoint(with: seen))
                seen.formUnion(prompts); read += prompts.count
                #expect(script.nextCursor == (cursor + prompts.count) % pool)
                cursor = script.nextCursor
            }
            #expect(seen.count == read && read >= pool - 6)
        }
    }

    @Test func aRetryReadsAsManySentencesAsTheAttemptBefore() {
        for language in ["en", "de"] {
            let pool = VoiceReadingPrompts.rotation(language: language).count
            // Wherever the rotation stands, a retry of a four- or five-sentence recording reads four or five, with
            // its two pauses, and still moves the rotation on.
            for cursor in 0..<pool {
                let first = VoiceReadingScript.setting(language: language, cursor: cursor)
                let retry = VoiceReadingScript.setting(language: language, cursor: first.nextCursor, sentences: first.sentenceCount)
                #expect(retry.sentenceCount == first.sentenceCount)
                #expect(retry.steps.filter { $0.prompt == nil }.count == 2 && retry.steps.last?.prompt != nil)
                #expect(retry.nextCursor == (first.nextCursor + first.sentenceCount) % pool)
            }
        }
    }

    @Test func enrollmentKeepsARecordingOnlyWhenItsProfileIsSaved() async throws {
        let root = try temporaryRoot()
        let service = VoiceIdentityService(root: root)
        func kept(_ samples: [Float]) -> VoiceKeptRecording {
            VoiceKeptRecording(samples: samples, sidecar: VoiceRecordingSidecar(kind: .setting, situationID: "car", situationName: "Car", route: .unknown, language: "en",
                                            intervals: [.init(kind: .reading, startMs: 0, endMs: Double(samples.count) / 16)]))
        }
        // A silent recording is rejected and leaves nothing behind.
        let silent = [Float](repeating: 0, count: 10 * 16000)
        await #expect(throws: VoiceIdentityError.self) {
            try await service.enroll(reading: [silent], situation: .alone, route: .unknown, keeping: kept(silent))
        }
        #expect(service.recordings.list().isEmpty)
        // A recording that passes the checks but cannot become a profile (no model in this folder) is not kept either.
        let speech = (0..<(10 * 16000)).map { sin(Float($0) / 7) * 0.2 }
        await #expect(throws: VoiceIdentityError.self) {
            try await service.enroll(reading: [speech], situation: .alone, route: .unknown, keeping: kept(speech))
        }
        #expect(service.recordings.list().isEmpty)
        #expect(!VoiceIdentityService.hasStoredProfile(at: root))
    }

    /// A voice saved with an earlier model is never matched: dictation is told to update it in Settings, and nothing
    /// is downloaded. Rebuilding keeps current profiles and drops one that has no kept recording to rebuild from.
    @Test func aVoiceFromAnEarlierModelAsksForAnUpdateAndDropsWhatCannotBeRebuilt() async throws {
        let root = try temporaryRoot()
        let embedding = (0..<192).map { Float($0) / 192 }
        let old = profile("alone", .unknown, embedding, revision: "f316edbc70d9023a94aaf8965538aba4330dc28e")
        try VoiceJSON.encoder.encode(VoiceProfileSet(profiles: [old])).write(to: root.appendingPathComponent(VoiceIdentityService.profilesName))
        let service = VoiceIdentityService(root: root)
        #expect(try await service.profileSet().outdated(revision: VoiceIdentityService.modelRevision).map(\.situationID) == ["alone"])
        await #expect(throws: VoiceIdentityError.modelUpdated) { try await service.requireReady() }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(VoiceIdentityService.modelName).path))

        let current = profile("car", VoiceInputRoute(kind: "builtIn", name: "iPhone Microphone"), embedding, revision: VoiceIdentityService.modelRevision)
        let rebuild = try await service.rebuildProfiles(VoiceProfileSet(profiles: [old, current]), from: [], heard: { _ in nil })
        #expect(rebuild.dropped == [old] && rebuild.rebuilt.isEmpty && rebuild.set.profiles == [current])
        #expect(rebuild.set.outdated(revision: VoiceIdentityService.modelRevision).isEmpty)
    }
}
