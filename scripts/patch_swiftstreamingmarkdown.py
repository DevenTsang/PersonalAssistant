#!/usr/bin/env python3
import stat
import sys
from pathlib import Path

STRONG_ORIGINAL = """    if self.parent is Paragraph && self.indexInParent == 0 && self.parent?.parent is ListItem && parent?.indexInParent == 0 {
      newContainer[.foregroundColor] = MDColor(config.inlineStyle.boldTextColor)
    }
"""
# Output of the old buggy script: STRONG_V1 (4-space indent) matched as a substring of the
# 6-space-indented line inside the if-block, leaving the condition in place.
STRONG_BROKEN = """    if self.parent is Paragraph && self.indexInParent == 0 && self.parent?.parent is ListItem && parent?.indexInParent == 0 {
      newContainer[.foregroundColor] = MDColor(config.inlineStyle.boldTextColor)
    newContainer[.backgroundColor] = MDColor(config.inlineStyle.boldTextColor).withAlphaComponent(0.20)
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


TABLE_LAYOUT_V3 = """struct TableLayout: Layout {
  struct CacheData {
    let columnWidths: [CGFloat]
    let rowHeights: [CGFloat]
  }

  let columnCount: Int
  let availableWidth: CGFloat

  private let defaultRowHeight: CGFloat = 44
  private let minColumnFloor: CGFloat = 48
  private let maxColumnFloor: CGFloat = 80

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
        intrinsic[col] = max(intrinsic[col], size.width.isFinite ? size.width : minColumnFloor)
      }
    }

    let viewport = max(width, 0)
    let columnWidths = viewport > 0
      ? fitProportional(intrinsic: intrinsic, targetWidth: viewport)
      : intrinsic.map { $0 > 0 ? $0 : minColumnFloor }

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

  private func fitProportional(intrinsic: [CGFloat], targetWidth: CGFloat) -> [CGFloat] {
    let count = intrinsic.count
    guard count > 0 else { return [] }
    let target = max(targetWidth, 1)
    let weights = intrinsic.map { max($0, 1) }
    let weightSum = weights.reduce(0, +)
    let floors = weights.map { min(max($0, minColumnFloor), maxColumnFloor) }
    let floorSum = floors.reduce(0, +)
    if floorSum > target {
      let ratio = target / floorSum
      return floors.map { $0 * ratio }
    }
    var widths = weights.map { target * ($0 / weightSum) }
    var deficit: CGFloat = 0
    for idx in 0..<count where widths[idx] < floors[idx] {
      deficit += floors[idx] - widths[idx]
      widths[idx] = floors[idx]
    }
    if deficit > 0 {
      let surpluses = (0..<count).map { max(widths[$0] - floors[$0], 0) }
      let totalSurplus = surpluses.reduce(0, +)
      if totalSurplus > 0 {
        let take = min(deficit, totalSurplus)
        for idx in 0..<count {
          widths[idx] -= take * (surpluses[idx] / totalSurplus)
        }
      }
    }
    let sum = widths.reduce(0, +)
    let diff = target - sum
    if abs(diff) > 0.5 {
      if diff > 0 {
        let eligible = (0..<count).filter { widths[$0] > 0 }
        let eligibleWeight = eligible.reduce(CGFloat(0)) { $0 + weights[$1] }
        if eligibleWeight > 0 {
          for idx in eligible {
            widths[idx] += diff * (weights[idx] / eligibleWeight)
          }
        }
      } else {
        let reducible = (0..<count).filter { widths[$0] > floors[$0] + 0.5 }
        let slack = reducible.reduce(CGFloat(0)) { $0 + (widths[$1] - floors[$1]) }
        if slack > 0 {
          for idx in reducible {
            widths[idx] += diff * ((widths[idx] - floors[idx]) / slack)
          }
        }
      }
    }
    let finalSum = widths.reduce(0, +)
    if finalSum > 0, abs(finalSum - target) > 0.5, let last = widths.indices.last {
      widths[last] = max(1, widths[last] + (target - finalSum))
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
            target.write_text(updated, encoding="utf-8", newline="\n")
            print(f"patch: applied: {rel}")
            return
    raise RuntimeError(f"expected source block not found in {rel}; upstream source changed")


def patch_strong(root: Path) -> None:
    rel = "Sources/MarkdownText/Inline/Markdown+InlineConvertible.swift"
    target = root / rel
    if not target.is_file():
        raise RuntimeError(f"target not found: {target}")
    text = target.read_text(encoding="utf-8")
    updated = text
    if STRONG_BROKEN in text:
        updated = text.replace(STRONG_BROKEN, STRONG_V2, 1)
        print(f"patch: fixed broken: {rel}")
    elif STRONG_ORIGINAL in text:
        updated = text.replace(STRONG_ORIGINAL, STRONG_V2, 1)
        print(f"patch: applied: {rel}")
    elif STRONG_V2 in text:
        print(f"patch: already applied: {rel}")
    elif STRONG_V1 in text:
        updated = text.replace(STRONG_V1, STRONG_V2, 1)
        print(f"patch: applied: {rel}")
    else:
        raise RuntimeError(f"expected Strong block not found in {rel}; upstream source changed")
    if updated != text:
        target.chmod(target.stat().st_mode | stat.S_IWUSR)
        target.write_text(updated, encoding="utf-8", newline="\n")
    if "if self.parent is Paragraph" in updated:
        raise RuntimeError(f"Strong patch verification failed in {rel}: conditional block still present")


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: patch_swiftstreamingmarkdown.py <SwiftStreamingMarkdown checkout dir>", file=sys.stderr)
        return 2
    root = Path(sys.argv[1])
    try:
        patch_strong(root)
        patch_file(
            root,
            "Sources/MarkdownText/Inline/Markdown+InlineConvertible.swift",
            EMPHASIS_PATCHED,
            [(EMPHASIS_FONT_BLOCK, EMPHASIS_PATCHED)],
        )
        patch_file(
            root,
            "Sources/MarkdownText/UI/Paragraph/UIKit/ParagraphUIView.swift",
            PARAGRAPH_SELECTABLE_OLD,
            [(PARAGRAPH_SELECTABLE_NEW, PARAGRAPH_SELECTABLE_OLD)],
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
            ".padding(.vertical, 10).padding(.horizontal, 8)",
            [(
                ".padding(12)",
                ".padding(.vertical, 10).padding(.horizontal, 8)",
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
            "private let maxColumnFloor: CGFloat = 80",
            [(TABLE_LAYOUT_OLD, TABLE_LAYOUT_V3)],
        )
    except RuntimeError as error:
        print(f"patch: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
