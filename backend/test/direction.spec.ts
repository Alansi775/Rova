import { movingForward } from '../src/common/geo';

describe('movingForward', () => {
  const line = [{ lat: 41.0, lon: 28.7 }, { lat: 41.0, lon: 28.8 }, { lat: 41.1, lon: 28.8 }];

  it('sees a bus moving with the route as forward', () => {
    expect(movingForward({ lat: 41.0, lon: 28.74 }, { lat: 41.0, lon: 28.75 }, line)).toBe(true);
    expect(movingForward({ lat: 41.03, lon: 28.8 }, { lat: 41.04, lon: 28.8 }, line)).toBe(true);
  });

  it('sees a bus moving against the route as backward', () => {
    expect(movingForward({ lat: 41.0, lon: 28.75 }, { lat: 41.0, lon: 28.74 }, line)).toBe(false);
  });

  it('refuses to guess from jitter or sideways movement', () => {
    expect(movingForward({ lat: 41.0, lon: 28.75 }, { lat: 41.00005, lon: 28.75 }, line)).toBeNull();
    expect(movingForward({ lat: 40.99, lon: 28.75 }, { lat: 41.0, lon: 28.75 }, line)).toBeNull();
    expect(movingForward({ lat: 41.0, lon: 28.74 }, { lat: 41.0, lon: 28.75 }, [])).toBeNull();
  });
});
