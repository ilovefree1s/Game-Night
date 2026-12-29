/* Blockheads: game client.
   Boxes flash up on a floor and are gone; count them and answer first (or cubes fly past, blocks light up, two sides to compare). The server (supabase/blockheads/install.sql) makes each round's plan and
   marks the answers. The flying is all drawn here, from that plan and a shared clock. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `cube${params.get('p')}_` : 'cube_';
  const store = {
    get(k) { try { return localStorage.getItem(NS + k); } catch { return null; } },
    set(k, v) { try { v === null ? localStorage.removeItem(NS + k) : localStorage.setItem(NS + k, v); } catch { /* private mode */ } },
  };
  const uuid = () => (crypto.randomUUID ? crypto.randomUUID()
    : '10000000-1000-4000-8000-100000000000'.replace(/[018]/g, (c) => (c ^ (crypto.getRandomValues(new Uint8Array(1))[0] & (15 >> (c / 4)))).toString(16)));
  let token = store.get('token');
  if (!token) { token = uuid(); store.set('token', token); }

  const cfg = window.GAME_HUB || {};
  const sb = !DEV && window.supabase && cfg.supabaseUrl
    ? window.supabase.createClient(cfg.supabaseUrl, cfg.supabaseKey, { auth: { persistSession: false } })
    : null;

  async function rpc(fn, args) {
    if (DEV) {
      const res = await fetch('/rpc/' + fn, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(args) });
      const body = await res.json();
      if (body.error) throw new Error(body.error);
      return body.data;
    }
    if (!sb) throw new Error('The game server is not configured yet.');
    let data; let error;
    for (let i = 0; i < 4; i++) {          // two phones bumping into each other on the server is safe to just try again
      ({ data, error } = await sb.rpc(fn, args));
      if (!error || !(error.code === '40P01' || /deadlock/i.test(error.message || ''))) break;
      await new Promise((r) => setTimeout(r, 60 + Math.random() * 240));
    }
    if (error) throw new Error(error.message || 'Something went wrong.');
    return data;
  }

  const COLORS = ['#ff595e', '#1982c4', '#8ac926', '#ffca3a', '#6a4c93', '#ff924c', '#52a675', '#4267ac', '#c5ca30', '#b5179e', '#36949d', '#f15bb5'];
  const $ = (sel, el = document) => el.querySelector(sel);
  const app = $('#app');
  const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

  // The player's name is picked once (in Settings on the home screen) and shared by every game.
  const NAME_KEY = 'gn_name' + (params.get('p') || '');
  const savedName = () => { try { return (localStorage.getItem(NAME_KEY) || '').trim(); } catch { return ''; } };
  const saveName = (v) => { try { localStorage.setItem(NAME_KEY, v); } catch { /* private mode */ } };
  let renaming = false;
  const nameField = () => (savedName() && !renaming
    ? `<p class="playing-as">Playing as <b>${esc(savedName())}</b> <button type="button" class="link" data-act="rename">Change</button></p><input id="nick-in" type="hidden" value="${esc(savedName())}">`
    : `<input id="nick-in" maxlength="16" placeholder="Your name" aria-label="Your name" value="${esc(savedName())}" required>`);

  // ------------------------------------------------------------------ sound + toast
  let muted = store.get('muted') === '1';
  if (window.GNAudio) window.GNAudio.mute(muted);
  let actx = null;
  function ctx() {
    actx = actx || new (window.AudioContext || window.webkitAudioContext)();
    if (actx.state === 'suspended') actx.resume();
    return actx;
  }
  function tone(freq, start, dur, type = 'triangle', vol = 0.1, slideTo = 0) {
    if (muted) return;
    vol *= window.GNAudio ? window.GNAudio.sfx() : 1; if (vol < 0.0002) return;      // Settings → sound effects volume
    try {
      const a = ctx(); const t = a.currentTime + start;
      const o = a.createOscillator(); const g = a.createGain();
      o.type = type; o.frequency.setValueAtTime(freq, t);
      if (slideTo) o.frequency.exponentialRampToValueAtTime(slideTo, t + dur);
      g.gain.setValueAtTime(0.0001, t);
      g.gain.exponentialRampToValueAtTime(vol, t + 0.015);
      g.gain.exponentialRampToValueAtTime(0.0001, t + dur);
      o.connect(g).connect(a.destination); o.start(t); o.stop(t + dur + 0.05);
    } catch { /* audio is optional */ }
  }
  const sfx = {
    tap: () => tone(520, 0, 0.07),
    key: () => tone(560, 0, 0.045, 'triangle', 0.08),
    ding: (k = 0) => { tone(988, k, 0.12, 'sine', 0.13); tone(1319, k + 0.06, 0.25, 'sine', 0.1); },
    buzz: (k = 0) => tone(150, k, 0.4, 'sawtooth', 0.08, 110),
    dud: (k = 0) => tone(300, k, 0.15, 'triangle', 0.08, 240),
    back: () => tone(420, 0, 0.06, 'triangle', 0.07, 320),
    beep: () => tone(440, 0, 0.09, 'square', 0.04),
    go: () => { tone(880, 0, 0.09, 'square', 0.06); tone(1320, 0.09, 0.14, 'square', 0.06); },
    tick: () => tone(1100, 0, 0.05, 'square', 0.05),
    thaw: () => tone(700, 0, 0.09, 'triangle', 0.08, 1050),
    yes: (p) => { tone(659, 0, 0.08); tone(p > 1 ? 1047 : 880, 0.07, 0.14); if (p > 2) tone(1319, 0.16, 0.16); if (p > 4) tone(1568, 0.26, 0.3); },
    other: () => tone(700, 0, 0.06, 'triangle', 0.05),
    no: () => tone(190, 0, 0.14, 'sawtooth', 0.05, 140),
    up: () => { tone(523, 0, 0.14); tone(415, 0.14, 0.14); tone(330, 0.28, 0.35); },
    cash: () => { [1319, 1568, 2093].forEach((f, k) => tone(f, k * 0.07, 0.16, 'sine', 0.12)); },
    fall: (k = 0) => { tone(900, k, 1.1, 'sine', 0.1, 120); tone(90, k + 1.1, 0.25, 'square', 0.08, 50); },
    win: () => { [523, 659, 784, 1047, 1319].forEach((f, k) => tone(f, k * 0.12, 0.4)); },
  };
  const buzz = (p) => { try { if (navigator.vibrate) navigator.vibrate(p); } catch { /* not supported */ } };
  let toastTimer = 0;
  function toast(msg) {
    const t = $('#toast'); t.textContent = msg; t.classList.add('show');
    clearTimeout(toastTimer); toastTimer = setTimeout(() => t.classList.remove('show'), 3200);
  }

  // ------------------------------------------------------------------ state + sync
  let S = null; let code = store.get('code'); let offset = 0;
  let busy = false; let again = false; let offline = false; let channel = null;
  let openLobby = null; let asked = 0;

  const player = (id) => (S && S.players.find((p) => p.id === id)) || { nickname: 'Someone', slot: 0, score: 0 };
  const me = () => player(S.me);
  const isHost = () => S && S.room.host_id === S.me;
  const serverNow = () => Date.now() + offset;
  const inGame = () => S.players.filter((p) => p.in_game);
  const face = (p, cls = '') => `<span class="face ${cls}" data-n="${esc(p.nickname)}" style="--c:${COLORS[p.slot % 12]}">${esc((p.nickname || '?').trim().charAt(0).toUpperCase())}</span>`;
  function accept(state) {
    if (S && state.room.id === S.room.id && state.room.version < S.room.version) return;
    const prev = S;
    S = state; const off = state.now - Date.now(); offset = prev && Math.abs(off - offset) < 600 ? offset + (off - offset) * 0.12 : off;      // small wifi hiccups don't make the clock jump
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    if (window.GNSay) window.GNSay('cube', state, token);
    if (window.GNAway) window.GNAway('cube', state, (id) => rpc('gnaway_skip', { p_game: 'cube', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    react(prev, state);
    render();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('cube_get_state', { p_code: code, p_token: token }));
      setOffline(false);
    } catch (e) {
      if (/not in this lobby|no longer exists/i.test(e.message)) { leaveLocal(); toast(e.message); } else setOffline(true);
    } finally {
      busy = false;
      if (again) { again = false; refresh(); }
    }
  }
  function setOffline(v) { if (offline !== v) { offline = v; document.body.classList.toggle('offline', v); } }

  function subscribe(roomId) {
    if (!sb || (channel && channel.roomId === roomId)) return;
    if (channel) sb.removeChannel(channel);
    channel = sb.channel('cube-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'cube_pings', filter: `room_id=eq.${roomId}` }, refresh)
      .subscribe();
    channel.roomId = roomId;
  }

  function leaveLocal() {
    if (channel && sb) { sb.removeChannel(channel); channel = null; }
    S = null; code = null; store.set('code', null); regions = {}; lastScreen = ''; render();
  }

  let beatNo = 0;
  setInterval(() => {
    beatNo++;
    if ((S && !['lobby', 'over'].includes(S.room.phase)) || beatNo % 3 === 0) refresh();
  }, 900);
  document.addEventListener('visibilitychange', () => { if (!document.hidden) refresh(); });
  window.addEventListener('online', refresh);

  async function act(fn, args = {}, btn) {
    if (btn) btn.disabled = true;
    try { const r = await rpc(fn, { p_code: code, p_token: token, ...args }); accept(r); return r; }
    catch (e) { toast(e.message); refresh(); return null; }
    finally { if (btn && btn.isConnected) btn.disabled = false; }
  }

  function react(prev, next) {
    const a = prev && prev.room; const b = next.room; if (!a || a.id !== b.id) return;
    if (b.step === 'answer' && a.step === 'answer' && a.round_no === b.round_no) { const n = (st) => st.players.filter((p) => p.in && p.id !== st.me).length; if (n(next) > n(prev)) sfx.other(); }
    if (b.phase === 'over' && a.phase !== 'over') sfx.win();
  }

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      ${window.GNBox()}
      <div class="gn-sign">
      <p class="tagline">How many was that?!</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      </div>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>Boxes flash up on the floor for about a second, then they're <b>gone</b>. Count them.</li>
          <li>Some hide behind others. Nothing floats, so if one's up high, there's something under it.</li>
          <li>Sometimes the whole floor <b>slides away</b> while you're still counting.</li>
          <li>Tap your number on the <b>number pad</b>, then <b>Done</b>. Be quick, but be right.</li>
          <li>First right answer gets <b>3 points</b>. Second gets <b>2</b>. Everybody else who's right gets <b>1</b>. If nobody's right, the closest gets <b>1</b>.</li>
          <li>Now and then, single cubes come <b>flying in from every side</b> instead. It might ask how many <b>red ones</b> there were, after they're gone. If there are other shapes mixed in, only count the cubes.</li>
          <li>It starts with a few and goes past 20. Most points at the end wins.</li>
          <li>The host can pick just <b>Flying</b>, <b>Lights</b> (tap back the blocks that lit up, or say how many were <b>pink</b>. You won’t know which until they’re gone), <b>Sides</b> (which side had more of one color), or a <b>Mix</b> of everything.</li>
        </ol>
      </details>
      <button class="link" data-act="mute">${muted ? 'Sound is off' : 'Sound is on'}</button>
    </section>`;
  }
  function paintMenu() {
    const btn = $('#main-btn'); if (!btn) return;
    const info = $('#lobby-info'); const fresh = $('#fresh-btn');
    if (openLobby) {
      const n = openLobby.players.length;
      btn.textContent = openLobby.phase === 'lobby' ? 'Join lobby' : 'Join (game in progress)';
      info.textContent = `${openLobby.host || 'Someone'}'s lobby is open · ${n} player${n === 1 ? '' : 's'}: ${openLobby.players.join(', ')}`;
      fresh.hidden = false;
    } else {
      btn.textContent = 'Create lobby';
      info.textContent = 'No lobby open yet. Create one and everyone else can join.';
      fresh.hidden = true;
    }
  }
  async function checkLobby() {
    if (S) return openLobby;
    try { openLobby = await rpc('cube_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
    return openLobby;
  }
  setInterval(() => { if (!S && !document.hidden) checkLobby(); }, 3000);

  async function enter(forceNew) {
    const input = $('#nick-in'); const nickname = input.value.trim();
    if (!nickname) { toast('Type your name first.'); input.focus(); return; }
    saveName(nickname); renaming = false;
    const btn = $('#main-btn'); btn.disabled = true;
    try {
      const lobby = forceNew ? null : await checkLobby();
      const state = lobby
        ? await rpc('cube_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('cube_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }

  // ------------------------------------------------------------------ pieces of the screen
  const title = () => { const r = S.room; return r.phase === 'lobby' ? 'Lobby' : r.phase === 'over' ? 'Game over' : `Round ${r.round_no} of ${r.rounds}`; };
  const topbar = () => `<header class="topbar">
    <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
    <div class="title">${title()}</div>
    <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
  </header>`;
  const seg = (name, cur, opts) => `<div class="seg" role="group">${opts.map(([v, label]) => `<button class="${String(cur) === String(v) ? 'on' : ''}" data-opt="${name}" data-val="${v}" aria-pressed="${String(cur) === String(v)}">${label}</button>`).join('')}</div>`;
  const you = (p) => (p.id === S.me ? ' <em>(you)</em>' : '');
  // Every round looks different: its own background, five of the eight colors, and its own style of stack, lights and decoys. All from the round's seed, so every phone matches.
  const HUES = ['red', 'blue', 'green', 'yellow', 'purple', 'orange', 'pink', 'white']; const SETS = [[0, 1, 2, 3, 4], [5, 1, 7, 2, 6], [6, 3, 1, 2, 7], [0, 7, 1, 3, 2], [4, 5, 2, 7, 1], [3, 6, 2, 1, 0], [7, 0, 2, 4, 3], [1, 5, 6, 7, 2]];
  const hx = (k) => SETS[S.room.plan.seed % SETS.length][k]; const look = (n, salt) => Math.floor(S.room.plan.seed / salt) % n;
  const BACKS = [['#3aa0a6', '#0f4a50'], ['#4f74c4', '#16244f'], ['#a05aa8', '#3d1844'], ['#4b9a5a', '#12401f'], ['#b8545c', '#4a141c'], ['#6d7f92', '#212c38'], ['#b9823e', '#4a2a0c'], ['#7a62c9', '#271a56']]; const back = () => BACKS[(parseInt(S.room.id.slice(0, 6), 16) + S.room.round_no * 3) % BACKS.length];
 const secs = (ms) => (ms / 1000).toFixed(1) + ' sec';

  function lobbyHtml() {
    const r = S.room; const host = isHost(); const list = S.players; const n = list.length;
    return `${window.GNBox()}<p class="eyebrow">Lobby open</p>
      <h1>${host ? 'Get everyone in' : "You're in"}</h1>
      <p class="dim">Everyone else opens this page and taps <b>Join lobby</b>. 1 to 12 players.</p>
      <button class="link" data-act="share">Share the link</button>
      <h3>Players <span>${n}</span></h3><ul class="roster">${list.map((p) => `<li class="row">${face(p)}<span class="who">${esc(p.nickname)}${you(p)}</span>${p.id === r.host_id ? '<span class="tag host">Host</span>' : ''}${p.connected ? '' : '<span class="tag">away</span>'}</li>`).join('')}</ul>
      ${host ? `<div class="opt"><span>Rounds</span>${seg('rounds', r.rounds, [[5, '5'], [10, '10'], [15, '15']])}</div>
        <div class="opt"><span>What comes out</span>${seg('kind', r.kind || 'mix', [['stack', 'Normal'], ['fly', 'Flying'], ['lit', 'Lights'], ['side', 'Sides'], ['mix', 'Mix']])}</div>
        <button class="btn primary" data-act="start">${n > 1 ? 'Start' : 'Practice alone'}</button>`
      : `<p class="dim center">${r.rounds} rounds. Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start…</p>`}`;
  }

  // Which part of the round this phone is on, by the clock (the question comes up on time even if the wifi hiccups)
  const part = () => { const r = S.room; if (r.step === 'show') return 'show'; return r.step === 'answer' || serverNow() >= r.phase_ends_at ? 'answer' : 'watch'; };
  const picked = () => S.room.my_pick ?? (sent && sent.round === S.room.round_no ? sent.pick : null);
  const taps = (p) => !!p.lit && p.ask === 'lit';      // Lights: tap them back. Any other Lights question is a number
  const QUESTION = { all: () => (S.room.plan.lit ? 'How many lit up?' : S.room.plan.stack ? 'How many boxes?' : 'How many cubes?'), cubes: () => 'How many <b>cubes</b>?', lit: () => `Tap all ${S.room.plan.lit.length} that lit up!`, side: () => { const k = hx(S.room.plan.hue); return `Which side had more <b class="h${k}">${HUES[k]}</b>?`; }, hue: (k) => `How many <b class="h${hx(k)}">${HUES[hx(k)]}</b> ${S.room.plan.lit ? 'lit up' : 'ones'}?` };
  const question = () => { const a = S.room.plan.ask; return QUESTION[a] ? QUESTION[a]() : QUESTION.hue(a); };
  const facesHtml = () => `<div class="fc">${S.players.filter((x) => x.in_game && !x.gone).map((x) => `<span class="${x.in ? 'in' : ''} ${x.skipped ? 'zz' : ''}">${face(x)}</span>`).join('')}</div>`;
  function lowHtml() {
    const r = S.room; const p = r.plan; const at = part(); const inIt = me().in_game;
    if (at === 'watch') { const ready = serverNow() < r.go_at - 100; return `<div class="qq ${ready && p.ask === 'cubes' ? 'cb' : ''}">${p.ask === 'cubes' ? 'Only count the cubes!' : p.lit ? (ready ? 'Watch the blocks…' : 'Remember them!') : p.left ? (ready ? 'Two bunches coming…' : 'Look at both sides!') : ready ? (p.stack ? 'Watch the floor…' : 'Get ready…') : p.stack ? 'Count the boxes!' : 'Count them!'}</div>`; }
    const faces = facesHtml();
    if (at === 'answer') { const my = picked(); if (taps(p)) return `<div class="qq">${my !== null ? 'Locked in!' : question()}</div><p class="left">${my !== null ? '&nbsp;' : inIt ? `<b>${p.lit.length - tiles.length}</b> to go. Tap one again to take it back.` : '&nbsp;'}</p>${S.players.length > 1 ? faces : ''}`; if (p.left) return `<div class="qq">${question()}</div><div class="kk sd ${my !== null ? 'lk' : ''}">${[[1, '← Left'], [2, 'Right →']].map(([v, t]) => `<button data-n="${v}" class="${my === v ? 'on' : ''}" ${my !== null || !inIt ? 'disabled' : ''}>${t}</button>`).join('')}</div>${S.players.length > 1 ? faces : ''}`; return `<div class="qq">${my !== null ? 'Locked in!' : question()}</div><div class="pad">${inIt ? [1, 2, 3, 4, 5, 6, 7, 8, 9, 0].map((d) => `<button data-key="${d}">${d}</button>`).join('') : ''}${inIt ? '<button data-key="back" class="bk" aria-label="Erase">⌫</button>' : ''}<p class="tally" id="tally" aria-live="polite"></p>${inIt ? '<button data-key="done" id="done">Done</button>' : ''}</div>${S.players.length > 1 ? '<div id="who-in"></div>' : ''}`; }
    const list = S.players.filter((x) => x.in_game).sort((x, y) => (y.pts || 0) - (x.pts || 0) || (x.ms ?? 1e9) - (y.ms ?? 1e9)); const what = p.ask.length === 1 ? ` ${HUES[hx(p.ask)]}` : p.ask === 'cubes' ? ' cubes' : p.stack ? ' boxes' : p.lit ? ' lit up' : '';
    if (!taps(p) && !p.left && !revealed()) { const all = S.players.filter((x) => x.in_game); return `<div class="qq sm" id="was">Count them out…</div><ul class="res ${all.length > 4 ? 'two' : ''}">${all.map((x) => `<li class="${x.id === S.me ? 'me' : ''}">${face(x)}<span><b>${x.id === S.me ? 'You' : esc(x.nickname)}</b><small>${x.pick === null ? 'No answer' : 'said'}</small></span><u>${x.pick ?? '–'}</u></li>`).join('')}</ul>`; }
    const note = (x) => (x.pick === null ? 'No answer' : x.pick === p.n ? (x.pts === 3 && list.filter((y) => y.pick === p.n).length > 1 ? 'First! ' : '') + secs(x.ms) : taps(p) ? `Got ${x.pick} of ${p.n}` : p.left ? `Said ${x.pick === 1 ? 'left' : 'right'}` : `${x.pts ? 'Closest! ' : ''}Said ${x.pick}, off by ${Math.abs(x.pick - p.n)}`);
    return `<div class="qq sm" id="was">${revealed() ? (taps(p) ? `These <b>${p.n}</b> were lit!` : p.left ? `<b>${p.n === 1 ? 'Left' : 'Right'}</b>, ${[of(p.left, p.hue), of(p.right, p.hue)].sort((x, y) => y - x).join(' to ')} ${HUES[hx(p.hue)]}!` : `There were <b>${p.n}</b>${what}!`) : taps(p) ? 'It was…' : 'Count them out…'}</div><ul class="res ${list.length > 4 ? 'two' : ''} ${revealed() ? '' : 'hid'}">${list.map((x) => `<li class="${x.pts ? 'ok' : ''} ${x.id === S.me ? 'me' : ''}">${face(x)}<span><b>${x.id === S.me ? 'You' : esc(x.nickname)}</b><small>${note(x)}</small></span><i>${x.pts ? '+' + x.pts : ''}</i><u>${x.score}</u></li>`).join('')}</ul>`;
  }
  const of = (l, k) => l.filter((x) => x === k).length; const steps = (p) => p.cnt || p.n;
  const revealAt = () => { const p = S.room.plan; return S.room.phase_ends_at - 4600 + 450; }; const revealed = () => serverNow() >= revealAt();

  function overHtml() {
    const r = S.room; const list = S.players.filter((p) => p.in_game).sort((a, b) => b.score - a.score || (a.best_ms ?? 1e9) - (b.best_ms ?? 1e9)); const top = list.length ? list[0].score : 0; const w = list.filter((p) => p.score === top && top > 0); const quick = list.filter((p) => p.best_ms).sort((a, b) => a.best_ms - b.best_ms)[0];
    const alone = list.length === 1;
    return `<div class="boom"><p class="eyebrow">${top} point${top === 1 ? '' : 's'}</p>${w.length ? `<div class="wf">${w.map((p) => face(p, 'big')).join('')}</div>` : ''}<h1>${!w.length ? 'Total blockheads!' : alone ? `${list[0].hits} out of ${r.rounds}!` : w.length > 1 ? "It's a tie!" : w[0].id === S.me ? 'You win!' : `${esc(w[0].nickname)} wins!`}</h1>${quick ? `<p>Fastest right answer: <b>${quick.id === S.me ? 'you' : esc(quick.nickname)}</b>, ${secs(quick.best_ms)}</p>` : ''}</div>
      <ul class="roster">${list.map((p) => `<li class="row ${w.includes(p) ? 'winner' : ''}">${face(p)}<span class="nm"><b>${esc(p.nickname)}${you(p)}</b><small>${p.hits} right${p.firsts && !alone ? ` · first ${p.firsts} time${p.firsts === 1 ? '' : 's'}` : ''}</small></span><span class="count">${p.score}</span></li>`).join('')}</ul>
      ${isHost() ? `<button class="btn primary" data-act="again" ${Date.now() < holdUntil ? 'disabled' : ''}>Play again</button>` : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start another…</p>`}`;
  }

  // ------------------------------------------------------------------ the cubes
  // Everything on the screen is worked out from the round's plan and the clock, so every phone shows the same thing at the same moment.
  const PAINT = [[222, 58, 46], [47, 127, 220], [62, 160, 72], [250, 200, 40], [150, 76, 196], [240, 122, 28], [240, 110, 170], [232, 236, 240]];
  const VERT = [[-1, -1, -1], [1, -1, -1], [1, 1, -1], [-1, 1, -1], [-1, -1, 1], [1, -1, 1], [1, 1, 1], [-1, 1, 1]]; const SIDES = [[0, 1, 2, 3], [5, 4, 7, 6], [4, 0, 3, 7], [1, 5, 6, 2], [4, 5, 1, 0], [3, 2, 6, 7]];
  function drawCube(g, x, y, s, ax, ay, c) {
    const ca = Math.cos(ax); const sa = Math.sin(ax); const cb = Math.cos(ay); const sb = Math.sin(ay);
    const P = VERT.map(([a, b, d]) => { const X = a * cb + d * sb; const Z0 = -a * sb + d * cb; return [x + X * s, y + (b * ca - Z0 * sa) * s, b * sa + Z0 * ca]; });
    for (const f of SIDES) {
      const [p, q, r] = [P[f[0]], P[f[1]], P[f[2]]]; const n = (q[0] - p[0]) * (r[1] - p[1]) - (q[1] - p[1]) * (r[0] - p[0]); if (n <= 0) continue;
      const ux = q[0] - p[0]; const uy = q[1] - p[1]; const uz = (q[2] - p[2]) * s; const vx = r[0] - p[0]; const vy = r[1] - p[1]; const vz = (r[2] - p[2]) * s; const ny = uz * vx - ux * vz; const nx = uy * vz - uz * vy; const l = Math.hypot(nx, ny, n) || 1; const lit = 0.8 + 0.42 * (ny / l) - 0.18 * (nx / l);
      g.beginPath(); f.forEach((i, k) => g[k ? 'lineTo' : 'moveTo'](P[i][0], P[i][1])); g.closePath(); g.fillStyle = `rgb(${c.map((v) => Math.max(0, Math.min(255, v * lit)) | 0)})`; g.fill(); g.strokeStyle = '#1d0d05'; g.lineWidth = Math.max(1.4, s * 0.09); g.lineJoin = 'round'; g.stroke();
    }
  }
  function drawBall(g, x, y, s, c) { const r = s * 1.25; const gr = g.createRadialGradient(x - r * 0.35, y - r * 0.4, r * 0.1, x, y, r); gr.addColorStop(0, '#fff'); gr.addColorStop(0.3, `rgb(${c})`); gr.addColorStop(1, `rgb(${c.map((v) => (v * 0.5) | 0)})`); g.beginPath(); g.arc(x, y, r, 0, 7); g.fillStyle = gr; g.fill(); g.strokeStyle = '#1d0d05'; g.lineWidth = Math.max(1.4, s * 0.09); g.stroke(); }
  function drawStar(g, x, y, s, a, c) { const R = s * 1.55; g.beginPath(); for (let i = 0; i < 10; i++) { const q = a + i * Math.PI / 5; const d = i % 2 ? R * 0.5 : R; g[i ? 'lineTo' : 'moveTo'](x + Math.cos(q) * d, y + Math.sin(q) * d); } g.closePath(); const gr = g.createLinearGradient(x, y - R, x, y + R); gr.addColorStop(0, `rgb(${c.map((v) => Math.min(255, v * 1.2) | 0)})`); gr.addColorStop(1, `rgb(${c.map((v) => (v * 0.6) | 0)})`); g.fillStyle = gr; g.fill(); g.strokeStyle = '#1d0d05'; g.lineWidth = Math.max(1.4, s * 0.09); g.lineJoin = 'round'; g.stroke(); }
  function drawRing(g, x, y, s, c) { const R = s * 0.95; const line = (w, k) => { g.beginPath(); g.arc(x, y, R, 0, 7); g.lineWidth = w; g.strokeStyle = k; g.stroke(); }; line(s * 0.95, '#1d0d05'); line(s * 0.77, `rgb(${c})`); g.beginPath(); g.arc(x, y, R * 1.08, 3.6, 5.2); g.lineWidth = s * 0.16; g.lineCap = 'round'; g.strokeStyle = 'rgba(255, 255, 255, 0.65)'; g.stroke(); }
  const thing = (g, v, x, y, s, ax, ay) => { const c = PAINT[hx(v % 10)]; if (v < 10) drawCube(g, x, y, s, ax, ay, c); else [() => drawBall(g, x, y, s, c), () => drawStar(g, x, y, s, ay, c), () => drawRing(g, x, y, s, c)][look(3, 11)](); };
  // The boxes on their floor. Drawn from the back corner forward and from the bottom up, which is also the order they turn green in afterwards.
  // gone: how far the whole floor has slid away, 0 to 1
  const BOX = [236, 226, 205]; const GREEN = [70, 190, 74];
  function drawStack(g, W, H, p, { empty = false, green = 0, gone = 0 } = {}) {
    const n = p.grid; const top = Math.max(...p.stack); const u = Math.min(W * 0.9 / (n * 1.732), H * 0.86 / (n + top + 0.4)); const A = u * 0.866; const B = u * 0.5; const [dx, dy] = [[0, 0], [-1, 0], [1, 0], [-0.8, 0.8], [0.8, 0.8]][p.slide || 0]; const ox = W / 2 + dx * gone * (W / 2 + n * A + 6); const oy = (H + (top - n) * u) / 2 + dy * gone * (H / 2 + n * u + 6); const at = (i, j, k) => [ox + (i - j) * A, oy + (i + j) * B - k * u];
    g.strokeStyle = 'rgba(255, 255, 255, 0.34)'; g.lineWidth = 1.5; g.beginPath(); for (let i = 0; i <= n; i++) { let a = at(i, 0, 0); let b = at(i, n, 0); g.moveTo(a[0], a[1]); g.lineTo(b[0], b[1]); a = at(0, i, 0); b = at(n, i, 0); g.moveTo(a[0], a[1]); g.lineTo(b[0], b[1]); } g.stroke(); if (empty) return;
    const shade = (c, m) => `rgb(${c.map((v) => Math.min(255, v * m) | 0)})`; let c = 0; g.strokeStyle = '#1d0d05'; g.lineWidth = Math.max(1.5, u * 0.045); g.lineJoin = 'round';
    for (let d = 0; d <= 2 * n - 2; d++) for (let i = Math.max(0, d - n + 1); i <= Math.min(d, n - 1); i++) { const j = d - i; for (let k = 0; k < p.stack[i * n + j]; k++) {
      const col = c++ < green ? GREEN : BOX; const [x, y] = at(i, j, k);
      const f = (pts, m) => { g.beginPath(); pts.forEach(([a, b], q) => g[q ? 'lineTo' : 'moveTo'](x + a * A, y + b * B)); g.closePath(); g.fillStyle = shade(col, m); g.fill(); g.stroke(); };
      f([[0, 0], [1, 1], [0, 2], [-1, 1]].map(([a, b]) => [a, b - 2]), 1.18); f([[-1, -1], [0, 0], [0, 2], [-1, 1]], 0.92); f([[1, -1], [0, 0], [0, 2], [1, 1]], 0.66);
    } }
  }
  // Blocks that light up
  let tiles = [];
  const tileBox = (W, H, n) => { const side = Math.min(W, H) * 0.93; const gap = side * 0.028; const t = (side - gap * (n - 1)) / n; return { t, gap, x: (W - side) / 2, y: (H - side) / 2 }; };
  const LAMP = [[255, 78, 66], [70, 158, 255], [96, 220, 84], [255, 218, 58], [168, 112, 255], [255, 146, 36], [255, 128, 200], [255, 252, 244]];      // the light's color, in the same order as HUES
  function drawTiles(g, W, H, p, state) {                 // The same cubes as every other round, dark until they light up. state(i): off, lit, mine, miss, wrong
    const b = tileBox(W, H, p.grid); const c = b.t + b.gap; const s = c / 3.3; const GLOW = [[255, 208, 60], [112, 226, 92], [84, 196, 255], [255, 130, 196], [255, 150, 60], [190, 140, 255]]; const one = GLOW[look(5, 19)]; const party = look(4, 23) === 0;      // now and then every light is its own color
    const halo = (x, y, col, a) => { const gr = g.createRadialGradient(x, y, s * 0.6, x, y, s * 2.7); gr.addColorStop(0, `rgba(${col}, ${a})`); gr.addColorStop(1, `rgba(${col}, 0)`); g.fillStyle = gr; g.fillRect(x - s * 2.7, y - s * 2.7, s * 5.4, s * 5.4); };
    for (const under of [true, false]) for (let i = 0; i < p.grid * p.grid; i++) {      // all the glows first, so they stay behind the blocks
      const k = state(i); const x = b.x + (i % p.grid) * c + b.t / 2; const y = b.y + Math.floor(i / p.grid) * c + b.t / 2; const at = p.tint ? p.lit.indexOf(i) : -1; const col = p.tint ? (at >= 0 && k !== 'mine' ? LAMP[hx(p.tint[at])] : GLOW[0]) : party ? GLOW[(i * 5 + p.seed) % 6] : one; if (under) { if (k === 'lit' || k === 'mine') halo(x, y, col, 0.9); continue; }
      if (k === 'lit' || k === 'mine') { drawCube(g, x, y, s * 1.1, 0.62, 0.62, col.map((v) => v * 1.12)); }
      else if (k === 'miss') { drawCube(g, x, y, s, 0.62, 0.62, col.map((v) => v * 0.42 + 26)); }
      else if (k === 'wrong') { drawCube(g, x, y, s, 0.62, 0.62, PAINT[0]); g.lineCap = 'round'; for (const [w, q] of [[0.52, '#1d0d05'], [0.28, '#fff']]) { g.lineWidth = s * w; g.strokeStyle = q; g.beginPath(); g.moveTo(x - s * 0.6, y - s * 0.6); g.lineTo(x + s * 0.6, y + s * 0.6); g.moveTo(x + s * 0.6, y - s * 0.6); g.lineTo(x - s * 0.6, y + s * 0.6); g.stroke(); } }
      else drawCube(g, x, y, s, 0.62, 0.62, [66, 62, 72]);
    }
  }
  // Two bunches, scattered on each half
  function drawSides(g, W, H, p, z) {                    // z: how far the count has got, or null while it's just a look
    const f = flight; const rows = f.rows; const cw = W / 2 / 3.25; const ch = H / (rows + 0.35); const s = Math.min(cw, ch) * 0.29;
    g.setLineDash([3, 12]); g.lineCap = 'round'; g.strokeStyle = 'rgba(255, 255, 255, 0.8)'; g.lineWidth = 4; g.beginPath(); g.moveTo(W / 2, 14); g.lineTo(W / 2, H - 14); g.stroke(); g.setLineDash([]);
    [p.left, p.right].forEach((l, side) => { let c = 0; const at = l.map((v, i) => { const [cell, dx, dy, a] = f.at[side][i]; return { v, a, x: (side ? W * 0.75 : W * 0.25) + ((cell % 3) - 1 + dx) * cw, y: H / 2 + (Math.floor(cell / 3) - (rows - 1) / 2 + dy) * ch }; }).sort((m, n) => m.y - n.y);
      for (const o of at) { const yes = o.v === p.hue; if (z === null) { drawCube(g, o.x, o.y, s, 0.62, o.a, PAINT[hx(o.v)]); continue; } if (yes) c++; const on = yes && z >= (c - 1) * 0.17; g.globalAlpha = yes ? (on ? 1 : 0.35) : 0.16; drawCube(g, o.x, o.y, s, 0.62, o.a, PAINT[hx(o.v)]); g.globalAlpha = 1; if (on) { g.font = `800 ${Math.round(s * 1.15)}px Outfit, sans-serif`; g.textAlign = 'center'; g.textBaseline = 'middle'; g.lineWidth = 5; g.lineJoin = 'round'; g.strokeStyle = '#1d0d05'; g.strokeText(c, o.x, o.y + s * 0.1); g.fillStyle = '#fff'; g.fillText(c, o.x, o.y + s * 0.1); } } });
  }
  let flight = null;                                     // this round's paths
  function plot(p) {
    let sd = p.seed % 2147483646 + 1; const R = () => (sd = (sd * 16807) % 2147483647) / 2147483647; for (let i = 0; i < 5; i++) R(); const n = p.items.length;
    if (p.left) { const rows = Math.min(6, Math.ceil(Math.max(p.left.length, p.right.length) / 3) + (Math.max(p.left.length, p.right.length) % 3 ? 0 : 1)); const spots = (l) => Array.from({ length: rows * 3 }, (_, i) => [R(), i]).sort((a, b) => a[0] - b[0]).slice(0, l.length).map(([, i]) => [i, (R() - 0.5) * 0.24, (R() - 0.5) * 0.24, R() * 1.5]); return { rows, at: [spots(p.left), spots(p.right)] }; }
    if (p.wall) { const w = n <= 6 ? 3 : n <= 12 ? 4 : 5; const rows = Math.ceil(n / w); const last = n - (rows - 1) * w; const spots = [0, 1, 2, 3, 4].slice(0, w).map((i) => [R(), i]).sort((a, b) => a[0] - b[0]).slice(0, last).map((x) => x[1]);
      return { wall: true, side: Math.floor(R() * 4), w, rows, turn: R() * 0.5, at: p.items.map((_, i) => { const y = Math.floor(i / w); return [y < rows - 1 ? i % w : spots[i - (rows - 1) * w], y]; }) }; }
    // spread out over the round, never from the same side three times running
    const sides = []; for (let i = 0; i < n; i++) { let k = Math.floor(R() * 4); if (i > 1 && sides[i - 1] === k && sides[i - 2] === k) k = (k + 1 + Math.floor(R() * 3)) % 4; sides.push(k); }
    return { list: p.items.map((v, i) => ({ v, side: sides[i], t: p.spread * (n > 1 ? Math.max(0, Math.min(1, (i + (i && i < n - 1 ? (R() - 0.5) * 1.3 : 0)) / (n - 1))) : 0), a: 0.14 + 0.72 * R(), b: 0.14 + 0.72 * R(), bend: (R() - 0.5) * 0.34, s: 0.056 + R() * 0.026, r: R() * 6, w: 2 + R() * 3.5, d: p.d * (0.9 + R() * 0.2) })) };
  }
  const EDGE = (side, a, m, W, H) => [[-m, H * a], [W + m, H * a], [W * a, -m], [W * a, H + m]][side];
  function drawFlight(g, W, H, p, u) {                   // u: seconds since the first one flew
    const u0 = Math.min(W, H * 0.92);
    if (flight.wall) {
      const q = u / p.d; if (q < 0 || q > 1) return; const f = flight; const gap = Math.min(W * 0.92 / f.w, H * 0.84 / f.rows, u0 * 0.215); const gapY = Math.min(gap * 1.16, H * 0.86 / f.rows); const s = gap * 0.325; const k = 2 * q - 1; const go = 0.5 + 0.5 * (0.2 * k + 0.8 * k * k * k);      // rushes in, nearly stops, rushes out
      const flat = f.side < 2; const span = (flat ? W + f.w * gap : H + f.rows * gapY) + s * 3; const off = (go - 0.5) * span * (f.side % 2 ? -1 : 1);
      p.items.forEach((v, i) => { const [cx, cy] = f.at[i]; thing(g, v, W / 2 + (cx - (f.w - 1) / 2) * gap + (flat ? off : 0), H / 2 + (cy - (f.rows - 1) / 2) * gapY + (flat ? 0 : off), s, 0.62, 0.62 + f.turn); }); return;
    }
    for (const c of flight.list) {
      const q = (u - c.t) / c.d; if (q < 0 || q > 1) continue; const s = c.s * u0; const a = EDGE(c.side, c.a, s * 2, W, H); const b = EDGE(c.side ^ 1, c.b, s * 2, W, H); const dx = b[0] - a[0]; const dy = b[1] - a[1];
      const at = (z) => { const o = Math.sin(z * Math.PI) * c.bend; return [a[0] + dx * z - dy * o, a[1] + dy * z + dx * o]; };
      for (let k = 3; k > 0; k--) { const [x, y] = at(q - k * 0.035); g.globalAlpha = 0.065 * (4 - k); g.fillStyle = '#fff'; g.beginPath(); g.arc(x, y, s * 1.05, 0, 7); g.fill(); } g.globalAlpha = 1;
      const [x, y] = at(q); thing(g, c.v, x, y, s, c.r + u * c.w, c.r + u * c.w * 1.3);
    }
  }
  function drawCount(g, W, H, p, z) {                    // the answer: they come back in rows and number themselves, or the stack builds itself again one by one
    if (p.left) { drawSides(g, W, H, p, z); return; }
    if (p.lit && !taps(p)) { const yes = (i) => p.ask === 'all' || p.tint[p.lit.indexOf(i)] === Number(p.ask); const order = p.lit.filter(yes).sort((a, b) => a - b); const many = Math.min(order.length, Math.floor(z / 0.17) + 1); drawTiles(g, W, H, p, (i) => { const k = order.indexOf(i); return k >= 0 && k < many ? 'lit' : p.lit.includes(i) ? 'miss' : 'off'; });
      g.font = '400 58px "Bree Serif", Georgia, serif'; g.textAlign = 'right'; g.textBaseline = 'top'; g.lineWidth = 7; g.lineJoin = 'round'; g.strokeStyle = '#1d0d05'; g.strokeText(many, W - 12, 6); g.fillStyle = '#ffd76a'; g.fillText(many, W - 12, 6); return; }
    if (p.lit) { const mine = S.room.my_tiles || []; const many = Math.floor(z / 0.17) + 1; const order = [...p.lit].sort((a, b) => a - b); drawTiles(g, W, H, p, (i) => { const k = order.indexOf(i); return k >= 0 && k < many ? (mine.includes(i) || !me().in_game || !mine.length ? 'lit' : 'miss') : k < 0 && mine.includes(i) ? 'wrong' : 'off'; }); return; }
    if (p.stack) { const many = Math.min(p.n, Math.floor(z / 0.17) + 1); drawStack(g, W, H, p, { green: many }); g.font = '400 58px "Bree Serif", Georgia, serif'; g.textAlign = 'right'; g.textBaseline = 'top'; g.lineWidth = 7; g.lineJoin = 'round'; g.strokeStyle = '#1d0d05'; g.strokeText(many, W - 16, 10); g.fillStyle = '#ffd76a'; g.fillText(many, W - 16, 10); return; }
    const counts = (v) => (p.ask === 'all' ? true : p.ask === 'cubes' ? v < 10 : v === Number(p.ask)); const list = [...p.items].sort((a, b) => counts(b) - counts(a)); const n = list.length; const w = n <= 6 ? 3 : n <= 12 ? 4 : n <= 20 ? 5 : 6; const rows = Math.ceil(n / w); const gx = W / (w + 0.25); const gy = Math.min(gx * 1.12, (H - 8) / rows); const s = Math.min(gx, gy) * 0.275;
    list.forEach((v, i) => { const yes = counts(v); const t = yes ? z - i * 0.17 : z; if (t < 0) return; const e = Math.min(1, t / 0.15); const row = Math.floor(i / w); const k = Math.min(w, n - row * w); const x = W / 2 + ((i % w) - (k - 1) / 2) * gx; const y = H / 2 + (row - (rows - 1) / 2) * gy - gy * 0.13; g.globalAlpha = yes ? e : 0.22;
      thing(g, v, x, y - (1 - e) * 40, s, 0.62, 0.78); if (yes) { g.font = `800 ${Math.round(gy * 0.24)}px Outfit, sans-serif`; g.textAlign = 'center'; g.textBaseline = 'middle'; g.lineWidth = 4; g.strokeStyle = '#1d0d05'; g.strokeText(i + 1, x, y + gy * 0.45); g.fillStyle = '#fff'; g.fillText(i + 1, x, y + gy * 0.45); } g.globalAlpha = 1; });
  }
  let beeped = ''; let whoosh = '';
  function paintBoard() {
    if (!S || S.room.phase !== 'play') return; const cv = $('#cv'); if (!cv) return; const r = S.room; const p = r.plan; const W = cv.clientWidth; const H = cv.clientHeight; if (!W || !H) return; const dpr = Math.min(2.5, window.devicePixelRatio || 1);
    if (cv.width !== Math.round(W * dpr) || cv.height !== Math.round(H * dpr)) { cv.width = Math.round(W * dpr); cv.height = Math.round(H * dpr); }
    const g = cv.getContext('2d'); g.setTransform(dpr, 0, 0, dpr, 0, 0); g.clearRect(0, 0, W, H); { const [a, b] = p.stack ? ['#4f93a8', '#1c4a5c'] : back(); const gr = g.createRadialGradient(W / 2, H * 0.42, 10, W / 2, H * 0.45, Math.max(W, H) * 0.72); gr.addColorStop(0, a); gr.addColorStop(1, b); g.fillStyle = gr; g.fillRect(0, 0, W, H); } if (!flight || flight.seed !== p.seed) { flight = plot(p); flight.seed = p.seed; }
    const at = part(); const now = serverNow(); const word = (t, size, c, a = 1) => { g.globalAlpha = a; g.font = `400 ${size}px "Bree Serif", Georgia, serif`; g.textAlign = 'center'; g.textBaseline = 'middle'; g.fillStyle = c; g.fillText(t, W / 2, H / 2); g.globalAlpha = 1; };
    if (at === 'watch') {
      const left = (r.go_at - now) / 1000;
      if (left > 0) { if (p.stack) drawStack(g, W, H, p, { empty: true }); if (p.lit) drawTiles(g, W, H, p, () => 'off'); const n = Math.ceil(left / 0.7); if (n <= 3) { const k = 1 - (left / 0.7 - (n - 1)); word(n, 150 - k * 40, '#ffd76a', 1 - k * 0.5); const key = r.round_no + ':' + n; if (beeped !== key) { beeped = key; sfx.beep(); } } }
      else { if (p.lit) drawTiles(g, W, H, p, (i) => (-left < p.d && p.lit.includes(i) ? 'lit' : 'off')); else if (p.left) { if (-left < p.d) drawSides(g, W, H, p, null); } else if (p.stack) { const q = -left / p.d; const k = Math.max(0, (q - 0.38) / 0.62); if (q < 1) drawStack(g, W, H, p, { gone: p.slide ? k ** 1.7 : 0 }); else if (!p.slide) drawStack(g, W, H, p, { empty: true }); } else drawFlight(g, W, H, p, -left); if (whoosh !== String(r.round_no)) { whoosh = String(r.round_no); sfx.go(); if (p.wall || p.stack || p.lit || p.left) tone(180, 0.05, p.d * 0.8, 'sine', 0.09, 520); } }
    } else if (at === 'answer' && p.lit) drawTiles(g, W, H, p, (i) => ((S.room.my_tiles || tiles).includes(i) ? 'mine' : 'off'));
    else if (at === 'answer' && p.stack) { if (!p.slide) drawStack(g, W, H, p, { empty: true }); }
    else if (at === 'answer') word(picked() !== null ? 'Locked in!' : 'Quick!', 52, '#fff3dc');
    else { const z = (now - (r.phase_ends_at - 4600 - 170 * steps(p))) / 1000 - 0.35; if (z > 0) drawCount(g, W, H, p, z); else if (p.stack) drawStack(g, W, H, p); const n = Math.min(steps(p), Math.floor(z / 0.17) + 1); const key = r.round_no + '#' + n; if (z > 0 && n > 0 && beeped !== key) { beeped = key; if (now < revealAt() + 100) tone(440 + n * 28, 0, 0.06, 'triangle', 0.08); } }
  }
  let mode = '';
  (function loop() { requestAnimationFrame(loop); if (!S || S.room.phase !== 'play') return; paintBoard();
    const m = `${S.room.round_no}:${part()}:${part() === 'show' ? revealed() : part() === 'watch' && serverNow() < S.room.go_at - 100}`; if (m !== mode) { mode = m; render(); const [, a, b] = m.split(':'); if (a === 'answer') { shownAt = performance.now(); if (serverNow() - openedAt() < 1500) onTime = S.room.round_no; sfx.ding(); buzz(30); } if (a === 'show' && b === 'true') { const x = me().pts; if (x) sfx.yes(x === 3 ? 5 : 2); else if (me().in_game) sfx.no(); } } })();
  // Your time runs from when the question showed up on this phone
  let shownAt = 0; let onTime = 0; const openedAt = () => (S.room.step === 'watch' ? S.room.phase_ends_at : S.room.phase_ends_at - 12000);

  let holdUntil = 0;
  let regions = {}; let lastScreen = '';
  function patch(id, html) {
    if (regions[id] === html) return;
    const el = document.getElementById(id); if (!el) return;
    regions[id] = html; el.innerHTML = html;
  }
  function screen(name, skeleton) {
    if (lastScreen === name) return false;
    lastScreen = name; regions = {};
    app.innerHTML = skeleton; window.scrollTo(0, 0); return true;
  }
  function render() {
    document.body.dataset.phase = S ? S.room.phase : 'menu';
    if (!S) {
      const first = lastScreen !== 'menu';
      screen('menu', '<div id="r-menu"></div>');
      patch('r-menu', menuHtml() + `<!--${muted}-->`);
      if (!$('#menu-form').dataset.bound) {
        $('#menu-form').dataset.bound = '1';
        $('#menu-form').addEventListener('submit', (ev) => { ev.preventDefault(); enter(false); });
      }
      paintMenu(); if (first) checkLobby();
      return;
    }
    const r = S.room; const name = r.phase; document.body.dataset.part = name; if (tileRound !== r.round_no || r.phase !== 'play') { tileRound = r.round_no; tiles = []; tally = 0; } if (sent && (sent.round !== r.round_no || r.phase !== 'play')) sent = null;
    const fresh = screen(name, name === 'play' ? '<div id="r-top"></div><section class="pl"><div class="bd"><canvas id="cv" role="img" aria-label="The boxes to count"></canvas></div><div id="r-low"></div></section>' : '<div id="r-top"></div><section><div id="r-main"></div></section>');
    if (fresh && name === 'over') { holdUntil = Date.now() + 1000; setTimeout(render, 1050); }
    patch('r-top', topbar()); if (name === 'play') { patch('r-low', lowHtml()); paintTally(); paintBoard(); } else patch('r-main', { lobby: lobbyHtml, over: overHtml }[name]()); paintClock();
  }

  // Nudging the server when a step is over
  let sent = null; let tileRound = 0; let tally = 0;
  function paintTally() { const t = $('#tally'); if (!t) return; const w = $('#who-in'); if (w) { const h = facesHtml(); if (w.dataset.h !== h) { w.dataset.h = h; w.innerHTML = h; } }      // on its own, so the buttons stay put under your thumb when somebody else locks in
    const my = picked(); t.textContent = my !== null ? my : tally || '?'; t.classList.toggle('z', my === null && !tally); for (const b of document.querySelectorAll('.pad button')) b.disabled = my !== null || (!(b.dataset.key > 0) && !tally); }
  function paintClock() {
    const r = S && S.room; if (!r || r.phase !== 'play' || !r.phase_ends_at) return; const late = serverNow() - r.phase_ends_at;
    if (late > (r.step === 'answer' ? 720 : 15) && Date.now() - asked > 350) { asked = Date.now(); refresh(); }
  }
  setInterval(() => { if (S) paintClock();
    if (S && S.room.phase === 'play' && tally && picked() === null && part() === 'answer' && me().in_game && serverNow() > openedAt() + 11900) send({ p_pick: tally });      // out of time: what you've tapped so far counts
  }, 60);

  // ------------------------------------------------------------------ taps
  // Answers count the moment your finger lands.
  document.addEventListener('pointerdown', async (ev) => {
    const b = ev.target.closest('[data-n]'); if (!b || b.disabled || picked() !== null || part() !== 'answer') return; ev.preventDefault();
    send({ p_pick: Number(b.dataset.n) });
  });
  // A number pad: tap your number, then Done. A keyboard works too.
  function press(k) {
    if (!S || S.room.phase !== 'play' || taps(S.room.plan) || S.room.plan.left || part() !== 'answer' || picked() !== null || !me().in_game) return;
    if (k === 'done') { if (tally) send({ p_pick: tally }); return; }
    if (k === 'back') { if (!tally) return; tally = Math.floor(tally / 10); sfx.back(); } else { const n = tally * 10 + Number(k); if (!n) return; tally = n > 99 ? Number(k) : n; sfx.key(); }
    buzz(10); paintTally();
  }
  document.addEventListener('keydown', (ev) => { if (ev.ctrlKey || ev.metaKey || ev.altKey || /INPUT|TEXTAREA/.test(ev.target.tagName)) return; const k = /^[0-9]$/.test(ev.key) ? ev.key : ev.key === 'Backspace' ? 'back' : ev.key === 'Enter' ? 'done' : ''; if (k && $('.pad')) { ev.preventDefault(); if (!ev.repeat) press(k); } });
  document.addEventListener('pointerdown', (ev) => {
    const b = ev.target.closest('[data-key]'); if (!b || b.disabled) return; ev.preventDefault(); press(b.dataset.key);
  });
  document.addEventListener('contextmenu', (ev) => { if (ev.target.closest('.pad')) ev.preventDefault(); });
  document.addEventListener('pointerdown', (ev) => {       // squares: the last one locks it in
    if (ev.target.id !== 'cv' || !S || S.room.phase !== 'play' || !taps(S.room.plan) || part() !== 'answer' || picked() !== null || !me().in_game) return; ev.preventDefault();
    const p = S.room.plan; const r = ev.target.getBoundingClientRect(); const b = tileBox(ev.target.clientWidth, ev.target.clientHeight, p.grid); const c = Math.floor((ev.clientX - r.left - ev.target.clientLeft - b.x + b.gap / 2) / (b.t + b.gap)); const y = Math.floor((ev.clientY - r.top - ev.target.clientTop - b.y + b.gap / 2) / (b.t + b.gap)); if (c < 0 || y < 0 || c >= p.grid || y >= p.grid) return;
    const i = y * p.grid + c; if (tiles.includes(i)) { tiles = tiles.filter((x) => x !== i); sfx.back(); } else { tiles = [...tiles, i]; sfx.key(); } buzz(12); if (tiles.length === p.lit.length) send({ p_tiles: tiles }); else render();
  });
  async function send(what) {
    const r = S.room; const ms = Math.round(onTime === r.round_no ? performance.now() - shownAt : serverNow() - openedAt()); sent = { round: r.round_no, pick: what.p_tiles ? 0 : what.p_pick }; sfx.key(); buzz(20); render();
    for (let i = 0; i < 4 && sent && S && S.room.round_no === r.round_no && S.room.my_pick === null; i++) { try { accept(await rpc(what.p_tiles ? 'cube_tap' : 'cube_answer', { p_code: code, p_token: token, p_round: r.round_no, p_ms: ms, ...what })); } catch { /* try again */ } if (S && S.room.my_pick === null) await new Promise((ok) => setTimeout(ok, 350)); }
  }
  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled) return;
    const d = b.dataset;
    if (d.opt) { sfx.tap(); act('cube_set_options', d.opt === 'rounds' ? { p_rounds: Number(d.val) } : { p_kind: d.val }); return; }
    switch (d.act) {
      case 'start': sfx.tap(); act('cube_start_game', {}, b); break;
      case 'again': sfx.tap(); act('cube_play_again', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'Blockheads', text: 'Join my Blockheads lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (d.sure) { rpc('cube_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
        else { d.sure = '1'; b.textContent = 'Leave?'; b.classList.add('danger'); setTimeout(() => { if (b.isConnected) { delete d.sure; b.textContent = '✕'; b.classList.remove('danger'); } }, 2500); }
        break;
      default:
    }
  });

  // ------------------------------------------------------------------ boot
  render();
  if (code) {
    checkLobby().then((lobby) => {
      if (lobby && lobby.code !== code) { code = null; store.set('code', null); return; }
      refresh();
    });
  }
})();
