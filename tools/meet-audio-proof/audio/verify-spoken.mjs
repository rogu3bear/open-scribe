import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { readFileSync, realpathSync, writeFileSync } from 'node:fs';
import { join, sep } from 'node:path';
import { switchContinuity } from './switch-continuity.mjs';

const root = realpathSync(process.argv[2]);
function command(program, args, input) {
  const result = spawnSync(program, args, {input, maxBuffer: 64 * 1024 * 1024});
  assert.equal(result.status, 0, program + ': ' + (result.error?.message || result.stderr));
  return result.stdout;
}
function json(name) { return JSON.parse(readFileSync(join(root, name), 'utf8')); }
function recognize(paths) {
  const result = JSON.parse(command(join(root, 'recognize'), ['final', 'en-US', ...paths]));
  assert.equal(result.status, 'measured', 'On-device speech recognition unavailable: ' + result.status);
  assert.equal(result.samples.length, paths.length);
  return result.samples.map(sample => sample.text);
}

const thresholds = { unrelatedToneHz: 1543, maximumOneSecondLevelDbFS: -50 };
function strongestMarker(pcm) {
  const size = 8000;
  assert(pcm.length >= size * 2, 'Need one second of saved audio');
  const rads = 2 * Math.PI * thresholds.unrelatedToneHz / size;
  const sine = Float64Array.from({length: size}, (_, i) => Math.sin(i * rads));
  const cosine = Float64Array.from({length: size}, (_, i) => Math.cos(i * rads));
  let maximum = 0;
  for (let offset = 0; (offset + size) * 2 <= pcm.length; offset += size / 4) {
    let a = 0, b = 0;
    for (let i = 0; i < size; i++) {
      const sample = pcm.readInt16LE(2 * (offset + i)) / 32768;
      a += sample * sine[i];
      b += sample * cosine[i];
    }
    maximum = Math.max(maximum, 2 * Math.hypot(a, b) / size);
  }
  return Number((20 * Math.log10(Math.max(1e-10, maximum))).toFixed(2));
}

// Exercise the meter at the same level as the actively playing unrelated tab.
const positive = Buffer.alloc(32000);
for (let i = 0; i < positive.length / 2; i++) {
  positive.writeInt16LE(Math.round(32768 * 0.07 * Math.sin(2 * Math.PI * 1543 * i / 8000)), i * 2);
}
const positiveDbFS = strongestMarker(positive);
assert(positiveDbFS > thresholds.maximumOneSecondLevelDbFS + 20);
assert(strongestMarker(Buffer.alloc(32000)) < thresholds.maximumOneSecondLevelDbFS);

const cases = [
  ['atMac-before', 'harbor', 'apples'], ['atPeer-before', 'apples', 'harbor'],
  ['atMac-after', 'lantern', 'pumpkins'], ['atPeer-after', 'pumpkins', 'lantern'],
];
const decoded = cases.map(([name]) => {
  const path = join(root, name + '.wav');
  command('ffmpeg', ['-y', '-nostdin', '-v', 'error', '-i', join(root, name + '.webm'),
    '-ar', '16000', '-ac', '1', '-c:a', 'pcm_s16le', path]);
  return path;
});
const speech = recognize(decoded);
const received = cases.map(([name, expected, opposite], i) => {
  const text = speech[i].toLowerCase().replaceAll('harbour', 'harbor');
  assert(text.includes(expected) && !text.includes(opposite), name + ' received: ' + text);
  return {endpoint: name, text: speech[i]};
});

const browser = json('browser.json');
assert(browser.playbackChange?.changed === true && !browser.error);
const continuity = {};
for (const [side, frequency] of [['atMac', 697], ['atPeer', 1103]]) {
  const capture = command('ffmpeg', ['-nostdin', '-v', 'error', '-i', join(root, side + '-switch.webm'),
    '-ac', '1', '-ar', '8000', '-f', 's16le', '-']);
  continuity[side] = switchContinuity(capture, frequency);
  const gap = Buffer.from(capture);
  const midpoint = 2 * Math.floor(gap.length / 4);
  gap.fill(0, midpoint, midpoint + 1600);
  assert.throws(() => switchContinuity(gap, frequency), /receive signal dropped/);
}
const saved = json('saved.json');
assert.deepEqual(saved.tracks.map(t => t.source).sort(), ['meet', 'mic']);
const tracks = saved.tracks.map(track => {
  assert(track.segments.length > 0);
  const chunks = track.segments.map(segment => {
    const path = realpathSync(segment.path);
    assert(path.startsWith(root + sep), 'Expected sealed generated audio in the proof directory');
    assert.equal(createHash('sha256').update(readFileSync(path)).digest('hex'), segment.sha256);
    return command('ffmpeg', ['-nostdin', '-v', 'error', '-i', path, '-ac', '1',
      '-ar', '16000', '-f', 's16le', '-']);
  });
  const pcm = Buffer.concat(chunks);
  const seconds = pcm.length / 32000;
  assert(seconds > 42, track.source + ' stopped before the post-switch speech');
  const pcmInput = ['-nostdin', '-v', 'error', '-f', 's16le', '-ar', '16000', '-ac', '1', '-i', 'pipe:0'];
  const level = strongestMarker(command('ffmpeg', [...pcmInput, '-ar', '8000', '-f', 's16le', '-'], pcm));
  assert(level < thresholds.maximumOneSecondLevelDbFS, track.source + ': unrelated tone at ' + level + ' dBFS');
  const wave = join(root, 'reopened-' + track.source + '.wav');
  command('ffmpeg', ['-y', ...pcmInput, '-c:a', 'pcm_s16le', wave], pcm);
  const [savedSpeech] = recognize([wave]);
  const words = savedSpeech.toLowerCase().replaceAll('harbour', 'harbor').split(/[^a-z]+/);
  const side = track.source === 'mic' ? 'atPeer' : 'atMac';
  for (const [name, expected, opposite] of cases.filter(([name]) => name.startsWith(side))) {
    assert(words.includes(expected) && !words.includes(opposite), name + ' saved audio: ' + savedSpeech);
  }
  return {source: track.source, seconds, savedSpeech, maximumMarkerDbFS: level,
    segments: track.segments.length, drafts: track.drafts};
});
const report = {result: 'passed', playback: browser.playbackChange, continuity, received, tracks, thresholds,
  positiveControlDbFS: positiveDbFS, scope: 'Disposable WebRTC peers, simulated playback devices and a generated microphone'};
if (process.env.OPEN_SCRIBE_MEET_DELAY_ACK === '1') {
  const delay = json('delayed-ack.json');
  assert.equal(delay.sequence, 520);
  assert(Number.isFinite(delay.elapsedMs) && delay.elapsedMs >= 540, 'Missing return-path stall');
  report.delayedAck = delay;
}
writeFileSync(join(root, 'sound-check.json'), JSON.stringify(report, null, 2) + '\n');
console.log(JSON.stringify(report, null, 2));
