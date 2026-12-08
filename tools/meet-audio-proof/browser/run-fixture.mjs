import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { cp, mkdir, mkdtemp, readFile, readdir, realpath, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parseArgs } from 'node:util';
import { runSpokenExchange } from './spoken-driver.mjs';

const folder = dirname(fileURLToPath(import.meta.url));
const meet = 'https://meet.google.com/abc-defg-hij';
const { values: options } = parseArgs({ options: {
  chrome: { type: 'string' },
  extension: { type: 'string' },
  'native-host': { type: 'string' },
  'native-host-name': { type: 'string' },
  headed: { type: 'boolean' },
  'spoken-dir': { type: 'string' },
  hosted: { type: 'boolean' },
} });
assert(options.chrome, 'Pass the full Chrome for Testing executable path with --chrome.');
assert(!options.extension || options['native-host'] && options['native-host-name'],
  'Extension proof needs the isolated native host program and registered name.');

const runFolder = await mkdtemp(join(tmpdir(), 'openscribe-meet-proof-'));
const profile = join(runFolder, 'profile');
const spoken = options['spoken-dir'] && await realpath(options['spoken-dir']);
assert(!options.hosted || spoken && options.extension, 'Hosted speech needs a fixture directory and extension');
assert(!spoken || options.extension && !options.headed, 'Spoken proof requires a silent disposable browser');
await mkdir(profile);
const extensionSource = options.extension ? await realpath(options.extension) : undefined;
const extension = extensionSource ? join(runFolder, 'extension-input') : undefined;
let extensionId;
let extensionDigests;
if (extension) {
  await cp(extensionSource, extension, {recursive: true, errorOnExist: true});
  extensionDigests = Object.fromEntries(await Promise.all((await readdir(extension)).sort()
    .map(async name => [name, createHash('sha256').update(await readFile(join(extension, name))).digest('hex')])));
  const manifest = JSON.parse(await readFile(join(extension, 'manifest.json'), 'utf8'));
  const idBytes = manifest.key ? Buffer.from(manifest.key, 'base64') : Buffer.from(extension);
  extensionId = createHash('sha256').update(idBytes).digest('hex').slice(0, 32)
    .replace(/[0-9a-f]/g, character => String.fromCharCode(97 + Number.parseInt(character, 16)));
  const hostFolder = join(profile, 'NativeMessagingHosts');
  await mkdir(hostFolder);
  const name = options['native-host-name'];
  assert.match(name, /^[a-z][a-z0-9_]*(?:\.[a-z][a-z0-9_]*)+$/);
  await writeFile(join(hostFolder, `${name}.json`), JSON.stringify({
    name, description: 'Open Scribe isolated browser acceptance fixture', type: 'stdio',
    path: resolve(options['native-host']), allowed_origins: [`chrome-extension://${extensionId}/`]
  }));
}

const args = [
  `--user-data-dir=${profile}`, '--remote-debugging-pipe', '--no-first-run',
  '--no-default-browser-check', '--disable-background-networking', '--disable-component-update',
  '--disable-sync', '--disable-default-apps', '--disable-features=MediaRouter',
  '--disable-background-timer-throttling', '--disable-renderer-backgrounding',
  '--disable-backgrounding-occluded-windows', '--window-size=1000,720',
  // Any unexpected non-loopback traffic is denied in the disposable browser.
  '--proxy-server=http://127.0.0.1:9',
];
if (!options.headed) args.push('--headless=new', '--mute-audio');
if (spoken) args.push('--use-fake-device-for-media-stream', '--use-fake-ui-for-media-stream');
if (extension) args.push('--enable-unsafe-extension-debugging');
args.push('about:blank');
const child = spawn(options.chrome, args, {
  stdio: ['ignore', 'ignore', 'pipe', 'pipe', 'pipe'],
  env: { ...process.env, OPEN_SCRIBE_MEET_PROBE_DIR: runFolder, OPEN_SCRIBE_MEET_BRIDGE_DIR: spoken || '' },
});

let stderr = '';
child.stderr.setEncoding('utf8').on('data', chunk => { stderr = (stderr + chunk).slice(-64000); });
let messageId = 0;
let fragment = '';
const pending = new Map();
const listeners = new Map();
const events = [];
child.stdio[3].on('error', error => events.push(String(error)));
child.stdio[4].setEncoding('utf8').on('data', chunk => {
  fragment += chunk;
  let boundary;
  while ((boundary = fragment.indexOf('\0')) >= 0) {
    const json = fragment.slice(0, boundary);
    fragment = fragment.slice(boundary + 1);
    if (!json) continue;
    const message = JSON.parse(json);
    const callback = pending.get(message.id);
    if (callback) callback(message);
    else if (message.method) {
      const listener = listeners.get(`${message.sessionId}:${message.method}`);
      if (listener) Promise.resolve(listener(message.params)).catch(error => events.push(String(error)));
    }
  }
});

function call(method, params = {}, sessionId, timeout = 8000) {
  return new Promise((resolve, reject) => {
    const id = ++messageId;
    const timer = setTimeout(() => {
      pending.delete(id);
      reject(new Error(`${method} timed out`));
    }, timeout);
    pending.set(id, message => {
      pending.delete(id);
      clearTimeout(timer);
      if (message.error) reject(new Error(`${method}: ${message.error.message}`));
      else resolve(message.result);
    });
    child.stdio[3].write(`${JSON.stringify({ id, method, params, sessionId })}\0`);
  });
}

async function page() {
  const { targetId } = await call('Target.createTarget', { url: 'about:blank' });
  const { sessionId } = await call('Target.attachToTarget', { targetId, flatten: true });
  return { targetId, sessionId };
}

async function actionTarget(url) {
  const { targetInfos } = await call('Target.getTargets', {filter: [{type: 'tab'}]});
  const targetId = targetInfos.find(info => info.url === url)?.targetId;
  assert(targetId, `Could not find toolbar action target ${url}`);
  return targetId;
}

async function evaluate(tab, expression) {
  const value = await call('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true }, tab.sessionId);
  if (value.exceptionDetails) throw new Error(value.exceptionDetails.exception?.description ?? value.exceptionDetails.text);
  return value.result.value;
}

async function eventually(label, fn, timeout = 15000) {
  const end = Date.now() + timeout;
  while (Date.now() < end) {
    const value = await fn();
    if (value) return value;
    await sleep(150);
  }
  throw new Error(`${label} timed out`);
}

async function start(tab, url, switchToTab = true) {
  if (switchToTab) await call('Target.activateTarget', { targetId: tab.targetId });
  await call('Page.navigate', { url }, tab.sessionId);
  const point = await eventually('fixture page', () => evaluate(tab, `(() => {
    const button = document.querySelector('#start');
    if (!button || !window.fixtureStatus) return null;
    const bounds = button.getBoundingClientRect();
    return {x: bounds.left + 10, y: bounds.top + 10};
  })()`));
  await call('Input.dispatchMouseEvent', { type: 'mousePressed', ...point, button: 'left', clickCount: 1 }, tab.sessionId);
  await call('Input.dispatchMouseEvent', { type: 'mouseReleased', ...point, button: 'left', clickCount: 1 }, tab.sessionId);
  await eventually('trusted audio start', async () => {
    const state = await evaluate(tab, 'window.fixtureStatus()');
    if (state.error) throw new Error(state.error);
    return state.ready && state.userGesture;
  });
}

function validSignal(spectrum, expected) {
  return spectrum[expected] > -45 && Object.entries(spectrum).every(([name, level]) =>
    name === expected || spectrum[expected] - level > 25);
}

async function measure(callTab, otherTab, name) {
  await sleep(1500);
  const callStats = await evaluate(callTab, 'window.measureFixture()');
  const otherStats = await evaluate(otherTab, 'window.measureFixture()');
  assert(callStats.playbackRunning, `${name}: playback deactivated`);
  assert(callStats.localState === 'connected' && callStats.remoteState === 'connected', `${name}: WebRTC disconnected`);
  assert(validSignal(callStats.local, 'downlink'), `${name}: missing or contaminated downlink ${JSON.stringify(callStats.local)}`);
  assert(validSignal(callStats.remote, 'uplink'), `${name}: missing or contaminated uplink ${JSON.stringify(callStats.remote)}`);
  assert(otherStats.playbackRunning && validSignal(otherStats.other, 'other'), `${name}: unrelated tab not playing its control tone`);
  return { name, ...callStats, unrelatedTab: otherStats.other };
}

const receipt = { runFolder, extensionSource, extension, extensionId, extensionDigests,
  headed: !!options.headed, checkpoints: [], events };
try {
  receipt.version = await call('Browser.getVersion');
  if (extension) {
    const loaded = await call('Extensions.loadUnpacked', {path: extension});
    assert.equal(loaded.id, extensionId, 'Chrome loaded a different extension identity');
  }
  const other = await page();
  const otherUrl = pathToFileURL(join(folder, 'fixture.html')).href;
  await start(other, otherUrl);
  if (extension) {
    await call('Extensions.triggerAction', {id: extensionId, targetId: await actionTarget(otherUrl)});
    await sleep(600);
    const wrongTabStart = options.hosted ? join(spoken, 'chrome-connection') : join(runFolder, 'extension-start.json');
    assert(!(await readFile(wrongTabStart).catch(() => undefined)),
      'Wrong tab opened a native recording');
    events.push('toolbar command on unrelated tab did not open native recorder');
  }
  const main = await page();
  let fixture = await readFile(join(folder, 'fixture.html'), 'utf8');
  if (spoken) {
    const script = await readFile(join(folder, 'spoken-page.js'), 'utf8');
    fixture = fixture.replace('<script>', () => '<script>' + script + '</script><script>');
  }
  listeners.set(`${main.sessionId}:Fetch.requestPaused`, async ({requestId, request}) => {
    assert.equal(request.url, meet, 'Unexpected network request in call fixture');
    await call('Fetch.fulfillRequest', {
      requestId, responseCode: 200, responseHeaders: [{name: 'Content-Type', value: 'text/html; charset=utf-8'}],
      body: Buffer.from(fixture).toString('base64'),
    }, main.sessionId);
    events.push('synthetic Meet-shaped document fulfilled before network');
  });
  await call('Fetch.enable', {patterns: [{urlPattern: meet, requestStage: 'Request'}]}, main.sessionId);
  await start(main, meet);
  receipt.checkpoints.push(await measure(main, other, 'before'));
  if (extension) {
    const targetId = await actionTarget(meet);
    await call('Extensions.triggerAction', {id: extensionId, targetId});
    const startedFile = options.hosted ? join(spoken, 'recording.json') : join(runFolder, 'extension.s16le');
    await eventually('first native PCM and recorder readiness',
      async () => !!(await readFile(startedFile).catch(() => undefined))?.length, 30000);
    receipt.checkpoints.push(await measure(main, other, 'during-capture'));
    if (spoken) {
      await runSpokenExchange({
        root: spoken, receipt, callPage: expression => evaluate(main, expression),
        switchTab: which => call('Target.activateTarget', {targetId: (which === 'meet' ? main : other).targetId}),
        measure: name => measure(main, other, name),
        awaitLive: async phase => {
          if (options.hosted) await eventually('live words for ' + phase,
            async () => !!(await readFile(join(spoken, phase + '.json')).catch(() => undefined))?.length, 18000);
        },
      });
      await call('Extensions.triggerAction', {id: extensionId, targetId});
      const savedFile = options.hosted ? join(spoken, 'saved.json') : join(runFolder, 'extension-stop.json');
      await eventually('saved speech recording', async () => !!(await readFile(savedFile).catch(() => undefined))?.length, 45000);
      receipt.nativeStop = JSON.parse(await readFile(savedFile, 'utf8'));
    } else {
      const bytesBeforeDeviceChange = (await readFile(join(runFolder, 'extension.s16le'))).length;
      await evaluate(main, "navigator.mediaDevices.dispatchEvent(new Event('devicechange'))");
      receipt.checkpoints.push(await measure(main, other, 'after-simulated-device-notification'));
      assert((await readFile(join(runFolder, 'extension.s16le'))).length > bytesBeforeDeviceChange,
        'A device inventory notification stopped capture of a live Meet stream');
      await call('Target.activateTarget', {targetId: other.targetId});
      const previousBytes = (await readFile(join(runFolder, 'extension.s16le'))).length;
      receipt.checkpoints.push(await measure(main, other, 'during-other-tab'));
      assert((await readFile(join(runFolder, 'extension.s16le'))).length > previousBytes,
        'PCM stopped when switching to the unrelated tab');
      await call('Target.activateTarget', {targetId: main.targetId});
      await call('Extensions.triggerAction', {id: extensionId, targetId});
      await eventually('native stop receipt', async () => !!(await readFile(join(runFolder, 'extension-stop.json')).catch(() => undefined))?.length);
      const pcm = await readFile(join(runFolder, 'extension.s16le'));
      receipt.nativeStop = JSON.parse(await readFile(join(runFolder, 'extension-stop.json'), 'utf8'));
      assert.equal(receipt.nativeStop.frames, pcm.length / 2);
      receipt.pcmSHA256 = createHash('sha256').update(pcm).digest('hex');
      const toneCheck = spawnSync(process.execPath, [join(folder, '../audio/check-tones.mjs'),
        '--format', 's16le', join(runFolder, 'extension.s16le')], {encoding: 'utf8'});
      if (toneCheck.stdout) await writeFile(join(runFolder, 'tones.json'), toneCheck.stdout);
      assert.equal(toneCheck.status, 0, toneCheck.stderr || toneCheck.error?.message);
    }
  } else {
    receipt.checkpoints.push(await measure(main, other, 'control-no-capture'));
  }
  receipt.checkpoints.push(await measure(main, other, 'after'));
  for (let index = 1; index < receipt.checkpoints.length; index++) {
    const previous = receipt.checkpoints[index - 1];
    const current = receipt.checkpoints[index];
    assert(current.localPackets > previous.localPackets && current.remotePackets > previous.remotePackets, 'RTP stalled');
    assert.equal(current.playbackTrackId, previous.playbackTrackId, 'Original playback track was replaced');
    assert(Math.abs(current.local.downlink - previous.local.downlink) < 4, 'Downlink level changed');
    assert(Math.abs(current.remote.uplink - previous.remote.uplink) < 4, 'Uplink level changed');
  }
  if (extension && !spoken) {
    const sealed = await readFile(join(runFolder, 'extension.s16le'));
    assert.equal(createHash('sha256').update(sealed).digest('hex'), receipt.pcmSHA256,
      'Captured PCM changed after Stop');
  }
  receipt.result = spoken ? 'two-way speech captured across browser playback switch' :
    extension ? 'extension, browser and PCM checks passed' : 'browser fixture control passed';
} catch (error) {
  receipt.error = String(error.stack ?? error);
  process.exitCode = 1;
} finally {
  if (child.exitCode === null && child.signalCode === null) {
    await call('Browser.close', {}, undefined, 1500).catch(() => child.kill('SIGTERM'));
  }
  await writeFile(join(runFolder, 'chrome-stderr.log'), stderr);
  await writeFile(join(runFolder, 'receipt.json'), JSON.stringify(receipt, null, 2) + '\n');
  console.log(JSON.stringify(receipt, null, 2));
}
