import SwiftUI
import UIKit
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

enum RichMarkdownTheme {
    static let config: MarkdownRenderConfig = {
        let base = MarkdownRenderConfig.default
        let paragraph = MarkdownRenderConfig.MarkdownTextStyle(
            textFonts: base.paragraphStyle.textFonts,
            textColor: MateTheme.textBody
        )
        let orderedList = MarkdownRenderConfig.MarkdownTextStyle(
            textFonts: base.orderedListStyle.textFonts,
            textColor: MateTheme.textList
        )
        let quote = MarkdownRenderConfig.MarkdownTextStyle(
            textFonts: base.blockQuoteStyle.textFonts,
            textColor: MateTheme.textSecondary
        )
        let heading = MarkdownRenderConfig.MarkdownHeadingTextStyle(
            h1Font: base.headingStyle.h1Font,
            h2Font: base.headingStyle.h2Font,
            h3Font: base.headingStyle.h3Font,
            h4Font: base.headingStyle.h4Font,
            h5Font: base.headingStyle.h5Font,
            h6Font: base.headingStyle.h6Font,
            textColor: MateTheme.textHeading
        )
        let table = MarkdownRenderConfig.MarkdownTableTextStyle(
            textFonts: base.tableStyle.textFonts,
            headerTextColor: MateTheme.textHeading,
            regularTextColor: MateTheme.textBody,
            headerBackgroundColor: MateTheme.tableHeaderFill,
            borderColor: MateTheme.tableBorder,
            actionButtonColor: MateTheme.linkText
        )
        let inline = MarkdownRenderConfig.MarkdownInlineTextStyle(
            boldTextColor: MateTheme.textEmphasis,
            linkTextFont: base.inlineStyle.linkTextFont,
            linkTextColor: MateTheme.linkText,
            linkUnderlineStyle: .single,
            codeTextFont: base.inlineStyle.codeTextFont,
            codeTextColor: MateTheme.inlineCodeText,
            codeBackgroundColor: MateTheme.inlineCodeBackground,
            codeUnderlineColor: .clear
        )
        return base
            .withShouldAnimateText(value: false)
            .withParagraphStyle(value: paragraph)
            .withHeadingStyle(value: heading)
            .withOrderedListStyle(value: orderedList)
            .withBlockQuoteStyle(value: quote)
            .withTableStyle(value: table)
            .withInlineStyle(value: inline)
            .withThematicBreakColor(value: MateTheme.ruleColor)
    }()
}

struct RichMessageView: View {
    @EnvironmentObject var app: AppCoordinator
    let text: String
    var onReplay: (() -> Void)? = nil
    @State private var lastRichLog = ""

    private var segments: [RichSegment] {
        RichMessageParser.parse(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                switch segment {
                case .prose(let source):
                    proseView(source)
                case .mermaid(let source):
                    MermaidSegmentView(source: source)
                case .infographic(let source, let complete):
                    InfographicSegmentView(dsl: source, isComplete: complete)
                }
            }
        }
        .task(id: text) {
            logSegmentDiagnostics()
        }
    }

    private func logSegmentDiagnostics() {
        let segs = segments
        var hasDiagram = false
        let sig = segs.map { seg -> String in
            switch seg {
            case .prose(let s): return "prose(\(s.count))"
            case .mermaid(let s): hasDiagram = true; return "mermaid(\(s.count))"
            case .infographic(let s, _): hasDiagram = true; return "infographic(\(s.count))"
            }
        }.joined(separator: ",")
        guard sig != lastRichLog, lastRichLog.isEmpty || hasDiagram else { return }
        lastRichLog = sig
        app.log.log("RICH: len=\(text.count) segments=[\(sig)]")
    }

    @ViewBuilder
    private func proseView(_ source: String) -> some View {
        let markdown = MarkdownView(text: source, config: RichMarkdownTheme.config, listener: nil)
            .frame(maxWidth: .infinity, alignment: .leading)
        if let onReplay {
            markdown
                .contentShape(Rectangle())
                .simultaneousGesture(
                    TapGesture().onEnded {
                        onReplay()
                    }
                )
        } else {
            markdown
        }
    }
}
