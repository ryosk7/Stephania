import {describe, expect, it} from 'vitest';
import {
  RANGES, axisTicks, chunk, compactData, dynamicMetrics, formatBytes, formatValue, linePath, nearest, niceStep, refreshMs,
  throttleState, ticks, toPoints, xOf, yAxis, yOf, type Frame,
} from './telemetry';

describe('throttleState', () => {
  it('reads nothing from 0', () => {
    expect(throttleState(0)).toEqual({now: [], sinceBoot: []});
  });
  it('decodes the current bits into words', () => {
    expect(throttleState(0x1).now).toEqual(['under-voltage']);
    expect(throttleState(0x5).now).toEqual(['under-voltage', 'throttled']);
    expect(throttleState(0xf).now).toEqual(['under-voltage', 'frequency capped', 'throttled', 'soft temperature limit']);
  });
  it('keeps "since boot" bits apart from the state now', () => {
    expect(throttleState(0x50000)).toEqual({now: [], sinceBoot: ['under-voltage', 'throttled']});
    expect(throttleState(0x20002)).toEqual({now: ['frequency capped'], sinceBoot: ['frequency capped']});
  });
});

describe('refreshMs', () => {
  it('refreshes ranges up to 1 h every 5 s and longer ones every minute', () => {
    expect(RANGES.map(refreshMs)).toEqual([5_000, 5_000, 60_000, 60_000, 60_000, 60_000]);
  });
});

describe('formatting', () => {
  it('formats bytes in binary units', () => {
    expect(formatBytes(0)).toBe('0 B');
    expect(formatBytes(1023)).toBe('1023 B');
    expect(formatBytes(1536)).toBe('1.5 KiB');
    expect(formatBytes(200 * 1024 * 1024)).toBe('200 MiB');
    expect(formatBytes(3.2 * 1024 ** 3)).toBe('3.2 GiB');
  });
  it('formats each unit the server reports', () => {
    expect(formatValue(42.25, '%')).toBe('42.3 %');
    expect(formatValue(50, '%')).toBe('50 %');
    expect(formatValue(61.04, '°C')).toBe('61 °C');
    expect(formatValue(1499.6, 'MHz')).toBe('1500 MHz');
    expect(formatValue(-61.4, 'dBm')).toBe('-61 dBm');
    expect(formatValue(2048, 'B')).toBe('2.0 KiB');
    expect(formatValue(12_500, 'B/s')).toBe('12 KiB/s');
    expect(formatValue(0.42, '')).toBe('0.4');
    expect(formatValue(3, null)).toBe('3');
  });
});

describe('series parsing and geometry', () => {
  const f: Frame = {from: 100, to: 200, yMin: 0, yMax: 50, width: 400, height: 100};

  it('keeps only well-formed [ts, avg, max] rows', () => {
    expect(toPoints([[1, 2, 3], [4, 5], [6, Number.NaN, 7], [8, 9, 10]])).toEqual([{ts: 1, avg: 2, max: 3}, {ts: 8, avg: 9, max: 10}]);
    expect(toPoints(undefined)).toEqual([]);
  });
  it('picks 1, 2 or 5 × 10^n steps, in powers of 1024 for bytes', () => {
    expect([0, 0.13, 1, 1.2, 2.2, 7, 12, 4300].map(r => niceStep(r))).toEqual([1, 0.2, 1, 2, 5, 10, 20, 5000]);
    const MiB = 1024 ** 2;
    expect(niceStep(40.4 * MiB, true)).toBe(50 * MiB);
    expect(niceStep(1500, true)).toBe(2048);
    expect(niceStep(0.2, true)).toBe(1);
  });
  it('builds axes on whole steps: amounts from zero, temperature and signal fitted', () => {
    expect(yAxis([12, 30], '%')).toEqual({min: 0, max: 100, step: 20});
    expect(yAxis([150], '%')).toEqual({min: 0, max: 150, step: 50});
    expect(yAxis([202 * 1024 ** 2], 'B')).toEqual({min: 0, max: 250 * 1024 ** 2, step: 50 * 1024 ** 2});
    expect(yAxis([], 'B/s')).toEqual({min: 0, max: 1, step: 1});
    expect(yAxis([44.5, 78.8], '°C')).toEqual({min: 40, max: 80, step: 10});
    expect(yAxis([-71, -58], 'dBm')).toEqual({min: -75, max: -55, step: 5});
    expect(yAxis([50, 50], '°C')).toEqual({min: 50, max: 60, step: 2});
    expect(axisTicks({min: 40, max: 80, step: 10})).toEqual([40, 50, 60, 70, 80]);
    expect(axisTicks({min: 0, max: 1, step: 0.2}).map(v => Math.round(v * 10) / 10)).toEqual([0, 0.2, 0.4, 0.6, 0.8, 1]);
  });
  it('spaces ticks evenly, both ends included', () => {
    expect(ticks(0, 100)).toEqual([0, 25, 50, 75, 100]);
    expect(ticks(10, 40, 3)).toEqual([10, 20, 30, 40]);
  });
  it('maps time to x and values to y (up is larger, clamped to the frame)', () => {
    expect([xOf(f, 100), xOf(f, 150), xOf(f, 200)]).toEqual([0, 200, 400]);
    expect([yOf(f, 0), yOf(f, 25), yOf(f, 50), yOf(f, 80), yOf(f, -5)]).toEqual([100, 50, 0, 0, 100]);
  });
  it('draws avg or max and breaks the line across gaps longer than three steps', () => {
    const pts = [{ts: 100, avg: 0, max: 10}, {ts: 110, avg: 50, max: 50}, {ts: 150, avg: 25, max: 30}, {ts: 160, avg: 25, max: 25}];
    expect(linePath(pts, 'avg', f, 10)).toBe('M0.0 100.0 L40.0 0.0 M200.0 50.0 L240.0 50.0');
    expect(linePath(pts, 'max', f, 20)).toBe('M0.0 80.0 L40.0 0.0 L200.0 40.0 L240.0 50.0');
    expect(linePath([], 'avg', f, 1)).toBe('');
  });
  it('finds the point closest in time', () => {
    const pts = [{ts: 10, avg: 1, max: 1}, {ts: 20, avg: 2, max: 2}, {ts: 30, avg: 3, max: 3}];
    expect(nearest(pts, 24)?.ts).toBe(20);
    expect(nearest(pts, 26)?.ts).toBe(30);
    expect(nearest(pts, -100)?.ts).toBe(10);
    expect(nearest([], 5)).toBeUndefined();
  });
});

describe('dynamicMetrics', () => {
  it('lists interfaces and services that have data, sorted and once each', () => {
    expect(dynamicMetrics([
      'cpu.percent', 'net.wlan0.rx_bps', 'net.eth0.tx_bps', 'net.wlan0.tx_bps',
      'service.stephania-control.cpu_percent', 'service.stephania.memory_bytes', 'service.stephania-control.memory_bytes',
      'net.wlan0.errors', 'service.x.restarts',
    ])).toEqual({interfaces: ['eth0', 'wlan0'], services: ['stephania', 'stephania-control']});
  });
});

describe('chunk', () => {
  it('splits into groups of at most the given size', () => {
    expect(chunk([1, 2, 3, 4, 5], 2)).toEqual([[1, 2], [3, 4], [5]]);
    expect(chunk([], 16)).toEqual([]);
  });
});

describe('compactData', () => {
  it('renders key=value pairs, nested values as JSON', () => {
    expect(compactData({state: 'live', bitrate: 6000, ok: true, by: null, peer: {ip: '10.0.0.2'}}))
      .toBe('state=live bitrate=6000 ok=true by=null peer={"ip":"10.0.0.2"}');
    expect(compactData({})).toBe('');
  });
  it('truncates long data with an ellipsis', () => {
    const s = compactData({text: 'x'.repeat(500)}, 20);
    expect(s).toHaveLength(20);
    expect(s.endsWith('…')).toBe(true);
  });
});
