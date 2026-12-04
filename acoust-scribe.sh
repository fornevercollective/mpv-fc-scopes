#!/usr/bin/env bash
# Local transcript, then four subtitle seats.
# Whisper.cpp transcribes. Local Qwen 2.5 7B translates into the
# elffin doom row: en, fr, es, ja.
# Writes /tmp/fc-scribe.json for the fc-scopes footer.
set -euo pipefail

WHISPER_MODEL="${WHISPER_MODEL:-$HOME/models/whisper/ggml-base.en.bin}"
# Qwen 2.5 7B fits this machine. The 9B file fails context allocation here.
SCRIBE_LLM="${SCRIBE_LLM:-$HOME/models/gguf/Qwen2.5-Coder-7B-Instruct-Q5_K_M.gguf}"
OUT="${FC_SCRIBE_OUT:-/tmp/fc-scribe.json}"
SRC="${1:?usage: acoust-scribe.sh audio-or-video}"

wav="$(mktemp /tmp/fc-scribe-XXXX.wav)"
trap 'rm -f "$wav"' EXIT
ffmpeg -y -hide_banner -loglevel error -i "$SRC" -ac 1 -ar 16000 -t 30 "$wav"

en="$(whisper-cli -m "$WHISPER_MODEL" -f "$wav" -nt -np -t 4 2>/dev/null | tr '\n' ' ' | sed 's/  */ /g;s/^ //;s/ $//')"
if [[ -z "$en" ]]; then
  echo "whisper returned nothing" >&2
  exit 1
fi

prompt="Translate this English line. Reply with exactly three lines and no other text:
fr: <French>
es: <Spanish>
ja: <Japanese>
English: ${en}"

raw="$(llama-completion -m "$SCRIBE_LLM" -c 768 -n 120 --temp 0 -ngl 0 -p "$prompt" 2>/dev/null || true)"
ans="${raw#*assistant}"
fr="$(printf '%s\n' "$ans" | sed -n 's/^fr:[[:space:]]*//p' | head -1)"
es="$(printf '%s\n' "$ans" | sed -n 's/^es:[[:space:]]*//p' | head -1)"
ja="$(printf '%s\n' "$ans" | sed -n 's/^ja:[[:space:]]*//p' | head -1)"

python3 - "$OUT" "$en" "$fr" "$es" "$ja" << 'PY'
import json, sys
out, en, fr, es, ja = sys.argv[1:]
with open(out, "w") as f:
    json.dump({"en": en, "fr": fr, "es": es, "ja": ja}, f, ensure_ascii=False)
    f.write("\n")
print(out)
PY
