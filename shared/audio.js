/* Game Night: shared sound settings and background music.
   Two volumes, saved on this device and set from Settings on the home screen:
     gn_sfx    how loud each game's sound effects are (0 to 1)
     gn_music  how loud the background music is (0 to 1; 0 turns it off)
   The menus (the home screen, and every game's first screen and lobby) play the songs in MENU below, in a random
   order. Once a game starts it's quiet music made here with the browser's synth. It all starts on the first tap
   (browsers don't allow sound before that) and pauses when the page is in the background.
   A game can play its own song instead: <script src="../../shared/audio.js" data-song="song.mp3">. It loops
   seamlessly, follows the same music volume, and the game can turn it down for a while with GNAudio.duck(0.5).
   A game can also play tracks of its own (Hot Potato's two songs): GNAudio.track.play(url, {vol, restart}), .rate(1.4),
   .pause(), .stop(). Only one plays at a time. It replaces the background music while it plays and follows the music volume. */
(() => {
  const SONG = (document.currentScript && document.currentScript.dataset.song) || '';
  // To add a menu song: put the mp3 in /songs and add its name here.
  const MENU = ['curious-motif.mp3', 'family-game-night.mp3'];
  const ROOT = new URL('../songs/', (document.currentScript && document.currentScript.src) || location.href).href;
  const inMenu = () => { const p = document.body ? document.body.dataset.phase : ''; return !p || p === 'menu' || p === 'lobby'; };
  const read = (key, fallback) => {
    try { const raw = localStorage.getItem(key); const n = raw === null ? fallback : Number(raw); return Number.isFinite(n) ? Math.max(0, Math.min(1, n)) : fallback; }
    catch { return fallback; }
  };
  const save = (key, v) => { try { localStorage.setItem(key, String(v)); } catch { /* private mode: lasts for this visit */ } };

  let sfx = read('gn_sfx', 1);
  let music = read('gn_music', 0.3);
  let muted = false;            // a game's own sound button silences the music too
  let duck = 1;                 // the game can turn its song down (e.g. during a draft)
  let songSrc = null; let songLoading = false; let songName = ''; let songAt = 0; let songFails = 0;      // songAt: the clock time when this song was at 0:00
  let songBus = null; let synthBus = null;
  let ctx = null; let master = null; let timer = 0; let nextBar = 0; let bar = 0; let tapped = false;
  const trks = {}; let trkCur = null; let trkOn = false; let trkRate = 1;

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
    o.connect(g).connect(synthBus); o.start(at); o.stop(at + dur + 0.05);
  }
  function scheduleBar(at, n) {
    const c = CHORDS[n % CHORDS.length];
    for (const m of c.pad) voice(hz(m), at, BAR + 0.3, 'sine', 0.09, 0.9, 1.1);
    voice(hz(c.bass), at, BAR * 0.95, 'triangle', 0.16, 0.05, 0.8);
    // plucks on the off-beats, a different pattern every other time round
    const steps = Math.floor(n / CHORDS.length) % 2 ? [1, 3, 5, 6] : [1, 3, 4, 7];
    steps.forEach((s, i) => voice(hz(c.arp[i % c.arp.length]), at + s * (BEAT / 2), 0.55, 'triangle', 0.07, 0.01, 0.45));
  }
  function build(a) {
    ctx = a; master = a.createGain(); master.gain.value = 0.0001; master.connect(a.destination);
    songBus = a.createGain(); songBus.gain.value = 0.0001; songBus.connect(master); synthBus = a.createGain(); synthBus.gain.value = 0.0001; synthBus.connect(master);
  }
  const wantSong = () => !!SONG || (songFails < MENU.length && inMenu());
  // Which menu song: carry on with the one that was playing on the page before, or else any one but the last one heard.
  function pickSong() {
    let was = null; try { was = JSON.parse(localStorage.getItem('gn_song')); } catch { /* nothing saved */ }
    if (was && !songName && MENU.includes(was.name) && Date.now() - was.t < 12000 && Date.now() >= was.t) return { name: was.name, from: was.at };
    const last = songName || (was && was.name); const rest = MENU.filter((m) => m !== last); const list = rest.length ? rest : MENU;
    return { name: list[Math.floor(Math.random() * list.length)], from: 0 };
  }
  function keepPlace() {
    if (SONG || !songSrc || !songName) return;
    try { localStorage.setItem('gn_song', JSON.stringify({ name: songName, at: Math.max(0, +(ctx.currentTime - songAt).toFixed(2)), t: Date.now() })); } catch { /* private mode */ }
  }
  // A game's own song loops. Menu songs play one after another.
  function startSong() {
    if (songSrc || songLoading || !ctx) return;
    songLoading = true;
    const next = SONG ? { name: SONG, from: 0 } : pickSong(); songName = next.name;
    fetch(SONG || ROOT + next.name).then((r) => { if (!r.ok) throw new Error('no song'); return r.arrayBuffer(); }).then((b) => new Promise((ok, no) => ctx.decodeAudioData(b, ok, no)))
      .then((buf) => {
        songLoading = false; songFails = 0; if (!wantSong()) return;                            // the game started while it was loading
        const src = ctx.createBufferSource(); const from = next.from < buf.duration - 3 ? next.from : 0;
        songSrc = src; src.buffer = buf; src.loop = !!SONG; src.connect(songBus); src.onended = () => { if (songSrc === src) { songSrc = null; pump(); } };
        songAt = ctx.currentTime - from; src.start(0, from); keepPlace();
      })
      .catch(() => { songLoading = false; songFails += 1; });
  }
  function mix() {                                       // songs in the menus, the quiet music in a game, with a short fade between them
    const s = wantSong(); const t = ctx.currentTime;
    songBus.gain.setTargetAtTime(s ? 0.8 : 0.0001, t, 0.35); synthBus.gain.setTargetAtTime(s ? 0.0001 : 0.5, t, 0.35);
    if (!s && songSrc) { const old = songSrc; songSrc = null; old.stop(t + 2); }
    return s;
  }
  function pump() {
    if (!ctx || ctx.state !== 'running') return;
    if (mix()) { if (!trkOn) startSong(); keepPlace(); return; }
    if (trkOn) return;                                   // a game track is playing instead
    if (nextBar < ctx.currentTime) nextBar = ctx.currentTime + 0.1;
    while (nextBar < ctx.currentTime + 1.2) { scheduleBar(nextBar, bar); bar += 1; nextBar += BAR; }
  }
  const trkLevel = (vol) => Math.max(0.0001, Math.min(1, (muted ? 0 : music) * 0.9 * vol));      // never past full, so it can't crackle
  const level = () => (muted ? 0 : music) * duck;
  function apply() {
    const on = tapped && level() > 0 && !document.hidden;
    if (on && !ctx) {
      try { build(new (window.AudioContext || window.webkitAudioContext)()); } catch { ctx = null; return; }
    }
    if (!ctx) return;
    master.gain.setTargetAtTime(Math.max(0.0001, trkOn ? 0 : level()), ctx.currentTime, 0.15);
    for (const t of Object.values(trks)) if (t.gain) t.gain.gain.setTargetAtTime(trkLevel(t.vol), ctx.currentTime, 0.02);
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
      if (!ctx) build(a);
      if (a.state !== 'running') a.resume();
      const o = a.createOscillator(); const g = a.createGain(); const t = a.currentTime;
      o.type = 'triangle'; o.frequency.setValueAtTime(660, t); o.frequency.setValueAtTime(990, t + 0.07);
      g.gain.setValueAtTime(0.0001, t); g.gain.exponentialRampToValueAtTime(Math.max(0.0002, 0.12 * sfx), t + 0.015); g.gain.exponentialRampToValueAtTime(0.0001, t + 0.2);
      o.connect(g).connect(a.destination); o.start(t); o.stop(t + 0.25);
    } catch { /* sound is optional */ }
  }

  // ---- a game's own tracks (played through Web Audio so the music slider works on iPhones too).
  // Several can be loaded; only one plays at a time, and switching is an instant cut.
  function trkGet(url) {
    if (trks[url]) return trks[url];
    const el = new Audio(url); el.loop = true; el.preload = 'auto'; el.crossOrigin = 'anonymous';
    if ('preservesPitch' in el) el.preservesPitch = true;
    const t = { el, node: null, gain: null, ok: false, vol: 1 };
    el.addEventListener('canplaythrough', () => { t.ok = true; });
    el.addEventListener('error', () => { t.ok = false; });
    trks[url] = t; return t;
  }
  function trkWire(t) {
    if (!ctx || t.node) return;
    try { t.node = ctx.createMediaElementSource(t.el); t.gain = ctx.createGain(); t.gain.gain.value = 0.0001; t.node.connect(t.gain).connect(ctx.destination); } catch { t.node = null; }
  }
  const track = {
    // play(url, {vol, restart, from}): vol on top of the music slider (over 1 = louder than the background music, up to 5); restart jumps to `from` seconds (default 0).
    play(url, opt = {}) {
      const t = trkGet(url); trkOn = true; tapped = true;
      if (!ctx) { try { build(new (window.AudioContext || window.webkitAudioContext)()); } catch { ctx = null; } }
      if (ctx && ctx.state !== 'running') ctx.resume().catch(() => {});
      for (const [u, o] of Object.entries(trks)) if (u !== url && !o.el.paused) o.el.pause();
      trkWire(t);
      const vol = opt.vol == null ? 1 : Math.max(0, Math.min(5, opt.vol));
      const changed = trkCur !== url || t.vol !== vol; t.vol = vol; trkCur = url;
      if (opt.restart) {
        const at = Math.max(0, Number(opt.from) || 0);
        if (t.el.readyState >= 1) { try { t.el.currentTime = at; } catch { /* not seekable yet */ } }
        else t.el.addEventListener('loadedmetadata', () => { try { t.el.currentTime = at; } catch { /* not seekable */ } }, { once: true });
      }
      if (t.gain && changed) t.gain.gain.setValueAtTime(trkLevel(vol), ctx.currentTime);
      if (changed) apply();
      if (Math.abs(t.el.playbackRate - trkRate) > 0.01) t.el.playbackRate = trkRate;
      if (t.el.paused) t.el.play().catch(() => {});
    },
    pause() { for (const o of Object.values(trks)) if (!o.el.paused) o.el.pause(); },
    stop() {
      trkOn = false; trkCur = null; trkRate = 1;
      for (const o of Object.values(trks)) { o.el.pause(); try { o.el.currentTime = 0; } catch { /* not loaded */ } o.el.playbackRate = 1; }
      apply();
    },
    rate(r) { trkRate = Math.max(0.5, Math.min(2, Number(r) || 1)); const t = trkCur && trks[trkCur]; if (t && Math.abs(t.el.playbackRate - trkRate) > 0.01) t.el.playbackRate = trkRate; },
    info: () => Object.fromEntries(Object.entries(trks).map(([u, o]) => [u, { playing: !o.el.paused, vol: o.vol, rate: +o.el.playbackRate.toFixed(2), at: +o.el.currentTime.toFixed(1) }])),
    ok: (url) => { const t = trks[url || trkCur]; return !!(t && t.ok); },
  };

  window.GNAudio = {
    track,
    song: () => (songSrc ? { name: songName, at: +(ctx.currentTime - songAt).toFixed(1) } : null),
    sfx: () => sfx,
    music: () => music,
    setSfx(v) { sfx = Math.max(0, Math.min(1, Number(v) || 0)); save('gn_sfx', sfx); },
    setMusic(v) { music = Math.max(0, Math.min(1, Number(v) || 0)); save('gn_music', music); tapped = true; apply(); },
    mute(on) { muted = !!on; apply(); },
    duck(v) { const d = Math.max(0, Math.min(1, Number(v))); if (d !== duck) { duck = d; apply(); } },
    blip,
  };
})();
