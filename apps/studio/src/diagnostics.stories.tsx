import type {Meta, StoryObj} from '@storybook/react-vite';
import {ApiError, type TelemetryNow, type TelemetrySeries} from './api/client';
import {Diagnostics} from './diagnostics';
import {initialLive} from './live';
import {StudioContext, type StudioContextValue} from './studio-context';

// Story fixtures: deterministic curves, not device measurements.
const NOW = 1_764_000_000;
const SPAN: Record<string, number> = {'15m': 900, '1h': 3600, '6h': 21_600, '24h': 86_400, '7d': 604_800, '30d': 2_592_000};
const SERVICES = ['stephania', 'stephania-control', 'stephania-phone'];
const BASE: Record<string, [number, string | null]> = {
  'cpu.percent': [38, '%'], 'cpu.temperature_c': [58, '°C'], 'cpu.freq_mhz': [1800, 'MHz'], 'load.1m': [1.2, ''],
  'mem.used_percent': [46, '%'], 'mem.available_bytes': [2.1e9, 'B'], 'disk.data_free_bytes': [21e9, 'B'], 'wifi.signal_dbm': [-61, 'dBm'],
  'net.wlan0.rx_bps': [40_000, 'B/s'], 'net.wlan0.tx_bps': [750_000, 'B/s'],
  ...Object.fromEntries(SERVICES.flatMap((s, i) => [
    [`service.${s}.cpu_percent`, [60 / (i + 1), '%']], [`service.${s}.memory_bytes`, [180e6 / (i + 1), 'B']],
  ])),
};

function now(throttled: number): TelemetryNow {
  const metrics: TelemetryNow['metrics'] = {};
  for (const [name, [value, unit]] of Object.entries(BASE)) metrics[name] = {value, unit, description: null};
  metrics['cpu.throttled'] = {value: throttled, unit: 'bits', description: null};
  return {at: NOW, metrics};
}

function series(metrics: readonly string[], range: string): TelemetrySeries {
  const span = SPAN[range] ?? 3600;
  const step = Math.max(1, Math.ceil(span / 240));
  const out: TelemetrySeries['series'] = {};
  metrics.forEach((m, k) => {
    const base = BASE[m]?.[0] ?? 0;
    const pts: number[][] = [];
    for (let ts = NOW - span; ts <= NOW; ts += step) {
      // A gap in the middle shows how missing samples look.
      if (Math.abs(ts - (NOW - span / 2)) < span / 30) continue;
      const avg = base * (1 + 0.25 * Math.sin(ts / (span / 6) + k));
      pts.push([ts, avg, avg * 1.15]);
    }
    out[m] = pts;
  });
  return {step, from: NOW - span, to: NOW, series: out, available: Object.keys(BASE)};
}

const entries = Array.from({length: 6}, (_, i) => ({
  id: 100 - i, ts: NOW - i * 420,
  kind: ['stream.state', 'engine.restarted', 'maintenance.window', 'system.update', 'stream.state', 'output.changed'][i]!,
  data: i % 2 ? {by: 'olga', from: '192.168.1.20'} : {state: 'native_worker_active', scene: {id: 'talk', revision: 3}},
}));

function context(role: 'admin' | 'operator', throttled: number): StudioContextValue {
  const api = {
    telemetry: async () => now(throttled),
    telemetrySeries: async (m: readonly string[], range: string) => series(m, range),
    activity: async () => {
      if (role === 'operator') throw new ApiError(403, 'forbidden_role', 'operators cannot do this');
      return {entries};
    },
  };
  return {
    api: api as unknown as StudioContextValue['api'],
    me: {kind: 'user', username: 'olga', role} as StudioContextValue['me'],
    live: initialLive, conn: 'open', canEdit: role === 'admin', onMessage: () => {}, logout: () => {},
  };
}

const meta = {title: 'Pages/Diagnostics', component: Diagnostics} satisfies Meta<typeof Diagnostics>;
export default meta;
type Story = StoryObj<typeof meta>;
export const Admin: Story = {decorators: [Story => <StudioContext value={context('admin', 0x20000)}><Story/></StudioContext>]};
export const Throttled: Story = {decorators: [Story => <StudioContext value={context('admin', 0x50005)}><Story/></StudioContext>]};
export const Operator: Story = {decorators: [Story => <StudioContext value={context('operator', 0)}><Story/></StudioContext>]};
