#!/bin/bash
set -euo pipefail
binary=${1:?Usage: benchmark_meeting.sh .build/debug/Vocaret [minutes]}
binary="$(cd "$(dirname "$binary")" && pwd)/$(basename "$binary")"
minutes=${2:-60}
[[ -x $binary ]] || { echo "Build the standalone Vocaret executable first." >&2; exit 2; }
[[ $minutes =~ ^[1-9][0-9]*$ ]] || { echo 'Minutes must be a positive integer' >&2; exit 2; }
case $binary in
    */.build/*/Vocaret) ;;
    *) echo 'Use a standalone SwiftPM build of Vocaret' >&2; exit 2 ;;
esac
model_dir="$HOME/Library/Application Support/Vocaret/Models/nemotron-labs-unified-asr/coreml"
[[ -r "$model_dir/nemotron_unified_encoder_int8.mlmodelc/model.mil" ]] || {
    echo 'The Nemotron offline encoder must already be cached.' >&2
    exit 2
}
output=$(mktemp -d "${TMPDIR:-/tmp}/vocaret-local-replay.XXXXXX")
trap 'rm -f "$output/voice.aiff" "$output/voice.wav" "$output/meeting.wav"' EXIT
say -v Samantha -r 180 -o "$output/voice.aiff" 'The client meeting is Tuesday at ten. Please bring the latest notes and review the import before the call.'
afconvert -f WAVE -d LEI16@16000 -c 1 "$output/voice.aiff" "$output/voice.wav"
python3 - "$output" "$minutes" <<'PY'
from pathlib import Path
import sys
import wave
output = Path(sys.argv[1])
minutes = int(sys.argv[2])
with wave.open(str(output / 'voice.wav'), 'rb') as voice:
    params = voice.getparams()
    assert (params.nchannels, params.sampwidth, params.framerate) == (1, 2, 16000)
    phrase = voice.readframes(params.nframes)
    assert params.nframes <= 15 * params.framerate
fixture = output / 'meeting.wav'
with wave.open(str(fixture), 'wb') as audio:
    audio.setparams(params)
    for _ in range(minutes * 4):
        audio.writeframesraw(phrase.ljust(15 * params.framerate * params.sampwidth, b'\0'))
print(f'{minutes} minutes, {fixture.stat().st_size:,} file bytes, {minutes * 4} phrases lasting {params.nframes / params.framerate:.3f} seconds each.')
PY
/usr/bin/time -l "$binary" --transcribe "$output/meeting.wav" --engine nemotron --language en > "$output/transcript.txt" 2> "$output/metrics.txt"
python3 - "$output" "$minutes" <<'PY'
from pathlib import Path
import re
import sys
folder = Path(sys.argv[1])
expected = int(sys.argv[2]) * 4
transcript = (folder / 'transcript.txt').read_text()
segments = re.findall(r'^\[\s*([0-9.]+)\s+–\s+([0-9.]+)\]\s+(.*)$', transcript, re.M)
assert len(segments) == expected, (len(segments), expected)
assert sum('client meeting' in segment[2].lower() for segment in segments) == expected
assert float(segments[-1][1]) > 60 * int(sys.argv[2]) - 15
print(f'{len(segments)}/{expected} phrases with the expected text anchor. Final timestamp {segments[-1][1]} s.')
PY
cat "$output/metrics.txt"
printf 'Transcript and raw metrics saved under %s\n' "$output"
