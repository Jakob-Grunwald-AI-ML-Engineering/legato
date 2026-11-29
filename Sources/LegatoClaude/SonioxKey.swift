import Foundation

/// The Soniox API key the apps use for dictation, meetings and the voice setup's word check: one owner for where
/// it is kept and how it is read.
public enum SonioxKey {
    /// The Keychain service of the saved key.
    public static let service = "de.gruenwald.legato.soniox"
    /// The Keychain item that Settings edits.
    public static var store: KeychainKeyStore { KeychainKeyStore(service: service) }

    /// The key to use now, or "" when there is none (or the Keychain cannot be read).
    ///
    /// Internal and debug builds only: when UserDefaults `LegatoSonioxKeyFile` (also a launch argument,
    /// `-LegatoSonioxKeyFile <path>`) names a readable file, its trimmed contents are the key, ahead of the Keychain,
    /// for an ad-hoc signed test copy that cannot use the Keychain. Release builds do not contain this.
    public static func current() -> String {
        #if DEBUG || LEGATO_INTERNAL
        if let key = keyFile(UserDefaults.standard) { return key }
        #endif
        return ((try? store.apiKey()) ?? nil) ?? ""
    }

    #if DEBUG || LEGATO_INTERNAL
    /// The trimmed contents of the file `LegatoSonioxKeyFile` names, when it is readable and not empty. Never logged.
    static func keyFile(_ defaults: UserDefaults) -> String? {
        guard let path = defaults.string(forKey: "LegatoSonioxKeyFile"), !path.isEmpty,
              let contents = try? String(contentsOfFile: (path as NSString).expandingTildeInPath, encoding: .utf8) else { return nil }
        let key = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }
    #endif
}
