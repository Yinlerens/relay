import SwiftUI
import UIKit

// MARK: - Block model

struct MDListItem: Hashable {
    enum Marker: Hashable {
        case bullet
        case number(String)
        case task(Bool)
    }

    var level: Int
    var marker: Marker
    var text: String
}

enum MDBlock: Hashable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case list([MDListItem])
    case quote(String)
    case code(language: String, code: String, closed: Bool)
    case table([[String]])
    case rule
}

struct MDNode: Identifiable, Hashable {
    let id: Int
    let block: MDBlock
}

// MARK: - Lightweight Markdown block parser (inline styling via AttributedString)

enum MarkdownParser {
    static func parse(_ raw: String) -> [MDNode] {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n")
        let sourceLines = text.components(separatedBy: "\n")
        var blocks: [MDBlock] = []
        var paragraph: [String] = []
        var i = 0
        // Small LIFO lookahead stack (max 2 items) avoids O(N^2) `Array.insert` shifts on split fences.
        var lookahead: [String] = []

        func hasMoreLines() -> Bool {
            !lookahead.isEmpty || i < sourceLines.count
        }

        func peekLine() -> String {
            if let top = lookahead.last { return top }
            return sourceLines[i]
        }

        func consumeLine() {
            if !lookahead.isEmpty {
                lookahead.removeLast()
            } else {
                i += 1
            }
        }

        func replaceCurrentLine(with replacement: String) {
            consumeLine()
            lookahead.append(replacement)
        }

        func flushParagraph() {
            if !paragraph.isEmpty {
                blocks.append(.paragraph(paragraph.joined(separator: "\n")))
                paragraph.removeAll()
            }
        }

        while hasMoreLines() {
            let line = peekLine()
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Fenced code (strict info validation + recovery for glued closing fences / inline spans)
            if let open = fencePrefix(trimmed) {
                if !isValidFenceInfo(open.rest, fenceChar: open.char) {
                    // Stray/orphan fence glued directly to prose (e.g. ```这是...); strip fence and parse normally.
                    replaceCurrentLine(with: open.rest)
                    continue
                }
                flushParagraph()
                let language = displayLanguage(from: open.rest)
                var codeLines: [String] = []
                var closed = false
                consumeLine()
                while hasMoreLines() {
                    let currentCodeLine = peekLine()
                    let innerTrimmed = currentCodeLine.trimmingCharacters(in: .whitespaces)
                    if let close = fencePrefix(innerTrimmed), close.char == open.char, close.count >= open.count {
                        if close.rest.isEmpty {
                            closed = true
                            consumeLine()
                            break
                        } else if !isValidFenceInfo(close.rest, fenceChar: close.char) {
                            // Closing fence glued directly to trailing prose; close block and re-parse remainder.
                            closed = true
                            replaceCurrentLine(with: close.rest)
                            break
                        }
                    }
                    codeLines.append(currentCodeLine)
                    consumeLine()
                }
                blocks.append(.code(language: language, code: codeLines.joined(separator: "\n"), closed: closed))
                continue
            }

            if let split = splitInlineTrailingFence(line) {
                // Consume the current line, push fence first and prefix on top so prefix is re-parsed normally.
                consumeLine()
                lookahead.append(split.fenceLine)
                lookahead.append(split.before)
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                consumeLine()
                continue
            }

            if let heading = headingInfo(trimmed) {
                flushParagraph()
                blocks.append(.heading(level: heading.level, text: heading.text))
                consumeLine()
                continue
            }

            if isRule(trimmed) {
                flushParagraph()
                blocks.append(.rule)
                consumeLine()
                continue
            }

            if trimmed.hasPrefix(">") {
                flushParagraph()
                var quoteLines: [String] = []
                while hasMoreLines() {
                    let t = peekLine().trimmingCharacters(in: .whitespaces)
                    guard t.hasPrefix(">") else { break }
                    var content = String(t.dropFirst())
                    if content.hasPrefix(" ") { content.removeFirst() }
                    quoteLines.append(content)
                    consumeLine()
                }
                blocks.append(.quote(quoteLines.joined(separator: "\n")))
                continue
            }

            if listItem(line) != nil {
                flushParagraph()
                var items: [MDListItem] = []
                while hasMoreLines() {
                    let current = peekLine()
                    if let item = listItem(current) {
                        items.append(item)
                        consumeLine()
                    } else if !current.trimmingCharacters(in: .whitespaces).isEmpty,
                              current.hasPrefix("  ") || current.hasPrefix("\t"),
                              !items.isEmpty {
                        items[items.count - 1].text += "\n" + current.trimmingCharacters(in: .whitespaces)
                        consumeLine()
                    } else {
                        break
                    }
                }
                blocks.append(.list(items))
                continue
            }

            if trimmed.hasPrefix("|") && trimmed.dropFirst().contains("|") {
                flushParagraph()
                var rows: [[String]] = []
                while hasMoreLines() {
                    let t = peekLine().trimmingCharacters(in: .whitespaces)
                    guard t.hasPrefix("|") else { break }
                    let cells = tableCells(t)
                    if !isTableSeparator(cells) { rows.append(cells) }
                    consumeLine()
                }
                if !rows.isEmpty {
                    blocks.append(.table(rows))
                }
                continue
            }

            paragraph.append(line)
            consumeLine()
        }
        flushParagraph()

        return blocks.enumerated().map { MDNode(id: $0.offset, block: $0.element) }
    }

    private static func fencePrefix(_ trimmed: String) -> (char: Character, count: Int, rest: String)? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        var count = 0
        for ch in trimmed {
            if ch == first { count += 1 } else { break }
        }
        guard count >= 3 else { return nil }
        let rest = String(trimmed.dropFirst(count)).trimmingCharacters(in: .whitespaces)
        return (first, count, rest)
    }

    private static func isValidFenceInfo(_ info: String, fenceChar: Character) -> Bool {
        if info.isEmpty { return true }
        if fenceChar == "`" && info.contains("`") { return false }
        if info.count > 48 { return false }
        guard info.unicodeScalars.allSatisfy({ $0.isASCII && $0.value >= 0x20 && $0.value <= 0x7E }) else {
            return false
        }
        let parts = info.split(whereSeparator: \.isWhitespace)
        guard let first = parts.first, !first.isEmpty, first.count <= 24 else { return false }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_+#.-/")
        guard first.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        if info.contains("\"") || info.contains("'") { return false }
        if parts.count > 1, let last = info.last, ".?!:;".contains(last) {
            return false
        }
        return true
    }

    private static func displayLanguage(from info: String) -> String {
        info.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
    }

    static func isMermaidLanguage(_ language: String) -> Bool {
        let normalized = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized == "mermaid" || normalized == "mmd"
    }

    private static func splitInlineTrailingFence(_ line: String) -> (before: String, fenceLine: String)? {
        guard let firstRange = line.range(of: "```") else { return nil }
        if line[firstRange.upperBound...].range(of: "```") != nil {
            // Multiple ``` occurrences on one line belong to an inline code span, not a block fence.
            return nil
        }
        let before = String(line[..<firstRange.lowerBound])
        let after = String(line[firstRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard !before.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        guard isValidFenceInfo(after, fenceChar: "`") else { return nil }
        return (before, "```" + after)
    }

    private static func headingInfo(_ line: String) -> (level: Int, text: String)? {
        var level = 0
        for ch in line {
            if ch == "#" { level += 1 } else { break }
        }
        guard (1...6).contains(level) else { return nil }
        let rest = line.dropFirst(level)
        guard rest.first == " " else { return nil }
        var text = rest.trimmingCharacters(in: .whitespaces)
        if text.hasSuffix("#") {
            var idx = text.endIndex
            while idx > text.startIndex {
                let prev = text.index(before: idx)
                if text[prev] == "#" {
                    idx = prev
                } else {
                    break
                }
            }
            if idx == text.startIndex {
                text = ""
            } else if text[text.index(before: idx)].isWhitespace {
                text = String(text[..<idx]).trimmingCharacters(in: .whitespaces)
            }
        }
        return (level, text)
    }

    private static func isRule(_ line: String) -> Bool {
        let compact = line.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
        return compact.allSatisfy { $0 == first }
    }

    private static func listItem(_ line: String) -> MDListItem? {
        var indent = 0
        for ch in line {
            if ch == " " { indent += 1 } else if ch == "\t" { indent += 4 } else { break }
        }
        let body = line.trimmingCharacters(in: .whitespaces)
        let level = min(indent / 2, 4)

        for prefix in ["- ", "* ", "+ "] where body.hasPrefix(prefix) {
            var rest = String(body.dropFirst(2))
            if rest.hasPrefix("[ ] ") {
                rest.removeFirst(4)
                return MDListItem(level: level, marker: .task(false), text: rest)
            }
            if rest.lowercased().hasPrefix("[x] ") {
                rest.removeFirst(4)
                return MDListItem(level: level, marker: .task(true), text: rest)
            }
            return MDListItem(level: level, marker: .bullet, text: rest)
        }

        var digits = ""
        for ch in body {
            if ch.isASCII && ch.isNumber { digits.append(ch) } else { break }
        }
        if !digits.isEmpty, digits.count <= 3 {
            let after = body.dropFirst(digits.count)
            if after.hasPrefix(". ") || after.hasPrefix(") ") {
                return MDListItem(level: level, marker: .number(digits), text: String(after.dropFirst(2)))
            }
        }
        return nil
    }

    private static func tableCells(_ line: String) -> [String] {
        var t = line
        if t.hasPrefix("|") { t.removeFirst() }
        if t.hasSuffix("|") { t.removeLast() }
        return t.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func isTableSeparator(_ cells: [String]) -> Bool {
        !cells.isEmpty && cells.allSatisfy { cell in
            let c = cell.replacingOccurrences(of: ":", with: "")
            return !c.isEmpty && c.allSatisfy { $0 == "-" }
        }
    }

    /// Inline Markdown (bold, italic, `code`, links, strikethrough) → AttributedString.
    static func inline(_ text: String, tint: Color) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        var attributed = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
        let codeFont = Font.system(size: 14.5, weight: .medium, design: .monospaced)
        let codeBackground: Color = Palette.fieldFill
        for run in attributed.runs {
            if let intent = run.inlinePresentationIntent, intent.contains(.code) {
                attributed[run.range].font = codeFont
                attributed[run.range].foregroundColor = tint
                attributed[run.range].backgroundColor = codeBackground
            }
            if run.link != nil {
                attributed[run.range].foregroundColor = tint
            }
        }
        return attributed
    }
}

// MARK: - Bounded render cache for finalized Markdown & syntax highlighting

@MainActor
private final class MarkdownRenderCache {
    static let shared = MarkdownRenderCache()

    private final class NodesBox: NSObject {
        let nodes: [MDNode]
        init(_ nodes: [MDNode]) { self.nodes = nodes }
    }

    private final class AttributedBox: NSObject {
        let attributed: AttributedString
        init(_ attributed: AttributedString) { self.attributed = attributed }
    }

    private let nodesCache = NSCache<NSString, NodesBox>()
    private let inlineCache = NSCache<NSString, AttributedBox>()
    private let highlightCache = NSCache<NSString, AttributedBox>()

    private init() {
        nodesCache.countLimit = 240
        inlineCache.countLimit = 600
        inlineCache.totalCostLimit = 8 * 1024 * 1024
        highlightCache.countLimit = 180
    }

    func nodes(for text: String, isStreaming: Bool) -> [MDNode] {
        if !isStreaming {
            let key = text as NSString
            if let hit = nodesCache.object(forKey: key) {
                return hit.nodes
            }
            let parsed = MarkdownParser.parse(text)
            nodesCache.setObject(NodesBox(parsed), forKey: key)
            return parsed
        }
        return MarkdownParser.parse(text)
    }

    func inline(_ text: String, tint: Color, tintKey: String, isStreaming: Bool) -> AttributedString {
        guard !isStreaming, !tintKey.isEmpty else {
            return MarkdownParser.inline(text, tint: tint)
        }
        let key = "\(tintKey)|\(text)" as NSString
        if let hit = inlineCache.object(forKey: key) {
            return hit.attributed
        }
        let parsed = MarkdownParser.inline(text, tint: tint)
        inlineCache.setObject(AttributedBox(parsed), forKey: key, cost: max(1, text.utf8.count * 4))
        return parsed
    }

    func highlightedCode(_ code: String, language: String, isStreaming: Bool) -> AttributedString {
        // Avoid running 5 full-buffer regex passes every 40ms while a long code block is still streaming.
        if isStreaming && code.count > 1200 {
            var plain = AttributedString(code)
            plain.foregroundColor = Palette.codeText
            return plain
        }
        if !isStreaming {
            let key = "\(language.lowercased())|\(code)" as NSString
            if let hit = highlightCache.object(forKey: key) {
                return hit.attributed
            }
            let result = SyntaxHighlighter.highlight(code, language: language)
            highlightCache.setObject(AttributedBox(result), forKey: key)
            return result
        }
        return SyntaxHighlighter.highlight(code, language: language)
    }
}

// MARK: - Markdown view

struct MarkdownView: View {
    let text: String
    let style: AgentStyle
    var isStreaming: Bool = false

    var body: some View {
        let nodes = MarkdownRenderCache.shared.nodes(for: text, isStreaming: isStreaming)
        VStack(alignment: .leading, spacing: 14) {
            ForEach(nodes) { node in
                blockView(node.block, isLast: node.id == nodes.count - 1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func inlineText(_ content: String) -> AttributedString {
        MarkdownRenderCache.shared.inline(
            content,
            tint: style.tint,
            tintKey: style.family.rawValue,
            isStreaming: isStreaming
        )
    }

    @ViewBuilder
    private func blockView(_ block: MDBlock, isLast: Bool) -> some View {
        switch block {
        case .heading(let level, let content):
            Text(inlineText(content))
                .font(headingFont(level))
                .foregroundStyle(Palette.textPrimary)
                .padding(.top, level <= 2 ? 6 : 2)
                .textSelection(.enabled)

        case .paragraph(let content):
            Text(inlineText(content))
                .font(RelayFont.body)
                .lineSpacing(5)
                .foregroundStyle(Palette.textPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

        case .list(let items):
            VStack(alignment: .leading, spacing: 7) {
                ForEach(items.indices, id: \.self) { index in
                    let item = items[index]
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        marker(item.marker)
                        Text(inlineText(item.text))
                            .font(RelayFont.body)
                            .lineSpacing(4)
                            .foregroundStyle(Palette.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(item.level) * 18)
                }
            }
            .textSelection(.enabled)

        case .quote(let content):
            HStack(alignment: .top, spacing: 12) {
                Capsule()
                    .fill(style.tint.opacity(0.55))
                    .frame(width: 3)
                Text(inlineText(content))
                    .font(.system(size: 15.5))
                    .italic()
                    .lineSpacing(4)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 2)

        case .code(let language, let code, let closed):
            let isBlockStreaming = isStreaming && isLast && !closed
            if MarkdownParser.isMermaidLanguage(language),
               !isBlockStreaming,
               !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                MermaidDiagramCard(code: code, tint: style.tint)
            } else {
                CodeBlockCard(language: language, code: code, isStreaming: isBlockStreaming)
            }

        case .table(let rows):
            if !rows.isEmpty {
                TableBlock(
                    rows: rows,
                    tint: style.tint,
                    tintKey: style.family.rawValue,
                    isStreaming: isStreaming
                )
            }

        case .rule:
            Rectangle()
                .fill(Palette.hairlineStrong)
                .frame(height: 0.6)
                .padding(.vertical, 6)
        }
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return RelayFont.display(23, weight: .bold)
        case 2: return RelayFont.display(20, weight: .semibold)
        case 3: return .system(size: 17, weight: .semibold)
        default: return .system(size: 15.5, weight: .semibold)
        }
    }

    @ViewBuilder
    private func marker(_ marker: MDListItem.Marker) -> some View {
        switch marker {
        case .bullet:
            Text("•")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(style.tint)
                .frame(minWidth: 12)
        case .number(let n):
            Text("\(n).")
                .font(.system(size: 15, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(style.tint)
                .frame(minWidth: 18, alignment: .trailing)
        case .task(let done):
            Image(systemName: done ? "checkmark.square.fill" : "square")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(done ? style.tint : Palette.textTertiary)
        }
    }
}

// MARK: - Table

struct TableBlock: View {
    let rows: [[String]]
    let tint: Color
    var tintKey: String = ""
    var isStreaming: Bool = false

    var body: some View {
        let columns = rows.map(\.count).max() ?? 0
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 10) {
                ForEach(rows.indices, id: \.self) { index in
                    let row = rows[index]
                    GridRow {
                        ForEach(0..<columns, id: \.self) { col in
                            Text(
                                MarkdownRenderCache.shared.inline(
                                    col < row.count ? row[col] : "",
                                    tint: tint,
                                    tintKey: tintKey,
                                    isStreaming: isStreaming
                                )
                            )
                                .font(.system(size: 14, weight: index == 0 ? .semibold : .regular))
                                .foregroundStyle(index == 0 ? Palette.textPrimary : Palette.textSecondary)
                                .fixedSize()
                        }
                    }
                    if index == 0 {
                        Rectangle()
                            .fill(Palette.hairlineStrong)
                            .frame(height: 0.6)
                            .gridCellUnsizedAxes(.horizontal)
                    }
                }
            }
            .padding(14)
        }
        .cardSurface(radius: 16)
    }
}

// MARK: - Code block card

struct CodeBlockCard: View {
    let language: String
    let code: String
    var isStreaming: Bool = false

    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language.isEmpty ? "code" : language.lowercased())
                    .font(RelayFont.mono(11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.72))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
                if isStreaming {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                }
                Spacer()
                Button(action: copy) {
                    HStack(spacing: 5) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .contentTransition(.symbolEffect(.replace))
                        Text(copied ? "已复制" : "复制")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(copied ? Color(hex: 0x5FD8A0) : Color.white.opacity(0.68))
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("复制代码")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Palette.codeHeader)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(MarkdownRenderCache.shared.highlightedCode(code, language: language, isStreaming: isStreaming))
                    .font(RelayFont.mono(13.5))
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .padding(14)
            }
        }
        .background(Palette.codeBackground)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Palette.codeBorder, lineWidth: 0.6)
        )
        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
        .environment(\.colorScheme, .dark)
    }

    private func copy() {
        UIPasteboard.general.string = code
        Haptics.success()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) { copied = true }
        Task {
            try? await Task.sleep(for: .milliseconds(1600))
            withAnimation(.easeOut(duration: 0.2)) { copied = false }
        }
    }
}

// MARK: - Syntax highlighting (linear, Swift Regex-based, dependency-free)

@MainActor
enum SyntaxHighlighter {
    private static let keywordRegex = #/\b(?:func|let|var|const|if|else|for|while|return|import|from|class|struct|enum|def|fn|pub|async|await|try|catch|throw|throws|new|true|false|nil|null|None|True|False|self|this|export|default|interface|type|public|private|protected|static|extends|implements|in|of|guard|switch|case|break|continue|do|package|use|mut|impl|match|lambda|yield|with|as|is|not|and|or|elif|except|finally|raise|pass|function|echo|then|fi|done|esac|select|where|go|defer|chan|map|protocol|extension|init|override|final|some|any)\b/#
    private static let numberRegex = #/\b(?:0x[0-9a-fA-F]+|\d+(?:\.\d+)?)\b/#
    private static let typeRegex = #/\b[A-Z][A-Za-z0-9_]+\b/#
    private static let stringRegex = #/"(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'|`(?:[^`\\]|\\.)*`/#
    private static let slashCommentRegex = #/(?://[^\n]*|/\*[\s\S]*?\*/)/#
    private static let hashCommentRegex = #/#[^\n]*/#
    private static let dashCommentRegex = #/--[^\n]*/#

    private static let hashLanguages: Set<String> = [
        "python", "py", "bash", "sh", "zsh", "shell", "console", "yaml", "yml", "ruby", "rb", "toml",
        "dockerfile", "docker", "r", "perl", "ini", "conf", "makefile", "make", "elixir", "ex",
    ]
    private static let dashLanguages: Set<String> = ["sql", "lua", "haskell", "hs"]

    static func highlight(_ code: String, language: String) -> AttributedString {
        var result = AttributedString(code)
        result.foregroundColor = Palette.codeText
        guard !code.isEmpty, code.count <= 16_000 else {
            return result
        }

        func mark<Output>(_ regex: Regex<Output>, _ color: Color) {
            for match in code.matches(of: regex) {
                guard let lower = AttributedString.Index(match.range.lowerBound, within: result),
                      let upper = AttributedString.Index(match.range.upperBound, within: result) else {
                    continue
                }
                result[lower..<upper].foregroundColor = color
            }
        }

        let lang = language.lowercased()
        mark(typeRegex, Color(hex: 0x8FCBFF))
        mark(keywordRegex, Color(hex: 0xB9A7FF))
        mark(numberRegex, Color(hex: 0xF5C38B))
        mark(stringRegex, Color(hex: 0x9FE0B8))
        if hashLanguages.contains(lang) {
            mark(hashCommentRegex, Color(hex: 0x6E7385))
        } else if dashLanguages.contains(lang) {
            mark(dashCommentRegex, Color(hex: 0x6E7385))
        } else {
            mark(slashCommentRegex, Color(hex: 0x6E7385))
        }

        return result
    }
}
