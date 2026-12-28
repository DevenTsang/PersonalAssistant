import SwiftUI
import SwiftStreamingMarkdown
import MermaidRender

enum RichSegment {
    case prose(String)
    case mermaid(String)
}

enum RichMessageParser {
    static func parse(_ text: String) -> [RichSegment] {
        guard !text.isEmpty else { return [] }
        var segments: [RichSegment] = []
        var prose: [String] = []
        var mermaid: [String] = []
        var inFence = false
        var inMermaid = false

        func flushProse() {
            let source = prose.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !source.isEmpty {
                segments.append(.prose(source))
            }
            prose.removeAll(keepingCapacity: true)
        }

        func flushMermaid() {
            let source = mermaid.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !source.isEmpty {
                segments.append(.mermaid(source))
            }
            mermaid.removeAll(keepingCapacity: true)
        }

        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !inFence {
                if trimmed.hasPrefix("```") {
                    let language = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased()
                    if language.hasPrefix("mermaid") {
                        flushProse()
                        inFence = true
                        inMermaid = true
                    } else {
                        inFence = true
                        inMermaid = false
                        prose.append(line)
                    }
                } else {
                    prose.append(line)
                }
            } else if trimmed.hasPrefix("```") {
                if inMermaid {
                    flushMermaid()
                } else {
                    prose.append(line)
                }
                inFence = false
                inMermaid = false
            } else if inMermaid {
                mermaid.append(line)
            } else {
                prose.append(line)
            }
        }

        if inMermaid {
            flushMermaid()
        }
        flushProse()
        return segments
    }
}

struct RichMessageView: View {
    let text: String

    private var segments: [RichSegment] {
        RichMessageParser.parse(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                switch segment {
                case .prose(let source):
                    MarkdownView(text: source, config: .default, listener: nil)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .mermaid(let source):
                    MermaidView(source, spacing: .compact)
                        .frame(maxWidth: .infinity)
                        .padding(8)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color.white.opacity(0.04))
                        )
                }
            }
        }
    }
}
