import SwiftUI

/// An agent's words, in the parts they're shown in.
nonisolated struct MarkdownBlock: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case text(AttributedString)
        case heading(Int, AttributedString)
        case item(depth: Int, mark: String, AttributedString)
        case quote(AttributedString)
        case code(language: String, String)
        case table([[AttributedString]])
        case rule
    }
    /// Its place: what's written already stays as it is while more comes.
    let id: Int
    let kind: Kind
}

/// Reads Markdown, remembering what it read: a reply is read again with every piece that comes.
nonisolated struct MarkdownReader: Sendable {
    private var known: [String: AttributedString] = [:]

    mutating func blocks(_ text: String) -> [MarkdownBlock] {
        if known.count > 600 { known = [:] }
        var out: [MarkdownBlock] = []
        var words: [Substring] = []
        func add(_ k: MarkdownBlock.Kind) { out.append(MarkdownBlock(id: out.count, kind: k)) }
        func flush(_ me: inout Self) {
            defer { words = [] }
            if !words.isEmpty { add(.text(me.inline(words.joined(separator: "\n")))) }
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.hasSuffix("\r") ? $0.dropLast() : $0 }
        var i = 0
        while i < lines.count {
            let line = lines[i], bare = line.trimmingPrefix(while: { $0 == " " || $0 == "\t" })
            i += 1
            if let fence = Self.fence(bare) {
                flush(&self)
                let indent = line.count - bare.count
                var code: [Substring] = []
                // One that isn't closed yet goes on to the end.
                while i < lines.count {
                    let l = lines[i].trimmingPrefix(while: { $0 == " " || $0 == "\t" })
                    i += 1
                    if let end = Self.fence(l), end.mark == fence.mark, end.count >= fence.count, end.rest.isEmpty { break }
                    let raw = lines[i - 1]
                    code.append(raw.prefix(indent).allSatisfy { $0 == " " } ? raw.dropFirst(indent) : raw)
                }
                add(.code(language: String(fence.rest.prefix { !$0.isWhitespace }), code.joined(separator: "\n")))
            } else if bare.isEmpty {
                flush(&self)
            } else if bare.first == "#", let h = bare.firstMatch(of: /^(#{1,6})\s+(.*?)\s*#*$/) {
                flush(&self)
                add(.heading(h.1.count, inline(String(h.2))))
            } else if "*-_".contains(bare.first!), bare.wholeMatch(of: /(\*\s*){3,}|(-\s*){3,}|(_\s*){3,}/) != nil {
                flush(&self)
                add(.rule)
            } else if Self.listed(bare), let l = bare.firstMatch(of: /^([-*+]|\d{1,4}[.)])\s+(.*)$/) {
                flush(&self)
                let depth = min(4, (line.count - bare.count) / 2)
                var mark = l.1.first!.isNumber ? String(l.1) : "•", rest = String(l.2)
                if let box = rest.firstMatch(of: /^\[([ xX])\]\s+/) {
                    mark = box.1 == " " ? "☐" : "☑"
                    rest.removeSubrange(box.range)
                }
                // Its further lines, set in under it.
                while i < lines.count, lines[i].first?.isWhitespace == true {
                    let l = lines[i].trimmingPrefix(while: { $0 == " " || $0 == "\t" })
                    if l.isEmpty || Self.fence(l) != nil || Self.listed(l) && l.firstMatch(of: /^([-*+]|\d{1,4}[.)])\s/) != nil { break }
                    rest += "\n" + l
                    i += 1
                }
                add(.item(depth: depth, mark: mark, inline(rest)))
            } else if bare.hasPrefix(">") {
                flush(&self)
                var quote = [Self.unquoted(bare)]
                while i < lines.count, lines[i].hasPrefix(">") {
                    quote.append(Self.unquoted(lines[i]))
                    i += 1
                }
                add(.quote(inline(quote.joined(separator: "\n"))))
            } else if bare.contains("|"), i < lines.count, lines[i].contains("-"), lines[i].wholeMatch(of: /\s*\|?(\s*:?-+:?\s*\|)*\s*:?-+:?\s*\|?\s*/) != nil, lines[i].contains("|") {
                flush(&self)
                var rows = [cells(bare)]
                i += 1
                while i < lines.count, lines[i].contains("|") {
                    rows.append(cells(lines[i]))
                    i += 1
                }
                let wide = rows[0].count
                add(.table(rows.map { Array(($0 + Array(repeating: AttributedString(), count: wide)).prefix(wide)) }))
            } else {
                words.append(line)
            }
        }
        flush(&self)
        return out
    }

    private static func fence(_ line: Substring) -> (mark: Character, count: Int, rest: Substring)? {
        guard let mark = line.first, mark == "`" || mark == "~" else { return nil }
        let count = line.prefix { $0 == mark }.count
        guard count >= 3 else { return nil }
        let rest = line.dropFirst(count).drop { $0 == " " }
        return rest.contains("`") ? nil : (mark, count, rest)
    }

    /// It may be a list's: a look before the slower one.
    private static func listed(_ line: Substring) -> Bool { line.first.map { "-*+0123456789".contains($0) } == true }

    private static func unquoted(_ line: Substring) -> Substring {
        let l = line.dropFirst()
        return l.first == " " ? l.dropFirst() : l
    }

    private mutating func cells(_ line: Substring) -> [AttributedString] {
        var l = line.trimmingCharacters(in: .whitespaces)
        if l.hasPrefix("|") { l.removeFirst() }
        if l.hasSuffix("|") && !l.hasSuffix("\\|") { l.removeLast() }
        return l.replacing("\\|", with: "\u{1}").split(separator: "|", omittingEmptySubsequences: false)
            .map { inline($0.replacing("\u{1}", with: "|").trimmingCharacters(in: .whitespaces)) }
    }

    private mutating func inline(_ s: String) -> AttributedString {
        if let had = known[s] { return had }
        var a = (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible))) ?? AttributedString(s)
        for run in a.runs {
            // A file's name isn't somewhere to go from here.
            if let to = run.link, !["https", "http", "mailto"].contains(to.scheme?.lowercased() ?? "") { a[run.range].link = nil }
        }
        known[s] = a
        return a
    }
}

struct MarkdownView: View, Equatable {
    let blocks: [MarkdownBlock]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks) { MarkdownBlockView(kind: $0.kind).equatable() }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MarkdownBlockView: View, Equatable {
    let kind: MarkdownBlock.Kind
    @ScaledMetric private var step: CGFloat = 20

    nonisolated static func == (a: Self, b: Self) -> Bool { a.kind == b.kind }

    var body: some View {
        switch kind {
        case .text(let t): Text(t).lineSpacing(3)
        case .heading(let level, let t):
            Text(t).font(level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline).padding(.top, 6).accessibilityAddTraits(.isHeader)
        case .item(let depth, let mark, let t):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(mark).foregroundStyle(.secondary).monospacedDigit().frame(minWidth: step, alignment: .trailing)
                Text(t).lineSpacing(3)
            }
            .padding(.leading, CGFloat(depth) * step)
            .accessibilityElement(children: .combine)
        case .quote(let t):
            Text(t).foregroundStyle(.secondary).padding(.leading, 14)
                .overlay(alignment: .leading) { Capsule().fill(.quaternary).frame(width: 3) }
        case .code(let language, let code): CodeBlock(title: language, code: code)
        case .table(let rows):
            ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 9) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                        GridRow { ForEach(Array(row.enumerated()), id: \.offset) { _, cell in Text(cell).fontWeight(i == 0 ? .semibold : nil).frame(maxWidth: 260, alignment: .leading) } }
                        if i < rows.count - 1 { Divider().gridCellUnsizedAxes(.horizontal) }
                    }
                }
                .font(.subheadline)
                .padding(.vertical, 4)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        case .rule: Divider().padding(.vertical, 4)
        }
    }
}

/// Code, or what a program said, as wide as it is.
struct CodeBlock: View {
    var title = ""
    let code: String
    /// Lines added or taken away.
    var added: Bool?
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title.isEmpty ? "Code" : title).font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    UIPasteboard.general.string = code
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        copied = false
                    }
                }
                .labelStyle(.iconOnly).contentTransition(.symbolEffect(.replace))
                .font(.footnote.weight(.medium)).foregroundStyle(.secondary).buttonStyle(.plain)
                .frame(width: 44, height: 36).contentShape(.rect)
                .sensoryFeedback(.success, trigger: copied) { _, now in now }
            }
            .padding(.leading, 14).padding(.trailing, 2)
            ScrollView(.horizontal) {
                Text(code).font(.footnote.monospaced()).lineSpacing(2).fixedSize()
                    .foregroundStyle(added.map { $0 ? Color.good : .bad } ?? .primary)
                    .padding(.horizontal, 14).padding(.bottom, 12)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
        .background(Color(uiColor: .secondarySystemFill).opacity(0.6), in: .rect(cornerRadius: 16))
        .clipShape(.rect(cornerRadius: 16))
    }
}
