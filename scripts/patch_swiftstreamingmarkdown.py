#!/usr/bin/env python3
import stat
import sys
from pathlib import Path

OLD = """    if self.parent is Paragraph && self.indexInParent == 0 && self.parent?.parent is ListItem && parent?.indexInParent == 0 {
      newContainer[.foregroundColor] = MDColor(config.inlineStyle.boldTextColor)
    }
"""
NEW = """    newContainer[.foregroundColor] = MDColor(config.inlineStyle.boldTextColor)
"""


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: patch_swiftstreamingmarkdown.py <SwiftStreamingMarkdown checkout dir>", file=sys.stderr)
        return 2
    root = Path(sys.argv[1])
    target = root / "Sources/MarkdownText/Inline/Markdown+InlineConvertible.swift"
    if not target.is_file():
        print(f"patch: target not found: {target}", file=sys.stderr)
        return 1
    text = target.read_text(encoding="utf-8")
    if OLD in text:
        target.chmod(target.stat().st_mode | stat.S_IWUSR)
        target.write_text(text.replace(OLD, NEW, 1), encoding="utf-8")
        print(f"patch: boldTextColor applied to all Strong nodes: {target}")
        return 0
    if NEW in text:
        print(f"patch: already applied: {target}")
        return 0
    print("patch: expected Markdown.Strong block not found; upstream source changed", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
