import Foundation

/// The Soniox API key the apps use for dictation, meetings and the voice setup's word check: one owner for where
/// it is kept and how it is read.
public enum SonioxKey {
    /// The Keychain service of the saved key.
    public static let service = "de.gruenwald.legato.soniox"
    /// The Keychain item that Settings edits.
    public static var store: KeychainKeyStore { KeychainKeyStore(service: service) }

    /// The key to use now, or "" when there is none (or the Keychain cannot be read). Internal and debug builds read
    /// `-LegatoSonioxKeyFile <path>` first (``KeychainKeyStore/apiKey()``).
    public static func current() -> String {
        ((try? store.apiKey()) ?? nil) ?? ""
    }
}
