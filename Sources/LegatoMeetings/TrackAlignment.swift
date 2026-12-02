import Foundation

/// Where one recorded track of a meeting sits against the meeting's mix, measured window by window from the audio.
///
/// The mix is the timeline every segment and word time is on. A source's own track is meant to be in step with it,
/// but meetings recorded before the session lined the tracks up with the mixer (or a recording that went wrong) can
/// run early or late, by a fixed amount or with a jump mid-meeting. Comparing the tracks' loudness word by word is only
/// meaningful when both are read where the mix heard that word, so the offset is measured first.
///
/// - **Offset** is track time minus mix time for the same audio: a track that runs early (audio missing from it, the
///   rest moved up) has a negative offset, and the mix's time `t` is the track's `t + offset`.
/// - **Measured per window** (``windowSeconds``) by cross-correlating the log-energy envelopes of the track and the mix
///   (``TrackEnergy`` frames, 20 ms) over lags of ±``maxLag``. The mix holds every track, so the track's own audio
///   shows as a peak at its offset.
/// - **Clear** only when the window has enough of the track's audio (``activeShare`` of its frames above
///   ``activeDB``), the peak correlation reaches ``minimumPeak`` and stands ``minimumMargin`` above the best lag
///   outside ``peakWidth`` of it. Anything else is unclear: no offset is guessed for it.
/// - **Between windows** (``offset(at:)``): a clear window's own offset. A window loud on the track but without a
///   clear peak takes the offset of the nearest clear windows on both sides when they agree within ``agreement``, else
///   none. A quiet window (too little of the track's audio to measure) takes the nearest clear window's offset: the
///   track is near silent there, so where exactly it is read hardly matters. A track quiet throughout is read as it is.
///
/// Measured on 13 Mac meetings of Nov–Dec 2026 (1,722 windows with audio on the track, each checked against the offset
/// its high-confidence neighbours agree on): E58504D0's system audio runs 920 ms early for the whole meeting, 80BC9451's
/// is in step until 139 min and then 1,420 ms early, 8B507642's jumps to 240 ms early at 13 min; the microphone sits
/// at 0–60 ms everywhere (the 20–60 ms are the echo of the speakers in it).
public struct TrackAlignment: Sendable, Equatable, Codable {
    /// Length of a window, seconds. Long enough for several turns of speech; short enough that each jump measured
    /// spoils one window only.
    public static let windowSeconds: TimeInterval = 60
    /// The farthest offset looked for, seconds. The largest measured was 1.42 s; beyond that an estimate.
    public static let maxLag: TimeInterval = 2
    /// A frame of the track counts as audio above this level, dBFS. An estimate: speech is well above it.
    public static let activeDB: Float = -50
    /// A window needs this share of its frames to be audio on the track before its offset is measured. An estimate;
    /// windows at a wrong lag were seen at every level of activity, so the correlation criteria do the deciding.
    public static let activeShare: Double = 0.05
    /// The peak correlation a clear window reaches. Measured: windows whose peak was at a wrong lag reached 0.12 with a
    /// margin of 0.05, or 0.16 with 0.04; with this and ``minimumMargin`` 1,504 of the 1,665 windows at their
    /// neighbours' offset are clear (681 of 797 on the microphone, which the mix's other track masks more), and no
    /// window at a wrong lag is.
    public static let minimumPeak: Float = 0.2
    /// How far the peak stands above the best lag outside its own width, for a clear window (see ``minimumPeak``).
    public static let minimumMargin: Float = 0.1
    /// Lags this close to the peak belong to it (the envelope's own smoothness), seconds. An estimate.
    public static let peakWidth: TimeInterval = 0.2
    /// Two clear windows agree when their offsets are this close, seconds. Measured: the microphone's echo moves its
    /// peak by up to 60 ms from window to window; the jumps seen were 100 ms and more.
    public static let agreement: TimeInterval = 0.1
    /// Log energy below this is all one silence, dBFS: digital silence and room noise are not told apart. An estimate.
    static let floorDB: Float = -70

    /// One window of the mix and what was measured in it.
    public struct Window: Sendable, Equatable, Codable {
        /// Start and end on the mix's timeline, seconds.
        public var start: TimeInterval
        public var end: TimeInterval
        /// The measured offset, when the window is clear.
        public var offset: TimeInterval?
        /// The lag with the highest correlation, seconds, the correlation there and the best one outside its width.
        public var bestLag: TimeInterval
        public var peak: Float
        public var runnerUp: Float
        /// The share of the window's frames that are audio on the track.
        public var active: Double
    }

    public var windows: [Window]
    /// How long the track is, seconds.
    public var trackSeconds: TimeInterval

    public init(windows: [Window], trackSeconds: TimeInterval) {
        self.windows = windows
        self.trackSeconds = trackSeconds
    }

    /// Measures `track` against `mix`, window by window.
    public static func estimate(track: TrackEnergy, mix: TrackEnergy) -> TrackAlignment {
        let frame = TrackEnergy.frame
        let x = envelope(mix.power), y = envelope(track.power)
        let activeLevel = pow(10, activeDB / 10)
        let perWindow = Int((windowSeconds / frame).rounded())
        let lags = Int((maxLag / frame).rounded())
        let width = Int((peakWidth / frame).rounded())
        var windows: [Window] = []
        var first = 0
        while first < x.count {
            let last = min(x.count, first + perWindow)
            let inTrack = max(0, min(last, track.power.count) - first)
            let active = Double(track.power[min(first, track.power.count)..<min(last, track.power.count)].filter { $0 >= activeLevel }.count)
                / Double(last - first)
            var scores = [Float](repeating: -1, count: 2 * lags + 1)
            if inTrack > 0 {
                for lag in -lags...lags { scores[lag + lags] = correlation(x, y, first..<last, lag: lag) }
            }
            let best = scores.indices.max { scores[$0] < scores[$1] } ?? lags
            let runnerUp = scores.indices.filter { abs($0 - best) > width }.map { scores[$0] }.max() ?? -1
            let peak = scores[best]
            let clear = active >= activeShare && peak >= minimumPeak && peak - runnerUp >= minimumMargin
            let bestLag = Double(best - lags) * frame
            windows.append(Window(
                start: Double(first) * frame, end: Double(last) * frame, offset: clear ? bestLag : nil,
                bestLag: bestLag, peak: peak, runnerUp: runnerUp, active: active))
            first = last
        }
        return TrackAlignment(windows: windows, trackSeconds: Double(track.power.count) * frame)
    }

    /// The track's offset at `time` on the mix's timeline (see the type's notes); nil where it is not known.
    public func offset(at time: TimeInterval) -> TimeInterval? {
        guard !windows.isEmpty else { return nil }
        if isQuietThroughout { return 0 }
        let index = min(windows.count - 1, max(0, Int((time / Self.windowSeconds).rounded(.down))))
        if let own = windows[index].offset { return own }
        let before = windows[..<index].lastIndex { $0.offset != nil }
        let after = windows[(index + 1)...].firstIndex { $0.offset != nil }
        if let before, let after, abs(windows[before].offset! - windows[after].offset!) <= Self.agreement {
            return (windows[before].offset! + windows[after].offset!) / 2
        }
        guard windows[index].active < Self.activeShare else { return nil }
        // Quiet: the nearest clear window, the earlier one on a tie.
        switch (before, after) {
        case let (b?, a?): return index - b <= a - index ? windows[b].offset : windows[a].offset
        case let (b?, nil): return windows[b].offset
        case let (nil, a?): return windows[a].offset
        case (nil, nil): return nil
        }
    }

    /// Where the mix's span is on the track; nil where its offset is not known or the track does not reach it.
    public func trackSpan(from start: TimeInterval, to end: TimeInterval) -> (start: TimeInterval, end: TimeInterval)? {
        guard let offset = offset(at: (start + end) / 2) else { return nil }
        let span = (start + offset, end + offset)
        guard span.0 >= 0, span.1 <= trackSeconds else { return nil }
        return span
    }

    /// No window has enough of the track's audio to measure: whatever its offset, reading it gives silence.
    public var isQuietThroughout: Bool { windows.allSatisfy { $0.active < Self.activeShare } }

    /// Some window could be measured, or there is nothing to measure.
    public var isUsable: Bool { isQuietThroughout || windows.contains { $0.offset != nil } }

    /// The share of the mix's windows whose offset is known (``offset(at:)``).
    public var knownShare: Double {
        windows.isEmpty ? 0 : Double(windows.filter { offset(at: ($0.start + $0.end) / 2) != nil }.count) / Double(windows.count)
    }

    /// The clear windows' offsets: their median, the share of windows that are clear, and where a clear window's offset
    /// differs from the previous clear one's by more than ``agreement`` (on the mix's timeline, with the new offset).
    public var summary: (median: TimeInterval?, clearShare: Double, jumps: [(at: TimeInterval, offset: TimeInterval)]) {
        let clear = windows.compactMap { w in w.offset.map { (w.start, $0) } }
        let sorted = clear.map(\.1).sorted()
        let median = sorted.isEmpty ? nil : sorted[sorted.count / 2]
        var jumps: [(at: TimeInterval, offset: TimeInterval)] = []
        for (a, b) in zip(clear, clear.dropFirst()) where abs(a.1 - b.1) > Self.agreement { jumps.append((b.0, b.1)) }
        return (median, windows.isEmpty ? 0 : Double(clear.count) / Double(windows.count), jumps)
    }

    private static func envelope(_ power: [Float]) -> [Float] {
        power.map { max(MeetingSelf.decibels($0), floorDB) }
    }

    /// Pearson correlation of `x` over `range` with `y` shifted by `lag` frames (`y[i + lag]`), over the frames both
    /// have; -1 when fewer than half the window overlap or either side is flat.
    private static func correlation(_ x: [Float], _ y: [Float], _ range: Range<Int>, lag: Int) -> Float {
        let lower = max(range.lowerBound, -lag), upper = min(range.upperBound, y.count - lag)
        let n = upper - lower
        guard n > 0, 2 * n >= range.count else { return -1 }
        var sx: Double = 0, sy: Double = 0, sxx: Double = 0, syy: Double = 0, sxy: Double = 0
        for i in lower..<upper {
            let a = Double(x[i]), b = Double(y[i + lag])
            sx += a; sy += b; sxx += a * a; syy += b * b; sxy += a * b
        }
        let count = Double(n)
        let vx = sxx - sx * sx / count, vy = syy - sy * sy / count
        guard vx > 1e-9, vy > 1e-9 else { return -1 }
        return Float((sxy - sx * sy / count) / (vx * vy).squareRoot())
    }
}

/// The Mac meeting's two recorded tracks, the microphone and the system audio, with each one's ``TrackAlignment``
/// against the mix: which track a span of the mix is louder on, read where each track has that span.
public struct MeetingTracks: Sendable, Equatable, Codable {
    public var mic: TrackEnergy
    public var system: TrackEnergy
    public var micAlignment: TrackAlignment
    public var systemAlignment: TrackAlignment

    public init(mic: TrackEnergy, system: TrackEnergy, micAlignment: TrackAlignment, systemAlignment: TrackAlignment) {
        self.mic = mic
        self.system = system
        self.micAlignment = micAlignment
        self.systemAlignment = systemAlignment
    }

    /// Measures both tracks against `mix`.
    public init(mic: TrackEnergy, system: TrackEnergy, mix: TrackEnergy) {
        self.init(
            mic: mic, system: system, micAlignment: .estimate(track: mic, mix: mix), systemAlignment: .estimate(track: system, mix: mix))
    }

    /// Both tracks could be lined up with the mix somewhere; otherwise the meeting is treated as if it had one track.
    public var isUsable: Bool { micAlignment.isUsable && systemAlignment.isUsable }

    /// Which track the mix's span is clearly louder on (``MeetingSelf/side(micPower:systemPower:)``); nil when neither
    /// is, or where either track's offset is not known there.
    public func side(from start: TimeInterval, to end: TimeInterval) -> MeetingSelf.Side? {
        guard isUsable, let m = micAlignment.trackSpan(from: start, to: end), let s = systemAlignment.trackSpan(from: start, to: end)
        else { return nil }
        return MeetingSelf.side(micPower: mic.meanPower(from: m.start, to: m.end), systemPower: system.meanPower(from: s.start, to: s.end))
    }
}
