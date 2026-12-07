import assert from 'node:assert/strict';

// The switch happens in the middle of these receiver-side recordings. Ignore
// codec startup and flush at the ends, then check every 40 ms carrier window.
export function switchContinuity(pcm, frequency) {
  const rate = 8000, window = 320, edge = 1200;
  const count = pcm.length / 2;
  assert(count > rate, 'Switch capture did not span one second');
  let lowest = 0;
  let windows = 0;
  for (let start = edge; start + window <= count - edge; start += window) {
    let sine = 0, cosine = 0;
    for (let i = 0; i < window; i++) {
      const sample = pcm.readInt16LE(2 * (start + i)) / 32768;
      const angle = i * 2 * Math.PI * frequency / rate;
      sine += sample * Math.sin(angle);
      cosine += sample * Math.cos(angle);
    }
    const db = 20 * Math.log10(Math.max(1e-10, 2 * Math.hypot(sine, cosine) / window));
    lowest = Math.min(lowest, db);
    windows++;
  }
  assert(lowest >= -45, frequency + ' Hz receive signal dropped to ' + lowest.toFixed(1) + ' dBFS');
  return {carrierHz: frequency, windows, windowMs: 40, minimumDbFS: Number(lowest.toFixed(2))};
}
