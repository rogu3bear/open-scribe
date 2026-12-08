import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const folder = fileURLToPath(new URL('.', import.meta.url));
const root = mkdtempSync(join(tmpdir(), 'openscribe-tone-control-'));
const checker = join(folder, 'check-tones.mjs');
const samplesPerSecond = 48000;
const samples = samplesPerSecond * 2;

function run(name, contaminationHz = 0, gap = false) {
  const pcm = Buffer.alloc(samples * 2);
  for (let frame = 0; frame < samples; frame++) {
    const second = frame / samplesPerSecond;
    const audible = !gap || second < 0.5 || second >= 1;
    const downlink = audible ? 0.07 * Math.sin(2 * Math.PI * 697 * second) : 0;
    const contamination = 0.01 * Math.sin(2 * Math.PI * contaminationHz * second);
    pcm.writeInt16LE(Math.round((downlink + contamination) * 32767), frame * 2);
  }
  const path = join(root, `${name}.s16le`);
  writeFileSync(path, pcm, { flag: 'wx' });
  const result = spawnSync(process.execPath, [checker, '--format', 's16le', path], { encoding: 'utf8' });
  return { status: result.status, report: JSON.parse(result.stdout) };
}

try {
  assert.equal(run('clean').status, 0);
  for (const frequency of [1103, 1543]) {
    const contaminated = run(`contamination-${frequency}`, frequency);
    assert.equal(contaminated.status, 1);
    assert(contaminated.report.leakage.length > 0);
  }
  const gapped = run('gap', 0, true);
  assert.equal(gapped.status, 1);
  assert(gapped.report.gaps.length > 0);
  console.log('PCM_ORACLE_CONTROLS_GREEN');
} finally {
  rmSync(root, { recursive: true });
}
