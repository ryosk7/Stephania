#!/usr/bin/env bash
# Venue audio graph (docs/AUDIO.md "Venue audio"): stephania-audio as a
# PipeWire node under the production quantum (128 frames, 2.7 ms), while
# x264 loads every core. A virtual microphone and HDMI pair feed the node;
# one recorder captures the sources and the node's outputs in the same
# graph cycle, so ci/audio_graph_check.py can prove sample-exact routing
# (PA = mic only, Program = mic + HDMI) with no added latency, and the
# node's own counters prove no missed or late cycle under load.
# The player and recorder are stephania-audio-probe filter nodes: PipeWire
# streams (pw-play/pw-record) would wait for a session manager to
# configure their ports, and this graph deliberately has none.
# Usage: ci/audio-graph.sh <stephania-audio> <stephania-audio-probe> [<stephania-ci-encode>|-] [out-dir]
set -Eeuo pipefail
bin=$(realpath "${1:?stephania-audio binary}")
probe=$(realpath "${2:?stephania-audio-probe binary}")
encoder=${3:--}
out=$(realpath -m "${4:-audio-graph-results}")
seconds=${AUDIO_GRAPH_SECONDS:-20}
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$out"
work=$(mktemp -d)
chmod 700 "$work"
pids=()
cleanup() {
  for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done
  wait 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

# Real-time scheduling within RLIMIT_RTPRIO, as LimitRTPRIO= gives the
# service on the device (no RTKit on a headless box).
if [[ $(ulimit -r) != unlimited && $(ulimit -r) -lt 90 ]]; then
  sudo prlimit --pid $$ --rtprio=95:95 --memlock=unlimited:unlimited
fi
echo "rtprio limit: $(ulimit -r)" | tee "$out/environment.txt"
nproc | sed 's/^/cpus: /' | tee -a "$out/environment.txt"
pipewire --version | tee -a "$out/environment.txt"

export XDG_RUNTIME_DIR=$work PIPEWIRE_RUNTIME_DIR=$work PIPEWIRE_REMOTE=pipewire-0
python3 "$here/audio_graph_check.py" fixtures "$work" "$((seconds + 10))"

pipewire -c "$here/audio-graph/pipewire.conf" > "$out/pipewire.log" 2>&1 & pids+=($!)
for _ in $(seq 100); do [[ -S $work/pipewire-0 ]] && break; sleep 0.1; done
[[ -S $work/pipewire-0 ]] || { cat "$out/pipewire.log"; exit 1; }

"$bin" --rt-priority 80 --input mic --input hdmi_l --input hdmi_r \
  --output pa_l --output pa_r --output program_l --output program_r \
  --route mic=pa_l --route mic=pa_r --route mic=program_l --route mic=program_r \
  --route hdmi_l=program_l --route hdmi_r=program_r \
  > "$out/stats.jsonl" 2> "$out/stephania-audio.log" & node=$!; pids+=($node)

if [[ $encoder != - ]]; then
  # 1080p30 x264 as fast as it goes: every core busy, harsher than the
  # paced encode on the device.
  ffmpeg -v error -y -f lavfi -i 'testsrc2=size=1920x1080:rate=30' -frames:v 120 -pix_fmt yuyv422 -f rawvideo "$work/input.yuv"
  STEPHANIA_CI_SOAK=1 "$encoder" "$work/input.yuv" /dev/null 100000000 6000 veryfast /dev/null > "$out/encoder.log" 2>&1 & pids+=($!)
  echo "load: stephania-ci-encode 1080p30 veryfast, unpaced" | tee -a "$out/environment.txt"
fi

# Recorder ports, all written in the same cycle: the mic and hdmi_l
# sources themselves, then the node's pa_l, pa_r and program_l.
"$probe" record --name ci.rec --rt-priority 70 --out "$out/recording.wav" --max-seconds "$((seconds + 10))" \
  src_mic src_hdmi_l pa_l pa_r program_l > "$out/rec-stats.jsonl" 2> "$out/rec.log" & rec=$!; pids+=($rec)
"$probe" play --name ci.player --rt-priority 70 "$work/mic.wav=mic" "$work/hdmi.wav=hdmi_l,hdmi_r" \
  > "$out/player-stats.jsonl" 2> "$out/player.log" & player=$!; pids+=($player)

port() { # node, direction (-o|-i), port name pattern
  local p
  for _ in $(seq 100); do
    p=$(pw-link "$2" | grep -E "^$1:$3\$" | head -1 || true)
    [[ -n $p ]] && { echo "$p"; return; }
    sleep 0.05
  done
  echo "port $1:$3 did not appear" >&2; pw-link -o -i >&2; exit 1
}
links=(
  "$(port ci.player -o mic)" "$(port stephania.audio -i mic)"
  "$(port ci.player -o hdmi_l)" "$(port stephania.audio -i hdmi_l)"
  "$(port ci.player -o hdmi_r)" "$(port stephania.audio -i hdmi_r)"
  "$(port ci.player -o mic)" "$(port ci.rec -i src_mic)"
  "$(port ci.player -o hdmi_l)" "$(port ci.rec -i src_hdmi_l)"
  "$(port stephania.audio -o pa_l)" "$(port ci.rec -i pa_l)"
  "$(port stephania.audio -o pa_r)" "$(port ci.rec -i pa_r)"
  "$(port stephania.audio -o program_l)" "$(port ci.rec -i program_l)"
)
for ((i = 0; i < ${#links[@]}; i += 2)); do pw-link "${links[i]}" "${links[i+1]}"; done
pw-link -l > "$out/links.txt"

# Judge the steady state only: from one second after the last link (the
# graph has settled) until just before teardown (which reconfigures it).
sleep 1
first=$(wc -l < "$out/stats.jsonl")
sleep "$seconds"
last=$(wc -l < "$out/stats.jsonl")
echo "$first $last" > "$out/window.txt"
kill -INT "$rec"; wait "$rec" || { echo "recorder failed"; cat "$out/rec.log"; exit 1; }
kill -TERM "$player"; wait "$player" || true
kill -TERM "$node"; wait "$node" || { echo "stephania-audio exited with an error"; cat "$out/stephania-audio.log"; exit 1; }
python3 "$here/audio_graph_check.py" check "$out" "$seconds"
