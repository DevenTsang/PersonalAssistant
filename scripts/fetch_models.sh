#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/ios/PersonalAssistant/Models"
KWS_DIR="$DEST/kws"
SPK_DIR="$DEST/campplus"
VAD_DIR="$DEST/vad"
mkdir -p "$KWS_DIR" "$SPK_DIR" "$VAD_DIR"

if command -v sha256sum >/dev/null 2>&1; then
  SHA256="sha256sum"
else
  SHA256="shasum -a 256"
fi

# --- KWS (zh-en-3M-2025-12-20, int8) ---
KWS_FILES=(encoder.int8.onnx decoder.onnx joiner.int8.onnx tokens.txt keywords.txt)
kws_ready=1
for f in "${KWS_FILES[@]}"; do
  [ -f "$KWS_DIR/$f" ] || kws_ready=0
done
if [ "$kws_ready" = "1" ]; then
  echo "KWS model already present, skip download"
else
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
fi

# --- CAM++ speaker embedding (zh-en advanced) ---
SPK_FILE="$SPK_DIR/campplus_zh_en_advanced.onnx"
SPK_SHA="53cab20ba8f2eb2f6e2d89ecc18e88ef3222169b61b4419cbc13666744a4574b"
if [ -f "$SPK_FILE" ] && echo "$SPK_SHA  $SPK_FILE" | $SHA256 -c - >/dev/null 2>&1; then
  echo "CAM++ model already present and verified, skip download"
else
  SPK_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx"
  rm -f "$SPK_FILE"
  curl -fsSL "$SPK_URL" -o "$SPK_FILE"
  echo "$SPK_SHA  $SPK_FILE" | $SHA256 -c -
fi

# --- Silero VAD (16k) ---
VAD_FILE="$VAD_DIR/silero_vad.onnx"
VAD_SHA="9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6"
if [ -f "$VAD_FILE" ] && echo "$VAD_SHA  $VAD_FILE" | $SHA256 -c - >/dev/null 2>&1; then
  echo "Silero VAD already present and verified, skip download"
else
  VAD_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx"
  rm -f "$VAD_FILE"
  curl -fsSL "$VAD_URL" -o "$VAD_FILE"
  echo "$VAD_SHA  $VAD_FILE" | $SHA256 -c -
fi

echo "models ready:"
ls -lh "$KWS_DIR" "$SPK_DIR" "$VAD_DIR"
