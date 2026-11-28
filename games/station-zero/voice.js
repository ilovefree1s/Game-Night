/* Station Zero: the voices. Used by the game (app.js) and by the page that lets you hear every line (voices.html).

   Phones read text in a flat voice, so the virus's lines are broken into short phrases and each phrase is given
   its own pitch and speed: shouted bits go up and fast, the last words drop low and slow, "human" is drawn out.
   The evil laugh is spoken the same way: the virus just says "Ha ha ha ha ha". */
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

  // The laugh is just the virus saying it: "Ha ha ha ha ha", low and mean.
  const LAUGH = { quick: ['Ha ha ha ha ha!', 0.01, 1.15], slow: ['Ha! Ha! Ha! Ha!', 0.01, 0.9] };
  function laughUtterance(vol, style) {
    const [text, pitch, rate] = LAUGH[style] || LAUGH.quick;
    const u = new SpeechSynthesisUtterance(text); const voice = english();
    if (voice) u.voice = voice;
    u.volume = vol; u.pitch = pitch; u.rate = rate;
    return u;
  }
  function laugh(vol = 1, style = 'quick') {
    if (!synth || vol <= 0) return;
    synth.speak(laughUtterance(vol, style));
  }

  // Says a line. opts: { volume 0-1, laugh: true to laugh when it's done, onstart, onend }
  function speak(text, who, opts = {}) {
    const vol = opts.volume === undefined ? 1 : opts.volume;
    if (!synth || vol <= 0) { if (opts.onstart) opts.onstart(); if (opts.onend) opts.onend(); return; }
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
    if (opts.laugh) us.push(laughUtterance(vol, opts.laugh === true ? 'quick' : opts.laugh));
    if (opts.onstart) us[0].onstart = opts.onstart;
    let done = false; const last = us[us.length - 1];
    last.onend = last.onerror = () => { if (!done) { done = true; if (opts.onend) opts.onend(); } };
    for (const u of us) synth.speak(u);
  }

  // Phones only let a page talk after a tap, so the first tap says nothing, quietly, and wakes the sound up.
  let unlocked = false;
  function unlock() {
    if (unlocked) return; unlocked = true;
    if (synth) { try { const u = new SpeechSynthesisUtterance(' '); u.volume = 0; synth.speak(u); } catch { /* fine */ } }
  }
  document.addEventListener('pointerdown', unlock, { once: true });

  window.SZVoice = { speak, laugh, cancel: () => { if (synth) synth.cancel(); }, can: !!synth, phrases, virusStyle };
})();
