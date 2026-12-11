#!/bin/bash
# One-command install: dependencies, models (about 1.6 GB), build, copy to ~/Applications.
set -euo pipefail
cd "$(dirname "$0")"

fail() { echo "ERROR: $*" >&2; exit 1; }

[ "$(uname -s)" = "Darwin" ] || fail "LiveTranslate runs on macOS only."
[ "$(uname -m)" = "arm64" ] || fail "An Apple Silicon Mac is required."
OS="$(sw_vers -productVersion)"
MAJOR="${OS%%.*}"; REST="${OS#*.}"; MINOR="${REST%%.*}"
if [ "$MAJOR" -lt 14 ] || { [ "$MAJOR" -eq 14 ] && [ "$MINOR" -lt 2 ]; }; then
  fail "macOS 14.2 or newer is required (this Mac has $OS)."
fi
command -v brew >/dev/null || fail "Homebrew is required. Install it from https://brew.sh and run this script again."
xcrun --find swift >/dev/null 2>&1 || fail "Apple's developer tools are required. Run 'xcode-select --install', wait for it to finish, and run this script again."

echo "==> whisper.cpp"
brew list whisper-cpp >/dev/null 2>&1 || brew install whisper-cpp

MODELS="$HOME/Library/Application Support/LiveTranslate/models"
mkdir -p "$MODELS"
fetch() {
  local file="$1" url="$2" sha="$3"
  if [ -f "$MODELS/$file" ] && [ "$(shasum -a 256 "$MODELS/$file" | cut -d' ' -f1)" = "$sha" ]; then
    echo "==> $file already downloaded"
    return
  fi
  echo "==> downloading $file"
  curl -L --fail --progress-bar -C - -o "$MODELS/$file.part" "$url"
  [ "$(shasum -a 256 "$MODELS/$file.part" | cut -d' ' -f1)" = "$sha" ] || fail "$file is corrupted (checksum mismatch). Delete $MODELS/$file.part and run this script again."
  mv "$MODELS/$file.part" "$MODELS/$file"
}
HF=https://huggingface.co
fetch ggml-large-v3-q5_0.bin "$HF/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-q5_0.bin" d75795ecff3f83b5faa89d1900604ad8c780abd5739fae406de19f23ecd98ad1
fetch ggml-medium-q5_0.bin "$HF/ggerganov/whisper.cpp/resolve/main/ggml-medium-q5_0.bin" 19fea4b380c3a618ec4723c3eef2eb785ffba0d0538cf43f8f235e7b3b34220f
fetch ggml-silero-v5.1.2.bin "$HF/ggml-org/whisper-vad/resolve/main/ggml-silero-v5.1.2.bin" 29940d98d42b91fbd05ce489f3ecf7c72f0a42f027e4875919a28fb4c04ea2cf

echo "==> building"
scripts/build.sh

echo "==> installing to ~/Applications"
pkill -x LiveTranslate 2>/dev/null || true
mkdir -p "$HOME/Applications"
rm -rf "$HOME/Applications/LiveTranslate.app"
ditto build/LiveTranslate.app "$HOME/Applications/LiveTranslate.app"

cat <<'DONE'

Installed: ~/Applications/LiveTranslate.app
Start it with:   open ~/Applications/LiveTranslate.app
On first start macOS asks to allow "System Audio Recording". Click Allow.
DONE
