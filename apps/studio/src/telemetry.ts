// Pure helpers for the Diagnostics page (docs/OBSERVABILITY.md): throttling
// flags in words, unit formatting, chart geometry and refresh timing. No
// React and no I/O here, so every rule is unit tested.
import type {TelemetryRange} from './api/client';

export const RANGES = ['15m', '1h', '6h', '24h', '7d', '30d'] as const satisfies readonly TelemetryRange[];

/** Prefix filters for the activity log; `undefined` lists every kind. */
export const ACTIVITY_FILTERS = [
  {label: 'All', prefix: undefined},
  {label: 'Stream', prefix: 'stream.'},
  {label: 'Maintenance', prefix: 'maintenance.'},
  {label: 'System', prefix: 'system.'},
  {label: 'Engine', prefix: 'engine.'},
] as const;

/** Series up to 1 h come from the 1 s samples in RAM: refresh often. Longer
 * ranges come from 10 s / 60 s buckets: a minute is enough. */
export function refreshMs(range: TelemetryRange): number {
  return range === '15m' || range === '1h' ? 5_000 : 60_000;
}

// Firmware get_throttled: low bits are the state now, bits 16-19 whether it
// happened since boot.
const THROTTLE_FLAGS: readonly [number, string][] = [
  [0x1, 'under-voltage'],
  [0x2, 'frequency capped'],
  [0x4, 'throttled'],
  [0x8, 'soft temperature limit'],
];

export type ThrottleState = {now: string[]; sinceBoot: string[]};

export function throttleState(bits: number): ThrottleState {
  const words = (shift: number) => THROTTLE_FLAGS.filter(([bit]) => (bits & (bit << shift)) !== 0).map(([, w]) => w);
  return {now: words(0), sinceBoot: words(16)};
}

/** One decimal at most, without a trailing ".0". */
function short(v: number): string {
  return String(Math.round(v * 10) / 10);
}

const BYTE_UNITS = ['B', 'KiB', 'MiB', 'GiB', 'TiB'] as const;

export function formatBytes(n: number): string {
  let v = Math.abs(n);
  let i = 0;
  while (v >= 1024 && i < BYTE_UNITS.length - 1) { v /= 1024; i += 1; }
  const digits = i === 0 || v >= 10 ? 0 : 1;
  return `${n < 0 ? '-' : ''}${v.toFixed(digits)} ${BYTE_UNITS[i]}`;
}

/** A metric value with the unit the server reported for it. */
export function formatValue(value: number, unit: string | null): string {
  switch (unit) {
    case 'B': return formatBytes(value);
    case 'B/s': return formatBytes(value) + '/s';
    case 'MHz': case 'dBm': return `${Math.round(value)} ${unit}`;
    case '%': case '°C': return `${short(value)} ${unit}`;
    case null: case '': case 'bits': return short(value);
    default: return `${short(value)} ${unit}`;
  }
}

export type Point = {ts: number; avg: number; max: number};

/** `[[ts, avg, max], ...]` from the API; malformed rows are dropped. */
export function toPoints(raw: readonly (readonly number[])[] | undefined): Point[] {
  const out: Point[] = [];
  for (const r of raw ?? []) {
    const [ts, avg, max] = r;
    if (r.length === 3 && Number.isFinite(ts) && Number.isFinite(avg) && Number.isFinite(max)) out.push({ts: ts!, avg: avg!, max: max!});
  }
  return out;
}

/** Smallest 1, 2 or 5 × 10^n at least `raw`; with `binary`, of the
 * largest power of 1024 below it (so byte axes read 50 MiB, not 47.7 MiB). */
export function niceStep(raw: number, binary = false): number {
  if (!(raw > 0)) return 1;
  let scale = 1;
  while (binary && scale * 1024 <= raw) scale *= 1024;
  const r = raw / scale;
  const p = 10 ** Math.floor(Math.log10(r));
  const m = [1, 2, 5, 10].find(x => x * p >= r * (1 - 1e-12)) ?? 10;
  return Math.max(binary ? 1 : 0, m * p * scale);
}

export type Axis = {min: number; max: number; step: number};

/** Y axis for one chart, on whole steps. Amounts (bytes, rates, percent)
 * start at zero and percent shows at least 0-100; temperature and signal
 * strength fit the data, at least 10 units tall. */
export function yAxis(values: readonly number[], unit: string | null): Axis {
  const finite = values.filter(Number.isFinite);
  let lo = finite.length ? Math.min(...finite) : 0;
  let hi = finite.length ? Math.max(...finite) : 0;
  if (unit === '°C' || unit === 'dBm') {
    hi = Math.max(hi, lo + 10);
  } else {
    lo = Math.min(0, lo);
    if (unit === '%') hi = Math.max(hi, 100);
  }
  if (hi <= lo) hi = lo + 1;
  const step = niceStep((hi - lo) / 5, unit === 'B' || unit === 'B/s');
  return {min: Math.floor(lo / step) * step, max: Math.ceil(hi / step) * step, step};
}

/** Tick values of an axis, both ends included. */
export function axisTicks(a: Axis): number[] {
  const n = Math.round((a.max - a.min) / a.step);
  return Array.from({length: n + 1}, (_, i) => a.min + i * a.step);
}

/** `count + 1` evenly spaced values from `min` to `max`. */
export function ticks(min: number, max: number, count = 4): number[] {
  return Array.from({length: count + 1}, (_, i) => min + ((max - min) * i) / count);
}

export type Frame = {from: number; to: number; yMin: number; yMax: number; width: number; height: number};

export function xOf(f: Frame, ts: number): number {
  return f.to === f.from ? 0 : ((ts - f.from) / (f.to - f.from)) * f.width;
}

export function yOf(f: Frame, v: number): number {
  const clamped = Math.min(f.yMax, Math.max(f.yMin, v));
  return f.yMax === f.yMin ? f.height : f.height - ((clamped - f.yMin) / (f.yMax - f.yMin)) * f.height;
}

/**
 * SVG path through `points` (sorted by time). A gap longer than three steps
 * (no samples: the device was off or the metric absent) starts a new
 * segment instead of drawing a line across it.
 */
export function linePath(points: readonly Point[], field: 'avg' | 'max', f: Frame, step: number): string {
  let d = '';
  let prev: number | undefined;
  for (const p of points) {
    const cmd = prev === undefined || p.ts - prev > 3 * Math.max(1, step) ? 'M' : 'L';
    d += `${d ? ' ' : ''}${cmd}${xOf(f, p.ts).toFixed(1)} ${yOf(f, p[field]).toFixed(1)}`;
    prev = p.ts;
  }
  return d;
}

/** The point closest in time to `ts`, or undefined for an empty series. */
export function nearest(points: readonly Point[], ts: number): Point | undefined {
  let best: Point | undefined;
  for (const p of points) if (!best || Math.abs(p.ts - ts) < Math.abs(best.ts - ts)) best = p;
  return best;
}

const NET = /^net\.([a-z0-9]+)\.(rx|tx)_bps$/;
const SERVICE = /^service\.([a-z-]+)\.(memory_bytes|cpu_percent)$/;

/** Interfaces and services that have data, from the `available` list. */
export function dynamicMetrics(available: readonly string[]): {interfaces: string[]; services: string[]} {
  const interfaces = new Set<string>();
  const services = new Set<string>();
  for (const name of available) {
    const n = NET.exec(name);
    if (n) interfaces.add(n[1]!);
    const s = SERVICE.exec(name);
    if (s) services.add(s[1]!);
  }
  return {interfaces: [...interfaces].sort(), services: [...services].sort()};
}

/** Fixed-size groups (the series endpoint takes at most 16 names). */
export function chunk<T>(xs: readonly T[], size: number): T[][] {
  const out: T[][] = [];
  for (let i = 0; i < xs.length; i += size) out.push(xs.slice(i, i + size));
  return out;
}

/** Activity data on one line: `key=value` pairs, nested values as JSON. */
export function compactData(data: Readonly<Record<string, unknown>>, max = 200): string {
  const text = Object.entries(data)
    .map(([k, v]) => `${k}=${typeof v === 'string' ? v : JSON.stringify(v) ?? String(v)}`)
    .join(' ');
  return text.length > max ? text.slice(0, max - 1) + '…' : text;
}
