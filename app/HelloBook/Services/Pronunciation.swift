import Foundation

/// Screen 6 — "neigh·bour·hood", sounds like "nay-ber-hood". No AI: Apple hyphenation + CMU dictionary (bundled).
struct WordHelp: Equatable {
    let word: String
    let syllables: String?      // neigh·bour·hood
    let soundsLike: String?     // nay-ber-hood
}

final class Pronunciation: @unchecked Sendable {
    static let shared = Pronunciation()
    private var dict: [String: [String]]?
    private var cache: [String: WordHelp] = [:]
    private let lock = NSLock()

    /// Loads the dictionary in the background (≈126k words) so the first tap is instant.
    func warmUp() { DispatchQueue.global(qos: .utility).async { _ = self.loadDict() } }

    func help(for raw: String) -> WordHelp {
        let word = raw.trimmingCharacters(in: CharacterSet.letters.inverted)
        lock.lock(); if let c = cache[word.lowercased()] { lock.unlock(); return c }; lock.unlock()
        let h = WordHelp(word: word, syllables: syllables(word), soundsLike: lookup(word).map(respell))
        lock.lock(); cache[word.lowercased()] = h; lock.unlock()
        return h
    }

    // MARK: syllables — Apple's hyphenation (British English, then US)
    private func syllables(_ word: String) -> String? {
        let s = word as NSString
        guard s.length >= 4 else { return nil }
        for locale in ["en_GB", "en_US"] {
            let cf = word as CFString
            let loc = Locale(identifier: locale) as CFLocale
            guard CFStringIsHyphenationAvailableForLocale(loc) else { continue }
            var cuts: [Int] = []
            var i = s.length
            while i > 0 {
                let c = CFStringGetHyphenationLocationBeforeIndex(cf, i, CFRange(location: 0, length: s.length), 0, loc, nil)
                if c == kCFNotFound || c <= 0 { break }
                cuts.append(c); i = c
            }
            if cuts.isEmpty { continue }
            var parts: [String] = []; var start = 0
            for c in cuts.reversed() { parts.append(s.substring(with: NSRange(location: start, length: c - start))); start = c }
            parts.append(s.substring(from: start))
            return parts.joined(separator: "·")
        }
        return nil
    }

    // MARK: dictionary lookup (with British → American spellings)
    private func loadDict() -> [String: [String]] {
        lock.lock(); defer { lock.unlock() }
        if let d = dict { return d }
        var d: [String: [String]] = [:]
        if let url = Bundle.main.url(forResource: "cmudict", withExtension: "tsv"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            d.reserveCapacity(130_000)
            for line in text.split(separator: "\n") {
                guard let tab = line.firstIndex(of: "\t") else { continue }
                d[String(line[..<tab])] = line[line.index(after: tab)...].split(separator: " ").map(String.init)
            }
        }
        dict = d
        return d
    }

    private func lookup(_ word: String) -> [String]? {
        let d = loadDict()
        var w = word.lowercased().replacingOccurrences(of: "’", with: "'")
        if w.hasSuffix("'s") { w.removeLast(2) }
        var tries = [w]
        let swaps: [(String, String)] = [("our", "or"), ("isation", "ization"), ("ise", "ize"), ("ising", "izing"),
                                         ("ised", "ized"), ("yse", "yze"), ("tre", "ter"), ("ogue", "og"),
                                         ("lled", "led"), ("lling", "ling"), ("ae", "e"), ("oe", "e")]
        for (a, b) in swaps where w.contains(a) { tries.append(w.replacingOccurrences(of: a, with: b)) }
        for t in tries { if let p = d[t] { return p } }
        return nil
    }

    // MARK: ARPAbet → easy respelling ("nay-ber-hood")
    private static let vowels: [String: String] = [
        "AA": "ah", "AE": "a", "AH": "uh", "AO": "aw", "AW": "ow", "AY": "y", "EH": "e", "ER": "er", "EY": "ay",
        "IH": "i", "IY": "ee", "OW": "oh", "OY": "oy", "UH": "oo", "UW": "oo",
    ]
    private static let consonants: [String: String] = [
        "B": "b", "CH": "ch", "D": "d", "DH": "th", "F": "f", "G": "g", "HH": "h", "JH": "j", "K": "k", "L": "l",
        "M": "m", "N": "n", "NG": "ng", "P": "p", "R": "r", "S": "s", "SH": "sh", "T": "t", "TH": "th", "V": "v",
        "W": "w", "Y": "y", "Z": "z", "ZH": "zh",
    ]

    private func respell(_ phones: [String]) -> String {
        // split into syllables around vowels; between two vowels, one consonant goes to the next syllable,
        // more than one: the first stays with the previous syllable
        var syl: [[String]] = []
        var pending: [String] = []
        for p in phones {
            let base = p.trimmingCharacters(in: .decimalDigits)
            if Self.vowels[base] != nil {
                if !syl.isEmpty, pending.count >= 2 { syl[syl.count - 1].append(pending.removeFirst()) }
                syl.append(pending + [p]); pending = []
            } else { pending.append(p) }
        }
        if !pending.isEmpty { if syl.isEmpty { syl = [pending] } else { syl[syl.count - 1] += pending } }
        return syl.map { s in
            var out = ""
            for (i, p) in s.enumerated() {
                let base = p.trimmingCharacters(in: .decimalDigits)
                if var v = Self.vowels[base] {
                    if base == "AY" && i == 0 { v = "eye" }
                    if base == "EH" && i == s.count - 1 { v = "eh" }
                    out += v
                } else { out += Self.consonants[base] ?? "" }
            }
            return out
        }.joined(separator: "-")
    }
}
