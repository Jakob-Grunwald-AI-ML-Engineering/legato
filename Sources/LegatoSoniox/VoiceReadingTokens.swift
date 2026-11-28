import Foundation
import LegatoVoiceIdentity

extension VoiceHeardUpdate {
    /// One Soniox answer as the voice setup's word check reads it: word pieces with their times, and an endpoint for
    /// the engine's `<end>` or `<fin>` marker or its finished answer.
    public init(soniox tokens: [SonioxToken], finished: Bool = false) {
        let markers = tokens.filter { $0.text.hasPrefix("<") }
        self.init(tokens: tokens.filter { !$0.text.hasPrefix("<") }
                    .map { VoiceHeardToken(text: $0.text, startMs: $0.startMs, endMs: $0.endMs, isFinal: $0.isFinal) },
                  endpoint: finished || markers.contains { $0.isFinal && ($0.text == "<end>" || $0.text == "<fin>") })
    }
}
