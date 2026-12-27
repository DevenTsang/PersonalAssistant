#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/ios/PersonalAssistant/Resources/models"
KWS_DIR="$DEST/kws"
SPK_DIR="$DEST/campplus"
mkdir -p "$KWS_DIR" "$SPK_DIR"

KWS_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/kws-models/sherpa-onnx-kws-zipformer-zh-en-3M-2025-12-20.tar.bz2"
KWS_TMP="$(mktemp -d)"
curl -fsSL "$KWS_URL" -o "$KWS_TMP/kws.tar.bz2"
tar -xjf "$KWS_TMP/kws.tar.bz2" -C "$KWS_TMP"
SRC="$KWS_TMP/sherpa-onnx-kws-zipformer-zh-en-3M-2025-12-20"
cp "$SRC/encoder-epoch-13-avg-2-chunk-16-left-64.int8.onnx" "$KWS_DIR/encoder.int8.onnx"
cp "$SRC/decoder-epoch-13-avg-2-chunk-16-left-64.onnx" "$KWS_DIR/decoder.onnx"
cp "$SRC/joiner-epoch-13-avg-2-chunk-16-left-64.int8.onnx" "$KWS_DIR/joiner.int8.onnx"
cp "$SRC/tokens.txt" "$KWS_DIR/tokens.txt"
cat > "$KWS_DIR/keywords.txt" <<'EOF'
n ǐ h ǎo x iǎo zh ù sh ǒu @你好小助手
EOF
rm -rf "$KWS_TMP"

SPK_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx"
SPK_FILE="$SPK_DIR/campplus_zh_en_advanced.onnx"
curl -fsSL "$SPK_URL" -o "$SPK_FILE"
echo "53cab20ba8f2eb2f6e2d89ecc18e88ef3222169b61b4419cbc13666744a4574b  $SPK_FILE" | shasum -a 256 -c -

echo "models ready:"
ls -lh "$KWS_DIR" "$SPK_DIR"
