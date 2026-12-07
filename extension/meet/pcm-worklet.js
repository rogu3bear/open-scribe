"use strict";

class OpenScribePCM extends AudioWorkletProcessor {
  constructor(options) {
    super();
    const { packetSamples, packetCredits } = options.processorOptions;
    this.packetSamples = packetSamples;
    this.packet = new DataView(new ArrayBuffer(packetSamples * 2));
    this.used = 0;
    this.credits = packetCredits;
    this.sequence = 0;
    this.port.onmessage = ({ data }) => {
      if (data === "credit" && this.credits < packetCredits) this.credits += 1;
    };
  }

  process(inputs) {
    // The explicit mono input uses the AudioWorklet node's speaker downmix.
    const samples = inputs[0]?.[0];
    if (!samples) return true;
    for (const sample of samples) {
      const value = Math.fround(Math.max(-1, Math.min(1, sample)));
      this.packet.setInt16(this.used * 2, Math.round(value * (value < 0 ? 32768 : 32767)), true);
      this.used += 1;
      if (this.used !== this.packetSamples) continue;
      if (this.credits === 0) {
        this.port.postMessage({ type: "overrun" });
        return false;
      }
      const buffer = this.packet.buffer;
      this.port.postMessage({ type: "pcm", sequence: this.sequence++, buffer }, [buffer]);
      this.credits -= 1;
      this.packet = new DataView(new ArrayBuffer(this.packetSamples * 2));
      this.used = 0;
    }
    // The output is zero-filled. Original audio keeps flowing through Meet.
    return true;
  }
}

registerProcessor("open-scribe-meet-pcm", OpenScribePCM);
