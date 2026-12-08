#!/usr/bin/env node
import assert from 'node:assert/strict';
import { appendFileSync, existsSync, realpathSync, writeFileSync } from 'node:fs';
import { basename, dirname, join } from 'node:path';
import { tmpdir } from 'node:os';

const root = realpathSync(process.env.OPEN_SCRIBE_MEET_PROBE_DIR ?? '/');
assert.match(basename(root), /^openscribe-meet-proof-[A-Za-z0-9]+$/);
assert.equal(dirname(root), realpathSync(tmpdir()));
const pcmPath = join(root, 'extension.s16le');
let sequence;
let frames = 0;
let count = 0;
let phase = 'waiting';
let received = Buffer.alloc(0);

function output(message) {
  const body = Buffer.from(JSON.stringify(message), 'utf8');
  const size = Buffer.alloc(4);
  size.writeUInt32LE(body.length);
  process.stdout.write(Buffer.concat([size, body]));
}

function message(body) {
  const { type } = body;
  if (type === 'start') {
    assert.equal(phase, 'waiting');
    assert(!existsSync(pcmPath), 'Fixture refuses to overwrite a previous recording');
    phase = 'ready';
    writeFileSync(join(root, 'extension-start.json'), JSON.stringify(body) + '\n', { flag: 'wx' });
    output({ type: 'ready' });
  } else if (type === 'audio') {
    assert.equal(phase, 'ready');
    assert(Number.isInteger(body.sequence));
    assert(Number.isInteger(sequence) ? body.sequence === sequence + 1 : body.sequence === 0 || body.sequence === 1);
    sequence = body.sequence;
    const pcm = Buffer.from(body.pcm, 'base64');
    assert.equal(pcm.length, 4800);
    assert.equal(pcm.toString('base64'), body.pcm);
    appendFileSync(pcmPath, pcm);
    frames += pcm.length / 2;
    output({ type: 'ack', sequence });
    count += 1;
    if (count === 1) output({ type: 'recording' });
  } else if (type === 'stop') {
    assert.equal(phase, 'ready');
    phase = 'stopped';
    writeFileSync(join(root, 'extension-stop.json'), JSON.stringify({frames, count, sequence, stop: body}) + '\n', { flag: 'wx' });
    output({ type: 'stopped' });
  } else {
    throw new Error(`Unexpected test host message ${type}`);
  }
}

try {
  for await (const chunk of process.stdin) {
    received = Buffer.concat([received, chunk]);
    while (received.length >= 4) {
      const length = received.readUInt32LE();
      assert(length > 0 && length <= 16384, 'invalid native message length');
      if (received.length < length + 4) break;
      message(JSON.parse(received.subarray(4, 4 + length).toString('utf8')));
      received = received.subarray(length + 4);
    }
  }
  assert.equal(received.length, 0, 'partial native message');
} catch (error) {
  writeFileSync(join(root, 'extension-host-error.log'), String(error.stack ?? error) + '\n');
  process.exitCode = 1;
}
