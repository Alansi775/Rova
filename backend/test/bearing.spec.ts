import { bearing, bearingDelta } from '../src/common/geo';

describe('bearing', () => {
  const o = { lat: 41.0, lon: 28.7 };

  it('points to the four compass directions', () => {
    expect(bearing(o, { lat: 41.1, lon: 28.7 })).toBeCloseTo(0, 1);
    expect(bearing(o, { lat: 41.0, lon: 28.8 })).toBeCloseTo(90, 0);
    expect(bearing(o, { lat: 40.9, lon: 28.7 })).toBeCloseTo(180, 1);
    expect(bearing(o, { lat: 41.0, lon: 28.6 })).toBeCloseTo(270, 0);
  });

  it('heads south-east from Şafak Residence to Avcılar Metrobüs', () => {
    const b = bearing({ lat: 41.016013, lon: 28.683227 }, { lat: 40.985755, lon: 28.724028 });
    expect(b).toBeGreaterThan(120);
    expect(b).toBeLessThan(150);
  });

  it('measures the smallest angle between bearings across north', () => {
    expect(bearingDelta(350, 10)).toBe(20);
    expect(bearingDelta(10, 350)).toBe(20);
    expect(bearingDelta(90, 270)).toBe(180);
    expect(bearingDelta(45, 45)).toBe(0);
  });
});
