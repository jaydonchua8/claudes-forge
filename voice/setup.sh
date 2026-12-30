#!/bin/sh
# Installs the George voice (Kokoro, Apache 2.0) into ~/.notchforge/voice. About 326 MB plus Python packages.
# Runs on this Mac only. Undo: rm -rf ~/.notchforge/voice
set -e
cd "$(dirname "$0")"
DIR="$HOME/.notchforge/voice"
UV=$(command -v uv || echo "$HOME/.local/bin/uv")
REPO=https://huggingface.co/onnx-community/Kokoro-82M-v1.0-ONNX/resolve/main
mkdir -p "$DIR"
cp george.py "$DIR/george.py"
get() { # url, file, size
  [ "$(stat -f %z "$2" 2>/dev/null)" = "$3" ] && return 0
  curl -fL --retry 3 -sS -o "$2.part" "$1"
  [ "$(stat -f %z "$2.part")" = "$3" ] || { echo "bad download: $2"; exit 1; }
  mv "$2.part" "$2"
}
get "$REPO/onnx/model.onnx" "$DIR/model.onnx" 325532232
for v in george fable lewis daniel; do get "$REPO/voices/bm_$v.bin" "$DIR/bm_$v.bin" 522240; done
[ -x "$DIR/env/bin/python" ] || "$UV" venv -q --python 3.12 "$DIR/env"
"$UV" pip install -q --python "$DIR/env/bin/python" kokoro-onnx
"$DIR/env/bin/python" "$DIR/george.py" --test "$DIR/test.wav"
echo "voice ready"
