#!/usr/bin/env python3
import stat
import sys
from pathlib import Path

STRONG_ORIGINAL = """    if self.parent is Paragraph && self.indexInParent == 0 && self.parent?.parent is ListItem && parent?.indexInParent == 0 {
      newContainer[.foregroundColor] = MDColor(config.inlineStyle.boldTextColor)
    }
"""
STRONG_V1 = """    newContainer[.foregroundColor] = MDColor(config.inlineStyle.boldTextColor)
"""
STRONG_V2 = """    newContainer[.foregroundColor] = MDColor(config.inlineStyle.boldTextColor)
    newContainer[.backgroundColor] = MDColor(config.inlineStyle.boldTextColor).withAlphaComponent(0.20)
"""

EMPHASIS_FONT_BLOCK = """    if let currentTextFonts = attributeContainer[.typography] as? TextFonts {
      let currentFont = attributeContainer[.font] as? MDFont
      newContainer[.font] = currentFont.map { currentTextFonts.italicize(font: $0) } ?? currentTextFonts.italic
    } else {
      newContainer[.font] = config.paragraphStyle.textFonts.italic ?? config.paragraphStyle.textFonts.normal
    }
"""
EMPHASIS_PATCHED = EMPHASIS_FONT_BLOCK + """    newContainer[.foregroundColor] = MDColor(config.inlineStyle.boldTextColor)
"""

PARAGRAPH_SELECTABLE_OLD = """    isEditable = false
    isSelectable = true
    isScrollEnabled = false
"""
PARAGRAPH_SELECTABLE_NEW = """    isEditable = false
    isSelectable = false
    isScrollEnabled = false
"""

TABLE_CONVERTER_OLD = """    var bodyContainer = attributeContainer
    var headerContainer = attributeContainer
    bodyContainer[.font] = config.tableStyle.textFonts.normal
    bodyContainer[.typography] = config.tableStyle.textFonts
    headerContainer[.font] = config.tableStyle.textFonts.bold ?? config.tableStyle.textFonts.normal
    headerContainer[.typography] = config.tableStyle.textFonts
"""
TABLE_CONVERTER_NEW = """    var bodyContainer = attributeContainer
    var headerContainer = attributeContainer
    bodyContainer[.font] = config.tableStyle.textFonts.normal
    bodyContainer[.typography] = config.tableStyle.textFonts
    bodyContainer[.foregroundColor] = MDColor(config.tableStyle.regularTextColor)
    headerContainer[.font] = config.tableStyle.textFonts.bold ?? config.tableStyle.textFonts.normal
    headerContainer[.typography] = config.tableStyle.textFonts
    headerContainer[.foregroundColor] = MDColor(config.tableStyle.headerTextColor)
"""

TABLE_LAYOUT_OLD = """struct TableLayout: Layout {
  struct CacheData {
    let columnWidths: [CGFloat]
    let rowHeights: [CGFloat]
  }

  let columnCount: Int
  let columnMaxWidths: [CGFloat]

  private let defaultRowHeight: CGFloat = 44

  func makeCache(subviews: Subviews) -> CacheData {
    guard columnCount > 0 else { return CacheData(columnWidths: [], rowHeights: []) }
    let rowCount = subviews.count / columnCount

    var columnWidths = Array(repeating: CGFloat(0), count: columnCount)
    for row in 0..<rowCount {
      for col in 0..<columnCount {
        let index = row * columnCount + col
        let size = subviews[index].sizeThatFits(.unspecified)
        columnWidths[col] = min(max(columnWidths[col], size.width), columnMaxWidths[col])
      }
    }

    var rowHeights = Array(repeating: CGFloat(0), count: rowCount)
    for row in 0..<rowCount {
      var rowHeight: CGFloat = 0
      for col in 0..<columnCount {
        let index = row * columnCount + col
        let height = subviews[index].sizeThatFits(.init(width: columnWidths[col], height: nil)).height
        let cellHeight = height.isFinite ? height : defaultRowHeight
        rowHeight = max(rowHeight, cellHeight)
      }
      rowHeights[row] = rowHeight
    }

    return CacheData(columnWidths: columnWidths, rowHeights: rowHeights)
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGSize {
    let totalWidth = cache.columnWidths.reduce(0, +)
    let totalHeight = cache.rowHeights.reduce(0, +)
    return CGSize(width: totalWidth, height: totalHeight)
  }
"""

TABLE_LAYOUT_V1 = """struct TableLayout: Layout {
  struct CacheData {
    let columnWidths: [CGFloat]
    let rowHeights: [CGFloat]
  }

  let columnCount: Int
  let availableWidth: CGFloat

  private let defaultRowHeight: CGFloat = 44
  private let minColumnWidth: CGFloat = 96

  func makeCache(subviews: Subviews) -> CacheData {
    buildCache(subviews: subviews, width: availableWidth)
  }

  func updateCache(_ cache: inout CacheData, subviews: Subviews) {
    cache = buildCache(subviews: subviews, width: availableWidth)
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGSize {
    let width = availableWidth > 0 ? availableWidth : (proposal.width ?? 0)
    cache = buildCache(subviews: subviews, width: width)
    let totalWidth = cache.columnWidths.reduce(0, +)
    let totalHeight = cache.rowHeights.reduce(0, +)
    return CGSize(width: totalWidth, height: totalHeight)
  }

  private func buildCache(subviews: Subviews, width: CGFloat) -> CacheData {
    guard columnCount > 0, subviews.count >= columnCount else {
      return CacheData(columnWidths: [], rowHeights: [])
    }
    let rowCount = subviews.count / columnCount
    var intrinsic = Array(repeating: CGFloat(0), count: columnCount)
    for row in 0..<rowCount {
      for col in 0..<columnCount {
        let size = subviews[row * columnCount + col].sizeThatFits(.unspecified)
        intrinsic[col] = max(intrinsic[col], size.width.isFinite ? size.width : minColumnWidth)
      }
    }

    let targetWidth = max(width, minColumnWidth * CGFloat(columnCount))
    let totalIntrinsic = intrinsic.reduce(0, +)
    var columnWidths = intrinsic
    if targetWidth > 0 {
      if totalIntrinsic <= targetWidth {
        let extra = targetWidth - totalIntrinsic
        if totalIntrinsic > 0 {
          for col in 0..<columnCount {
            columnWidths[col] += extra * (intrinsic[col] / totalIntrinsic)
          }
        } else {
          for col in 0..<columnCount {
            columnWidths[col] = targetWidth / CGFloat(columnCount)
          }
        }
      } else {
        let order = (0..<columnCount).sorted { intrinsic[$0] < intrinsic[$1] }
        var remaining = targetWidth
        var left = columnCount
        for col in order {
          let fair = remaining / CGFloat(max(left, 1))
          let widthForColumn = max(minColumnWidth, min(intrinsic[col], max(fair, minColumnWidth)))
          columnWidths[col] = widthForColumn
          remaining -= widthForColumn
          left -= 1
        }
        let diff = targetWidth - columnWidths.reduce(0, +)
        if abs(diff) > 0.5, let last = order.last {
          columnWidths[last] = max(minColumnWidth, columnWidths[last] + diff)
        }
      }
    }

    var rowHeights = Array(repeating: CGFloat(0), count: rowCount)
    for row in 0..<rowCount {
      var rowHeight: CGFloat = 0
      for col in 0..<columnCount {
        let index = row * columnCount + col
        let height = subviews[index].sizeThatFits(.init(width: columnWidths[col], height: nil)).height
        let cellHeight = height.isFinite ? height : defaultRowHeight
        rowHeight = max(rowHeight, cellHeight)
      }
      rowHeights[row] = rowHeight
    }
    return CacheData(columnWidths: columnWidths, rowHeights: rowHeights)
  }
"""


TABLE_LAYOUT_V2 = """struct TableLayout: Layout {
  struct CacheData {
    let columnWidths: [CGFloat]
    let rowHeights: [CGFloat]
  }

  let columnCount: Int
  let availableWidth: CGFloat

  private let defaultRowHeight: CGFloat = 44
  private let minColumnWidth: CGFloat = 96
  private let maxColumnWidth: CGFloat = 300

  func makeCache(subviews: Subviews) -> CacheData {
    buildCache(subviews: subviews, width: availableWidth)
  }

  func updateCache(_ cache: inout CacheData, subviews: Subviews) {
    cache = buildCache(subviews: subviews, width: availableWidth)
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGSize {
    let width = availableWidth > 0 ? availableWidth : (proposal.width ?? 0)
    cache = buildCache(subviews: subviews, width: width)
    let totalWidth = cache.columnWidths.reduce(0, +)
    let totalHeight = cache.rowHeights.reduce(0, +)
    return CGSize(width: totalWidth, height: totalHeight)
  }

  private func buildCache(subviews: Subviews, width: CGFloat) -> CacheData {
    guard columnCount > 0, subviews.count >= columnCount else {
      return CacheData(columnWidths: [], rowHeights: [])
    }
    let rowCount = subviews.count / columnCount
    var intrinsic = Array(repeating: CGFloat(0), count: columnCount)
    for row in 0..<rowCount {
      for col in 0..<columnCount {
        let size = subviews[row * columnCount + col].sizeThatFits(.unspecified)
        intrinsic[col] = max(intrinsic[col], size.width.isFinite ? size.width : minColumnWidth)
      }
    }

    let viewport = max(width, 0)
    let columnWidths: [CGFloat]
    if columnCount <= 2 {
      columnWidths = fitLinearly(intrinsic: intrinsic, targetWidth: max(viewport, minColumnWidth * CGFloat(columnCount)))
    } else {
      let desired = intrinsic.map { min(max($0, minColumnWidth), maxColumnWidth) }
      let totalDesired = desired.reduce(0, +)
      if viewport <= 0 {
        columnWidths = desired
      } else if totalDesired <= viewport {
        columnWidths = fitLinearly(intrinsic: intrinsic, targetWidth: viewport)
      } else if totalDesired <= viewport * 1.15 {
        let ratio = viewport / totalDesired
        columnWidths = desired.map { $0 * ratio }
      } else {
        columnWidths = desired
      }
    }

    var rowHeights = Array(repeating: CGFloat(0), count: rowCount)
    for row in 0..<rowCount {
      var rowHeight: CGFloat = 0
      for col in 0..<columnCount {
        let index = row * columnCount + col
        let height = subviews[index].sizeThatFits(.init(width: columnWidths[col], height: nil)).height
        let cellHeight = height.isFinite ? height : defaultRowHeight
        rowHeight = max(rowHeight, cellHeight)
      }
      rowHeights[row] = rowHeight
    }
    return CacheData(columnWidths: columnWidths, rowHeights: rowHeights)
  }

  private func fitLinearly(intrinsic: [CGFloat], targetWidth: CGFloat) -> [CGFloat] {
    let count = intrinsic.count
    guard count > 0 else { return [] }
    let target = max(targetWidth, minColumnWidth * CGFloat(count))
    let total = intrinsic.reduce(0, +)
    if total <= target {
      let extra = target - total
      if total > 0 {
        return intrinsic.map { $0 + extra * ($0 / total) }
      }
      return Array(repeating: target / CGFloat(count), count: count)
    }
    var widths = Array(repeating: CGFloat(0), count: count)
    var remainingIndices = Array(0..<count)
    var remaining = target
    while !remainingIndices.isEmpty {
      let totalRemainingIntrinsic = remainingIndices.reduce(CGFloat(0)) { $0 + intrinsic[$1] }
      for idx in remainingIndices {
        let share = totalRemainingIntrinsic > 0
          ? remaining * (intrinsic[idx] / totalRemainingIntrinsic)
          : remaining / CGFloat(remainingIndices.count)
        widths[idx] = max(share, minColumnWidth)
      }
      let used = widths.reduce(0, +)
      if used <= target + 0.5 {
        break
      }
      let nextIndices = remainingIndices.filter { widths[$0] > minColumnWidth + 0.5 }
      if nextIndices.count == remainingIndices.count {
        widths = widths.map { $0 * target / max(used, 1) }
        break
      }
      let fixed = remainingIndices.filter { !nextIndices.contains($0) }
      for idx in fixed {
        widths[idx] = minColumnWidth
      }
      remaining = max(0, target - CGFloat(fixed.count) * minColumnWidth)
      remainingIndices = nextIndices
    }
    let sum = widths.reduce(0, +)
    if sum > 0, abs(sum - target) > 0.5, let last = widths.indices.last {
      widths[last] = max(0, widths[last] + (target - sum))
    }
    return widths
  }
"""


def patch_file(root: Path, rel: str, marker: str, candidates: list[tuple[str, str]], replace_all: bool = False) -> None:
    target = root / rel
    if not target.is_file():
        raise RuntimeError(f"target not found: {target}")
    text = target.read_text(encoding="utf-8")
    if marker in text:
        print(f"patch: already applied: {rel}")
        return
    for old, new in candidates:
        if old in text:
            target.chmod(target.stat().st_mode | stat.S_IWUSR)
            updated = text.replace(old, new) if replace_all else text.replace(old, new, 1)
            target.write_text(updated, encoding="utf-8")
            print(f"patch: applied: {rel}")
            return
    raise RuntimeError(f"expected source block not found in {rel}; upstream source changed")


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: patch_swiftstreamingmarkdown.py <SwiftStreamingMarkdown checkout dir>", file=sys.stderr)
        return 2
    root = Path(sys.argv[1])
    try:
        patch_file(
            root,
            "Sources/MarkdownText/Inline/Markdown+InlineConvertible.swift",
            STRONG_V2,
            [(STRONG_V1, STRONG_V2), (STRONG_ORIGINAL, STRONG_V2)],
        )
        patch_file(
            root,
            "Sources/MarkdownText/Inline/Markdown+InlineConvertible.swift",
            EMPHASIS_PATCHED,
            [(EMPHASIS_FONT_BLOCK, EMPHASIS_PATCHED)],
        )
        patch_file(
            root,
            "Sources/MarkdownText/UI/Paragraph/UIKit/ParagraphUIView.swift",
            PARAGRAPH_SELECTABLE_NEW,
            [(PARAGRAPH_SELECTABLE_OLD, PARAGRAPH_SELECTABLE_NEW)],
        )
        patch_file(
            root,
            "Sources/MarkdownText/Block/Table+.swift",
            TABLE_CONVERTER_NEW,
            [(TABLE_CONVERTER_OLD, TABLE_CONVERTER_NEW)],
        )
        table_view = "Sources/MarkdownText/UI/TableView.swift"
        patch_file(
            root,
            table_view,
            "      Text(headings[colIdx])\n        .lineLimit(nil)",
            [(
                "      Text(headings[colIdx])\n        .foregroundStyle(config.tableStyle.headerTextColor)\n        .lineLimit(nil)",
                "      Text(headings[colIdx])\n        .lineLimit(nil)",
            )],
        )
        patch_file(
            root,
            table_view,
            "        Text(attributedString)\n          .lineLimit(nil)",
            [(
                "        Text(attributedString)\n          .foregroundStyle(config.tableStyle.regularTextColor)\n          .lineLimit(nil)",
                "        Text(attributedString)\n          .lineLimit(nil)",
            )],
        )
        patch_file(
            root,
            table_view,
            "try? AttributedString($0, including: \\.uiKit)",
            [(
                "    self.headings = headings.map { AttributedString($0) }",
                "    self.headings = headings.map { (try? AttributedString($0, including: \\.uiKit)) ?? AttributedString() }",
            )],
        )
        patch_file(
            root,
            table_view,
            "try? AttributedString(content, including: \\.uiKit)",
            [(
                "          return .text(string: AttributedString(content))",
                "          return .text(string: (try? AttributedString(content, including: \\.uiKit)) ?? AttributedString())",
            )],
        )
        patch_file(
            root,
            table_view,
            "        .accessibilityValue(String.itemPositionInTable(rowIndex: 1, totalRow: numOfRows + 1, columnIndex: colIdx + 1, totalColumn: headings.count))\n    }",
            [(
                "        .accessibilityValue(String.itemPositionInTable(rowIndex: 1, totalRow: numOfRows + 1, columnIndex: colIdx + 1, totalColumn: headings.count))\n      Spacer()\n    }",
                "        .accessibilityValue(String.itemPositionInTable(rowIndex: 1, totalRow: numOfRows + 1, columnIndex: colIdx + 1, totalColumn: headings.count))\n    }",
            )],
        )
        patch_file(
            root,
            table_view,
            "          .accessibilityValue(String.itemPositionInTable(rowIndex: rowIdx + 2, totalRow: numOfRows + 1, columnIndex: colIdx + 1, totalColumn: headings.count))\n      }\n      .frame(maxHeight: .infinity)",
            [(
                "          .accessibilityValue(String.itemPositionInTable(rowIndex: rowIdx + 2, totalRow: numOfRows + 1, columnIndex: colIdx + 1, totalColumn: headings.count))\n        Spacer()\n      }\n      .frame(maxHeight: .infinity)",
                "          .accessibilityValue(String.itemPositionInTable(rowIndex: rowIdx + 2, totalRow: numOfRows + 1, columnIndex: colIdx + 1, totalColumn: headings.count))\n      }\n      .frame(maxHeight: .infinity)",
            )],
            replace_all=True,
        )
        patch_file(
            root,
            table_view,
            "TableLayout(columnCount: headings.count, availableWidth: scrollWidth)",
            [(
                "      TableLayout(columnCount: headings.count, columnMaxWidths: self.actualColumnMaxWidths()) {",
                "      TableLayout(columnCount: headings.count, availableWidth: scrollWidth) {",
            )],
        )
        patch_file(
            root,
            table_view,
            "        .cornerRadius(12)\n    }",
            [(
                "        .cornerRadius(12)\n        .onWidthChange { newWidth in\n          scrollWidth = newWidth\n        }\n    }",
                "        .cornerRadius(12)\n    }",
            )],
        )
        patch_file(
            root,
            table_view,
            "private let maxColumnWidth: CGFloat = 300",
            [(TABLE_LAYOUT_V1, TABLE_LAYOUT_V2), (TABLE_LAYOUT_OLD, TABLE_LAYOUT_V2)],
        )
    except RuntimeError as error:
        print(f"patch: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
