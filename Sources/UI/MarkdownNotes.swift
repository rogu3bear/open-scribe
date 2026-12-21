import SwiftUI

// Render common note blocks while retaining Markdown as the stored and copied format.
struct MarkdownNotes: View {
    let source: String

    private enum Block {
        case heading(Int, String)
        case paragraph(String)
        case item(Int, String, String)
        case quote(String)
        case code(String)
        case rule
    }

    private var blocks: [Block] {
        var result = [Block]()
        var paragraph = [String]()
        var code = [String]()
        var fenced = false
        func flush() {
            if !paragraph.isEmpty {
                result.append(.paragraph(paragraph.joined(separator: " ")))
                paragraph.removeAll()
            }
        }
        for raw in source.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                flush()
                if fenced { result.append(.code(code.joined(separator: "\n"))); code.removeAll() }
                fenced.toggle()
                continue
            }
            if fenced { code.append(raw); continue }
            if line.isEmpty { flush(); continue }
            if let range = line.range(of: #"^#{1,6} +"#, options: .regularExpression) {
                flush()
                result.append(.heading(line[range].filter { $0 == "#" }.count, String(line[range.upperBound...])))
            } else if ["---", "***", "___"].contains(line) {
                flush()
                result.append(.rule)
            } else if line.hasPrefix("> ") {
                flush()
                result.append(.quote(String(line.dropFirst(2))))
            } else if let range = line.range(of: #"^(?:[-*+] |[0-9]+[.] )"#, options: .regularExpression) {
                flush()
                let marker = String(line[range])
                result.append(.item(max(0, raw.prefix { $0 == " " }.count / 2),
                                    marker.first?.isNumber == true ? marker.trimmingCharacters(in: .whitespaces) : "•",
                                    String(line[range.upperBound...])))
            } else { paragraph.append(line) }
        }
        flush()
        if fenced { result.append(.code(code.joined(separator: "\n"))) }
        return result
    }

    private func inline(_ value: String) -> Text {
        if let styled = try? AttributedString(markdown: value,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return Text(styled)
        }
        return Text(value)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let level, let value):
                    inline(value).font(.system(size: level == 1 ? 22 : level == 2 ? 19 : 16,
                                               weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                case .paragraph(let value): inline(value).readingText()
                case .item(let depth, let marker, let value):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(marker).frame(minWidth: 16, alignment: .trailing)
                        inline(value).readingText()
                    }.padding(.leading, CGFloat(min(depth, 3) * 18))
                case .quote(let value):
                    inline(value).readingText().padding(.leading, 12)
                        .overlay(alignment: .leading) { Rectangle().fill(.secondary).frame(width: 2) }
                case .code(let value):
                    Text(value).font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled).padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
                case .rule: Divider()
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: 550, alignment: .leading)
    }
}
