#if DEBUG
import Foundation
import LegatoDevHarness
import LegatoVoiceIdentity

/// Debug builds only: times the voice model on this device. `voice-embed-bench` embeds a synthetic voice-like signal
/// 20 times per window length (0.5, 2 and 10 s) and reports the median and slowest milliseconds. Needs the model
/// (Settings voice setup or Update voice); `voice-embed-bench prepare` downloads it first. Reports numbers only.
@MainActor enum DebugVoiceBench {
    static func register(_ harness: DevHarness) {
        harness.register("voice-embed-bench") { command in
            let service = VoiceIdentityService.shared
            if command.args.first == "prepare" { try await service.prepareModels() }
            var result: [String: Any] = ["model": VoiceIdentityService.modelRevision]
            for seconds in [0.5, 2.0, 10.0] {
                let samples = signal(seconds: seconds)
                _ = try await service.embedding(samples: samples)
                var times: [Double] = []
                for _ in 0..<20 {
                    let start = ContinuousClock.now
                    _ = try await service.embedding(samples: samples)
                    let elapsed = ContinuousClock.now - start
                    times.append(Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000)
                }
                times.sort()
                result["\(seconds)s"] = ["medianMs": (times[9] + times[10]) / 2, "maxMs": times[19]]
            }
            return result
        }
    }

    /// A pitch-varying harmonic tone with noise: enough energy and structure for the model to run its full path.
    private static func signal(seconds: Double) -> [Float] {
        let count = Int(seconds * 16000)
        var generator = SystemRandomNumberGenerator()
        return (0..<count).map { i in
            let t = Double(i) / 16000
            let pitch = 120 + 30 * sin(2 * .pi * 0.7 * t)
            let voice = (1...5).reduce(0.0) { $0 + sin(2 * .pi * pitch * Double($1) * t) / Double($1) }
            return Float(0.1 * voice + 0.01 * Double.random(in: -1...1, using: &generator))
        }
    }
}
#endif
