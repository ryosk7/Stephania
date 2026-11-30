#!/usr/bin/env python3
"""Fixtures and verdict for ci/audio-graph.sh (docs/AUDIO.md "Venue audio").

  audio_graph_check.py fixtures <dir> <seconds>   write mic.wav and hdmi.wav
  audio_graph_check.py check <out-dir> <seconds>  analyse recording.wav and
                                                  stats.jsonl; write summary.md

The recorder took the sources and the node outputs in the same graph cycle,
so a correct node reproduces them sample for sample at lag 0:
  pa_l = pa_r = mic            (no HDMI on the PA, no added latency)
  program_l   = mic + hdmi_l
Any missed or late cycle in the window would break that equality, and the
node's counters must also show none.
"""
import json
import math
import random
import struct
import sys
import wave

RATE = 48000
QUANTUM = 128
MIC_DBFS = -20.0
HDMI_DBFS = -18.0
TOLERANCE = 2  # s16 LSB: float sum of two s16 inputs, rounded once


def write_wav(path, channels, frames):
    with wave.open(path, "wb") as w:
        w.setnchannels(channels)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(b"".join(struct.pack(f"<{channels}h", *f) for f in frames))


def fixtures(directory, seconds):
    n = int(seconds) * RATE
    rng = random.Random(126)
    # Mic: band-limited noise (unique at every lag, so any offset shows).
    amp = 32767 * 10 ** (MIC_DBFS / 20) * math.sqrt(3)
    write_wav(f"{directory}/mic.wav", 1, [(int(rng.uniform(-amp, amp)),) for _ in range(n)])
    hdmi_amp = 32767 * 10 ** (HDMI_DBFS / 20)
    write_wav(f"{directory}/hdmi.wav", 2, [
        (int(hdmi_amp * math.sin(2 * math.pi * 440 * i / RATE)), int(hdmi_amp * math.sin(2 * math.pi * 660 * i / RATE)))
        for i in range(n)])


def read_wav(path):
    with wave.open(path, "rb") as w:
        ch = w.getnchannels()
        assert w.getsampwidth() == 2 and w.getframerate() == RATE, "recording must be s16 48 kHz"
        raw = w.readframes(w.getnframes())
    data = struct.unpack(f"<{len(raw) // 2}h", raw)
    return [data[c::ch] for c in range(ch)]


def lag_of(ref, sig, start, span=4096, search=1024):
    """Lag (samples) that best aligns sig to ref around `start`, for diagnosis."""
    best, best_lag = -1.0, None
    seg = ref[start:start + span]
    for lag in range(-search, search + 1):
        s = sig[start + lag:start + lag + span]
        if len(s) < span:
            continue
        c = sum(a * b for a, b in zip(seg[::4], s[::4]))
        if c > best:
            best, best_lag = c, lag
    return best_lag


def dbfs(x):
    return 20 * math.log10(max(x, 1e-9) / 32768)


def goertzel(x, freq):
    k = 2 * math.cos(2 * math.pi * freq / RATE)
    s1 = s2 = 0.0
    for v in x:
        s1, s2 = v + k * s1 - s2, s1
    power = s1 * s1 + s2 * s2 - k * s1 * s2
    return math.sqrt(max(power, 0)) * 2 / len(x)


def check(out, seconds):
    ch = read_wav(f"{out}/recording.wav")
    assert len(ch) == 5, f"expected 5 channels, got {len(ch)}"
    mic, hdmi_l, pa_l, pa_r, prog_l = ch
    # Steady window: every link is up once all five channels carry signal.
    active = [next((i for i, v in enumerate(c) if v), None) for c in ch]
    failures = []
    if None in active:
        failures.append(f"silent channel(s) in the recording: first non-zero sample per channel {active}")
        start = end = 0
    else:
        start = max(active) + RATE // 2
        end = len(mic) - RATE // 4
    window = max(0, end - start)
    if window < (seconds - 3) * RATE:
        failures.append(f"steady window {window / RATE:.1f}s shorter than {seconds - 3}s")

    def worst(expected, got):
        return max((abs(e - g) for e, g in zip(expected[start:end], got[start:end])), default=0)

    pa_err = max(worst(mic, pa_l), worst(mic, pa_r))
    prog_err = worst([a + b for a, b in zip(mic, hdmi_l)], prog_l)
    lags = {}
    if pa_err > TOLERANCE or prog_err > TOLERANCE:
        mid = start + window // 2
        lags = {"pa_l": lag_of(mic, pa_l, mid), "program_l": lag_of(mic, prog_l, mid)}
        failures.append(f"outputs differ from sources (PA {pa_err} LSB, Program {prog_err} LSB); lags {lags}")
    seg = slice(start, min(end, start + RATE))
    hdmi_on_pa = dbfs(goertzel(pa_l[seg], 440))
    hdmi_on_program = dbfs(goertzel(prog_l[seg], 440))

    # Per-second snapshots: counters are cumulative, interval_* are maxima
    # of that second. The steady window is lines [first, last).
    lines = [json.loads(l) for l in open(f"{out}/stats.jsonl") if l.strip()]
    first, last = (int(x) for x in open(f"{out}/window.txt").read().split())
    steady = lines[first:last]
    stats = {}
    if len(steady) < seconds - 2:
        failures.append(f"only {len(steady)} stats snapshots in the {seconds}s window")
    else:
        base, end = lines[first - 1] if first else {k: 0 for k in steady[-1]}, steady[-1]
        stats = {k: end[k] - base[k] for k in ("cycles", "missed_cycles", "missed_frames", "late_cycles")}
        stats.update(quantum=end["quantum"], realtime=end["realtime"],
                     max_process_us=max(l["interval_process_us"] for l in steady),
                     max_cycle_us=max(l["interval_cycle_us"] for l in steady),
                     max_start_delay_us=max(l["interval_start_delay_us"] for l in steady))
        stats["setup_and_teardown"] = {k: lines[-1][k] - stats[k] for k in ("missed_cycles", "late_cycles")}
        if stats["quantum"] != QUANTUM:
            failures.append(f"graph quantum {stats['quantum']} != {QUANTUM}")
        if not stats["realtime"]:
            failures.append("data thread is not real-time (SCHED_FIFO/RR)")
        if stats["missed_cycles"]:
            failures.append(f"{stats['missed_cycles']} missed cycles ({stats['missed_frames']} frames)")
        if stats["late_cycles"]:
            failures.append(f"{stats['late_cycles']} late cycles (finished > {QUANTUM / RATE * 1000:.2f} ms after wake-up)")
        if stats["cycles"] < (len(steady) - 1) * RATE // QUANTUM:
            failures.append(f"only {stats['cycles']} cycles in {len(steady)}s")

    env = open(f"{out}/environment.txt").read().strip().splitlines()
    result = {
        "pass": not failures, "failures": failures, "window_seconds": round(window / RATE, 2),
        "pa_max_error_lsb": pa_err, "program_max_error_lsb": prog_err, "lags": lags,
        "hdmi_440hz_on_pa_dbfs": round(hdmi_on_pa, 1), "hdmi_440hz_on_program_dbfs": round(hdmi_on_program, 1),
        "added_latency_samples": 0 if pa_err <= TOLERANCE else lags.get("pa_l"),
        "stats": stats, "environment": env,
    }
    json.dump(result, open(f"{out}/result.json", "w"), indent=2)
    period_ms = QUANTUM / RATE * 1000
    summary = [
        "## Venue audio graph (stephania-audio on PipeWire)", "",
        f"- Environment: {', '.join(env)}",
        f"- Quantum: {stats.get('quantum')} frames ({period_ms:.2f} ms); data thread real-time: {stats.get('realtime')}",
        f"- Window compared sample by sample: {window / RATE:.1f} s",
        f"- PA = mic: max error {pa_err} LSB; Program = mic + HDMI: max error {prog_err} LSB (lag 0 ⇒ node adds no latency)",
        f"- HDMI 440 Hz on PA: {hdmi_on_pa:.1f} dBFS; on Program: {hdmi_on_program:.1f} dBFS",
        f"- Cycles: {stats.get('cycles')}, missed: {stats.get('missed_cycles')}, late: {stats.get('late_cycles')}",
        f"- Slowest cycle: driver wake-up → node start {stats.get('max_start_delay_us')} µs, node processing {stats.get('max_process_us')} µs, wake-up → done {stats.get('max_cycle_us')} µs (budget {period_ms * 1000:.0f} µs)",
        f"- Outside the window (graph setup/teardown): {stats.get('setup_and_teardown')}",
        "", "**PASS**" if not failures else "**FAIL**: " + "; ".join(failures), "",
    ]
    open(f"{out}/summary.md", "w").write("\n".join(summary))
    print("\n".join(summary))
    return 0 if not failures else 1


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "fixtures":
        fixtures(sys.argv[2], int(sys.argv[3]))
    elif len(sys.argv) == 4 and sys.argv[1] == "check":
        sys.exit(check(sys.argv[2], int(sys.argv[3])))
    else:
        sys.exit(__doc__)
