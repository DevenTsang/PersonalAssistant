import SwiftUI
import SwiftStreamingMarkdown
import MermaidRender

enum RichSegment {
    case prose(String)
    case mermaid(String)
    case infographic(String, Bool)
}

enum RichMessageParser {
    private enum FenceKind {
        case prose
        case mermaid
        case infographic
        case voice
    }

    static func parse(_ text: String) -> [RichSegment] {
        guard !text.isEmpty else { return [] }
        var segments: [RichSegment] = []
        var prose: [String] = []
        var mermaid: [String] = []
        var infographic: [String] = []
        var voiceLines: [String] = []
        var inFence = false
        var fenceKind: FenceKind = .prose
        var atStart = true
        var voiceClosed = false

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

        func flushInfographic(complete: Bool) {
            let source = infographic.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !source.isEmpty {
                segments.append(.infographic(source, complete))
            }
            infographic.removeAll(keepingCapacity: true)
        }

        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !inFence {
                if atStart && trimmed.isEmpty {
                    continue
                }
                if trimmed.hasPrefix("```") {
                    let language = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased()
                    if atStart && language == "voice" {
                        inFence = true
                        fenceKind = .voice
                        voiceLines.removeAll(keepingCapacity: true)
                        continue
                    }
                    atStart = false
                    if language.hasPrefix("infographic") {
                        flushProse()
                        inFence = true
                        fenceKind = .infographic
                        infographic.removeAll(keepingCapacity: true)
                    } else if language.hasPrefix("mermaid") {
                        flushProse()
                        inFence = true
                        fenceKind = .mermaid
                        mermaid.removeAll(keepingCapacity: true)
                    } else {
                        inFence = true
                        fenceKind = .prose
                        prose.append(line)
                    }
                } else {
                    atStart = false
                    prose.append(line)
                }
            } else if trimmed.hasPrefix("```") {
                switch fenceKind {
                case .prose:
                    prose.append(line)
                case .mermaid:
                    flushMermaid()
                case .infographic:
                    flushInfographic(complete: true)
                case .voice:
                    voiceClosed = true
                    atStart = false
                }
                inFence = false
                fenceKind = .prose
            } else {
                switch fenceKind {
                case .prose:
                    prose.append(line)
                case .mermaid:
                    mermaid.append(line)
                case .infographic:
                    infographic.append(line)
                case .voice:
                    voiceLines.append(line)
                }
            }
        }

        if inFence {
            switch fenceKind {
            case .mermaid:
                flushMermaid()
            case .infographic:
                flushInfographic(complete: false)
            case .prose, .voice:
                break
            }
        }
        flushProse()
        if segments.isEmpty, voiceClosed {
            let voiceText = voiceLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !voiceText.isEmpty {
                segments.append(.prose(voiceText))
            }
        }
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
                case .infographic(let source, let complete):
                    InfographicSegmentView(dsl: source, isComplete: complete)
                }
            }
        }
    }
}
