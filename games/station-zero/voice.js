/* Station Zero: the voices. Used by the game (app.js) and by the page that lets you hear every line (voices.html).

   Phones read text in a flat voice, so the virus's lines are broken into short phrases and each phrase is given
   its own pitch and speed: shouted bits go up and fast, the last words drop low and slow, "human" is drawn out.
   The evil laugh isn't speech: it's built from sound (see below), so it is the same on every phone. */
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

  // ---- the laugh
  // Built from sound, not speech, so it is the same on every phone. It's shaped like a classic talking-toy villain:
  // five quick "ha"s about a fifth of a second apart, a long "haaaa" that sags, and one last short one.
  // The voice is a buzzy tone pushed through "ah" vowel resonances and then a small tinny speaker.
  let actx = null;
  const audio = () => { try { actx = actx || new (window.AudioContext || window.webkitAudioContext)(); if (actx.state === 'suspended') actx.resume(); } catch { actx = null; } return actx; };
  //            start  long   pitch from → to (Hz)
  const HAS = [[0.00, 0.17, 262, 240], [0.21, 0.15, 256, 236], [0.40, 0.15, 248, 226], [0.58, 0.16, 236, 214], [0.78, 0.13, 226, 206],
    [0.99, 0.60, 204, 172], [1.75, 0.35, 186, 148]];
  function buildLaugh(ctx, t0, vol) {
    // the little speaker: no bass at all, a honk around 2 kHz, nothing above 3 kHz, and a bit of crunch
    const hp = ctx.createBiquadFilter(); hp.type = 'highpass'; hp.frequency.value = 1350; hp.Q.value = 0.9;
    const hp2 = ctx.createBiquadFilter(); hp2.type = 'highpass'; hp2.frequency.value = 1250; hp2.Q.value = 0.7;
    const honk = ctx.createBiquadFilter(); honk.type = 'peaking'; honk.frequency.value = 1950; honk.Q.value = 1.2; honk.gain.value = 9;
    const lp = ctx.createBiquadFilter(); lp.type = 'lowpass'; lp.frequency.value = 2900; lp.Q.value = 0.9;
    const crunch = ctx.createWaveShaper(); const curve = new Float32Array(257);
    for (let i = 0; i < 257; i++) { const x = i / 128 - 1; curve[i] = Math.tanh(2.6 * x); }
    crunch.curve = curve;
    const out = ctx.createGain(); out.gain.value = vol;
    hp.connect(hp2).connect(honk).connect(crunch).connect(lp).connect(out).connect(ctx.destination);
    const noise = ctx.createBuffer(1, Math.ceil(ctx.sampleRate * 1.0), ctx.sampleRate); const nd = noise.getChannelData(0);
    for (let k = 0; k < nd.length; k++) nd[k] = Math.random() * 2 - 1;

    for (const [at, len, f0, f1] of HAS) {
      const t = t0 + at; const long = len > 0.3;
      // "ah": three vowel resonances
      const mouth = ctx.createGain(); mouth.gain.value = 1;
      for (const [freq, q, g] of [[1050, 5, 0.5], [1750, 7, 1.0], [2350, 8, 0.9]]) {
        const bp = ctx.createBiquadFilter(); bp.type = 'bandpass'; bp.frequency.value = freq; bp.Q.value = q;
        const gg = ctx.createGain(); gg.gain.value = g; mouth.connect(bp).connect(gg).connect(hp);
      }
      // the voice: a buzz whose pitch falls through the syllable
      const env = ctx.createGain(); env.gain.setValueAtTime(0.0001, t);
      env.gain.exponentialRampToValueAtTime(1, t + 0.018);
      env.gain.setValueAtTime(1, t + len * (long ? 0.86 : 0.6));
      env.gain.exponentialRampToValueAtTime(0.0001, t + len);
      for (const detune of [1]) {
        const o = ctx.createOscillator(); o.type = 'sawtooth';
        o.frequency.setValueAtTime(f0 * detune, t); o.frequency.exponentialRampToValueAtTime(f1 * detune, t + len);
        if (long) {            // a long "haaa" shakes
          const wob = ctx.createOscillator(); wob.frequency.value = 5.5; const depth = ctx.createGain(); depth.gain.value = 3;
          wob.connect(depth).connect(o.frequency); wob.start(t); wob.stop(t + len + 0.02);
        }
        const og = ctx.createGain(); og.gain.value = 0.9; o.connect(og).connect(env); o.start(t); o.stop(t + len + 0.02);
      }
      env.connect(mouth);
      // breath: the "h" in front, and a little air all the way through
      const air = ctx.createBufferSource(); air.buffer = noise; air.loop = true;
      const ag = ctx.createGain(); ag.gain.setValueAtTime(0.0001, Math.max(0, t - 0.045));
      ag.gain.exponentialRampToValueAtTime(0.5, t - 0.005 > 0 ? t - 0.005 : 0.001);
      ag.gain.exponentialRampToValueAtTime(0.09, t + 0.04);
      ag.gain.exponentialRampToValueAtTime(0.0001, t + len);
      air.connect(ag).connect(mouth); air.start(Math.max(0, t - 0.045), Math.random() * 0.5); air.stop(t + len + 0.02);
    }
    return 2.2;       // seconds
  }
  function laugh(vol = 1) {
    const ctx = audio(); if (!ctx || vol <= 0) return 0;
    return buildLaugh(ctx, ctx.currentTime + 0.06, 0.6 * vol);
  }

  // Says a line. opts: { volume 0-1, laugh: true to laugh when it's done, onstart, onend }
  function speak(text, who, opts = {}) {
    const vol = opts.volume === undefined ? 1 : opts.volume;
    if (!synth || vol <= 0) { if (opts.onstart) opts.onstart(); const wait = opts.laugh ? laugh(vol) : 0; if (opts.onend) setTimeout(opts.onend, wait * 1000); return; }
    const voice = english();
    const parts = who === 'virus' ? phrases(text) : [text];
    const us = parts.map((p, i) => {
      const u = new SpeechSynthesisUtterance(p);
      if (voice) u.voice = voice;
      u.volume = vol;
      if (who === 'virus') { const [pitch, rate] = virusStyle(p, i, parts.length); u.pitch = pitch; u.rate = rate; }
      else { u.pitch = 1.25; u.rate = 1.02; }
      return u;
    });
    if (opts.onstart) us[0].onstart = opts.onstart;
    let done = false; const last = us[us.length - 1];
    last.onend = last.onerror = () => {
      if (done) return; done = true;
      const wait = opts.laugh ? laugh(vol) : 0;                 // the laugh comes straight after the last word
      if (opts.onend) setTimeout(opts.onend, wait * 1000);
    };
    for (const u of us) synth.speak(u);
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
