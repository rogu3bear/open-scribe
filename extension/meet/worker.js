"use strict";

importScripts("scope.js");

const scope = globalThis.openScribeMeetScope;
const packetLength = 4 * Math.ceil((scope.packetSamples * 2) / 3);
let active = null;

chrome.action.onClicked.addListener((tab) => {
  if (!Number.isInteger(tab.id)) return;
  if (active?.tabId === tab.id) return stop(active);
  if (active) return badge(tab.id, "!", "Open Scribe is capturing another Meet tab.");
  if (!tab.active || !scope.accepts(tab.url)) {
    return badge(tab.id, "!", "Open a Google Meet call, then click Record playing Meet audio.");
  }
  if (tab.mutedInfo?.muted) return badge(tab.id, "!", "Unmute this Meet tab before recording.");
  const session = { tabId: tab.id, url: tab.url, phase: "preparing", nextSequence: 0, nextAck: 0,
    peak: 0, maxAckGapMs: 0 };
  active = session;
  badge(tab.id, "…", "Checking for playing Meet audio…");
  deadline(session, 5_000, "Chrome could not prepare the Meet audio in time.");
  prepare(session);
});

chrome.tabs.onUpdated.addListener((tabId, info) => {
  if (active?.tabId !== tabId) return;
  if (info.mutedInfo?.muted) return stop(active, "The Meet tab was muted.", "muted");
  if (info.status === "loading" || (info.url && info.url !== active.url)) {
    stop(active, "The Meet document navigated.", "navigation");
  }
});

chrome.tabs.onRemoved.addListener((tabId) => {
  if (active?.tabId === tabId) stop(active, "The Meet tab closed.", "closed");
});

async function prepare(session) {
  try {
    const [document] = await chrome.scripting.executeScript({
      target: { tabId: session.tabId, frameIds: [0] },
      files: ["scope.js", "capture.js"],
      world: "ISOLATED",
    });
    if (active !== session || session.phase !== "preparing") return;
    if (document?.frameId !== 0 || !document.documentId) throw new Error();
    const content = chrome.tabs.connect(session.tabId, { name: scope.port, documentId: document.documentId });
    session.content = content;
    content.onMessage.addListener((message) => fromDocument(session, message));
    content.onDisconnect.addListener(() => {
      if (active !== session || session.phase === "stopping") return;
      void chrome.runtime.lastError;
      stop(session, "The Meet capture document disconnected.");
    });
    content.postMessage({ type: "prepare", url: session.url });
  } catch {
    stop(session, "Chrome could not access this Meet document.");
  }
}

function fromDocument(session, message) {
  if (active !== session || session.phase === "stopping") return;
  if (message?.type === "failed") {
    return stop(session, shortMessage(message.message, "Meet audio stopped."),
      message.overrun === true ? "overrun" : "document");
  }
  if (message?.type === "prepared" && session.phase === "preparing") return openNative(session);
  if (message?.type !== "audio" || session.phase !== "streaming") {
    return stop(session, "Chrome sent Meet audio outside the capture session.");
  }
  const { sequence, pcm } = message;
  if (sequence !== session.nextSequence || typeof pcm !== "string" || pcm.length !== packetLength
      || !/^[A-Za-z0-9+/]+={0,2}$/.test(pcm) || session.nextSequence - session.nextAck >= scope.packetCredits) {
    return stop(session, "Chrome returned invalid or out-of-order Meet audio.", "packet");
  }
  if (session.nextSequence === session.nextAck) session.lastAck = performance.now();
  session.nextSequence += 1;
  session.peak = Math.max(session.peak, session.nextSequence - session.nextAck);
  session.lastAudio = performance.now();
  try { session.native.postMessage({ type: "audio", sequence, pcm }); }
  catch { stop(session, "Open Scribe stopped receiving Meet audio."); }
}

function openNative(session) {
  try {
    session.phase = "awaiting-native";
    badge(session.tabId, "…", "Waiting for Open Scribe to open the recorder…");
    deadline(session, 30_000, "Open Scribe did not open its recorder in time.");
    const native = chrome.runtime.connectNative("app.open_scribe.meet");
    session.native = native;
    native.onMessage.addListener((message) => fromNative(session, message));
    native.onDisconnect.addListener(() => {
      void chrome.runtime.lastError;
      if (active === session) finish(session, session.reason || "The Open Scribe connection closed.");
    });
    native.postMessage({ type: "start" });
  } catch {
    finish(session, "Open Scribe’s Meet connection is unavailable.");
  }
}

function fromNative(session, message) {
  if (active !== session) return;
  if (message?.type === "error") return finish(session, shortMessage(message.message, "Open Scribe stopped."));
  if (message?.type === "stopped") return finish(session, session.reason);
  if (session.phase === "stopping") return;
  if (message?.type === "ready" && session.phase === "awaiting-native") {
    session.phase = "streaming";
    session.lastAudio = performance.now();
    session.lastAck = session.lastAudio;
    deadline(session, 12_000, "Open Scribe did not confirm recording.");
    if (!tellDocument(session, { type: "begin" })) return;
    session.watch = setInterval(() => watchAudio(session), 250);
    return;
  }
  if (message?.type === "recording" && session.phase === "streaming") {
    clearTimeout(session.deadline);
    return badge(session.tabId, "REC", "Recording playing Meet audio. Click to stop.");
  }
  if (message?.type === "ack" && session.phase === "streaming"
      && message.sequence === session.nextAck && session.nextAck < session.nextSequence) {
    session.nextAck += 1;
    const now = performance.now();
    session.maxAckGapMs = Math.max(session.maxAckGapMs, Math.round(now - session.lastAck));
    session.lastAck = now;
    tellDocument(session, { type: "credit" });
    return;
  }
  stop(session, "Open Scribe returned an unexpected capture response.", "reply");
}

function tellDocument(session, message) {
  try {
    session.content.postMessage(message);
    return true;
  } catch {
    stop(session, "The Meet capture document disconnected.");
    return false;
  }
}

function watchAudio(session) {
  const now = performance.now();
  if (now - session.lastAudio > 2_000) stop(session, "Chrome stopped supplying Meet audio.", "audioTimeout");
  else if (session.nextAck < session.nextSequence && now - session.lastAck > 2_000) {
    stop(session, "Open Scribe stopped accepting Meet audio.", "ackTimeout");
  }
}

function deadline(session, milliseconds, reason) {
  clearTimeout(session.deadline);
  session.deadline = setTimeout(() => stop(session, reason), milliseconds);
}

function stop(session, reason, code = "connection") {
  if (active !== session || session.phase === "stopping") return;
  session.phase = "stopping";
  session.reason = reason;
  clearTimeout(session.deadline);
  clearInterval(session.watch);
  session.content?.disconnect();
  if (!session.native) return finish(session, reason);
  try {
    // Only counters and fixed codes cross the bridge. Never send the title,
    // URL, document error text or media in terminal diagnostics.
    const pending = session.nextSequence > session.nextAck;
    session.native.postMessage({ type: reason ? "interrupted" : "stop", reason: reason ? code : "user",
      sent: session.nextSequence, acked: session.nextAck, peak: session.peak,
      gapMs: Math.max(session.maxAckGapMs, pending ? Math.round(performance.now() - session.lastAck) : 0) });
    session.deadline = setTimeout(() => finish(session, reason || "Open Scribe did not confirm Stop."), 5_000);
  } catch {
    finish(session, reason || "The Open Scribe connection closed.");
  }
}

function finish(session, reason) {
  if (active !== session) return;
  active = null;
  clearTimeout(session.deadline);
  clearInterval(session.watch);
  session.content?.disconnect();
  session.native?.disconnect();
  badge(session.tabId, reason ? "!" : "", reason || "Record playing Meet audio");
}

function shortMessage(message, fallback) {
  return typeof message === "string" && message.length <= 180 ? message : fallback;
}

function badge(tabId, text, title) {
  chrome.action.setBadgeText({ tabId, text }).catch(() => {});
  chrome.action.setBadgeBackgroundColor({ tabId, color: text === "REC" ? "#9f2323" : "#405268" }).catch(() => {});
  chrome.action.setTitle({ tabId, title }).catch(() => {});
}
