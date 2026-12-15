import Foundation

/// The words dictation should get right: the user's own list, the folder's
/// agent names, and distinctive file and folder names. Fed to the engine as
/// contextual strings where it honors them, to `VocabularyCorrector`
/// always, and to the optional cleanup pass.
public enum DictationVocabulary {
    /// Up to `limit` terms, the user's words first, then agents, then files;
    /// duplicates (ignoring case and spacing) dropped.
    public static func terms(userWords: [String], agentNames: [String], fileNames: [String], limit: Int = 200) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        func add(_ raw: String) {
            let term = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let key = VocabularyCorrector.letters(term)
            guard key.count >= 2, result.count < limit, seen.insert(key).inserted else { return }
            result.append(term)
        }
        userWords.forEach(add)
        agentNames.forEach(add)
        fileNames.compactMap(fileTerm).forEach(add)
        return result
    }

    /// A file or folder name as a spoken term, or nil when it isn't
    /// distinctive enough to correct toward: "Krea Bots.md" → "Krea Bots",
    /// "DaVinci-Resolve notes.txt" → "DaVinci Resolve notes", but not
    /// "notes.md" (one ordinary word would rewrite ordinary speech).
    public static func fileTerm(_ name: String) -> String? {
        var base = name
        if let dot = base.lastIndex(of: "."), dot != base.startIndex {
            let ext = base[base.index(after: dot)...]
            if ext.count <= 5, !ext.contains(" ") { base = String(base[..<dot]) }
        }
        let words = base.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
            .split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty, words.count <= 4, !base.hasPrefix(".") else { return nil }
        if words.count == 1 {
            let word = words[0]
            let innerCaps = word.dropFirst().contains(where: \.isUppercase)
            let digits = word.contains(where: \.isNumber) && word.contains(where: \.isLetter)
            guard innerCaps || digits else { return nil }
        }
        return words.joined(separator: " ")
    }
}

/// Rewrites near-misses of vocabulary terms to their spelling: case and
/// spacing ("krea bots", "Da Vinci resolve"), and sound-alike splits and
/// joins an engine makes of a name it doesn't know ("Creedbots" → "Krea
/// Bots", "star Kyle" → "Starchild"). Conservative by design: a single
/// ordinary word is only replaced by a single-word term when the spelling
/// is very close, and both must start with the same sound.
public struct VocabularyCorrector: Sendable {
    struct Term: Sendable {
        let text: String
        let letters: String
        let sound: String
        let words: Int
        /// Short or plain one-word terms ("Max") are only fixed when spelled
        /// exactly, never fuzzily, and not just for case.
        let fuzzy: Bool
        let caseOnly: Bool
    }

    let terms: [Term]
    let maxWindow: Int

    public init(terms: [String]) {
        self.terms = terms.compactMap { text in
            let letters = Self.letters(text)
            guard letters.count >= 2 else { return nil }
            let words = text.split(whereSeparator: \.isWhitespace).count
            let distinctive = words > 1 || text.dropFirst().contains(where: \.isUppercase) || text.contains(where: \.isNumber)
            let sound = Self.sound(letters)
            return Term(text: text, letters: letters, sound: sound, words: words,
                        fuzzy: letters.count >= 5 && sound.count >= 4, caseOnly: distinctive || letters.count >= 5)
        }
        maxWindow = min(5, (self.terms.map(\.words).max() ?? 1) + 2)
    }

    public var isEmpty: Bool { terms.isEmpty }

    private struct Token {
        let range: Range<String.Index>
        let letters: String
        /// Ends in 's (the possessive stays after the corrected term).
        let possessive: Bool
    }

    public func correct(_ text: String) -> String {
        guard !terms.isEmpty, !text.isEmpty else { return text }
        let tokens = Self.tokens(in: text)
        var output = ""
        var cursor = text.startIndex
        var index = 0
        while index < tokens.count {
            if let (length, term, possessive, quality) = bestMatch(tokens, at: index),
               // A better match starting at the next word wins ("the da Vinci
               // resolve" is "the" + "DaVinci Resolve", not one fuzzy window).
               !(length > 1 && (bestMatch(tokens, at: index + 1)?.3 ?? 0) > quality) {
                let start = tokens[index].range.lowerBound
                var end = tokens[index + length - 1].range.upperBound
                if possessive { end = text.index(end, offsetBy: -2) }
                let original = String(text[start..<end])
                output += text[cursor..<start]
                output += original == term.text ? original : term.text
                cursor = end
                index += length
            } else {
                index += 1
            }
        }
        output += text[cursor...]
        return output
    }

    /// The best term at `index`: window length, term, possessive, quality
    /// (above 2 for an exact spelling, else the spelling similarity).
    private func bestMatch(_ tokens: [Token], at index: Int) -> (Int, Term, Bool, Double)? {
        guard index < tokens.count else { return nil }
        var best: (length: Int, term: Term, possessive: Bool, quality: Double)?
        for length in 1...maxWindow where index + length <= tokens.count {
            var letters = tokens[index..<(index + length)].map(\.letters).joined()
            let possessive = tokens[index + length - 1].possessive
            if possessive { letters.removeLast() }
            for term in terms {
                guard let quality = match(letters, words: length, term: term) else { continue }
                // Prefer exact, then closer spelling, then the longer window.
                if best == nil || quality > best!.quality || (quality == best!.quality && length > best!.length) {
                    best = (length, term, possessive, quality)
                }
            }
        }
        return best.map { ($0.length, $0.term, $0.possessive, $0.quality) }
    }

    /// 3 for an exact spelling (ignoring case and spaces), the spelling
    /// similarity (0…1) for a sound-alike, nil otherwise.
    private func match(_ letters: String, words: Int, term: Term) -> Double? {
        if letters == term.letters {
            if words == 1, term.words == 1, !term.caseOnly { return nil }
            return 3
        }
        guard term.fuzzy, letters.count >= 4, words <= term.words + 2 else { return nil }
        let sound = Self.sound(letters)
        guard sound.first == term.sound.first else { return nil }
        let soundDistance = Self.distance(sound, term.sound)
        guard soundDistance <= 1 else { return nil }
        let spelling = 1 - Double(Self.distance(letters, term.letters)) / Double(max(letters.count, term.letters.count))
        // A sound-alike must also be spelled somewhat alike ("Creedbots" for
        // "Krea Bots", not "go through" for "Kyoto Trip"); a single ordinary
        // word for a single-word term must be spelled very alike, or this
        // would turn ordinary words into names.
        let needed = words == 1 && term.words == 1 ? 0.8 : (soundDistance == 0 ? 0.45 : 0.55)
        guard spelling >= needed else { return nil }
        // Don't swallow extra words that the term doesn't account for.
        guard abs(letters.count - term.letters.count) <= max(2, term.letters.count / 3) else { return nil }
        return spelling
    }

    // MARK: Text

    private static func tokens(in text: String) -> [Token] {
        var tokens: [Token] = []
        var start: String.Index?
        var index = text.startIndex
        func close(at end: String.Index) {
            guard let s = start else { return }
            var upper = end
            // Trailing apostrophes belong to the punctuation, not the word.
            while upper > s, "'’".contains(text[text.index(before: upper)]) { upper = text.index(before: upper) }
            let range = s..<upper
            let raw = String(text[range])
            let word = letters(raw)
            let possessive = raw.count > 2 && (raw.hasSuffix("'s") || raw.hasSuffix("’s"))
            if !word.isEmpty { tokens.append(Token(range: range, letters: word, possessive: possessive)) }
            start = nil
        }
        while index < text.endIndex {
            let c = text[index]
            if c.isLetter || c.isNumber || ((c == "'" || c == "’") && start != nil) {
                if start == nil { start = index }
            } else {
                close(at: index)
            }
            index = text.index(after: index)
        }
        close(at: text.endIndex)
        return tokens
    }

    /// Lowercased letters and digits only: "DaVinci-Resolve" → "davinciresolve".
    static func letters(_ text: String) -> String {
        String(text.lowercased().filter { ($0.isLetter || $0.isNumber) && $0 != "'" && $0 != "’" })
    }

    /// A rough sound key: consonant skeleton with common English spellings of
    /// the same sound merged ("krea bots" and "creedbots" → KRBTS / KRTBTS).
    static func sound(_ letters: String) -> String {
        var s = letters.folding(options: .diacriticInsensitive, locale: nil)
        let pairs: [(String, String)] = [
            ("ph", "f"), ("ck", "k"), ("sch", "sk"), ("ch", "k"), ("sh", "s"), ("th", "t"), ("qu", "k"), ("dg", "j"),
            ("gh", "g"), ("wr", "r"), ("kn", "n"), ("ce", "se"), ("ci", "si"), ("cy", "sy"),
        ]
        for (from, to) in pairs { s = s.replacingOccurrences(of: from, with: to) }
        var key = ""
        for (offset, c) in s.enumerated() {
            var mapped: Character
            switch c {
            case "c", "q", "g": mapped = "k"
            case "z": mapped = "s"
            case "x": mapped = "k"
            case "d": mapped = "t"
            case "b": mapped = "p"
            case "v": mapped = "f"
            default: mapped = c
            }
            if "aeiouyhw".contains(mapped) {
                if offset == 0 { key.append("a") }
                continue
            }
            if key.last != mapped { key.append(mapped) }
        }
        return key
    }

    static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = previous
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}
