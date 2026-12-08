import assert from 'node:assert/strict';
import { readFile, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';

export async function runSpokenExchange({ root, callPage, switchTab, measure, awaitLive, receipt }) {
  async function exchange(phase) {
    const local = await readFile(join(root, 'mic-' + phase + '.wav'));
    const remote = await readFile(join(root, 'meet-' + phase + '.wav'));
    await writeFile(join(root, phase + '.cue'), String(Date.now()) + '\n', {flag: 'wx'});
    const expression = 'window.spokenEndpoints.speakAtBothEnds(' +
      JSON.stringify(local.toString('base64')) + ',' + JSON.stringify(remote.toString('base64')) + ')';
    const received = await callPage(expression);
    for (const [side, audio] of Object.entries(received)) {
      assert(['atMac', 'atPeer'].includes(side));
      const buffer = Buffer.from(audio, 'base64');
      assert(buffer.length > 1024, side + ' received no usable audio');
      await writeFile(join(root, side + '-' + phase + '.webm'), buffer, {flag: 'wx'});
    }
    await sleep(1700);
    await awaitLive(phase);
  }
  await exchange('before');
  receipt.checkpoints.push(await measure('speech-before-switch'));
  const { atMac, atPeer, ...playbackChange } = await callPage('window.spokenEndpoints.changePlayback()');
  await writeFile(join(root, 'atMac-switch.webm'), Buffer.from(atMac, 'base64'), {flag: 'wx'});
  await writeFile(join(root, 'atPeer-switch.webm'), Buffer.from(atPeer, 'base64'), {flag: 'wx'});
  receipt.playbackChange = playbackChange;
  await switchTab('other');
  receipt.checkpoints.push(await measure('other-tab-foreground-after-switch'));
  // Keep the competing tab in front past the 41-second failure observed in
  // the attended call, then require new speech from both recording sources.
  await sleep(42000);
  await exchange('after');
  await switchTab('meet');
  receipt.checkpoints.push(await measure('speech-after-switch'));
}
