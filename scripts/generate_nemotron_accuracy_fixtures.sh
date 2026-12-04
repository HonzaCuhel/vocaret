#!/bin/bash
set -euo pipefail

output=${1:?Usage: bash scripts/generate_nemotron_accuracy_fixtures.sh OUTPUT_DIR}
mkdir -p "$output"
temporary_dir=$(mktemp -d "${TMPDIR:-/tmp}/vocaret-nemotron-fixtures.XXXXXX")
trap 'rm -r "$temporary_dir"' EXIT

czech='Příští čtvrtek přineseme čerstvé pečivo a připravíme snídani.'
english='Please review the latest report and update the schedule.'

# Use macOS voices already installed on the test Mac.
render() {
    local name=$1 voice=$2 script=$3
    say -v "$voice" -r 185 -o "$temporary_dir/$name.aiff" "$script"
    afconvert -f WAVE -d LEI16@16000 -c 1 "$temporary_dir/$name.aiff" "$temporary_dir/$name.wav"
    printf '%s\n' "$script" > "$output/$name.txt"
}

render czech Zuzana "$czech"
render english Samantha "$english"
render accent Zuzana "$english"
printf '%s %s\n' "$czech" "$english" > "$output/mixed.txt"
cp "$output/mixed.txt" "$output/mixed-paused.txt"

python3 - "$temporary_dir" "$output" <<'PY'
from pathlib import Path
import struct
import sys
import wave

source, output = map(Path, sys.argv[1:])
sample_rate = 16_000
sample_width = 2


def read_speech(name):
    with wave.open(str(source / f"{name}.wav"), "rb") as audio:
        if (audio.getnchannels(), audio.getsampwidth(), audio.getframerate()) != (1, sample_width, sample_rate):
            raise SystemExit(f"Unexpected WAV format for {name}")
        data = audio.readframes(audio.getnframes())
    # Trim synthesized leading/trailing silence for a controlled switch interval.
    speech_frames = [index for index, (sample,) in enumerate(struct.iter_unpack("<h", data)) if abs(sample) >= 256]
    if not speech_frames:
        raise SystemExit(f"No audible samples for {name}")
    margin = int(0.02 * sample_rate)
    start = max(0, speech_frames[0] - margin)
    end = speech_frames[-1] + margin + 1
    return data[start * sample_width:end * sample_width]


def silence(seconds):
    return bytes(int(seconds * sample_rate) * sample_width)


def write_fixture(name, speech):
    with wave.open(str(output / f"{name}.wav"), "wb") as audio:
        audio.setnchannels(1)
        audio.setsampwidth(sample_width)
        audio.setframerate(sample_rate)
        audio.writeframes(silence(0.1) + speech + silence(0.2))
        print(f"{name}: {audio.getnframes() / sample_rate:.2f} seconds")


czech = read_speech("czech")
english = read_speech("english")
write_fixture("czech", czech)
write_fixture("english", english)
write_fixture("accent", read_speech("accent"))
write_fixture("mixed", czech + silence(0.1) + english)
write_fixture("mixed-paused", czech + silence(1.0) + english)
PY
