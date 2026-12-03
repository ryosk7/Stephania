# Observability (metrics and activity log)

Implements the first part of docs/MASTER-ARCHITECTURE.md §28: one place on
the device to see how it is doing and what happened, to find bottlenecks
and check optimisations. Nothing leaves the device; Studio (Diagnostics)
and `stephctl` read it through the management API.

## What is collected
`services/control/lib/telemetry.rb` samples every second, from files only
(no subprocess except `df`, once a minute):

| Metric | Source |
|---|---|
| `cpu.percent` | `/proc/stat` (all cores, busy share between two samples) |
| `cpu.temperature_c` | `/sys/class/thermal/thermal_zone0/temp` |
| `cpu.freq_mhz` | `cpu0/cpufreq/scaling_cur_freq` |
| `cpu.throttled` | firmware `get_throttled` (bits now: 0x1 under-voltage, 0x2 frequency capped, 0x4 throttled, 0x8 soft temperature limit) |
| `load.1m` | `/proc/loadavg` |
| `mem.available_bytes`, `mem.used_percent` | `/proc/meminfo` |
| `net.<iface>.rx_bps`, `tx_bps` | `/proc/net/dev` (Ethernet and Wi-Fi interfaces) |
| `wifi.signal_dbm` | `/proc/net/wireless` |
| `service.<unit>.memory_bytes`, `cpu_percent` | cgroup v2 `memory.current`, `cpu.stat` of each Stephania service |
| `disk.data_free_bytes` | `df` of `/data` |

A metric whose source is missing is left out, never estimated (§1: no
fabricated metrics). Counters become rates between two samples, so the
first sample after a start has no rates.

The **activity log** is every event of the event stream (`GET /api/v1/events`)
except meters: stream state changes, engine restarts, scene changes,
maintenance windows and certificates, updates, output changes.

## Where it is kept
- The last hour at 1 s: RAM only, so nothing is written to the SD card
  every second.
- 10 s averages and maxima for 24 hours, 60 s ones for 30 days, and the
  activity log (30 days, at most 20000 entries): `telemetry.db` next to
  the control database on the data partition. It is a separate file so
  update snapshots (docs/UPDATE.md) neither copy nor roll it back.

## Reading it
- `GET /api/v1/telemetry`: latest sample with units (any account).
- `GET /api/v1/telemetry/series?metrics=a,b&range=1h`: history, at most
  720 points per metric (any account).
- `GET /api/v1/activity`: newest first, `before` pages, `kind` filters by
  prefix (admins: it shows who did what from where).
- Studio → Diagnostics; `stephctl metrics`, `stephctl activity`
  (docs/MAINTENANCE.md).

## Not yet
- Pipeline metrics from the engine (capture and output fps, dropped
  frames, encoder time, bitrate, RTMPS round-trip time; §28): the engine
  measures some of them but only logs them as text. Next: an IPC
  `metrics.snapshot` sampled with the rest.
- Persistent, size-bounded journal (logs are in RAM and lost at reboot).
- Export (OpenTelemetry) to an external service: not planned for now.
