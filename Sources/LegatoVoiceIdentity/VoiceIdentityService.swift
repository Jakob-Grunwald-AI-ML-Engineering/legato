import Foundation
import CoreML
import CryptoKit

public enum VoiceIdentityError: LocalizedError, Sendable {
    /// `modelUpdated`: the saved voice is from an earlier voice model; Settings updates it (``VoiceIdentityService/updateProfiles(heard:)``).
    case setupRequired, modelUpdated, invalidEnrollment, invalidModel, corruptDownload
    public var errorDescription: String? {
        switch self {
        case .setupRequired: "Set up your voice in Settings, or turn Background voices off before dictating."
        case .modelUpdated: "The voice model was updated. Update your voice in Settings, or turn Background voices off."
        case .invalidEnrollment: "Too little speech was heard. Read the sentences aloud clearly, then try again."
        case .invalidModel: "The voice model could not run. Record your voice again in Settings, or turn Background voices off."
        case .corruptDownload: "The voice model download failed verification. Try again."
        }
    }
}

public enum VoiceIsolationSettings {
    public static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "voiceIsolation.enabled") }
        set { UserDefaults.standard.set(newValue, forKey: "voiceIsolation.enabled") }
    }
    /// Keep each setup and setting recording on this device for testing. Off: audio stays in memory and is discarded.
    public static var keepRecordings: Bool {
        get { UserDefaults.standard.bool(forKey: "voiceIsolation.keepRecordings") }
        set { UserDefaults.standard.set(newValue, forKey: "voiceIsolation.keepRecordings") }
    }
    /// Where the next setting recording starts in the sentence rotation (`VoiceReadingScript.setting`).
    public static var promptCursor: Int {
        get { UserDefaults.standard.integer(forKey: "voiceIsolation.promptCursor") }
        set { UserDefaults.standard.set(newValue, forKey: "voiceIsolation.promptCursor") }
    }
    /// A saved voice: the profile set, or a single profile saved before profile sets (migrated on first load).
    public static var hasProfile: Bool { VoiceIdentityService.hasStoredProfile(at: VoiceIdentityService.defaultRoot) }
}

/// Owns the user's voice: the pinned speaker-embedding model (ReDimNet2-B3, multilingual), the hidden profiles (one per
/// setting and microphone route, in `profiles.json`), kept test recordings and matching. Embeddings stay on this
/// device; recording audio is saved only while "Keep recordings for testing" is on, and is never uploaded.
public actor VoiceIdentityService {
    public static let shared = VoiceIdentityService()
    /// Stored on every profile: profiles of another revision are not matched (``VoiceProfileSet/matchable(revision:)``)
    /// until ``updateProfiles(heard:)`` rebuilds them.
    public static let modelRevision = "redimnet2-b3-v1"
    /// The compiled model in the voice folder: 16 kHz mono samples in [-1, 1] in (`audio`, 1 × 5600…960000), a
    /// 192-value embedding out (`embedding`). Its front end is part of the model. Converted by
    /// `scripts/dev/voice-model-convert.py`.
    public static let modelName = "ReDimNet2B3.mlmodelc"
    /// Where ``prepareModels()`` downloads the files listed in `ModelAssets.json` (a release of this repository).
    static let modelBaseURL = "https://github.com/Jakob-Grunwald-AI-ML-Engineering/legato/releases/download/voice-model-redimnet2-b3-v1/"
    /// Earlier models' files, removed once this model is ready.
    static let retiredModels = ["CamPlusPlus_v2.mlmodelc", "CamPlusPreprocessor_v2.mlmodelc"]
    /// The shortest and longest input the model takes, in samples.
    public static let minimumSamples = 5600
    static let maximumSamples = 960_000
    public static var defaultRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legato/VoiceIdentity", isDirectory: true)
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "LegatoKit", isDirectory: true)
    }
    public static let profilesName = "profiles.json"
    static let legacyProfileName = "profile.json"
    public static func hasStoredProfile(at root: URL) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(profilesName).path)
            || FileManager.default.fileExists(atPath: root.appendingPathComponent(legacyProfileName).path)
    }
    /// One file of the model: where it goes in the voice folder, its release asset name and its SHA-256.
    private struct Asset: Decodable { let path: String; let asset: String; let sha256: String }
    private let root: URL
    private var model: MLModel?
    private var profiles: VoiceProfileSet?
    public init(root: URL = VoiceIdentityService.defaultRoot) { self.root = root }
    public var hasProfile: Bool { Self.hasStoredProfile(at: root) }
    public nonisolated var profilesURL: URL { root.appendingPathComponent(Self.profilesName) }
    public nonisolated var recordings: VoiceRecordingStore {
        VoiceRecordingStore(root: root.appendingPathComponent("Recordings", isDirectory: true))
    }

    private static func modelManifestURL() throws -> URL {
        #if os(macOS)
        // The signed meeting helper is under Contents/Helpers. Its resources are in the containing app.
        if let helpers = Bundle.main.executableURL?.deletingLastPathComponent(), helpers.lastPathComponent == "Helpers",
           let app = Bundle(url: helpers.deletingLastPathComponent().deletingLastPathComponent()),
           let bundleURL = app.url(forResource: "LegatoKit_LegatoVoiceIdentity", withExtension: "bundle"),
           let resource = Bundle(url: bundleURL)?.url(forResource: "ModelAssets", withExtension: "json") {
            return resource
        }
        #endif
        guard let resource = Bundle.module.url(forResource: "ModelAssets", withExtension: "json") else {
            throw VoiceIdentityError.setupRequired
        }
        return resource
    }

    /// Explicit setup only (a recording, updating the voice, the after-meeting speaker check). Pinned files are hash
    /// checked before use. No download on ordinary dictation. Once the model loads, earlier models' files go.
    public func prepareModels() async throws {
        let manifest = try JSONDecoder().decode([Asset].self, from: Data(contentsOf: Self.modelManifestURL()))
        for asset in manifest {
            try Task.checkCancellation()
            let destination = root.appendingPathComponent(asset.path)
            if let existing = try? Data(contentsOf: destination), Self.digest(existing) == asset.sha256 { continue }
            let url = URL(string: Self.modelBaseURL + asset.asset)!
            let (data, response) = try await URLSession.shared.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200, Self.digest(data) == asset.sha256 else { throw VoiceIdentityError.corruptDownload }
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: destination, options: .atomic)
        }
        try loadModels()
        for name in Self.retiredModels { try? FileManager.default.removeItem(at: root.appendingPathComponent(name)) }
    }
    private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    /// CPU only: as fast as the GPU and stable. Measured on an M1 Pro Mac (median of 20), one 2 s window embeds in
    /// 41 ms on the CPU, 48 ms with the GPU; with every unit 13 ms, but its embeddings drift (cosine 0.99994 to the
    /// CPU's), and CPU plus Neural Engine crashed running this flexible-length model.
    private func loadModels() throws {
        if model != nil { return }
        let configuration = MLModelConfiguration(); configuration.computeUnits = .cpuOnly
        do {
            model = try MLModel(contentsOf: root.appendingPathComponent(Self.modelName), configuration: configuration)
        } catch { throw VoiceIdentityError.setupRequired }
    }

    // MARK: Profiles

    /// The saved voice; empty when there is none. A single profile from before profile sets becomes the Alone setting
    /// (route unknown) and is rewritten as `profiles.json`, so nobody has to record again.
    public func profileSet() throws -> VoiceProfileSet {
        if let profiles { return profiles }
        let loaded: VoiceProfileSet
        if let data = try? Data(contentsOf: profilesURL) {
            loaded = try VoiceJSON.decoder.decode(VoiceProfileSet.self, from: data)
        } else if let data = try? Data(contentsOf: root.appendingPathComponent(Self.legacyProfileName)),
                  let migrated = VoiceProfileSet.migrating(legacy: data, date: Self.creationDate(root.appendingPathComponent(Self.legacyProfileName))) {
            try save(migrated)
            try? FileManager.default.removeItem(at: root.appendingPathComponent(Self.legacyProfileName))
            loaded = migrated
        } else { loaded = VoiceProfileSet() }
        profiles = loaded
        return loaded
    }
    private static func creationDate(_ url: URL) -> Date {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.creationDate] as? Date) ?? Date()
    }
    private func save(_ set: VoiceProfileSet) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Task.checkCancellation()
        try VoiceJSON.encoder.encode(set).write(to: profilesURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: profilesURL.path)
        profiles = set
    }

    /// Saves the voice of `situation` on `route` from the reading parts of one recording (the quiet pauses are not
    /// passed in). The same setting on the same route replaces its profile; another route adds one.
    /// `keeping` is the whole recording for "Keep recordings for testing": it is kept only when its profile is
    /// saved, so a rejected, failed or cancelled recording leaves nothing behind.
    @discardableResult
    public func enroll(reading segments: [[Float]], situation: VoiceSituation, route: VoiceInputRoute,
                       keeping recording: VoiceKeptRecording? = nil,
                       date: Date = Date()) throws -> VoiceProfile {
        try save(embedding: readingEmbedding(segments), situation: situation, route: route, reading: segments, keeping: recording, date: date)
    }
    /// Reading a profile needs at least, in seconds of the reading parts together.
    public static let minimumReadingSeconds = 8.0
    /// The voice of one recording's reading parts, not saved yet. Throws ``VoiceIdentityError/invalidEnrollment`` for
    /// too little speech.
    public func readingEmbedding(_ segments: [[Float]]) throws -> [Float] {
        let total = segments.reduce(0) { $0 + $1.count }
        let energy = segments.reduce(Float(0)) { sum, segment in segment.reduce(sum) { $0 + $1 * $1 } } / Float(max(1, total))
        guard Double(total) >= Self.minimumReadingSeconds * 16000, segments.allSatisfy({ $0.allSatisfy(\.isFinite) }), energy > 0.00001 else { throw VoiceIdentityError.invalidEnrollment }
        try Task.checkCancellation()
        try loadModels()
        let embedding = try profileEmbedding(segments)
        try Task.checkCancellation()
        return embedding
    }
    /// Saves a ``readingEmbedding(_:)`` as the profile of `situation` on `route`, as ``enroll(reading:situation:route:keeping:date:)`` does.
    /// `reading` (the same reading parts) measures the profile's ``VoiceProfile/crossFloor`` against the other profiles.
    @discardableResult
    public func save(embedding: [Float], situation: VoiceSituation, route: VoiceInputRoute, reading segments: [[Float]] = [],
                     keeping recording: VoiceKeptRecording? = nil,
                     date: Date = Date()) throws -> VoiceProfile {
        try Task.checkCancellation()
        var set = try profileSet()
        var others = set
        others.profiles.removeAll { $0.situationID == situation.id && $0.route.key == route.key }
        let floor = try crossFloor(reading: segments, against: others.matchable(revision: Self.modelRevision))
        try Task.checkCancellation()
        let profile = VoiceProfile(situationID: situation.id, situationName: situation.name, route: route, embedding: embedding,
                                   date: date, revision: Self.modelRevision, recordingID: recording?.sidecar.id, crossFloor: floor)
        set.upsert(profile)
        let kept = try recording.map { try recordings.save(samples: $0.samples, sidecar: $0.sidecar, tokens: $0.tokens) }
        do { try save(set) } catch {
            if let kept { try? FileManager.default.removeItem(at: kept) }
            throw error
        }
        return profile
    }
    /// The audio the background filter scores at most per word: the second before the word's end. Measured on one user's
    /// six iPhone settings (#365): against two seconds, one second kept as much background out and lost fewer of the
    /// user's words at the start of a sentence, where a longer window still holds the TV that talked just before.
    public static let filterWindowSamples = 16000
    /// How `segments` score against `others` in the filter's windows (one per second): the 5th percentile,
    /// so the voice of a setting without its own profile. Nil with nothing to compare or fewer than ten windows.
    public func crossFloor(reading segments: [[Float]], against others: [[Float]]) throws -> Float? {
        guard !others.isEmpty else { return nil }
        var scores: [Float] = []
        for segment in segments where segment.count >= Self.filterWindowSamples {
            for start in stride(from: 0, through: segment.count - Self.filterWindowSamples, by: 16000) {
                try Task.checkCancellation()
                scores.append(try bestScore(samples: Array(segment[start..<(start + Self.filterWindowSamples)]), against: others))
            }
        }
        guard scores.count >= 10 else { return nil }
        return scores.sorted()[Int(Double(scores.count - 1) * 0.05)]
    }
    /// The filter thresholds for the saved voice (``VoiceProfileSet/filterPolicy(revision:)``).
    public func filterPolicy() throws -> VoiceFilterPolicy { try profileSet().filterPolicy(revision: Self.modelRevision) }
    /// One quiet-room recording as the Alone setting, route unknown (the pre-setup entry point).
    public func enroll(samples: [Float]) async throws {
        try enroll(reading: [samples], situation: .alone, route: .unknown)
    }
    @discardableResult
    public func addSituation(named name: String) throws -> VoiceSituation? {
        var set = try profileSet()
        guard let situation = set.addSituation(named: name) else { return nil }
        try save(set)
        return situation
    }
    public func deleteSituation(id: String) throws {
        var set = try profileSet()
        set.removeSituation(id: id)
        try save(set)
    }
    /// "Delete voice": every profile, the user's own settings and every kept recording. Turns the option off.
    public func deleteProfile() async throws {
        for name in [Self.profilesName, Self.legacyProfileName] {
            let url = root.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
        try recordings.deleteAll()
        profiles = nil; VoiceIsolationSettings.enabled = false
    }

    // MARK: Model updates

    /// Settings' "Update voice" for profiles of an earlier model (``VoiceProfileSet/outdated(revision:)``): downloads
    /// this model, rebuilds them from their kept recordings (``rebuildProfiles(_:from:heard:)``) and saves the result at
    /// once. `heard` reads the word check's answers saved in a recording folder.
    @discardableResult
    public func updateProfiles(heard: @Sendable (URL) throws -> [VoiceHeardUpdate]?) async throws -> VoiceProfileRebuild {
        try await prepareModels()
        profiles = nil
        let rebuild = try rebuildProfiles(try profileSet(), from: recordings.list().map(\.folder), heard: heard)
        try save(rebuild.set)
        return rebuild
    }

    /// Profiles of another model revision, embedded again with this model from the kept recordings they were computed
    /// from, out of the same reading parts setup used (``VoiceRecordingSidecar/enrollmentParts(heard:)``). Every rebuilt
    /// profile's cross floor is then measured against all the other profiles, as ``save(embedding:situation:route:reading:keeping:date:)``
    /// does. Profiles of this revision stay as they are; a profile without a kept recording, or with too little reading
    /// in it, is dropped (its setting needs recording again). Nothing is saved here: the replay tool keeps the result in memory.
    /// - Parameters:
    ///   - folders: kept recording folders (`recording.json` and its audio).
    ///   - heard: the word check's answers saved in a folder (`tokens.json`); nil without.
    public func rebuildProfiles(_ set: VoiceProfileSet, from folders: [URL],
                                heard: @Sendable (URL) throws -> [VoiceHeardUpdate]?) throws -> VoiceProfileRebuild {
        var kept: [String: (folder: URL, sidecar: VoiceRecordingSidecar)] = [:]
        for folder in folders {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(VoiceRecordingStore.sidecarName)),
                  let sidecar = try? VoiceJSON.decoder.decode(VoiceRecordingSidecar.self, from: data) else { continue }
            kept[sidecar.id] = (folder, sidecar)
        }
        var result = set, dropped: [VoiceProfile] = [], readings: [Int: [[Float]]] = [:]
        for (index, profile) in set.profiles.enumerated() where profile.revision != Self.modelRevision {
            try Task.checkCancellation()
            guard let id = profile.recordingID, let recording = kept[id],
                  let audio = try? VoiceWAV.decode(Data(contentsOf: recording.folder.appendingPathComponent(recording.sidecar.audioFile))),
                  audio.sampleRate == 16000 else { dropped.append(profile); continue }
            let parts = recording.sidecar.enrollmentParts(heard: (try? heard(recording.folder)) ?? nil)
            let segments = VoiceCaptureSchedule.audio(of: parts, in: audio.samples)
            do {
                result.profiles[index].embedding = try readingEmbedding(segments)
            } catch VoiceIdentityError.invalidEnrollment { dropped.append(profile); continue }
            result.profiles[index].revision = Self.modelRevision
            result.profiles[index].crossFloor = nil
            readings[index] = segments
        }
        // Floors once every profile is rebuilt, so each one is measured against all the others.
        for (index, segments) in readings {
            var others = result
            others.profiles.remove(at: index)
            result.profiles[index].crossFloor = try crossFloor(reading: segments, against: others.matchable(revision: Self.modelRevision))
        }
        let rebuilt = readings.keys.sorted().map { result.profiles[$0] }
        result.profiles.removeAll { $0.revision != Self.modelRevision }
        return VoiceProfileRebuild(set: result, rebuilt: rebuilt, dropped: dropped)
    }

    // MARK: Matching

    /// Throws ``VoiceIdentityError/modelUpdated`` when the only saved voice is from an earlier model (Settings updates
    /// it; nothing is downloaded here), ``VoiceIdentityError/setupRequired`` without a voice or the model.
    public func requireReady() throws {
        profiles = nil
        let set = try profileSet()
        if set.matchable(revision: Self.modelRevision).isEmpty {
            throw set.outdated(revision: Self.modelRevision).isEmpty ? VoiceIdentityError.setupRequired : VoiceIdentityError.modelUpdated
        }
        try loadModels()
    }
    /// Each stream freezes the profiles it started with, so a new recording takes effect on the next take.
    /// The score is the best cosine over all profiles.
    public func makeMatcher() throws -> @Sendable ([Float]) async throws -> Float {
        try requireReady()
        return try matcher(for: profileSet())
    }
    /// The production matcher over an explicit profile set (the Mac replay tool passes the exported one).
    public func matcher(for set: VoiceProfileSet) throws -> @Sendable ([Float]) async throws -> Float {
        let embeddings = set.matchable(revision: Self.modelRevision)
        guard !embeddings.isEmpty else { throw VoiceIdentityError.setupRequired }
        return { samples in try await self.bestScore(samples: samples, against: embeddings) }
    }
    /// The best match of `samples` against the saved voice ("is this me").
    public func similarity(samples: [Float]) throws -> Float {
        let embeddings = try profileSet().matchable(revision: Self.modelRevision)
        guard !embeddings.isEmpty else { throw VoiceIdentityError.setupRequired }
        return try bestScore(samples: samples, against: embeddings)
    }
    /// The normalized embedding of 16 kHz mono samples (0.35 s to 60 s). Needs `prepareModels()` first, not a profile.
    /// Callers that compare voices keep the vectors in memory only.
    public func embedding(samples: [Float]) throws -> [Float] {
        if model == nil { try loadModels() }
        return try embed(samples)
    }
    private func bestScore(samples: [Float], against embeddings: [[Float]]) throws -> Float {
        if model == nil { try loadModels() }
        let vector = try embed(samples)
        guard let score = VoiceProfileSet.bestScore(vector, among: embeddings) else { throw VoiceIdentityError.invalidModel }
        return score
    }
    /// The mean of ten-second window embeddings over all reading parts, normalized: long recordings stay within the
    /// window lengths the model's conversion was verified on (0.35–10 s), and every part counts by its length.
    private func profileEmbedding(_ segments: [[Float]]) throws -> [Float] {
        let window = 10 * 16000, minimum = 3 * 16000
        var sum: [Float] = [], weight: Float = 0
        for segment in segments {
            var start = 0
            while start < segment.count {
                var end = min(segment.count, start + window)
                // A short tail joins the window before it instead of being embedded alone.
                if segment.count - end < minimum { end = segment.count }
                let piece = Array(segment[start..<end])
                start = end
                guard piece.count >= minimum || (segment.count < minimum && piece.count >= Self.minimumSamples) else { continue }
                let vector = try embed(piece), w = Float(piece.count)
                if sum.isEmpty { sum = [Float](repeating: 0, count: vector.count) }
                guard vector.count == sum.count else { throw VoiceIdentityError.invalidModel }
                for i in vector.indices { sum[i] += vector[i] * w }
                weight += w
            }
        }
        guard weight > 0 else { throw VoiceIdentityError.invalidEnrollment }
        let norm = sqrt(sum.reduce(Float(0)) { $0 + $1 * $1 })
        guard norm.isFinite, norm > 0 else { throw VoiceIdentityError.invalidModel }
        return sum.map { $0 / norm }
    }
    /// The model takes the samples as they are ([-1, 1]); its front end computes the features.
    private func embed(_ samples: [Float]) throws -> [Float] {
        guard let model, samples.count >= Self.minimumSamples, samples.count <= Self.maximumSamples else { throw VoiceIdentityError.invalidModel }
        let wave = try MLMultiArray(shape: [1, NSNumber(value: samples.count)], dataType: .float32)
        let pointer = wave.dataPointer.assumingMemoryBound(to: Float.self)
        samples.withUnsafeBufferPointer { pointer.update(from: $0.baseAddress!, count: samples.count) }
        let result = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["audio": MLFeatureValue(multiArray: wave)]))
        guard let array = result.featureValue(for: "embedding")?.multiArrayValue else { throw VoiceIdentityError.invalidModel }
        let vector = (0..<array.count).map { array[$0].floatValue }
        let norm = sqrt(vector.reduce(Float(0)) { $0 + $1 * $1 })
        guard norm.isFinite, norm > 0 else { throw VoiceIdentityError.invalidModel }
        return vector.map { $0 / norm }
    }
}
