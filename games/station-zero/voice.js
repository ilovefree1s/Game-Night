/* Station Zero: the voices. Used by the game (app.js) and by the page that lets you hear every line (voices.html).

   Phones read text in a flat voice, so the virus's lines are broken into short phrases and each phrase is given
   its own pitch and speed: shouted bits go up and fast, the last words drop low and slow, "human" is drawn out.
   The evil laugh isn't speech at all: it's built from sound, so it works the same on every phone. */
(() => {
  'use strict';
  const synth = window.speechSynthesis;
  let voices = [];
  if (synth) { const grab = () => { voices = synth.getVoices(); }; grab(); synth.onvoiceschanged = grab; }
  const english = () => { const en = voices.filter((v) => /^en/i.test(v.lang)); return en.find((v) => /male|david|daniel|fred|alex|guy/i.test(v.name) && !/female/i.test(v.name)) || en[0] || null; };

  // Split a line into phrases, keeping the punctuation that ends each one.
  const phrases = (text) => (text.match(/[^,.!?]+[,.!?]*/g) || [text]).map((s) => s.trim()).filter(Boolean);

  // How the virus says one phrase: [pitch 0-2, speed].
  function virusStyle(p, i, n) {
    const last = i === n - 1;
    if (/^(humans?|commandos?)[.!,]*$/i.test(p)) return [0.01, 0.6];             // dripping with contempt
    if (/^(no|now|so|wrong button|security breach)[.!,]*$/i.test(p) || (/!$/.test(p) && p.length < 18)) return [0.75, 1.05];   // barked
    if (/!$/.test(p)) return [0.5, 0.95];
    if (last) return [0.01, 0.68];                                               // the end of a line sinks
    return [i % 2 ? 0.3 : 0.12, 0.84];                                           // otherwise it rises and falls a little
  }

  let actx = null;
  const audio = () => { try { actx = actx || new (window.AudioContext || window.webkitAudioContext)(); if (actx.state === 'suspended') actx.resume(); } catch { actx = null; } return actx; };

  // The laugh: a run of deep "HA"s that slow down and sink, with an echo. `ctx` can be an offline one, for testing.
  function buildLaugh(ctx, t0, vol) {
    const out = ctx.createGain(); out.gain.value = vol;
    const echo = ctx.createDelay(0.5); echo.delayTime.value = 0.11; const fb = ctx.createGain(); fb.gain.value = 0.32;
    out.connect(ctx.destination); out.connect(echo); echo.connect(fb); fb.connect(echo); echo.connect(ctx.destination);
    const n = 8; let t = t0; let gap = 0.17;
    for (let i = 0; i < n; i++) {
      const lastOne = i === n - 1;
      const len = lastOne ? 0.55 : 0.12 + i * 0.006;
      const f = 128 * Math.pow(0.945, i);
      const env = ctx.createGain(); env.gain.setValueAtTime(0.0001, t);
      env.gain.exponentialRampToValueAtTime(lastOne ? 0.8 : 1, t + 0.025);
      env.gain.exponentialRampToValueAtTime(0.0001, t + len);
      // "ah": two vowel resonances over a buzzy voice, plus the same voice an octave down
      const f1 = ctx.createBiquadFilter(); f1.type = 'bandpass'; f1.frequency.value = 720; f1.Q.value = 4;
      const f2 = ctx.createBiquadFilter(); f2.type = 'bandpass'; f2.frequency.value = 1150; f2.Q.value = 6;
      const low = ctx.createBiquadFilter(); low.type = 'lowpass'; low.frequency.value = 420;
      const mix2 = ctx.createGain(); mix2.gain.value = 0.55; const mixLow = ctx.createGain(); mixLow.gain.value = 0.9;
      for (const [mult, type] of [[1, 'sawtooth'], [0.5, 'sawtooth'], [1.006, 'square']]) {
        const o = ctx.createOscillator(); o.type = type;
        o.frequency.setValueAtTime(f * mult * 1.12, t); o.frequency.exponentialRampToValueAtTime(f * mult * (lastOne ? 0.7 : 0.9), t + len);
        o.connect(f1); o.connect(f2); o.connect(low); o.start(t); o.stop(t + len + 0.03);
      }
      f1.connect(env); f2.connect(mix2).connect(env); low.connect(mixLow).connect(env); env.connect(out);
      // the breathy "h" in front
      const nb = ctx.createBuffer(1, Math.ceil(ctx.sampleRate * 0.05), ctx.sampleRate); const d = nb.getChannelData(0);
      for (let k = 0; k < d.length; k++) d[k] = (Math.random() * 2 - 1) * (1 - k / d.length);
      const ns = ctx.createBufferSource(); ns.buffer = nb; const hp = ctx.createBiquadFilter(); hp.type = 'highpass'; hp.frequency.value = 1400;
      const ng = ctx.createGain(); ng.gain.value = 0.16; ns.connect(hp).connect(ng).connect(out); ns.start(Math.max(0, t - 0.035));
      t += gap + len * 0.25; gap *= 1.07;
    }
    return t - t0 + 0.6;       // how long it lasts
  }
  function laugh(vol = 1) {
    const ctx = audio(); if (!ctx || vol <= 0) return 0;
    return buildLaugh(ctx, ctx.currentTime + 0.05, 0.5 * vol);
  }

  // Says a line. opts: { volume 0-1, laugh: true to laugh when it's done, onstart, onend }
  function speak(text, who, opts = {}) {
    const vol = opts.volume === undefined ? 1 : opts.volume;
    const finish = () => { if (opts.laugh) laugh(vol); if (opts.onend) opts.onend(); };
    if (!synth || vol <= 0) { if (opts.onstart) opts.onstart(); finish(); return; }
    const voice = english();
    const parts = who === 'virus' ? phrases(text) : [text];
    parts.forEach((p, i) => {
      const u = new SpeechSynthesisUtterance(p);
      if (voice) u.voice = voice;
      u.volume = vol;
      if (who === 'virus') { const [pitch, rate] = virusStyle(p, i, parts.length); u.pitch = pitch; u.rate = rate; }
      else { u.pitch = 1.25; u.rate = 1.02; }
      if (i === 0 && opts.onstart) u.onstart = opts.onstart;
      if (i === parts.length - 1) { let done = false; u.onend = u.onerror = () => { if (!done) { done = true; finish(); } }; }
      synth.speak(u);
    });
  }

  // Phones only let a page talk after a tap, so the first tap says nothing, quietly, and wakes the sound up.
  let unlocked = false;
  function unlock() {
    if (unlocked) return; unlocked = true; audio();
    if (synth) { try { const u = new SpeechSynthesisUtterance(' '); u.volume = 0; synth.speak(u); } catch { /* fine */ } }
  }
  document.addEventListener('pointerdown', unlock, { once: true });

  window.SZVoice = { speak, laugh, cancel: () => { if (synth) synth.cancel(); }, can: !!synth, buildLaugh, phrases, virusStyle };
})();
