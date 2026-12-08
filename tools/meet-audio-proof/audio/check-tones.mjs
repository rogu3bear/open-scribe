import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { parseArgs } from 'node:util';

const { values: options, positionals } = parseArgs({
  allowPositionals: true,
  options: {
    format: { type: 'string', default: 'file' },
    rate: { type: 'string', default: '48000' },
  },
});
assert.equal(positionals.length, 1, 'Provide one audio path, optionally --format s16le --rate 48000.');
const filename = positionals[0];
const sampleRate = Number.parseInt(options.rate, 10);
assert(sampleRate >= 8000 && sampleRate <= 192000, 'invalid sample rate');
assert(['file', 'f32le', 's16le'].includes(options.format), 'unknown format');
const bytes = options.format === 'file' ? decode(filename) : readFileSync(filename);
const bytesPerSample = options.format === 's16le' ? 2 : 4;
assert(bytes.length % bytesPerSample === 0, 'invalid PCM length');

function decode(path) {
  const result = spawnSync('ffmpeg', ['-nostdin', '-v', 'error', '-i', path, '-map', '0:a:0', '-ac', '1',
    '-ar', String(sampleRate), '-f', 'f32le', '-'], { maxBuffer: 64 * 1024 * 1024 });
  assert.equal(result.status, 0, result.error?.message ?? result.stderr.toString());
  return result.stdout;
}

const tones = { downlink: 697, uplink: 1103, unrelated: 1543 };
const frameCount = bytes.length / bytesPerSample;
const windowFrames = Math.floor(sampleRate / 4);
const windows = [];
for (let frameOffset = 0; frameOffset + windowFrames <= frameCount; frameOffset += windowFrames) {
  windows.push(measure(frameOffset));
}
if (frameCount >= windowFrames && frameCount % windowFrames !== 0) {
  windows.push(measure(frameCount - windowFrames));
}
assert(windows.length >= 4, 'Need at least 1 s of captured PCM.');
function measure(frameOffset) {
  let squaredSamples = 0;
  const spectrum = Object.entries(tones).map(([tone, frequency]) => ({
    tone, radiansPerFrame: 2 * Math.PI * frequency / sampleRate, sine: 0, cosine: 0,
  }));
  for (let index = 0; index < windowFrames; index++) {
    const offset = bytesPerSample * (frameOffset + index);
    const sample = bytesPerSample === 2 ? bytes.readInt16LE(offset) / 32768 : bytes.readFloatLE(offset);
    assert(Number.isFinite(sample), 'Nonfinite sample');
    squaredSamples += sample * sample;
    for (const band of spectrum) {
      band.sine += sample * Math.sin(band.radiansPerFrame * index);
      band.cosine += sample * Math.cos(band.radiansPerFrame * index);
    }
  }
  const level = value => Math.round(20 * Math.log10(Math.max(1e-10, value)) * 10) / 10;
  return {
    seconds: frameOffset / sampleRate,
    rmsDbFS: level(Math.sqrt(squaredSamples / windowFrames)),
    ...Object.fromEntries(spectrum.map(band => [band.tone, level(2 * Math.hypot(band.sine, band.cosine) / windowFrames)])),
  };
}

const activeWindows = windows.filter(window => window.downlink >= -40);
const gaps = windows.slice(1, -1).filter(window => window.downlink < -40);
const leakage = windows.filter(window => window.unrelated > -55 || window.uplink > -55);
const receipt = { filename, sampleRate, frameCount, seconds: frameCount / sampleRate,
  minimumDownlinkDbFS: -40, maximumOtherToneDbFS: -55, gaps, leakage, windows };
console.log(JSON.stringify(receipt, null, 2));
assert(activeWindows.length >= 3 && gaps.length === 0, 'Expected continuous 697 Hz downlink in interior windows.');
assert.equal(leakage.length, 0, 'Captured unrelated-tab or uplink tone.');
