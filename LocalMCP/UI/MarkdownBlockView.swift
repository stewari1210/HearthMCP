import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Block-level Markdown renderer (headings, fenced code blocks, lists, blockquotes, paragraphs)
/// so assistant responses preserve full structure instead of flattening into a single `Text`.
struct MarkdownBlockView: View {
    enum Block: Identifiable, Equatable {
        case heading(id: Int, level: Int, text: String)
        case codeBlock(id: Int, language: String, code: String)
        case listItem(id: Int, marker: String, text: String)
        case blockquote(id: Int, text: String)
        case paragraph(id: Int, text: String)

        var id: Int {
            switch self {
            case .heading(let id, _, _),
                 .codeBlock(let id, _, _),
                 .listItem(let id, _, _),
                 .blockquote(let id, _),
                 .paragraph(let id, _):
                return id
            }
        }
    }

    let markdown: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Self.parseBlocks(markdown)) { block in
                switch block {
                case .heading(_, let level, let text):
                    inlineText(text)
                        .font(headingFont(level))
                        .fontWeight(.semibold)
                        .padding(.top, level == 1 ? 4 : 2)

                case .codeBlock(_, let language, let code):
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(language.isEmpty ? "code" : language)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                #if canImport(UIKit)
                                UIPasteboard.general.string = code
                                #endif
                            } label: {
                                Label("Copy", systemImage: "doc.on.doc")
                                    .font(.caption2)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(code)
                                .font(.system(.footnote, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                    .padding(10)
                    .background(Color(.tertiarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                case .listItem(_, let marker, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(marker == "·" ? "•" : marker)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                            .frame(minWidth: 14, alignment: .trailing)
                        inlineText(text)
                            .font(.body)
                            .lineSpacing(4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, 2)
                    .padding(.vertical, 1)

                case .blockquote(_, let text):
                    HStack(alignment: .top, spacing: 8) {
                        Rectangle()
                            .fill(Color.accentColor.opacity(0.6))
                            .frame(width: 3)
                        inlineText(text)
                            .font(.body)
                            .lineSpacing(4)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)

                case .paragraph(_, let text):
                    inlineText(text)
                        .font(.body)
                        .lineSpacing(4)
                }
            }
        }
        .textSelection(.enabled)
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .title3
        case 2: return .headline
        default: return .subheadline
        }
    }

    private func inlineText(_ raw: String) -> Text {
        let sanitized = LaTeXTextSanitizer.clean(raw)
        if let attr = try? AttributedString(
            markdown: sanitized,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attr)
        }
        return Text(sanitized)
    }

    static func parseBlocks(_ input: String) -> [Block] {
        let lines = input.components(separatedBy: .newlines)
        var blocks: [Block] = []
        var nextID = 0
        var idx = 0
        var paragraphBuffer: [String] = []

        func flushParagraph() {
            let joined = paragraphBuffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            paragraphBuffer.removeAll()
            guard !joined.isEmpty else { return }
            blocks.append(.paragraph(id: nextID, text: joined))
            nextID += 1
        }

        while idx < lines.count {
            let line = lines[idx]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Fenced code block
            if trimmed.hasPrefix("```") {
                flushParagraph()
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                idx += 1
                while idx < lines.count {
                    let inner = lines[idx]
                    if inner.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        idx += 1
                        break
                    }
                    codeLines.append(inner)
                    idx += 1
                }
                blocks.append(.codeBlock(id: nextID, language: lang, code: codeLines.joined(separator: "\n")))
                nextID += 1
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                idx += 1
                continue
            }

            // Headings
            if trimmed.hasPrefix("### ") {
                flushParagraph()
                blocks.append(.heading(id: nextID, level: 3, text: String(trimmed.dropFirst(4))))
                nextID += 1
                idx += 1
                continue
            } else if trimmed.hasPrefix("## ") {
                flushParagraph()
                blocks.append(.heading(id: nextID, level: 2, text: String(trimmed.dropFirst(3))))
                nextID += 1
                idx += 1
                continue
            } else if trimmed.hasPrefix("# ") {
                flushParagraph()
                blocks.append(.heading(id: nextID, level: 1, text: String(trimmed.dropFirst(2))))
                nextID += 1
                idx += 1
                continue
            }

            // Blockquote
            if trimmed.hasPrefix("> ") {
                flushParagraph()
                blocks.append(.blockquote(id: nextID, text: String(trimmed.dropFirst(2))))
                nextID += 1
                idx += 1
                continue
            }

            // Unordered list item
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("· ") {
                flushParagraph()
                blocks.append(.listItem(id: nextID, marker: "•", text: String(trimmed.dropFirst(2))))
                nextID += 1
                idx += 1
                continue
            }

            // Ordered list item (e.g. "1. ")
            if let dotRange = trimmed.range(of: ". "),
               trimmed[..<dotRange.lowerBound].allSatisfy(\.isNumber),
               !trimmed[..<dotRange.lowerBound].isEmpty {
                flushParagraph()
                let num = String(trimmed[..<dotRange.lowerBound]) + "."
                let rest = String(trimmed[dotRange.upperBound...])
                blocks.append(.listItem(id: nextID, marker: num, text: rest))
                nextID += 1
                idx += 1
                continue
            }

            paragraphBuffer.append(line)
            idx += 1
        }

        flushParagraph()
        return blocks
    }
}
