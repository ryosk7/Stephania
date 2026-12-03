// Diagnostics (docs/OBSERVABILITY.md): the device's own metrics now, their
// history, and the activity log. Everything is read from the device; a
// metric the device does not measure is shown as not measured.
import {TriangleAlert} from 'lucide-react';
import React, {useEffect, useRef, useState} from 'react';
import {ApiError, type ActivityEntry, type TelemetryNow, type TelemetryRange} from './api/client';
import {useStudio} from './studio-context';
import {
  ACTIVITY_FILTERS, RANGES, axisTicks, chunk, compactData, dynamicMetrics, formatValue, linePath, nearest, refreshMs,
  throttleState, ticks, toPoints, xOf, yAxis, yOf, type Frame, type Point,
} from './telemetry';

type Api = ReturnType<typeof useStudio>['api'];
const card = 'rounded-card border border-border bg-surface p-4';

/** Runs `task` now and every `ms` while mounted (skipped while the tab is
 * hidden or the previous run is still going). `alive()` turns false once the
 * inputs change, so a late answer never overwrites a newer one. */
function usePoll(task: (alive: () => boolean) => Promise<void>, ms: number, deps: readonly unknown[]) {
  useEffect(() => {
    let alive = true;
    let busy = false;
    const tick = () => {
      if (busy || document.hidden) return;
      busy = true;
      void task(() => alive).finally(() => { busy = false; });
    };
    tick();
    const timer = setInterval(tick, ms);
    return () => { alive = false; clearInterval(timer); };
  }, [ms, ...deps]);
}

const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e));

export function Diagnostics() {
  const {api} = useStudio();
  return (
    <div data-testid="diagnostics" className="flex flex-col gap-3">
      <CurrentTiles api={api}/>
      <History api={api}/>
      <ActivityLog api={api}/>
    </div>
  );
}

const TILES = [
  {metric: 'cpu.percent', label: 'CPU'},
  {metric: 'cpu.temperature_c', label: 'Temperature'},
  {metric: 'cpu.freq_mhz', label: 'Clock'},
  {metric: 'mem.used_percent', label: 'Memory used'},
  {metric: 'wifi.signal_dbm', label: 'Wi-Fi signal'},
  {metric: 'disk.data_free_bytes', label: 'Data free'},
] as const;

function CurrentTiles({api}: {api: Api}) {
  const [now, setNow] = useState<TelemetryNow>();
  const [error, setError] = useState<string>();
  usePoll(async alive => {
    try {
      const r = await api.telemetry();
      if (alive()) { setNow(r); setError(undefined); }
    } catch (e) {
      if (alive()) setError(errorText(e));
    }
  }, 2_000, []);

  const m = now?.metrics ?? {};
  const value = (name: string) => {
    const x = m[name];
    return x ? formatValue(x.value, x.unit) : now ? 'not measured' : '…';
  };
  const sub: Partial<Record<string, string>> = {
    'cpu.percent': m['load.1m'] ? 'load ' + formatValue(m['load.1m'].value, '') : undefined,
    'mem.used_percent': m['mem.available_bytes'] ? formatValue(m['mem.available_bytes'].value, 'B') + ' available' : undefined,
  };
  const throttled = m['cpu.throttled'];
  const th = throttled ? throttleState(throttled.value) : undefined;
  return (
    <section aria-label="current metrics" className={card}>
      <h2 className="mt-0">Device now</h2>
      {error && <p className="m-0 text-sm text-warning" data-testid="telemetry-error">Metrics unavailable: {error}</p>}
      <ul className="m-0 grid list-none grid-cols-[repeat(auto-fill,minmax(150px,1fr))] gap-2 p-0">
        {TILES.map(t => (
          <li key={t.metric} data-testid={'tile-' + t.metric} className="rounded-control bg-fill px-3 py-2">
            <div className="text-xs text-secondary">{t.label}</div>
            <div className="text-xl font-semibold tabular-nums">{value(t.metric)}</div>
            {sub[t.metric] && <div className="text-xs text-secondary">{sub[t.metric]}</div>}
          </li>
        ))}
        <li data-testid="tile-cpu.throttled" className={'rounded-control px-3 py-2 ' + (th?.now.length ? 'bg-warning/15' : 'bg-fill')}>
          <div className="text-xs text-secondary">Throttling</div>
          {!th ? <div className="text-xl font-semibold">{now ? 'not measured' : '…'}</div>
            : th.now.length ? (
              <div className="flex items-start gap-1.5 font-semibold text-warning">
                <TriangleAlert size={18} aria-hidden className="mt-0.5 shrink-0"/>
                <span>{th.now.join(', ')}</span>
              </div>
            ) : <div className="text-xl font-semibold">None</div>}
          {th && th.sinceBoot.length > 0 && <div className="text-xs text-secondary">Since boot: {th.sinceBoot.join(', ')}</div>}
        </li>
      </ul>
    </section>
  );
}

const BASE = ['cpu.percent', 'cpu.temperature_c', 'mem.used_percent'] as const;
type SeriesData = {step: number; from: number; to: number; points: Record<string, Point[]>};
type Line = {metric: string; label: string};
type ChartSpec = {title: string; unit: string; lines: Line[]};

function chartSpecs(available: readonly string[]): ChartSpec[] {
  const {interfaces, services} = dynamicMetrics(available);
  return [
    {title: 'CPU', unit: '%', lines: [{metric: 'cpu.percent', label: 'CPU'}]},
    {title: 'Temperature', unit: '°C', lines: [{metric: 'cpu.temperature_c', label: 'SoC'}]},
    {title: 'Memory used', unit: '%', lines: [{metric: 'mem.used_percent', label: 'Memory'}]},
    ...interfaces.map(i => ({title: `Network ${i}`, unit: 'B/s', lines: [
      {metric: `net.${i}.rx_bps`, label: 'received'}, {metric: `net.${i}.tx_bps`, label: 'sent'},
    ]})),
    ...(services.length ? [
      {title: 'Service CPU (of one core)', unit: '%', lines: services.map(s => ({metric: `service.${s}.cpu_percent`, label: s}))},
      {title: 'Service memory', unit: 'B', lines: services.map(s => ({metric: `service.${s}.memory_bytes`, label: s}))},
    ] : []),
  ];
}

function History({api}: {api: Api}) {
  const [range, setRange] = useState<TelemetryRange>('1h');
  const [available, setAvailable] = useState<string[]>([]);
  const [data, setData] = useState<SeriesData>();
  const [error, setError] = useState<string>();
  const specs = chartSpecs(available);
  const metrics = [...new Set([...BASE, ...specs.flatMap(s => s.lines.map(l => l.metric))])];

  usePoll(async alive => {
    try {
      const parts = await Promise.all(chunk(metrics, 16).map(names => api.telemetrySeries(names, range)));
      if (!alive()) return;
      const first = parts[0]!;
      const points: Record<string, Point[]> = {};
      for (const p of parts) for (const [name, raw] of Object.entries(p.series)) points[name] = toPoints(raw);
      setData({step: first.step, from: first.from, to: first.to, points});
      setError(undefined);
      // New interfaces or services: the changed list re-runs this poll at once.
      const next = [...first.available].sort();
      setAvailable(cur => (cur.join() === next.join() ? cur : next));
    } catch (e) {
      if (alive()) setError(errorText(e));
    }
  }, refreshMs(range), [range, metrics.join()]);

  return (
    <section aria-label="history" className={card}>
      <div className="flex flex-wrap items-center gap-2">
        <h2 className="m-0 flex-1">History</h2>
        <div role="group" aria-label="range" className="flex flex-wrap">
          {RANGES.map(r => <button key={r} aria-pressed={range === r} onClick={() => setRange(r)}>{r}</button>)}
        </div>
      </div>
      {error && <p className="m-0 text-sm text-warning" data-testid="series-error">History unavailable: {error}</p>}
      <div className="mt-2 grid grid-cols-[repeat(auto-fill,minmax(320px,1fr))] gap-3">
        {data && specs.map(s => <Chart key={s.title} spec={s} data={data} range={range}/>)}
      </div>
    </section>
  );
}

const W = 480;
const H = 160;
const PAD = {left: 64, right: 8, top: 8, bottom: 22};

function timeLabel(ts: number, range: TelemetryRange): string {
  const d = new Date(ts * 1000);
  return range === '7d' || range === '30d'
    ? d.toLocaleDateString(undefined, {month: 'numeric', day: 'numeric'})
    : d.toLocaleTimeString(undefined, {hour: '2-digit', minute: '2-digit'});
}

function Chart({spec, data, range}: {spec: ChartSpec; data: SeriesData; range: TelemetryRange}) {
  const svg = useRef<SVGSVGElement>(null);
  const [hoverTs, setHoverTs] = useState<number>();
  const lines = spec.lines.map((l, i) => ({...l, color: `var(--series-${(i % 8) + 1})`, points: data.points[l.metric] ?? []}));
  const all = lines.flatMap(l => l.points.flatMap(p => [p.avg, p.max]));
  const axis = yAxis(all, spec.unit);
  const f: Frame = {from: data.from, to: data.to, yMin: axis.min, yMax: axis.max, width: W - PAD.left - PAD.right, height: H - PAD.top - PAD.bottom};
  const empty = lines.every(l => l.points.length === 0);

  function move(e: React.PointerEvent<SVGSVGElement>) {
    const box = svg.current?.getBoundingClientRect();
    if (!box || box.width === 0) return;
    const x = ((e.clientX - box.left) / box.width) * W - PAD.left;
    setHoverTs(f.from + (Math.min(Math.max(x, 0), f.width) / f.width) * (f.to - f.from));
  }
  // Values at the pointer, or the latest ones.
  const readout = lines.map(l => ({...l, point: hoverTs === undefined ? l.points.at(-1) : nearest(l.points, hoverTs)}));
  const shownTs = readout.find(r => r.point)?.point?.ts;
  const summary = readout.map(r => `${r.label} ${r.point ? formatValue(r.point.avg, spec.unit) : 'no data'}`).join(', ');

  return (
    <figure className="m-0 flex flex-col gap-1" data-testid={'chart-' + spec.title}>
      <figcaption className="flex flex-wrap items-baseline gap-x-2 text-sm">
        <span className="font-semibold">{spec.title}</span>
        <span className="text-xs text-secondary">{shownTs === undefined ? '' : (hoverTs === undefined ? 'latest · ' : '') + new Date(shownTs * 1000).toLocaleString()}</span>
      </figcaption>
      <ul className="m-0 flex list-none flex-wrap gap-x-3 gap-y-0.5 p-0 text-xs" aria-live="off">
        {readout.map(r => (
          <li key={r.metric} className="flex items-center gap-1">
            <svg width="12" height="4" aria-hidden><rect width="12" height="4" rx="2" fill={r.color}/></svg>
            <span className="text-secondary">{r.label}</span>
            <span className="tabular-nums">{r.point ? formatValue(r.point.avg, spec.unit) : '–'}</span>
            {r.point && r.point.max !== r.point.avg && <span className="text-secondary tabular-nums">(max {formatValue(r.point.max, spec.unit)})</span>}
          </li>
        ))}
      </ul>
      <svg ref={svg} viewBox={`0 0 ${W} ${H}`} className="w-full touch-none select-none" role="img"
        aria-label={`${spec.title}, ${range}: ${empty ? 'no data' : summary}`}
        onPointerMove={move} onPointerLeave={() => setHoverTs(undefined)}>
        <g transform={`translate(${PAD.left} ${PAD.top})`} fontSize="11">
          {axisTicks(axis).map(v => (
            <g key={v}>
              <line x1={0} x2={f.width} y1={yOf(f, v)} y2={yOf(f, v)} stroke="var(--border)"/>
              <text x={-6} y={yOf(f, v)} dy="0.35em" textAnchor="end" fill="var(--secondary)">{formatValue(v, spec.unit)}</text>
            </g>
          ))}
          {ticks(f.from, f.to, 3).map((ts, i) => (
            <text key={ts} x={xOf(f, ts)} y={f.height + 16} textAnchor={i === 0 ? 'start' : i === 3 ? 'end' : 'middle'} fill="var(--secondary)">{timeLabel(ts, range)}</text>
          ))}
          {lines.map(l => (
            <g key={l.metric} fill="none" stroke={l.color} strokeLinejoin="round" strokeLinecap="round">
              <path d={linePath(l.points, 'max', f, data.step)} strokeWidth={1} strokeOpacity={0.4}/>
              <path d={linePath(l.points, 'avg', f, data.step)} strokeWidth={2}/>
            </g>
          ))}
          {empty && <text x={f.width / 2} y={f.height / 2} textAnchor="middle" fill="var(--secondary)">No data in this range</text>}
          {hoverTs !== undefined && shownTs !== undefined && (
            <line x1={xOf(f, shownTs)} x2={xOf(f, shownTs)} y1={0} y2={f.height} stroke="var(--secondary)" strokeDasharray="3 3"/>
          )}
        </g>
      </svg>
    </figure>
  );
}

const PAGE = 50;

function ActivityLog({api}: {api: Api}) {
  const [filter, setFilter] = useState<string | undefined>(undefined);
  const [entries, setEntries] = useState<ActivityEntry[]>([]);
  const [state, setState] = useState<'loading' | 'ready' | 'forbidden' | {error: string}>('loading');
  const [more, setMore] = useState(false);
  const [busy, setBusy] = useState(false);
  const generation = useRef(0);

  async function load(before?: number) {
    const gen = generation.current;
    setBusy(true);
    try {
      const r = await api.activity({limit: PAGE, before, kind: filter});
      if (gen !== generation.current) return;
      setEntries(cur => (before === undefined ? r.entries : [...cur, ...r.entries]));
      setMore(r.entries.length === PAGE);
      setState('ready');
    } catch (e) {
      if (gen !== generation.current) return;
      setState(e instanceof ApiError && e.status === 403 && e.code === 'forbidden_role' ? 'forbidden' : {error: errorText(e)});
    } finally {
      if (gen === generation.current) setBusy(false);
    }
  }
  useEffect(() => {
    generation.current += 1;
    setState('loading');
    void load();
  }, [filter]);

  return (
    <section aria-label="activity" className={card}>
      <div className="flex flex-wrap items-center gap-2">
        <h2 className="m-0 flex-1">Activity</h2>
        {state !== 'forbidden' && (
          <div role="group" aria-label="kind" className="flex flex-wrap">
            {ACTIVITY_FILTERS.map(k => <button key={k.label} aria-pressed={filter === k.prefix} onClick={() => setFilter(k.prefix)}>{k.label}</button>)}
          </div>
        )}
      </div>
      {state === 'forbidden' ? <p className="mb-0 text-sm text-secondary" data-testid="activity-forbidden">The activity log is visible to admins only.</p> : <>
        {typeof state === 'object' && <p className="m-0 text-sm text-warning" data-testid="activity-error">Activity unavailable: {state.error}</p>}
        {state === 'ready' && entries.length === 0 && <p className="mb-0 text-sm text-secondary">Nothing recorded yet.</p>}
        <ol className="m-0 list-none p-0" data-testid="activity-list">
          {entries.map(e => (
            <li key={e.id} className="flex flex-wrap items-baseline gap-x-3 border-b border-border py-1.5 text-sm">
              <time dateTime={new Date(e.ts * 1000).toISOString()} className="text-secondary tabular-nums">{new Date(e.ts * 1000).toLocaleString()}</time>
              <span className="font-mono">{e.kind}</span>
              <span className="min-w-48 flex-1 break-words font-mono text-xs text-secondary">{compactData(e.data)}</span>
            </li>
          ))}
        </ol>
        {more && <button disabled={busy} onClick={() => void load(entries.at(-1)?.id)}>Load older</button>}
      </>}
    </section>
  );
}
