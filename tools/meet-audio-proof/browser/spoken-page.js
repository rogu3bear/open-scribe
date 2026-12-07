// Loaded only in the disposable WebRTC test document.
async function prepareSpokenEndpoints(context, outgoing, incoming, downlink, uplink, playback) {
  async function decode(base64) {
    const bytes = Uint8Array.from(atob(base64), c => c.charCodeAt(0));
    return context.decodeAudioData(bytes.buffer);
  }

  function record(stream) {
    const recorder = new MediaRecorder(stream, { mimeType: 'audio/webm;codecs=opus' });
    const chunks = [];
    const result = new Promise((resolve, reject) => {
      recorder.ondataavailable = event => { if (event.data.size) chunks.push(event.data); };
      recorder.onerror = event => reject(new Error(event.error?.message || 'Endpoint recorder failed'));
      recorder.onstop = async () => {
        try {
          const bytes = new Uint8Array(await new Blob(chunks).arrayBuffer());
          let binary = '';
          for (let i = 0; i < bytes.length; i += 8192) {
            binary += String.fromCharCode(...bytes.subarray(i, i + 8192));
          }
          resolve(btoa(binary));
        } catch (error) { reject(error); }
      };
    });
    recorder.start();
    return () => { recorder.stop(); return result; };
  }

  function speak(buffer, destination) {
    const voice = context.createBufferSource();
    voice.buffer = buffer;
    voice.connect(destination);
    voice.start();
    return new Promise(resolve => { voice.onended = () => { voice.disconnect(); resolve(); }; });
  }

  return {
    async speakAtBothEnds(local, remote) {
      const [localSpeech, remoteSpeech] = await Promise.all([decode(local), decode(remote)]);
      const saveLocal = record(downlink);
      const saveRemote = record(uplink);
      await new Promise(resolve => setTimeout(resolve, 350));
      await Promise.all([speak(localSpeech, outgoing), speak(remoteSpeech, incoming)]);
      await new Promise(resolve => setTimeout(resolve, 750));
      const [atMac, atPeer] = await Promise.all([saveLocal(), saveRemote()]);
      return { atMac, atPeer };
    },
    async changePlayback() {
      // The runner enables Chromium's fake media devices before opening this document.
      // A fake input grant unlocks Chromium's device labels in the isolated profile.
      const grant = await navigator.mediaDevices.getUserMedia({audio: true});
      try {
        const outputs = (await navigator.mediaDevices.enumerateDevices())
          .filter(device => device.kind === 'audiooutput' && /fake/i.test(device.label));
        const alternative = outputs.find(device => device.deviceId && device.deviceId !== 'default'
          && device.deviceId !== playback.sinkId);
        if (!alternative) throw new Error('Chrome supplied no alternate synthetic audio output');
        const saveMac = record(downlink);
        const savePeer = record(uplink);
        await new Promise(resolve => setTimeout(resolve, 700));
        const previous = playback.sinkId;
        await playback.setSinkId(alternative.deviceId);
        if (playback.sinkId !== alternative.deviceId || playback.sinkId === previous) {
          throw new Error('Chrome did not select the alternate audio output');
        }
        await new Promise(resolve => setTimeout(resolve, 700));
        const [atMac, atPeer] = await Promise.all([saveMac(), savePeer()]);
        return { from: previous || 'default', to: alternative.label, changed: true, atMac, atPeer };
      } finally { for (const track of grant.getTracks()) track.stop(); }
    },
  };
}
