#!/usr/bin/env python3
"""Generate the on-device TTS polyphone lexicon bundled by the iOS app.

Outputs (ios/PersonalAssistant/Pronunciation/):
  polyphone.tsv  word<TAB>index:pinyin[,index:pinyin...]  (every polyphonic char in the phrase, phrase reading)
  surnames.tsv   char<TAB>pinyin                          (polyphonic surnames used by the surname+title rule)
  LICENSE.txt    MIT notices of the two upstream datasets

Sources (MIT):
  mozillazg/pinyin-data        v0.16.2  char -> readings (Unihan based)
  mozillazg/phrase-pinyin-data v0.20.1  phrase -> per-char syllables
Tone-marked pinyin is converted to ASCII tone numbers (zēng -> zeng1, lǜ -> lv4); neutral-tone (unmarked)
syllables are skipped so those chars are left to the system voice.
"""
import argparse
import os
import re
import sys
import urllib.request

PINYIN_DATA = ("mozillazg/pinyin-data", "5294a278fbb187bd8fe966b7e83151e0416f22b3", "v0.16.2")
PHRASE_DATA = ("mozillazg/phrase-pinyin-data", "99b9fa87503f6598c94dd7c083c170b71675410b", "v0.20.1")
OUT_DIR = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "ios", "PersonalAssistant", "Pronunciation"))

# Polyphonic surnames: surname reading when used as a person's surname (e.g. 曾总 -> zeng1 zong3).
# Common non-surname chars (任/应/要/都/能/长/藏/种/折) are excluded to avoid "任经理"/"要总结" style false hits.
SURNAMES = [
    ("曾", "zeng1"), ("单", "shan4"), ("解", "xie4"), ("仇", "qiu2"), ("查", "zha1"),
    ("区", "ou1"), ("朴", "piao2"), ("盖", "ge3"), ("乐", "yue4"), ("覃", "qin2"),
    ("华", "hua4"), ("燕", "yan1"), ("纪", "ji3"), ("尉", "yu4"), ("秘", "bi4"),
    ("缪", "miao4"), ("繁", "po2"), ("员", "yun4"), ("祭", "zhai4"), ("隗", "wei3"),
    ("句", "gou1"), ("过", "guo1"), ("谌", "chen2"), ("宓", "fu2"), ("眭", "sui1"),
    ("佴", "nai4"), ("乜", "nie4"), ("召", "shao4"), ("阚", "kan4"), ("相", "xiang4"),
]

HAN = re.compile(r"^[一-鿿]+$")
TONE_MAP = {}
for _tone, _pairs in {
    1: "āa ēe īi ōo ūu ǖv",
    2: "áa ée íi óo úu ǘv",
    3: "ǎa ěe ǐi ǒo ǔu ǚv",
    4: "àa èe ìi òo ùu ǜv",
}.items():
    for _p in _pairs.split():
        TONE_MAP[_p[0]] = (_p[1], _tone)

MIT_TEMPLATE = """{name}
Source: https://github.com/{repo} ({version}, commit {sha})
License: MIT

Copyright (c) 2016 mozillazg

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
"""


def fetch(repo, sha, path, proxy):
    url = f"https://raw.githubusercontent.com/{repo}/{sha}/{path}"
    handlers = [urllib.request.ProxyHandler({"http": proxy, "https": proxy})] if proxy else []
    opener = urllib.request.build_opener(*handlers)
    req = urllib.request.Request(url, headers={"User-Agent": "pa-lexicon-builder"})
    with opener.open(req, timeout=120) as resp:
        return resp.read().decode("utf-8")


def to_tone_number(syllable):
    tone = 0
    out = []
    for ch in syllable:
        if ch in TONE_MAP:
            if tone:
                return None
            vowel, tone = TONE_MAP[ch]
            out.append(vowel)
        elif ch == "ü":
            out.append("v")
        elif ch in "ńňǹ":
            out.append("n")
        elif ch == "ḿ":
            out.append("m")
        else:
            out.append(ch.lower())
    if tone == 0:
        return None
    base = "".join(out)
    if not re.fullmatch(r"[a-z]+", base):
        return None
    return f"{base}{tone}"


def parse_chars(text):
    chars = {}
    for line in text.splitlines():
        line = line.split("#")[0].strip()
        if ":" not in line:
            continue
        code, rest = line.split(":", 1)
        code = code.strip()
        if not code.startswith("U+"):
            continue
        chars[chr(int(code[2:], 16))] = [r.strip() for r in rest.split(",") if r.strip()]
    return chars


def build_polyphone(chars, phrase_text):
    phrases = {}
    stats = {"phrases": 0, "kept": 0, "marks": 0, "dropped_neutral": 0}
    for line in phrase_text.splitlines():
        line = line.split("#")[0].strip()
        if ":" not in line:
            continue
        word, pin = line.split(":", 1)
        word = word.strip()
        syllables = pin.split()
        if not HAN.match(word) or len(word) != len(syllables):
            continue
        stats["phrases"] += 1
        hit = []
        for i, ch in enumerate(word):
            readings = chars.get(ch, [])
            if len(readings) > 1:
                syl = to_tone_number(syllables[i])
                if syl is None:
                    stats["dropped_neutral"] += 1
                    continue
                hit.append((i, syl))
        if hit:
            if word in phrases:
                continue
            phrases[word] = hit
            stats["kept"] += 1
            stats["marks"] += len(hit)
    return phrases, stats


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--proxy", default=os.environ.get("HTTPS_PROXY") or os.environ.get("https_proxy") or "")
    args = ap.parse_args()

    pinyin_text = fetch(PINYIN_DATA[0], PINYIN_DATA[1], "pinyin.txt", args.proxy)
    phrase_text = fetch(PHRASE_DATA[0], PHRASE_DATA[1], "pinyin.txt", args.proxy)
    chars = parse_chars(pinyin_text)
    phrases, stats = build_polyphone(chars, phrase_text)
    print(f"chars={len(chars)} poly={sum(1 for r in chars.values() if len(r) > 1)} stats={stats}")
    assert len(chars) > 40000, "pinyin-data parse failed"
    assert stats["kept"] > 44000 and stats["marks"] > 80000, f"lexicon suspiciously small: {stats}"
    for sample, expect in (("银行", [(1, "hang2")]), ("重庆", [(0, "chong2")]), ("音乐", [(1, "yue4")]),
                           ("长大", [(0, "zhang3"), (1, "da4")]), ("长城", [(0, "chang2")]),
                           ("会计", [(0, "kuai4")]), ("单于", [(0, "chan2"), (1, "yu2")]), ("尉迟", [(0, "yu4")]),
                           ("便宜", [(0, "pian2")])):
        got = phrases.get(sample)
        assert got == expect, f"sample mismatch {sample}: {got} != {expect}"

    os.makedirs(OUT_DIR, exist_ok=True)
    header = (
        "# Generated by scripts/build_tts_lexicon.py — do not edit.\n"
        f"# pinyin-data {PINYIN_DATA[2]} ({PINYIN_DATA[1][:12]}), phrase-pinyin-data {PHRASE_DATA[2]} ({PHRASE_DATA[1][:12]}); MIT, see LICENSE.txt\n"
    )
    with open(os.path.join(OUT_DIR, "polyphone.tsv"), "w", encoding="utf-8", newline="\n") as f:
        f.write(header)
        for word in sorted(phrases):
            marks = ",".join(f"{i}:{syl}" for i, syl in phrases[word])
            f.write(f"{word}\t{marks}\n")
    with open(os.path.join(OUT_DIR, "surnames.tsv"), "w", encoding="utf-8", newline="\n") as f:
        f.write("# Polyphonic surnames -> surname reading (tone-number pinyin). Used by the clause-start + title rule.\n")
        for ch, syl in SURNAMES:
            assert ch in chars and syl in [to_tone_number(r) for r in chars[ch]], f"bad surname reading: {ch} {syl}"
            f.write(f"{ch}\t{syl}\n")
    with open(os.path.join(OUT_DIR, "LICENSE.txt"), "w", encoding="utf-8", newline="\n") as f:
        f.write(MIT_TEMPLATE.format(name="mozillazg/pinyin-data", repo=PINYIN_DATA[0], version=PINYIN_DATA[2], sha=PINYIN_DATA[1]))
        f.write("\n" + "=" * 72 + "\n\n")
        f.write(MIT_TEMPLATE.format(name="mozillazg/phrase-pinyin-data", repo=PHRASE_DATA[0], version=PHRASE_DATA[2], sha=PHRASE_DATA[1]))
        f.write("\nGenerated files polyphone.tsv and surnames.tsv are derived works of the datasets above (MIT).\n")
    print(f"wrote {OUT_DIR}/polyphone.tsv ({stats['kept']} words, {stats['marks']} marks), surnames.tsv ({len(SURNAMES)} entries), LICENSE.txt")


if __name__ == "__main__":
    sys.exit(main())
