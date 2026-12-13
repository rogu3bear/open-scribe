"use strict";

(() => {
  if (globalThis.openScribeMeetListening) return;
  globalThis.openScribeMeetListening = true;
  const scope = globalThis.openScribeMeetScope;

  chrome.runtime.onConnect.addListener((port) => {
    if (port.name !== scope.port || port.sender?.id !== chrome.runtime.id) return;
    new MeetMediaCapture(port).listen();
  });

  function playingMedia() {
    const tracks = new Map();
    for (const element of document.querySelectorAll("audio, video")) {
      if (element.paused || element.ended || element.muted || element.volume <= 0
          || element.readyState < HTMLMediaElement.HAVE_CURRENT_DATA) continue;
      if (!(element.srcObject instanceof MediaStream)) continue;
      const candidates = element.srcObject.getAudioTracks().filter((track) =>
        track.readyState === "live" && track.enabled && !track.muted);
      if (candidates.length === 0) continue;
      if (candidates.length !== 1) {
        throw new Error("This Meet playback setup cannot be copied safely.");
      }
      const track = candidates[0];
      tracks.set(track, Math.max(tracks.get(track) ?? 0, element.volume));
    }
    if (tracks.size === 0) throw new Error("No accessible playing Meet call audio was found.");
    if (tracks.size > 16) throw new Error("This Meet playback setup cannot be copied safely.");
    return tracks;
  }

  class MeetMediaCapture {
    constructor(port) {
      this.port = port;
      this.listeners = new AbortController();
      this.sources = new Map();
      this.phase = "idle";
    }

    listen() {
      this.port.onDisconnect.addListener(() => this.finish());
      this.port.onMessage.addListener((message) => {
        if (message?.type === "prepare" && this.phase === "idle") this.prepare(message.url);
        else if (message?.type === "begin" && this.phase === "ready") this.begin();
        else if (message?.type === "credit" && this.phase === "running") this.worklet.port.postMessage("credit");
        else if (message?.type === "stop") this.finish();
      });
    }

    async prepare(url) {
      this.phase = "preparing";
      this.url = url;
      try {
        this.checkDocument();
        playingMedia();
        const signal = this.listeners.signal;
        const documentEnded = () => this.fail("The Meet document closed or navigated.");
        window.addEventListener("pagehide", documentEnded, { signal });
        document.addEventListener("freeze", documentEnded, { signal });

        this.context = new AudioContext({ sampleRate: scope.sampleRate, sinkId: { type: "none" } });
        if (this.context.sinkId?.type !== "none" || this.context.sampleRate !== scope.sampleRate) {
          throw new Error("Chrome could not open a silent 48 kHz capture sink.");
        }
        await this.context.audioWorklet.addModule(chrome.runtime.getURL("pcm-worklet.js"));
        if (this.phase !== "preparing") return;
        await this.context.resume();
        if (this.phase !== "preparing") return;
        if (this.context.state !== "running" || this.context.sinkId?.type !== "none") {
          throw new Error("Chrome could not start the silent capture sink.");
        }
        this.context.addEventListener("statechange", () => {
          if (this.context.state !== "running") this.fail("Chrome suspended the capture stream.");
        }, { signal });
        this.context.addEventListener("sinkchange", () => {
          this.fail("Chrome changed the capture output.");
        }, { signal });
        this.worklet = new AudioWorkletNode(this.context, "open-scribe-meet-pcm", {
          channelCount: 1,
          channelCountMode: "explicit",
          channelInterpretation: "speakers",
          processorOptions: { packetSamples: scope.packetSamples, packetCredits: scope.packetCredits },
        });
        this.worklet.addEventListener("processorerror", () => this.fail("The Meet audio processor stopped."), { signal });
        this.worklet.port.onmessage = ({ data }) => this.sendPacket(data);
        this.checkDocument();
        this.phase = "ready";
        this.port.postMessage({ type: "prepared" });
      } catch (error) {
        this.fail(error instanceof Error && error.name === "Error"
          ? error.message : "Chrome could not prepare Meet audio capture.");
      }
    }

    begin() {
      this.phase = "running";
      this.refresh();
      if (this.phase !== "running") return;
      try {
        this.worklet.connect(this.context.destination);
        this.watch = setInterval(() => this.refresh(), 200);
      } catch {
        this.fail("Chrome could not start the Meet audio processor.");
      }
    }

    checkDocument() {
      if (!scope.accepts(location.href) || location.href !== this.url) {
        throw new Error("The Meet document changed before capture.");
      }
    }

    refresh() {
      try {
        this.checkDocument();
        if (this.context.sinkId?.type !== "none") throw new Error("Chrome changed the capture output.");
        // Meet owns the physical playback route. Its live input tracks feed our silent graph.
        const tracks = playingMedia();
        for (const [track, nodes] of this.sources) {
          if (tracks.has(track)) continue;
          nodes.source.disconnect();
          nodes.gain.disconnect();
          this.sources.delete(track);
        }
        for (const [track, volume] of tracks) {
          if (!this.sources.has(track)) {
            const source = this.context.createMediaStreamSource(new MediaStream([track]));
            const gain = this.context.createGain();
            gain.gain.value = volume;
            source.connect(gain).connect(this.worklet);
            this.sources.set(track, { source, gain });
          } else {
            this.sources.get(track).gain.gain.value = volume;
          }
        }
      } catch (error) {
        this.fail(error instanceof Error && error.name === "Error"
          ? error.message : "Meet audio could not continue.");
      }
    }

    sendPacket(data) {
      if (this.phase !== "running") return;
      if (data.type === "overrun") {
        this.fail("Open Scribe did not accept Meet audio quickly enough.", true);
        return;
      }
      if (data.type !== "pcm" || data.buffer.byteLength !== scope.packetSamples * 2) {
        this.fail("The Meet audio processor returned an invalid packet.");
        return;
      }
      try {
        const pcm = btoa(String.fromCharCode(...new Uint8Array(data.buffer)));
        this.port.postMessage({ type: "audio", sequence: data.sequence, pcm });
      } catch {
        this.finish();
      }
    }

    fail(message, overrun = false) {
      if (this.phase === "finished") return;
      try { this.port.postMessage({ type: "failed", message, overrun }); } catch { /* Connection closed. */ }
      this.finish();
    }

    finish() {
      if (this.phase === "finished") return;
      this.phase = "finished";
      this.listeners.abort();
      clearInterval(this.watch);
      this.worklet?.port.close();
      this.worklet?.disconnect();
      for (const { source, gain } of this.sources.values()) {
        source.disconnect();
        gain.disconnect();
      }
      this.sources.clear();
      // The input tracks are owned by Meet. Only release the private graph.
      this.context?.close().catch(() => {});
    }
  }
})();
