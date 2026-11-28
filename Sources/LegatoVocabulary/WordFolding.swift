import Foundation

/// The comparable forms of written words, shared by the vocabulary matcher and the voice setup's word check: words
/// are runs of letters and digits, lowercased and folded two ways (umlauts expanded, ä→ae, ß→ss, and plain diacritic
/// removal, ü→u), and compared by Levenshtein distance.
public enum WordFolding {
    /// The words of `text`: runs of letters and digits.
    public static func words(in text: String) -> [String] {
        text.split { !($0.isLetter || $0.isNumber) }.map(String.init)
    }

    /// Lowercase letters and digits only, folded with umlaut expansion and with plain diacritic removal (one or two
    /// distinct forms; none when `text` has no letter or digit).
    public static func variants(of text: String) -> [String] {
        let lower = text.lowercased()
        var expanded = ""
        var plain = ""
        for ch in lower {
            switch ch {
            case "ä": expanded += "ae"; plain += "a"
            case "ö": expanded += "oe"; plain += "o"
            case "ü": expanded += "ue"; plain += "u"
            case "ß": expanded += "ss"; plain += "ss"
            default:
                let base = String(ch).folding(options: .diacriticInsensitive, locale: nil)
                expanded += base
                plain += base
            }
        }
        var out: [String] = []
        for v in [expanded, plain] {
            let kept = String(v.filter { $0.isLetter || $0.isNumber })
            if !kept.isEmpty, !out.contains(kept) { out.append(kept) }
        }
        return out
    }

    /// Levenshtein distance.
    public static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var cur = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return prev[b.count]
    }
}
