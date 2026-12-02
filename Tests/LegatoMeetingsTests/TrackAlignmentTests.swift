import Foundation
import Testing
@testable import LegatoMeetings

/// A track's offset against the mix is measured from the audio, window by window, and only trusted where it is clear.
@Suite struct TrackAlignmentTests {
    /// Deterministic pseudo-random numbers (SplitMix64).
    struct Random {
        var state: UInt64
        mutating func next() -> Double {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return Double(z ^ (z >> 31)) / Double(UInt64.max)
        }
        mutating func range(_ lower: Double, _ upper: Double) -> Double { lower + (upper - lower) * next() }
    }

    /// Speech-like power per 20 ms frame: talk spurts with a syllable flicker between pauses.
    static func speech(seconds: Double, seed: UInt64) -> [Float] {
        var random = Random(state: seed)
        let frames = Int(seconds / TrackEnergy.frame)
        var power: [Float] = []
        while power.count < frames {
            power += Array(repeating: 1e-8, count: Int(random.range(0.2, 2) / TrackEnergy.frame))
            let level = random.range(1e-3, 1e-1)
            for _ in 0..<Int(random.range(0.3, 3) / TrackEnergy.frame) { power.append(Float(level * random.range(0.05, 1))) }
        }
        return Array(power.prefix(frames))
    }

    /// `content` (on the mix's timeline) as a track that has it `offset(frame)` frames later (negative: earlier).
    static func track(_ content: [Float], offset: (Int) -> Int) -> [Float] {
        content.indices.map { k in
            let source = k - offset(k)
            return content.indices.contains(source) ? content[source] : 1e-8
        }
    }

    static func mix(_ a: [Float], _ b: [Float]) -> TrackEnergy { TrackEnergy(power: zip(a, b).map { $0 + $1 }) }

    let seconds = 300.0
    var mic: [Float] { Self.speech(seconds: seconds, seed: 1) }
    var remote: [Float] { Self.speech(seconds: seconds, seed: 2) }

    @Test func aTrackThatRunsEarlyIsMeasuredInEveryWindow() {
        let system = Self.track(remote, offset: { _ in -46 })  // 920 ms early
        let alignment = TrackAlignment.estimate(track: TrackEnergy(power: system), mix: Self.mix(mic, remote))
        #expect(alignment.windows.count == 5)
        for window in alignment.windows { #expect(window.offset.map { abs($0 + 0.92) < 1e-9 } == true) }
        #expect(alignment.offset(at: 150) == alignment.windows[2].offset)
        #expect(alignment.summary.jumps.isEmpty)

        let micAlignment = TrackAlignment.estimate(track: TrackEnergy(power: mic), mix: Self.mix(mic, remote))
        #expect(micAlignment.windows.allSatisfy { $0.offset == 0 }, "the microphone is in step")
    }

    @Test func aJumpMidMeetingIsFollowedWindowByWindow() {
        let jump = 9_000  // 180 s, a window boundary
        let system = Self.track(remote, offset: { $0 < jump ? 0 : -71 })  // 1.42 s early from 3 min on
        let alignment = TrackAlignment.estimate(track: TrackEnergy(power: system), mix: Self.mix(mic, remote))
        let offsets = alignment.windows.map { $0.offset.map { ($0 * 100).rounded() / 100 } }
        #expect(offsets == [0, 0, 0, -1.42, -1.42])
        #expect(alignment.summary.jumps.count == 1 && alignment.summary.jumps.first?.at == 180)
    }

    @Test func noiseAndSilenceAreNeverGivenAnOffset() {
        var random = Random(state: 3)
        let noise = TrackEnergy(power: (0..<15_000).map { _ in Float(random.range(1e-3, 1e-1)) })
        let mix = Self.mix(mic, remote)
        let fromNoise = TrackAlignment.estimate(track: noise, mix: mix)
        #expect(fromNoise.windows.allSatisfy { $0.offset == nil })
        #expect(!fromNoise.isUsable && fromNoise.offset(at: 100) == nil, "loud but unrelated to the mix: unusable")

        let silence = TrackAlignment.estimate(track: TrackEnergy(power: Array(repeating: 0, count: 15_000)), mix: mix)
        #expect(silence.windows.allSatisfy { $0.offset == nil })
        #expect(silence.isQuietThroughout && silence.offset(at: 100) == 0, "nothing to misplace: read as it is")
    }

    @Test func anUnclearWindowIsBridgedOnlyBetweenNeighboursThatAgree() {
        func window(_ index: Int, _ offset: TimeInterval?, active: Double = 0.5) -> TrackAlignment.Window {
            .init(start: Double(index) * 60, end: Double(index + 1) * 60, offset: offset, bestLag: offset ?? 0, peak: 0, runnerUp: 0, active: active)
        }
        let agree = TrackAlignment(windows: [window(0, -0.9), window(1, nil), window(2, -0.92)], trackSeconds: 180)
        #expect(agree.offset(at: 90).map { abs($0 + 0.91) < 1e-9 } == true)
        let jump = TrackAlignment(windows: [window(0, 0), window(1, nil), window(2, -1.4)], trackSeconds: 180)
        #expect(jump.offset(at: 90) == nil, "a jump somewhere in it: no offset")
        let edge = TrackAlignment(windows: [window(0, nil), window(1, -0.9)], trackSeconds: 120)
        #expect(edge.offset(at: 30) == nil)
        let quiet = TrackAlignment(windows: [window(0, nil, active: 0), window(1, -0.9), window(2, nil, active: 0.01), window(3, 0)], trackSeconds: 240)
        #expect(quiet.offset(at: 30) == -0.9 && quiet.offset(at: 150) == -0.9, "a quiet window takes the nearest clear one")
    }

    @Test func theTracksAreReadWhereTheyHaveTheMixsSpan() {
        // 1–3 s the user speaks; the remote voice is heard in the mix at 3–5 s but sits in its track at 2–4 s.
        let frames = 15_000
        var mic = [Float](repeating: 1e-8, count: frames), remote = mic
        for i in 50..<150 { mic[i] = 0.05 }
        for i in 150..<250 { remote[i] = 0.05 }
        // Enough speech elsewhere for the offset to be measured.
        let rest = Self.speech(seconds: 300, seed: 4)
        for i in 300..<frames { remote[i] = rest[i] }
        let system = Self.track(remote, offset: { _ in -50 })
        let tracks = MeetingTracks(mic: TrackEnergy(power: mic), system: TrackEnergy(power: system), mix: Self.mix(mic, remote))
        #expect(tracks.isUsable)
        #expect(tracks.side(from: 1.5, to: 2.5) == .mic)
        #expect(tracks.side(from: 3.5, to: 4.5) == .system, "read a second early in its own track")
        #expect(tracks.side(from: 0.2, to: 0.6) == nil, "the system track does not have that span")
    }
}
