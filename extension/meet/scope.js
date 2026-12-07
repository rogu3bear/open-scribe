"use strict";

// Loaded only by the service worker and the extension's isolated world.
globalThis.openScribeMeetScope = Object.freeze({
  port: "open-scribe-meet-capture",
  sampleRate: 48_000,
  packetSamples: 2_400,
  packetCredits: 8,
  accepts(value) {
    try {
      const url = new URL(value);
      return url.origin === "https://meet.google.com" && !url.username && !url.password
        && /^\/[a-z]{3}-[a-z]{4}-[a-z]{3}$/.test(url.pathname);
    } catch {
      return false;
    }
  },
});
