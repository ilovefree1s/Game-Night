/* Game Night: shared sound settings and background music.
   Two volumes, saved on this device and set from Settings on the home screen:
     gn_sfx    how loud each game's sound effects are (0 to 1)
     gn_music  how loud the background music is (0 to 1; 0 turns it off)
   The music is made here with the browser's synth, so there are no audio files to load. It starts on the
   first tap (browsers don't allow sound before that) and pauses when the page is in the background.
   A game can play its own song instead: <script src="../../shared/audio.js" data-song="song.mp3">. It loops
   seamlessly, follows the same music volume, and the game can turn it down for a while with GNAudio.duck(0.5).
   A game can also start a track of its own while it plays (Hot Potato's song): GNAudio.track.play(url), .rate(1.4),
   .pause(), .stop(). It replaces the background music while it plays and follows the music volume. */
(() => {
  const SONG = (document.currentScript && document.currentScript.dataset.song) || '';
  const read = (key, fallback) => {
    try { const raw = localStorage.getItem(key); const n = raw === null ? fallback : Number(raw); return Number.isFinite(n) ? Math.max(0, Math.min(1, n)) : fallback; }
    catch { return fallback; }
  };
  const save = (key, v) => { try { localStorage.setItem(key, String(v)); } catch { /* private mode: lasts for this visit */ } };

  let sfx = read('gn_sfx', 1);
  let music = read('gn_music', 0.3);
  let muted = false;            // a game's own sound button silences the music too
  let duck = 1;                 // the game can turn its song down (e.g. during a draft)
  let songSrc = null; let songLoading = false;
  let ctx = null; let master = null; let timer = 0; let nextBar = 0; let bar = 0; let tapped = false;
  let trk = null; let trkNode = null; let trkGain = null; let trkUrl = ''; let trkOk = false; let trkOn = false; let trkRate = 1;

  // A slow four-chord loop: soft pad, a bass note, and a few plucked notes on top.
  const BPM = 76; const BEAT = 60 / BPM; const BAR = BEAT * 4;
  const hz = (midi) => 440 * 2 ** ((midi - 69) / 12);
  const CHORDS = [
    { bass: 45, pad: [57, 60, 64, 67], arp: [72, 76, 79, 76] },   // A minor 7
    { bass: 41, pad: [57, 60, 65, 69], arp: [72, 77, 81, 77] },   // F major 7
    { bass: 48, pad: [55, 60, 64, 71], arp: [72, 76, 83, 79] },   // C major 7
    { bass: 43, pad: [55, 59, 62, 67], arp: [71, 74, 79, 74] },   // G major
  ];

  function voice(freq, at, dur, type, peak, attack, release) {
    const o = ctx.createOscillator(); const g = ctx.createGain();
    o.type = type; o.frequency.value = freq;
    g.gain.setValueAtTime(0.0001, at);
    g.gain.linearRampToValueAtTime(peak, at + attack);
    g.gain.setValueAtTime(peak, Math.max(at + attack, at + dur - release));
    g.gain.linearRampToValueAtTime(0.0001, at + dur);
    o.connect(g).connect(master); o.start(at); o.stop(at + dur + 0.05);
  }
  function scheduleBar(at, n) {
    const c = CHORDS[n % CHORDS.length];
    for (const m of c.pad) voice(hz(m), at, BAR + 0.3, 'sine', 0.09, 0.9, 1.1);
    voice(hz(c.bass), at, BAR * 0.95, 'triangle', 0.16, 0.05, 0.8);
    // plucks on the off-beats, a different pattern every other time round
    const steps = Math.floor(n / CHORDS.length) % 2 ? [1, 3, 5, 6] : [1, 3, 4, 7];
    steps.forEach((s, i) => voice(hz(c.arp[i % c.arp.length]), at + s * (BEAT / 2), 0.55, 'triangle', 0.07, 0.01, 0.45));
  }
  // A game's own song: load it once, then loop it.
  function startSong() {
    if (songSrc || songLoading || !ctx) return;
    songLoading = true;
    fetch(SONG).then((r) => r.arrayBuffer()).then((b) => new Promise((ok, no) => ctx.decodeAudioData(b, ok, no)))
      .then((buf) => { songSrc = ctx.createBufferSource(); songSrc.buffer = buf; songSrc.loop = true; songSrc.connect(master); songSrc.start(); })
      .catch(() => { songLoading = false; });
  }
  function pump() {
    if (!ctx || ctx.state !== 'running') return;
    if (trkOn) return;                                   // a game track is playing instead
    if (SONG) { startSong(); return; }
    if (nextBar < ctx.currentTime) nextBar = ctx.currentTime + 0.1;
    while (nextBar < ctx.currentTime + 1.2) { scheduleBar(nextBar, bar); bar += 1; nextBar += BAR; }
  }
  const level = () => (muted ? 0 : music) * (SONG ? 0.8 : 0.5) * duck;
  function apply() {
    const on = tapped && level() > 0 && !document.hidden;
    if (on && !ctx) {
      try { ctx = new (window.AudioContext || window.webkitAudioContext)(); } catch { ctx = null; return; }
      master = ctx.createGain(); master.gain.value = 0.0001; master.connect(ctx.destination);
    }
    if (!ctx) return;
    master.gain.setTargetAtTime(Math.max(0.0001, trkOn ? 0 : level()), ctx.currentTime, 0.15);
    if (trkGain) trkGain.gain.setTargetAtTime(Math.max(0.0001, (muted ? 0 : music) * 0.9), ctx.currentTime, 0.1);
    if (on) {
      if (ctx.state !== 'running') ctx.resume().then(pump).catch(() => {});
      if (!timer) timer = setInterval(pump, 300);
      pump();
    } else {
      clearInterval(timer); timer = 0;
      if (ctx.state === 'running') setTimeout(() => { if (ctx && !(tapped && level() > 0 && !document.hidden)) ctx.suspend().catch(() => {}); }, 500);
    }
  }
  const wake = () => { tapped = true; apply(); };
  ['pointerdown', 'keydown', 'touchend'].forEach((t) => window.addEventListener(t, wake, { passive: true }));
  document.addEventListener('visibilitychange', apply);

  // A short blip at the current effects volume, so the slider can be heard while it is dragged.
  function blip() {
    if (sfx <= 0) return;
    try {
      const a = ctx || new (window.AudioContext || window.webkitAudioContext)();
      if (!ctx) { ctx = a; master = a.createGain(); master.gain.value = 0.0001; master.connect(a.destination); }
      if (a.state !== 'running') a.resume();
      const o = a.createOscillator(); const g = a.createGain(); const t = a.currentTime;
      o.type = 'triangle'; o.frequency.setValueAtTime(660, t); o.frequency.setValueAtTime(990, t + 0.07);
      g.gain.setValueAtTime(0.0001, t); g.gain.exponentialRampToValueAtTime(Math.max(0.0002, 0.12 * sfx), t + 0.015); g.gain.exponentialRampToValueAtTime(0.0001, t + 0.2);
      o.connect(g).connect(a.destination); o.start(t); o.stop(t + 0.25);
    } catch { /* sound is optional */ }
  }

  // ---- a game's own track (plays through Web Audio so the music slider works on iPhones too)
  function trkEnsure(url) {
    if (trk && trkUrl === url) return;
    if (trk) { try { trk.pause(); } catch { /* gone */ } }
    trkUrl = url; trkOk = false;
    trk = new Audio(url); trk.loop = true; trk.preload = 'auto'; trk.crossOrigin = 'anonymous';
    if ('preservesPitch' in trk) trk.preservesPitch = true;
    trk.addEventListener('canplaythrough', () => { trkOk = true; });
    trk.addEventListener('error', () => { trkOk = false; });
    trkNode = null; trkGain = null;
  }
  function trkWire() {
    if (!ctx || trkNode || !trk) return;
    try { trkNode = ctx.createMediaElementSource(trk); trkGain = ctx.createGain(); trkNode.connect(trkGain).connect(ctx.destination); } catch { trkNode = null; }
  }
  const track = {
    play(url) {
      trkEnsure(url); trkOn = true; tapped = true;
      if (!ctx) { try { ctx = new (window.AudioContext || window.webkitAudioContext)(); master = ctx.createGain(); master.gain.value = 0.0001; master.connect(ctx.destination); } catch { ctx = null; } }
      if (ctx && ctx.state !== 'running') ctx.resume().catch(() => {});
      trkWire(); apply();
      trk.playbackRate = trkRate;
      if (trk.paused) trk.play().catch(() => {});
    },
    pause() { if (trk && !trk.paused) trk.pause(); },
    stop() { trkOn = false; if (trk) { trk.pause(); try { trk.currentTime = 0; } catch { /* not loaded */ } } trkRate = 1; apply(); },
    rate(r) { trkRate = Math.max(0.5, Math.min(2, Number(r) || 1)); if (trk && Math.abs(trk.playbackRate - trkRate) > 0.01) trk.playbackRate = trkRate; },
    ok: () => trkOk,
  };

  window.GNAudio = {
    track,
    sfx: () => sfx,
    music: () => music,
    setSfx(v) { sfx = Math.max(0, Math.min(1, Number(v) || 0)); save('gn_sfx', sfx); },
    setMusic(v) { music = Math.max(0, Math.min(1, Number(v) || 0)); save('gn_music', music); tapped = true; apply(); },
    mute(on) { muted = !!on; apply(); },
    duck(v) { const d = Math.max(0, Math.min(1, Number(v))); if (d !== duck) { duck = d; apply(); } },
    blip,
  };
})();
