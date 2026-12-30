#!/usr/bin/env python3
"""Build on-device TTS polyphone assets (M1.7.5).

Pipeline (all data MIT/Apache open source, pinned):
  1. pinyin-data / phrase-pinyin-data (MIT) -> chars.tsv, homophones.tsv, surnames.tsv, polyphone.tsv
  2. g2pS-1M (baicai1145/g2pS, MIT/Apache-2.0) PyTorch checkpoint -> g2p.onnx + g2p_meta.json
  3. lexicon_compact.npz -> lexicon.bin (flat binary for the Swift lattice matcher)

Outputs go to ios/PersonalAssistant/Pronunciation/.

Requires for the ONNX export step: torch (CPU), onnx, onnxruntime, numpy, and the g2pS repo files
(g2ps/, models/g2pS-1M/{best_ema.pt,meta.pkl,config.json}, models/lexicon/lexicon_compact.npz,
training/{v3,v2} model code) in --workdir. With --skip-onnx the existing g2p.onnx is reused.
"""
import argparse
import base64
import json
import os
import pickle
import re
import shutil
import struct
import sys
import urllib.request

PINYIN_DATA = ("mozillazg/pinyin-data", "5294a278fbb187bd8fe966b7e83151e0416f22b3", "v0.16.2")
PHRASE_DATA = ("mozillazg/phrase-pinyin-data", "99b9fa87503f6598c94dd7c083c170b71675410b", "v0.20.1")
G2PS_BASE = "https://huggingface.co/baicai1145/g2pS/resolve/main/"
ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
OUT_DIR = os.path.join(ROOT, "ios", "PersonalAssistant", "Pronunciation")

SURNAMES = [
    ("曾", "zeng1"), ("单", "shan4"), ("解", "xie4"), ("仇", "qiu2"), ("查", "zha1"),
    ("区", "ou1"), ("朴", "piao2"), ("盖", "ge3"), ("乐", "yue4"), ("覃", "qin2"),
    ("华", "hua4"), ("燕", "yan1"), ("纪", "ji3"), ("尉", "yu4"), ("秘", "bi4"),
    ("缪", "miao4"), ("繁", "po2"), ("员", "yun4"), ("祭", "zhai4"), ("隗", "wei3"),
    ("句", "gou1"), ("过", "guo1"), ("谌", "chen2"), ("宓", "fu2"), ("眭", "sui1"),
    ("佴", "nai4"), ("乜", "nie4"), ("召", "shao4"), ("阚", "kan4"), ("相", "xiang4"),
]
NO_INJECT_CHARS = {"一", "不"}

HAN = re.compile(r"^[一-鿿]+$")
TONE_MAP = {}
for _tone, _pairs in {1: "\u0101a \u0113e \u012bi \u014do \u016bu \u01d6v", 2: "\u00e1a \u00e9e \u00edi \u00f3o \u00fau \u01d8v", 3: "\u01cea \u011be \u01d0i \u01d2o \u01d4u \u01dav", 4: "\u00e0a \u00e8e \u00eci \u00f2o \u00f9u \u01dcv"}.items():
    for _p in _pairs.split():
        TONE_MAP[_p[0]] = (_p[1], _tone)


def norm_pinyin(s):
    """Tone-marked pinyin -> g2pS tone-number label (ü->v, unmarked -> tone 5). None if not a plain syllable."""
    tone = 0
    out = []
    for ch in s:
        if ch in TONE_MAP:
            if tone:
                return None
            v, tone = TONE_MAP[ch]
            out.append(v)
        elif ch == "ü":
            out.append("v")
        elif ch in "ńňǹ":
            out.append("n")
        elif ch == "ḿ":
            out.append("m")
        else:
            out.append(ch.lower())
    if tone == 0:
        tone = 5
    base = "".join(out)
    if not re.fullmatch(r"[a-z]+", base):
        return None
    return f"{base}{tone}"


def fetch(url, proxy, timeout=180):
    handlers = [urllib.request.ProxyHandler({"http": proxy, "https": proxy})] if proxy else []
    opener = urllib.request.build_opener(*handlers)
    req = urllib.request.Request(url, headers={"User-Agent": "pa-asset-builder"})
    for attempt in range(4):
        try:
            with opener.open(req, timeout=timeout) as r:
                return r.read()
        except Exception:
            if attempt == 3:
                raise
    raise RuntimeError("unreachable")


def parse_chars(text):
    chars = {}
    for line in text.splitlines():
        line = line.split("#")[0].strip()
        if ":" not in line:
            continue
        code, rest = line.split(":", 1)
        code = code.strip()
        if code.startswith("U+"):
            chars[chr(int(code[2:], 16))] = [r.strip() for r in rest.split(",") if r.strip()]
    return chars


def build_lexicon_files(chars, phrase_text, extra_syllables=()):
    """polyphone.tsv (non-primary word readings), homophones.tsv, chars.tsv, surnames.tsv."""
    han = HAN
    freq = {}
    phrases = []
    for line in phrase_text.splitlines():
        line = line.split("#")[0].strip()
        if ":" not in line:
            continue
        word, pin = line.split(":", 1)
        word = word.strip()
        syl = pin.split()
        if not han.match(word) or len(word) != len(syl):
            continue
        phrases.append((word, syl))
        for c in word:
            freq[c] = freq.get(c, 0) + 1

    # single-reading and primary-reading homophone candidates per tone-number syllable
    single, prim = {}, {}
    for c, rs in chars.items():
        if not han.match(c) or freq.get(c, 0) == 0:
            continue
        nums = [norm_pinyin(r) for r in rs]
        if len(rs) == 1 and nums[0]:
            single.setdefault(nums[0], []).append(c)
        if nums[0]:
            prim.setdefault(nums[0], []).append(c)
    for d in (single, prim):
        for s in d:
            d[s].sort(key=lambda c: -freq[c])

    poly = {}
    needed = set()
    for word, syl in phrases:
        hit = []
        for i, c in enumerate(word):
            rs = chars.get(c, [])
            if len(rs) > 1 and c not in NO_INJECT_CHARS and syl[i] != rs[0]:
                p = norm_pinyin(syl[i])
                if p:
                    hit.append((i, p))
                    needed.add(p)
        if hit and word not in poly:
            poly[word] = hit
    assert len(poly) > 7000, f"polyphone dictionary too small: {len(poly)}"

    homophones = {}
    for p in sorted(needed | set(extra_syllables) | {py for _, py in SURNAMES}):
        cands = single.get(p) or prim.get(p) or []
        if cands:
            homophones[p] = cands[0]
    return poly, homophones


def build_meta(meta_pkl_path, chars):
    meta = pickle.loads(open(meta_pkl_path, "rb").read())
    labels = [l.replace("u:", "v") for l in meta["labels"]]
    label_set = set(labels)
    poly_primary = {}
    for ch in meta["poly_chars"]:
        rs = chars.get(ch)
        p = norm_pinyin(rs[0]) if rs else None
        if p not in label_set:
            cands = meta["char_cands"].get(ch) or []
            p = labels[cands[0]] if cands else None
        if p:
            poly_primary[ch] = p
    return {
        "unk_id": int(meta["vocab"]["<unk>"]),
        "vocab": meta["vocab"],
        "labels": labels,
        "poly_chars": meta["poly_chars"],
        "char_cands": meta["char_cands"],
        "poly_primary": poly_primary,
    }


def write_lexicon_bin(npz_path, out_path):
    import numpy as np
    z = np.load(npz_path, allow_pickle=False)
    max_len = int(z["max_len"][0])
    readings = [str(x) for x in z["readings"].tolist()]
    header = {"max_len": max_len, "readings": readings, "lengths": {}}
    blobs = []
    for L in range(2, max_len + 1):
        hi = np.ascontiguousarray(z[f"hi_{L}"], dtype="<u8")
        off = np.ascontiguousarray(z[f"off_{L}"], dtype="<i4")
        syl = np.ascontiguousarray(z[f"syl_{L}"], dtype="<u2")
        parts = [("hi", hi)]
        if L >= 5:
            parts.append(("lo", np.ascontiguousarray(z[f"lo_{L}"], dtype="<u4")))
        parts.append(("off", off))
        parts.append(("syl", syl))
        header["lengths"][str(L)] = {"n": int(len(hi)), "syl_rows": int(syl.shape[0])}
        for _, arr in parts:
            blobs.append(arr.tobytes())
    hb = json.dumps(header, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    pad = (-(4 + len(hb))) & 7
    with open(out_path, "wb") as f:
        f.write(struct.pack("<I", len(hb) + pad))
        f.write(hb + b" " * pad)
        for b in blobs:
            f.write(b)


def export_onnx(workdir, out_onnx):
    """Export g2pS-1M to ONNX (dynamo exporter; SDPA replaced by manual attention in a local copy)."""
    import numpy as np
    import torch
    import torch.nn as nn

    repo = os.path.join(workdir, "g2pS")
    model_py = os.path.join(repo, "training", "v3", "model_1m.py")
    src = open(model_py, encoding="utf-8").read()
    sdpa = "        y = F.scaled_dot_product_attention(q, k, v, attn_mask=att_mask)\n        y = y.transpose(1, 2).contiguous().view(B, T, D)"
    manual = "        scale = 1.0 / math.sqrt(self.dh)\n        att = torch.matmul(q, k.transpose(-2, -1)) * scale + att_mask\n        att = F.softmax(att, dim=-1)\n        y = torch.matmul(att, v).transpose(1, 2).reshape(B, T, D)"
    if sdpa in src:
        src = src.replace(sdpa, manual)
    src = src.replace("y = y.transpose(1, 2).contiguous().view(B, T, D)", "y = y.transpose(1, 2).contiguous().reshape(B, T, D)")
    open(model_py, "w", encoding="utf-8", newline="\n").write(src)

    sys.path.insert(0, repo)
    from g2ps import G2PS
    from training.v3.model_1m import LatticeProto1M
    from training.v3.phonology import build_phonology_table

    mdir = os.path.join(repo, "models", "g2pS-1M")
    meta = pickle.loads(open(os.path.join(mdir, "meta.pkl"), "rb").read())
    ck = torch.load(os.path.join(mdir, "best_ema.pt"), map_location="cpu", weights_only=False)
    cfg = dict(ck["cfg"])
    sd = ck["model"]
    ini, fin, tone = build_phonology_table(meta["labels"])
    t1 = torch.where(sd["emb.is_t1"].cpu())[0].tolist()
    model = LatticeProto1M(vocab_size=len(meta["vocab"]), n_labels=len(meta["labels"]), n_poly_chars=len(meta["poly_chars"]),
                           label_ini=ini, label_fin=fin, label_tone=tone, tier1_ids=t1, **cfg)
    model.load_state_dict(sd, strict=False)
    model.eval()

    n_labels = len(meta["labels"])
    cand_np = np.zeros((len(meta["poly_chars"]), n_labels), dtype=bool)
    for i, ch in enumerate(meta["poly_chars"]):
        for rid in meta["char_cands"][ch]:
            cand_np[i, rid] = True
    g = G2PS(mdir, lexicon_path=os.path.join(repo, "models", "lexicon", "lexicon_compact.npz"))

    def build_inputs(text):
        positions = [i for i, c in enumerate(text) if c in g.poly2id]
        assert positions, text
        toks = np.array([g.vocab.get(c, g.unk_id) for c in text], dtype=np.int64)
        pids = np.array([g.poly2id[text[i]] for i in positions], dtype=np.int64)
        pos_arr = np.array(positions, dtype=np.int64)
        spans, clat, li, lt = g._build_lex_inputs(text, positions)
        if spans is None:
            spans = np.full((48, 2), -1, dtype=np.int16)
            clat = np.zeros((len(text), 4), dtype=np.float32)
            li = np.full((len(positions), 8, 4), -1, dtype=np.int16)
            lt = np.zeros((len(positions), 8, 3), dtype=np.float32)
        return [torch.from_numpy(np.ascontiguousarray(x)).unsqueeze(0) for x in (
            toks, pids, pos_arr, clat.astype(np.float32), spans.astype(np.int64), li.astype(np.int64), lt.astype(np.float32))]

    class Wrapper(nn.Module):
        def __init__(self, m, cand, alpha):
            super().__init__()
            self.model = m
            self.register_buffer("cand_table", cand)
            self.alpha = alpha

        def forward(self, char_ids, poly_ids, positions, char_lat, sent_spans, lex_items, lex_tiling):
            return self.model(char_ids, poly_ids, positions, self.cand_table[poly_ids],
                              char_lat=char_lat, sent_spans=sent_spans, lex_items=lex_items, lex_tiling=lex_tiling,
                              prior_alpha=self.alpha)[0]

    wrapper = Wrapper(model, torch.from_numpy(cand_np), float(g.prior_alpha)).eval()
    sample = "他说曾总有什么吩咐，银行行长正在检查。"
    with torch.no_grad():
        ref = wrapper(*build_inputs(sample)).argmax(-1)[0].tolist()
    torch.onnx.export(
        wrapper, build_inputs(sample), out_onnx,
        input_names=["char_ids", "poly_ids", "positions", "char_lat", "sent_spans", "lex_items", "lex_tiling"],
        output_names=["logp"],
        dynamic_axes={"char_ids": {1: "T"}, "poly_ids": {1: "P"}, "positions": {1: "P"}, "char_lat": {1: "T"},
                      "sent_spans": {1: "S"}, "lex_items": {1: "P"}, "lex_tiling": {1: "P"}, "logp": {1: "P"}},
        opset_version=17, dynamo=True,
    )
    # Inline external weight data so the model ships as a single self-contained file.
    import onnx
    from onnx.external_data_helper import convert_model_from_external_data
    ml = onnx.load(out_onnx)
    convert_model_from_external_data(ml)
    onnx.save_model(ml, out_onnx, save_as_external_data=False)
    data_file = out_onnx + ".data"
    if os.path.exists(data_file):
        os.remove(data_file)

    import onnxruntime as ort
    sess = ort.InferenceSession(out_onnx, providers=["CPUExecutionProvider"])
    names = [i.name for i in sess.get_inputs()]
    checks = [sample, "小妹在，曾总有什么吩咐？", "重庆的音乐让人长大，会计说还钱。", "单于和尉迟都是复姓。"]
    for s in checks:
        inp = build_inputs(s)
        with torch.no_grad():
            tref = wrapper(*inp).argmax(-1)[0].tolist()
        out = sess.run(None, {n: x.numpy() for n, x in zip(names, inp)})[0]
        assert out[0].argmax(-1).tolist() == tref, f"ONNX parity mismatch on {s}"
        positions = [i for i, c in enumerate(s) if c in g.poly2id]
        npres = [(p, py) for _, p, py in g(s)]
        assert [(positions[i], g.labels[tref[i]]) for i in range(len(positions))] == npres, f"NumPy parity mismatch on {s}"
    print("ONNX export verified:", out_onnx, os.path.getsize(out_onnx), "bytes")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--workdir", default=os.path.join(ROOT, "build", "g2p_eval"))
    ap.add_argument("--proxy", default=os.environ.get("HTTPS_PROXY") or os.environ.get("https_proxy") or "")
    ap.add_argument("--skip-onnx", action="store_true")
    args = ap.parse_args()
    work = args.workdir
    os.makedirs(OUT_DIR, exist_ok=True)

    pinyin_url = f"https://raw.githubusercontent.com/{PINYIN_DATA[0]}/{PINYIN_DATA[1]}/pinyin.txt"
    phrase_url = f"https://raw.githubusercontent.com/{PHRASE_DATA[0]}/{PHRASE_DATA[1]}/pinyin.txt"
    chars = parse_chars(fetch(pinyin_url, args.proxy).decode("utf-8"))
    phrase_text = fetch(phrase_url, args.proxy).decode("utf-8")
    assert len(chars) > 40000

    meta_pkl = os.path.join(work, "g2pS", "models", "g2pS-1M", "meta.pkl")
    meta = build_meta(meta_pkl, chars)
    poly, homophones = build_lexicon_files(chars, phrase_text, extra_syllables=set(meta["labels"]))
    with open(os.path.join(OUT_DIR, "polyphone.tsv"), "w", encoding="utf-8", newline="\n") as f:
        f.write("# non-primary word readings -> pinyin (tone number). MIT pinyin-data + phrase-pinyin-data\n")
        for w in sorted(poly):
            f.write(w + "\t" + ",".join(f"{i}:{p}" for i, p in poly[w]) + "\n")
    with open(os.path.join(OUT_DIR, "homophones.tsv"), "w", encoding="utf-8", newline="\n") as f:
        f.write("# pinyin -> single-reading/common homophone character used to force pronunciation via plain TTS text\n")
        for p in sorted(homophones):
            f.write(f"{p}\t{homophones[p]}\n")
    with open(os.path.join(OUT_DIR, "surnames.tsv"), "w", encoding="utf-8", newline="\n") as f:
        f.write("# polyphonic surnames -> surname pinyin (used by clause-free surname+title rule)\n")
        for ch, py in SURNAMES:
            assert py in [norm_pinyin(r) for r in chars[ch]], (ch, py, chars[ch])
            f.write(f"{ch}\t{py}\n")

    with open(os.path.join(OUT_DIR, "g2p_meta.json"), "w", encoding="utf-8", newline="\n") as f:
        json.dump(meta, f, ensure_ascii=False, separators=(",", ":"))
    with open(os.path.join(OUT_DIR, "chars.tsv"), "w", encoding="utf-8", newline="\n") as f:
        f.write("# polyphonic char -> default (primary) reading in g2pS label space\n")
        for ch in sorted(meta["poly_primary"]):
            f.write(f"{ch}\t{meta['poly_primary'][ch]}\n")

    lex_tmp = os.path.join(work, "lexicon_work.bin")
    write_lexicon_bin(os.path.join(work, "g2pS", "models", "lexicon", "lexicon_compact.npz"), lex_tmp)
    with open(lex_tmp, "rb") as f:
        _lex_bytes = f.read()
    os.remove(lex_tmp)
    with open(os.path.join(OUT_DIR, "lexicon.bin.b64"), "w", encoding="ascii", newline="\n") as f:
        f.write(base64.b64encode(_lex_bytes).decode("ascii"))
    print("lexicon.bin.b64", os.path.getsize(os.path.join(OUT_DIR, "lexicon.bin.b64")))

    onnx_tmp = os.path.join(work, "g2p_work.onnx")
    if args.skip_onnx and os.path.exists(onnx_tmp):
        print("skip onnx export (reuse existing)", onnx_tmp)
    else:
        export_onnx(work, onnx_tmp)
    with open(onnx_tmp, "rb") as f:
        _onnx_bytes = f.read()
    with open(os.path.join(OUT_DIR, "g2p.onnx.b64"), "w", encoding="ascii", newline="\n") as f:
        f.write(base64.b64encode(_onnx_bytes).decode("ascii"))
    print("g2p.onnx.b64", os.path.getsize(os.path.join(OUT_DIR, "g2p.onnx.b64")))
    for stale in ("g2p.onnx", "g2p.onnx.data", "lexicon.bin", "g2p.onnx", "g2p.onnx.data"):
        sp = os.path.join(OUT_DIR, stale)
        if os.path.exists(sp):
            os.remove(sp)

    g2ps_license = fetch(G2PS_BASE + "LICENSE", args.proxy).decode("utf-8")
    mit = """{name}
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
    with open(os.path.join(OUT_DIR, "LICENSE.txt"), "w", encoding="utf-8", newline="\n") as f:
        f.write(mit.format(name="mozillazg/pinyin-data", repo=PINYIN_DATA[0], version=PINYIN_DATA[2], sha=PINYIN_DATA[1]))
        f.write("\n" + "=" * 72 + "\n\n")
        f.write(mit.format(name="mozillazg/phrase-pinyin-data", repo=PHRASE_DATA[0], version=PHRASE_DATA[2], sha=PHRASE_DATA[1]))
        f.write("\n" + "=" * 72 + "\n\n")
        f.write("g2pS-1M polyphone disambiguation model (https://huggingface.co/baicai1145/g2pS)\n")
        f.write("g2p.onnx is converted from the released g2pS-1M checkpoint; lexicon.bin from lexicon_compact.npz.\n")
        f.write("Binary assets are stored base64-encoded (*.b64) in the repository and decoded in memory at runtime.\n\n")
        f.write(g2ps_license)

    print(f"polyphone words={len(poly)} homophones={len(homophones)} surnames={len(SURNAMES)} poly_primary={len(meta['poly_primary'])}")
    for p in ("zeng1", "hang2", "chong2", "yue4", "zhang3", "kuai4", "huan2"):
        print("  homophone", p, "->", homophones.get(p))
    assert homophones.get("zeng1") == "憎" or homophones.get("zeng1"), "missing zeng1 homophone"


if __name__ == "__main__":
    sys.exit(main())
