import Foundation

/// From what was heard to what's written.
nonisolated enum Spoken {
    static func written(_ heard: String, language: String, fillers: Bool, words: [String]) -> String {
        var text = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        if fillers { text = without(text, language: language) }
        return own(text, words)
    }

    // MARK: Um and uh

    /// What people say while they think, by language: "um" is a word in German and Portuguese,
    /// "er" in German, "eh" in Spanish. Other languages are left as they are.
    private static let fillers: [String: String] = [
        "en": "[Uu]+m+|[Uu]+h+m*|[Ee]+rm+",
        "de": "[Ää]+h+m*|[Öö]+h+m*|[Ee]+hm+",
        "fr": "[Ee]uh+|[Hh]eu+",
        "nl": "[Uu]+h+m*|[Ee]+hm+",
        "it": "[Ee]+hm+",
        "es": "[Ee]+hm+",
    ]

    static func without(_ text: String, language: String) -> String {
        guard let one = fillers[String(language.prefix { $0 != "-" && $0 != "_" }).lowercased()] else { return text }
        // On its own: not in "umbrella", "uh-huh", "um.edu" or "~/um".
        let alone = #"(?<![\p{L}\p{N}'’\-_./@#~])(?:\#(one))(?![\p{L}\p{N}'’\-_/@]|\.[\p{L}\p{N}])"#
        guard let find = try? NSRegularExpression(pattern: "\(alone)(?:(?:\\.{3}|[,…])?\\s+\(alone))*(\\.{3}|[,…])?") else { return text }
        let whole = text as NSString
        var out = "", from = 0
        for m in find.matches(in: text, range: NSRange(location: 0, length: whole.length)) {
            guard m.range.location >= from else { continue }
            out += whole.substring(with: NSRange(location: from, length: m.range.location - from))
            from = NSMaxRange(m.range)
            var rest = Substring(whole.substring(from: from))
            let before = out.last { !$0.isWhitespace }
            if before == nil || ".?!…".contains(before!) || out.last?.isNewline == true {
                // It opened the sentence: whatever follows does now.
                rest = rest.drop { $0.isWhitespace }
                if let c = rest.first, ".?!".contains(c) { rest = rest.drop { ".?!".contains($0) || $0.isWhitespace } }
                from = whole.length - rest.utf16.count
                if whole.substring(with: m.range).first?.isUppercase == true, let c = rest.first, c.isLowercase {
                    out += c.uppercased()
                    from += c.utf16.count
                }
            } else {
                while out.last?.isWhitespace == true { out.removeLast() }
                // The commas were around it, not around what's left.
                let ends = rest.first { !$0.isWhitespace }.map { ".?!".contains($0) } ?? true
                if out.last == ",", m.range(at: 1).location != NSNotFound || ends { out.removeLast() }
            }
        }
        out += whole.substring(from: from)
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Names and commands

    /// The letters and digits of it, however it's spaced and written.
    private static func bare(_ s: some StringProtocol) -> String {
        String(s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber })
    }

    /// Their own words, spelled as they spell them: "glass desk" is GlassDesk.
    static func own(_ text: String, _ words: [String]) -> String {
        let known = Dictionary(words.map { (bare($0), $0) }.filter { $0.0.count >= 2 }) { a, _ in a }
        guard !known.isEmpty else { return text }
        let parts = text.ranges(of: /[\p{L}\p{N}\p{M}]+/)
        var out = "", from = text.startIndex, i = 0
        while i < parts.count {
            var took = 0
            for n in stride(from: min(4, parts.count - i), through: 1, by: -1) {
                let between = (i..<i + n - 1).allSatisfy { ["", " ", "-", ".", "_"].contains(text[parts[$0].upperBound..<parts[$0 + 1].lowerBound]) }
                let key = parts[i..<i + n].map { bare(text[$0]) }.joined()
                // Short ones only in one piece: "to do" isn't always a name.
                guard between, n == 1 || key.count >= 4, let word = known[key] else { continue }
                out += text[from..<parts[i].lowerBound] + word
                from = parts[i + n - 1].upperBound
                took = n
                break
            }
            i += max(1, took)
        }
        return out + text[from...]
    }

    // MARK: Next to what's there

    /// Whether a space goes between two that are written one after the other.
    static func spaced(_ before: Character?, _ after: Character?) -> Bool {
        guard let before, let after, !before.isWhitespace, !after.isWhitespace else { return false }
        if "([{<“‘«¿¡\"'`/\\@#$~_-".contains(before) || ",.;:!?)]}>”’»…%\"'".contains(after) { return false }
        return !unspaced(before) && !unspaced(after)
    }

    /// Chinese, Japanese and Thai are written without.
    private static func unspaced(_ c: Character) -> Bool {
        guard let v = c.unicodeScalars.first?.value else { return false }
        return (0x0E00...0x0E7F).contains(v) || (0x3000...0x30FF).contains(v) || (0x3400...0x4DBF).contains(v)
            || (0x4E00...0x9FFF).contains(v) || (0xFF00...0xFFEF).contains(v) || (0x20000...0x3FFFF).contains(v)
    }

    static func after(_ before: Character?, _ text: String) -> String { spaced(before, text.first) ? " " + text : text }
}
