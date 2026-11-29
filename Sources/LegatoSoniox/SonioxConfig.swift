import Foundation

public struct SonioxConfig: Sendable {
    public static let endpoint = URL(string: "wss://stt-rt.soniox.com/transcribe-websocket")!
    /// The longest Soniox may wait after speech ends before it sends `<end>` (`max_endpoint_delay_ms`; allowed 500-3000,
    /// Soniox's default 2000). 1000 lets the phone's chunk mode clean at shorter pauses. It applies to every endpoint-detecting
    /// take, so the Mac and tap mode also see their endpoints sooner. Meetings (diarization) detect no endpoints and leave it out.
    public static let maxEndpointDelayMs = 1000
    public let general: String
    public let terms: [String]
    /// Ask Soniox to tell speakers apart (a meeting); dictation leaves it off and its start message unchanged.
    public let diarization: Bool
    public var estimatedContextTokens: Int { general.utf8.count + terms.reduce(0) { $0 + $1.utf8.count + 4 } }
    public init(mode: String = "Note", personalPrompt: String = "", terms: [String] = [], diarization: Bool = false) {
        self.diarization = diarization
        // One UTF-8 byte per estimated token is conservative for multilingual text. Leave margin for schema.
        var remaining = 7500
        var selected: [String] = []
        for term in terms.prefix(100) where !term.isEmpty {
            let bytes = term.utf8.count + 4
            guard bytes <= remaining else { continue }
            selected.append(term); remaining -= bytes
        }
        self.terms = selected
        var summary = "Mode: \(mode)\n\(personalPrompt)"
        while summary.utf8.count > remaining { summary.removeLast() }
        self.general = summary
    }
    public func request(apiKey: String) -> URLRequest {
        var request = URLRequest(url: Self.endpoint)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        return request
    }
    /// Characters of free-text background context at most (inside the byte budget left by general and terms).
    public static let backgroundCharacterLimit = 1500
    /// The background text that fits: the newest end of `text`, at most `backgroundCharacterLimit` characters and
    /// whatever is left of the byte budget.
    func fittedBackground(_ text: String) -> String {
        var fitted = String(text.suffix(Self.backgroundCharacterLimit))
        let remaining = 7500 - estimatedContextTokens
        while fitted.utf8.count > max(0, remaining) && !fitted.isEmpty { fitted.removeFirst() }
        return fitted
    }
    public func message(backgroundText: String = "") throws -> Data {
        var context: [String: Any] = ["general": [["key": "composer", "value": general]], "terms": terms]
        let background = fittedBackground(backgroundText)
        if !background.isEmpty { context["text"] = background }
        var message: [String: Any] = [
            "model": "stt-rt-v6", "audio_format": "pcm_s16le", "sample_rate": 16000, "num_channels": 1,
            "language_hints": ["de", "en"], "enable_language_identification": true,
            "enable_endpoint_detection": !diarization, "context": context
        ]
        if diarization { message["enable_speaker_diarization"] = true } else { message["max_endpoint_delay_ms"] = Self.maxEndpointDelayMs }
        return try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
    }
}
