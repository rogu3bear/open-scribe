"use strict";

const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
const test = require("node:test");

const meet = "https://meet.google.com/abc-defg-hij";
const manifest = require("./manifest.json");

function load(context, file) {
  vm.runInContext(fs.readFileSync(path.join(__dirname, file), "utf8"), context, { filename: file });
}

function event() {
  return {
    addListener(listener) { this.listener = listener; },
    emit(...args) { this.listener?.(...args); },
  };
}

function port() {
  return {
    sent: [],
    onMessage: event(),
    onDisconnect: event(),
    postMessage(message) { this.sent.push(message); },
    disconnect() { this.disconnected = true; },
  };
}

function browser() {
  const native = port();
  const tab = port();
  const badges = [];
  const updated = event();
  const removed = event();
  const click = event();
  const context = vm.createContext({
    URL, performance, clearTimeout() {}, clearInterval() {}, setInterval() {}, setTimeout() {},
    importScripts: (file) => load(context, file),
    chrome: {
      action: {
        onClicked: click,
        setBadgeText: async (value) => { badges.push(value.text); },
        setBadgeBackgroundColor: async () => {},
        setTitle: async () => {},
      },
      scripting: { executeScript: async () => [{ frameId: 0, documentId: "the-document" }] },
      tabs: {
        onUpdated: updated,
        onRemoved: removed,
        connect(id, options) {
          assert.equal(id, 7);
          assert.equal(options.documentId, "the-document");
          return tab;
        },
      },
      runtime: {
        connectNative(name) {
          assert.equal(name, "app.open_scribe.meet");
          return native;
        },
      },
    },
  });
  load(context, "worker.js");
  return { badges, click, native, removed, tab, updated, context };
}

async function prepare(harness) {
  harness.click.emit({ id: 7, active: true, url: meet });
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(harness.tab.sent[0].type, "prepare");
  assert.equal(harness.native.sent.length, 0);
  harness.tab.onMessage.emit({ type: "prepared" });
  assert.equal(harness.native.sent[0].type, "start");
  harness.native.onMessage.emit({ type: "ready" });
  assert.equal(harness.tab.sent[1].type, "begin");
  assert.equal(harness.badges.includes("REC"), false);
}

test("only the clicked Google Meet document can arm capture", async () => {
  const harness = browser();
  const rejects = ["http://meet.google.com/abc-defg-hij", `${meet}/after`,
    "https://meet.google.com@elsewhere.invalid/abc-defg-hij",
    "https://admin@meet.google.com/abc-defg-hij", "https://meet.google.com/landing"];
  for (const url of rejects) harness.click.emit({ id: 7, active: true, url });
  harness.click.emit({ id: 7, active: false, url: meet });
  harness.click.emit({ id: 7, active: true, url: meet, mutedInfo: { muted: true } });
  assert.equal(harness.tab.sent.length, 0);
  assert.equal(harness.context.openScribeMeetScope.accepts(`${meet}?authuser=0`), true);
  assert.deepEqual(manifest.permissions, ["activeTab", "nativeMessaging", "scripting"]);
});

test("native readiness, ack, durable recording, and terminal stop stay distinct", async () => {
  const harness = browser();
  await prepare(harness);
  const pcm = Buffer.alloc(4_800).toString("base64");
  harness.tab.onMessage.emit({ type: "audio", sequence: 0, pcm });
  assert.equal(harness.native.sent[1].type, "audio");
  assert.equal(harness.native.sent[1].pcm, pcm);
  harness.native.onMessage.emit({ type: "ack", sequence: 0 });
  assert.equal(harness.tab.sent[2].type, "credit");
  harness.native.onMessage.emit({ type: "recording" });
  assert.equal(harness.badges.at(-1), "REC");
  harness.click.emit({ id: 7, active: true, url: meet });
  assert.equal(harness.native.sent[2].type, "stop");
  assert.equal(harness.tab.disconnected, true);
  assert.equal(harness.native.disconnected, undefined);
  harness.native.onMessage.emit({ type: "stopped" });
  assert.equal(harness.native.disconnected, true);
});

test("unexpected acknowledgments and navigation end capture", async () => {
  for (const failure of ["ack", "navigation", "muted"]) {
    const harness = browser();
    await prepare(harness);
    if (failure === "ack") harness.native.onMessage.emit({ type: "ack", sequence: 1 });
    else if (failure === "muted") harness.updated.emit(7, { mutedInfo: { muted: true } });
    else harness.updated.emit(7, { status: "loading" });
    assert.equal(harness.native.sent.at(-1).type, "interrupted");
    harness.native.onMessage.emit({ type: "stopped" });
    assert.equal(harness.badges.at(-1), "!");
  }
});

test("worklet writes monotonic capped PCM16 LE and stops on credit exhaustion", () => {
  let Processor;
  const output = [];
  const context = vm.createContext({
    AudioWorkletProcessor: class { port = { postMessage: (value) => output.push(value) }; },
    registerProcessor(name, processor) {
      assert.equal(name, "open-scribe-meet-pcm");
      Processor = processor;
    },
  });
  load(context, "pcm-worklet.js");
  const worklet = new Processor({ processorOptions: { packetSamples: 4, packetCredits: 1 } });
  const block = [[Float32Array.from([-2, -0.5, 0.5, 2])]];
  assert.equal(worklet.process(block), true);
  assert.equal(output[0].sequence, 0);
  assert.deepEqual([...Buffer.from(output[0].buffer)], [0, 128, 0, 192, 0, 64, 255, 127]);
  worklet.port.onmessage({ data: "credit" });
  assert.equal(worklet.process(block), true);
  assert.equal(output[1].sequence, 1);
  assert.equal(worklet.process(block), false);
  assert.equal(output[2].type, "overrun");
});

test("a delayed durable ack preserves every packet and reports the peak backlog", async () => {
  const h = browser();
  await prepare(h);
  const scope = h.context.openScribeMeetScope;
  const pcm = Buffer.alloc(scope.packetSamples * 2).toString("base64");
  // Stall the return path for 550 ms, then return the ordered receipts.
  const burst = 1 + Math.ceil(0.55 * scope.sampleRate / scope.packetSamples);
  for (let sequence = 0; sequence < burst; sequence++) {
    h.tab.onMessage.emit({ type: "audio", sequence, pcm });
    assert.equal(h.native.sent.at(-1).sequence, sequence);
  }
  for (let sequence = 0; sequence < burst; sequence++) h.native.onMessage.emit({ type: "ack", sequence });
  assert.equal(h.tab.sent.filter(m => m.type === "credit").length, burst);
  h.click.emit({ id: 7, active: true, url: meet });
  const end = h.native.sent.at(-1);
  assert.equal(end.type, "stop");
  assert.equal(end.sent, burst);
  assert.equal(end.acked, burst);
  assert.equal(end.peak, burst);
});

test("a sustained stall remains bounded and never fabricates an ack", async () => {
  const h = browser();
  await prepare(h);
  const { packetSamples, packetCredits } = h.context.openScribeMeetScope;
  assert.ok(packetCredits * packetSamples <= 48_000);
  const pcm = Buffer.alloc(packetSamples * 2).toString("base64");
  for (let sequence = 0; sequence < packetCredits; sequence++) {
    h.tab.onMessage.emit({ type: "audio", sequence, pcm });
  }
  h.tab.onMessage.emit({ type: "failed", overrun: true, message: "private text" });
  const end = h.native.sent.at(-1);
  assert.equal(end.type, "interrupted");
  assert.equal(end.reason, "overrun");
  assert.equal(end.peak, packetCredits);
  assert.equal(end.acked, 0);
  assert.equal(JSON.stringify(end).includes("private text"), false);
  assert.equal(h.tab.sent.some(m => m.type === "credit"), false);
});
