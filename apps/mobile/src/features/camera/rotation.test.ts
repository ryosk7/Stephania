import {describe, expect, it, vi} from 'vitest';

vi.mock('@react-native-async-storage/async-storage', () => ({default: {getItem: vi.fn(), setItem: vi.fn()}}));
vi.mock('@modules/stephania-camera', () => ({}));

const {AUTO, nextRotation, parseRotations, quarter} = await import('./rotation');

describe('camera rotation', () => {
  it('parses stored settings and treats anything unknown as automatic', () => {
    expect(parseRotations(null)).toEqual(AUTO);
    expect(parseRotations('not json')).toEqual(AUTO);
    expect(parseRotations('{"rear":90,"front":null}')).toEqual({rear: 90, front: null});
    expect(parseRotations('{"rear":45,"front":"90"}')).toEqual(AUTO);
    expect(parseRotations('[270]')).toEqual(AUTO);
  });

  it('snaps angles to quarter turns', () => {
    expect([0, 89, 91, 180, 269, 360, -90].map(quarter)).toEqual([0, 90, 90, 180, 270, 0, 270]);
  });

  it('turns the rear camera clockwise, starting from the automatic angle', () => {
    expect(nextRotation('rear', null, 0)).toBe(90);
    expect(nextRotation('rear', null, 180)).toBe(270);
    expect(nextRotation('rear', 270, 0)).toBe(0);
  });

  it('turns the mirrored front preview clockwise on screen', () => {
    expect(nextRotation('front', null, 0)).toBe(270);
    expect(nextRotation('front', 270, 0)).toBe(180);
    expect(nextRotation('front', 0, 180)).toBe(270);
  });
});
