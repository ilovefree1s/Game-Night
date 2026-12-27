/* Inkception: game client.
   Follows the Inkception game in Secret Ink: one secret word, one chain, once round the table,
   one player at a time, each on their own phone. The chain lives in the database
   (supabase/inkception/schema.sql). Everyone watches each drawing as it is made; the secret word and
   the guesses are only sent to the player who has to work from them, until the reveal.

   A drawing is a list of strokes: { c: marker number, w: pen width, p: [x, y, x, y, ...] } on a 1000 x 1000 board. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `inkc${params.get('p')}_` : 'inkc_';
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
  function tone(freq, start, dur, type = 'triangle', vol = 0.1) {
    if (muted) return;
    vol *= window.GNAudio ? window.GNAudio.sfx() : 1; if (vol < 0.0002) return;      // Settings → sound effects volume
    try {
      actx = actx || new (window.AudioContext || window.webkitAudioContext)();
      if (actx.state === 'suspended') actx.resume();
      const t = actx.currentTime + start;
      const o = actx.createOscillator(); const g = actx.createGain();
      o.type = type; o.frequency.setValueAtTime(freq, t);
      g.gain.setValueAtTime(0.0001, t);
      g.gain.exponentialRampToValueAtTime(vol, t + 0.02);
      g.gain.exponentialRampToValueAtTime(0.0001, t + dur);
      o.connect(g).connect(actx.destination); o.start(t); o.stop(t + dur + 0.05);
    } catch { /* audio is optional */ }
  }
  const sfx = {
    tap: () => tone(520, 0, 0.07),
    deal: () => { [392, 523, 659].forEach((f, i) => tone(f, i * 0.09, 0.2)); },
    alarm: () => { for (let i = 0; i < 3; i++) { tone(740, i * 0.22, 0.12, 'square', 0.07); tone(560, i * 0.22 + 0.11, 0.12, 'square', 0.07); } },
    win: () => { [523, 659, 784, 1047].forEach((f, i) => tone(f, i * 0.12, 0.4)); },
    lose: () => { tone(330, 0, 0.3, 'sawtooth', 0.06); tone(220, 0.22, 0.5, 'sawtooth', 0.06); },
  };
  let toastTimer = 0;
  function toast(msg) {
    const t = $('#toast'); t.textContent = msg; t.classList.add('show');
    clearTimeout(toastTimer); toastTimer = setTimeout(() => t.classList.remove('show'), 3200);
  }


  // ------------------------------------------------------------------ ink
  // Everyone draws with their own marker color.
  const INK = ['#ff4d6d', '#3d9bff', '#3ddc84', '#ffd447', '#c77dff', '#ff9a3d', '#2dffd0', '#ffffff', '#ff7ad9', '#b6ff3d'];
  const PEN = 12;
  const num = (v, lo, hi, d) => (Number.isFinite(Number(v)) ? Math.max(lo, Math.min(hi, Number(v))) : d);

  // A finished drawing as a picture. Everything in it is checked, since it came from someone else's phone.
  function drawingSvg(strokes) {
    let out = '';
    for (const st of Array.isArray(strokes) ? strokes.slice(0, 600) : []) {
      if (!st || !Array.isArray(st.p) || st.p.length < 2) continue;
      const col = INK[num(st.c, 0, INK.length - 1, 0) | 0]; const w = num(st.w, 2, 60, PEN);
      const pts = st.p.slice(0, 4000).map((v) => num(v, -50, 1050, 0));
      if (pts.length < 4) out += `<circle cx="${pts[0]}" cy="${pts[1]}" r="${w / 2}" fill="${col}" style="color:${col}"/>`;
      else { let str = ''; for (let i = 0; i + 1 < pts.length; i += 2) str += `${pts[i]},${pts[i + 1]} `; out += `<polyline points="${str}" fill="none" stroke="${col}" stroke-width="${w}" stroke-linecap="round" stroke-linejoin="round" style="color:${col}"/>`; }
    }
    return `<svg class="art" viewBox="0 0 1000 1000" role="img" aria-label="A drawing">${out}</svg>`;
  }

  // The pad being drawn on right now.
  const ink = { strokes: [], cur: null };
  let pad = null; let pctx = null;
  function paintStroke(st) {
    if (!pctx) return;
    const k = pad.width / 1000;
    pctx.strokeStyle = pctx.fillStyle = INK[st.c]; pctx.lineWidth = st.w * k; pctx.lineCap = 'round'; pctx.lineJoin = 'round';
    pctx.shadowColor = INK[st.c]; pctx.shadowBlur = 5 * k;
    if (st.p.length < 4) { pctx.beginPath(); pctx.arc(st.p[0] * k, st.p[1] * k, (st.w * k) / 2, 0, Math.PI * 2); pctx.fill(); return; }
    pctx.beginPath(); pctx.moveTo(st.p[0] * k, st.p[1] * k);
    for (let i = 2; i + 1 < st.p.length; i += 2) pctx.lineTo(st.p[i] * k, st.p[i + 1] * k);
    pctx.stroke();
  }
  function repaint() {
    if (!pctx) return;
    pctx.clearRect(0, 0, pad.width, pad.height);
    for (const st of ink.strokes) paintStroke(st);
    if (ink.cur) paintStroke(ink.cur);
  }
  function initPad() {
    pad = document.getElementById('pad'); pctx = null;
    if (!pad) return;
    const size = Math.round(pad.getBoundingClientRect().width * Math.min(2, window.devicePixelRatio || 1)) || 600;
    pad.width = size; pad.height = size; pctx = pad.getContext('2d');
    repaint();
    const where = (ev) => { const r = pad.getBoundingClientRect(); return [Math.round(((ev.clientX - r.left) / r.width) * 1000), Math.round(((ev.clientY - r.top) / r.height) * 1000)]; };
    pad.addEventListener('pointerdown', (ev) => {
      if (!canDraw()) return;
      ev.preventDefault(); try { pad.setPointerCapture(ev.pointerId); } catch { /* fine */ }
      const [x, y] = where(ev); ink.cur = { c: me().slot % INK.length, w: PEN, p: [x, y] }; paintStroke(ink.cur);
      shareStroke(true);
    });
    pad.addEventListener('pointermove', (ev) => {
      const st = ink.cur; if (!st) return;
      ev.preventDefault();
      const [x, y] = where(ev); const n = st.p.length; const dx = x - st.p[n - 2]; const dy = y - st.p[n - 1];
      if (dx * dx + dy * dy < 36 || n > 3000) return;
      st.p.push(x, y);
      shareStroke(false);
      // only the newest bit of line needs painting
      const k = pad.width / 1000;
      pctx.strokeStyle = INK[st.c]; pctx.lineWidth = st.w * k; pctx.lineCap = 'round'; pctx.shadowColor = INK[st.c]; pctx.shadowBlur = 5 * k;
      pctx.beginPath(); pctx.moveTo(st.p[n - 2] * k, st.p[n - 1] * k); pctx.lineTo(x * k, y * k); pctx.stroke();
    });
    const end = () => { if (!ink.cur) return; shareStroke(true); if (ink.strokes.length < 500) ink.strokes.push(ink.cur); ink.cur = null; saveLive(); render(); };
    pad.addEventListener('pointerup', end); pad.addEventListener('pointercancel', end);
  }

  // ------------------------------------------------------------------ state + sync
  let S = null; let code = store.get('code'); let offset = 0;
  let busy = false; let again = false; let offline = false; let channel = null;
  let openLobby = null;
  let task = null; let taskKey = ''; let sending = false;      // my turn: the piece I'm working from
  let chain = null; let chainKey = '';                         // the finished chain

  // Everyone watches the drawing as it is made. `live` is what this phone is showing of someone else's turn.
  const live = { key: '', strokes: [], heardAt: 0 };
  const liveKey = () => (S ? `${S.room.round_no}:${S.room.step - (S.room.step % 2)}` : '');   // a guess step shows the drawing before it
  let lastShare = 0; let saveTimer = 0;

  // Drawer → everyone, phone to phone (when realtime is connected): the stroke in progress, a few times a second.
  function shareStroke(force) {
    const st = ink.cur; if (!st || !channel || !sb) return;
    const now = Date.now(); if (!force && now - lastShare < 110) return;
    lastShare = now;
    try { channel.send({ type: 'broadcast', event: 'ink', payload: { k: liveKey(), i: ink.strokes.length, s: st } }); } catch { /* the saved copy still gets through */ }
  }
  function shareCount() {
    if (channel && sb) { try { channel.send({ type: 'broadcast', event: 'ink', payload: { k: liveKey(), n: ink.strokes.length } }); } catch { /* fine */ } }
  }
  // Drawer → database: the whole picture so far, about once a second, for phones that missed the direct feed.
  function saveLive(now) {
    clearTimeout(saveTimer);
    const go = () => { if (task && task.kind === 'draw' && myTurn()) return rpc('inkc_live', { p_code: code, p_token: token, p_step: task.step, p_drawing: ink.strokes }).catch(() => {}); return Promise.resolve(); };
    if (now) return go();
    saveTimer = setTimeout(go, 700); return null;
  }
  // Viewer: a piece of the drawing arrived.
  function onInk(m) {
    if (!S || !m || myTurn() || m.k !== liveKey()) return;
    if (live.key !== m.k) { live.key = m.k; live.strokes = []; }
    if (typeof m.n === 'number') live.strokes.length = Math.max(0, Math.min(live.strokes.length, m.n));
    else if (m.s && typeof m.i === 'number' && m.i >= 0 && m.i < 600) { live.strokes.length = Math.min(live.strokes.length, m.i + 1); live.strokes[m.i] = m.s; }
    live.heardAt = Date.now(); paintLive();
  }
  // Viewer: nothing has come directly for a moment, so read the saved copy.
  async function pullLive() {
    if (!S || S.room.phase !== 'play' || myTurn() || Date.now() - live.heardAt < 2000) return;
    const key = liveKey();
    try {
      const l = await rpc('inkc_get_live', { p_code: code, p_token: token });
      if (key !== liveKey() || Date.now() - live.heardAt < 2000) return;
      live.key = key; live.strokes = l && `${l.round_no}:${l.step}` === key && Array.isArray(l.drawing) ? l.drawing : [];
      paintLive();
    } catch { /* try again on the next check-in */ }
  }
  function paintLive() {
    const el = document.getElementById('live-art'); if (!el) return;
    const strokes = live.key === liveKey() ? live.strokes.filter(Boolean) : [];
    el.innerHTML = drawingSvg(strokes);
  }

  const player = (id) => (S && S.players.find((p) => p.id === id)) || { nickname: 'Someone', slot: 0 };
  const me = () => player(S.me);
  const isHost = () => S && S.room.host_id === S.me;
  const myTurn = () => S && S.room.phase === 'play' && S.room.turn_id === S.me;
  const face = (p) => `<span class="face" style="--c:${INK[p.slot % INK.length]}">${esc((p.nickname || '?').trim().charAt(0).toUpperCase())}</span>`;
  const canDraw = () => myTurn() && task && task.kind === 'draw' && !sending;

  function accept(state) {
    if (S && state.room.id === S.room.id && state.room.version < S.room.version) return;
    const prev = S;
    S = state; offset = state.now - Date.now();
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    if (window.GNSay) window.GNSay('inkc', state, token);
    react(prev, state);
    loadWork();
    if (live.key !== liveKey()) { live.key = liveKey(); live.strokes = []; live.heardAt = 0; }
    render();
    pullLive();
  }

  // Fetches what this phone needs: the piece to work from on my turn, or the whole chain at the reveal.
  async function loadWork() {
    const r = S.room;
    if (myTurn()) {
      const key = `${r.id}:${r.round_no}:${r.step}`;
      if (key !== taskKey) {
        taskKey = key; task = null; sending = false; ink.strokes = []; ink.cur = null;
        try { const t = await rpc('inkc_get_task', { p_code: code, p_token: token }); if (taskKey === key && t && t.step === r.step) { task = t; render(); } else if (taskKey === key) taskKey = ''; }
        catch { if (taskKey === key) taskKey = ''; }
      }
    } else if (r.phase === 'reveal') {
      const key = `${r.id}:${r.round_no}`;
      if (key !== chainKey) {
        chainKey = key; chain = null;
        try { const c = await rpc('inkc_get_chain', { p_code: code, p_token: token }); if (chainKey === key && c) { chain = c; render(); } else if (chainKey === key) chainKey = ''; }
        catch { if (chainKey === key) chainKey = ''; }
      }
    }
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('inkc_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('inkc-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'inkc_pings', filter: `room_id=eq.${roomId}` }, refresh)
      .on('broadcast', { event: 'ink' }, (msg) => onInk(msg && msg.payload))
      .subscribe();
    channel.roomId = roomId;
  }

  function leaveLocal() {
    if (channel && sb) { sb.removeChannel(channel); channel = null; }
    S = null; code = null; store.set('code', null); regions = {}; lastScreen = ''; task = null; taskKey = ''; chain = null; chainKey = ''; render();
  }

  setInterval(refresh, 2500);
  document.addEventListener('visibilitychange', () => { if (!document.hidden) refresh(); });
  window.addEventListener('online', refresh);

  async function act(fn, args = {}, btn) {
    if (btn) btn.disabled = true;
    try { accept(await rpc(fn, { p_code: code, p_token: token, ...args })); return true; }
    catch (e) { toast(e.message); refresh(); return false; }
    finally { if (btn && btn.isConnected) btn.disabled = false; }
  }

  function react(prev, next) {
    const a = prev && prev.room; const b = next.room;
    if (!a) return;
    if (b.phase === 'play' && b.turn_id === next.me && (a.turn_id !== next.me || a.step !== b.step || a.round_no !== b.round_no)) { sfx.alarm(); if (navigator.vibrate) navigator.vibrate([120, 60, 120]); }
    else if (b.phase === 'play' && (a.phase !== 'play' || a.step !== b.step)) sfx.tap();
    if (b.phase === 'reveal' && a.phase !== 'reveal') sfx.win();
  }

  // Hands in my drawing or my guess and passes the chain on.
  async function handIn() {
    if (!task || !myTurn() || sending) return;
    const args = { p_step: task.step };
    if (task.kind === 'draw') {
      if (ink.cur) { ink.strokes.push(ink.cur); ink.cur = null; }
      if (!ink.strokes.length) { toast('Draw something first.'); return; }
      args.p_drawing = ink.strokes;
      await saveLive(true);          // so everyone is looking at the finished picture while the next player guesses
    } else {
      const el = $('#guess-in'); const v = el ? el.value.trim() : '';
      if (!v) { toast('Type your best guess first.'); if (el) el.focus(); return; }
      args.p_guess = v;
    }
    sending = true; render();
    try { const st = await rpc('inkc_submit', { p_code: code, p_token: token, ...args }); sending = false; sfx.deal(); accept(st); }
    catch (e) { sending = false; toast(e.message); render(); }
  }

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  const HOW = `<ol>
      <li>One player gets a <b>secret word</b> and draws it. Everyone watches the drawing appear, but nobody else sees the word.</li>
      <li>The next player writes what they think it is. The guess stays secret.</li>
      <li>The next draws that guess. Draw, guess, draw, guess, once round the table.</li>
      <li>Then the whole chain is revealed next to the word it started as.</li>
    </ol>`;
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      <h1 class="logo">INKCEPTION</h1>
      <p class="tagline">Draw it. Guess it.<br>Draw the guess.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      <details class="how"><summary>How it goes</summary>${HOW}</details>
      <button class="link" data-act="mute">${muted ? 'Sound is off' : 'Sound is on'}</button>
    </section>`;
  }
  function paintMenu() {
    const btn = $('#main-btn'); if (!btn) return;
    const info = $('#lobby-info'); const fresh = $('#fresh-btn');
    if (openLobby) {
      const n = openLobby.players.length;
      btn.textContent = openLobby.phase === 'lobby' ? 'Join lobby' : 'Join (chain in progress)';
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
    try { openLobby = await rpc('inkc_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('inkc_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('inkc_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }

  // ------------------------------------------------------------------ pieces of the screen
  function titleText() {
    const r = S.room;
    if (r.phase === 'lobby') return 'Lobby';
    if (r.phase === 'reveal') return 'The reveal';
    return `Step ${r.step + 1} of ${r.steps_total}`;
  }
  const topbar = () => `<header class="topbar">
    <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
    <div class="title">${titleText()}</div>
    <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
  </header>`;

  const row = (p, mark, cls = '') => `<li class="row ${cls}">${face(p)}<span class="who">${esc(p.nickname)}${p.id === S.me ? ' <em>(you)</em>' : ''}</span>${mark || ''}${p.connected ? '' : '<span class="tag">away</span>'}</li>`;

  // ------------------------------------------------------------------ screens: each returns { head, pad, tools, main }
  function lobbyView() {
    const r = S.room; const host = isHost();
    const n = S.players.filter((p) => p.connected).length;
    return { main: `<p class="eyebrow">Lobby open</p>
      <h1>${host ? "Who's playing?" : "You're in"}</h1>
      <p class="dim">Everyone else opens this page and taps <b>Join lobby</b>. 2 to 6 players, each on their own phone.</p>
      <button class="link" data-act="share">Share the link</button>
      <h3>Players <span>${S.players.length}</span></h3>
      <ul class="roster">${S.players.map((p) => row(p, p.id === r.host_id ? '<span class="tag host">Host</span>' : '')).join('')}</ul>
      ${n > 6 ? '<p class="dim center">A chain is 6 players. The first 6 to join are in this one; the rest watch.</p>' : ''}
      <details class="how" open><summary>How it goes</summary>${HOW}</details>
      ${host ? `<button class="btn primary" data-act="start" ${n < 2 ? 'disabled' : ''}>${n < 2 ? 'Need 1 more player' : 'Start the chain'}</button>`
      : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start the chain…</p>`}` };
  }

  // Everyone's place in the chain, and how far it has got. No words or drawings: those stay secret.
  function chainList() {
    const r = S.room;
    return `<ul class="roster">${r.order.map((id, i) => {
      const p = player(id); const kind = i % 2 ? 'guesses' : 'draws';
      const mark = i < r.step ? `<span class="tag host">${i % 2 ? 'Guessed' : 'Drew'}</span>` : i === r.step ? `<span class="tag now">${i % 2 ? 'Guessing' : 'Drawing'}…</span>` : `<span class="tag wait">${kind}</span>`;
      return row(p, mark, i === r.step ? 'active' : '');
    }).join('')}</ul>`;
  }

  function playView() {
    const r = S.room; const t = player(r.turn_id); const drawStep = r.step % 2 === 0;
    if (!myTurn()) {
      const m = me(); const nextId = r.order[r.step + 1]; const next = nextId ? player(nextId) : null;
      const nextLine = next ? `Next up: <b>${next.id === S.me ? 'you' : esc(next.nickname)}</b> ${(r.step + 1) % 2 ? (next.id === S.me ? 'guess' : 'guesses') : (next.id === S.me ? 'draw' : 'draws')}` : 'Then the reveal';
      return {
        head: `<div class="brief"><p class="eyebrow">${m.in_game ? (r.order.indexOf(S.me) < r.step ? 'Your part is done' : 'Your turn is coming') : "You're watching this chain"}</p>
          <h2>${esc(t.nickname)} is ${drawStep ? 'drawing' : 'guessing this'}…</h2></div>
          <div class="art-card watch" id="live-art"></div>
          <p class="next ${next && next.id === S.me ? 'me' : ''}">${nextLine}</p>`,
        main: `${chainList()}
          ${isHost() && !t.connected ? `<button class="link" data-act="skip">${esc(t.nickname)} is away. Skip them</button>` : ''}` };
    }
    if (!task) return { main: '<p class="dim center">Getting your piece of the chain…</p>' };
    if (task.kind === 'draw') {
      return {
        head: `<div class="brief"><p class="eyebrow">${task.step === 0 ? 'Your secret word — draw it' : `${esc(task.from || 'Someone')} guessed — draw it`}</p><h2>${task.step === 0 ? esc(task.word) : `“${esc(task.word)}”`}</h2></div>`,
        pad: '<div class="pad-wrap"><canvas id="pad" aria-label="Drawing board"></canvas></div>',
        tools: `<div class="tools"><p class="dim">No words, no letters, no numbers.</p><button class="tool" data-act="undo" ${ink.strokes.length ? '' : 'disabled'}>↶ Undo</button></div>`,
        main: `<button class="btn primary" data-act="done" ${sending ? 'disabled' : ''}>${sending ? 'Sending…' : task.last ? 'Done — reveal the chain' : 'Done — pass it on'}</button>`,
      };
    }
    return {
      head: `<div class="brief"><p class="eyebrow">Guess the drawing</p><h2>${esc(task.from || 'Someone')} drew this. What is it?</h2></div>
        <div class="art-card">${drawingSvg(task.drawing)}</div>`,
      main: `<form class="guess-form" id="guess-form" autocomplete="off"><label class="lbl" for="guess-in">I think it's…</label><input id="guess-in" maxlength="40" placeholder="your best guess" enterkeyhint="done">
        <button class="btn primary" type="submit" ${sending ? 'disabled' : ''}>${sending ? 'Sending…' : task.last ? 'Lock it in — reveal the chain' : 'Lock it in — pass it on'}</button></form>`,
    };
  }

  function revealView() {
    const r = S.room; const host = isHost();
    if (!chain) return { main: '<p class="dim center">Opening the chain…</p>' };
    const guesses = chain.entries.filter((e) => e.step % 2 === 1 && e.guess);
    const ended = guesses.length ? guesses[guesses.length - 1].guess : null;
    let out = `<div class="ends"><div class="origin"><p class="eyebrow">It started as</p><h2>${esc(chain.prompt)}</h2></div>
      ${ended ? `<div class="origin end"><p class="eyebrow">It ended as</p><h2>${esc(ended)}</h2></div>` : ''}</div>
      <h3>How it got there</h3>`;
    chain.entries.forEach((e, i) => {
      const p = player(e.player_id);
      out += `${i ? '<p class="arrow">↓</p>' : ''}<div class="piece"><div class="by">${face(p)}<span><b>${esc(p.nickname)}</b> ${e.step % 2 ? 'guessed' : 'drew'}</span></div>
        ${e.step % 2 ? `<p class="said">“${esc(e.guess)}”</p>` : `<div class="art-card">${drawingSvg(e.drawing)}</div>`}</div>`;
    });
    const foot = host ? '<button class="btn primary" data-act="start">Play again</button><button class="link" data-act="lobby">Change players</button>'
      : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start another chain…</p>`;
    return { main: `<div class="chain">${out}</div>${foot}` };
  }

  // ------------------------------------------------------------------ render
  let regions = {}; let lastScreen = '';
  function patch(id, html) {
    if (regions[id] === html) return false;
    // Don't wipe a guess someone is in the middle of typing.
    const g0 = $('#guess-in'); const kept = id === 'r-main' && g0 ? g0.value : null; const typing = document.activeElement === g0;
    regions[id] = html;
    const el = document.getElementById(id); if (el) el.innerHTML = html;
    const g = $('#guess-in');
    if (g && kept !== null) { g.value = kept; if (typing) g.focus(); }
    return true;
  }
  function screen(name, skeleton) {
    if (lastScreen === name) return;
    lastScreen = name; regions = {};
    app.innerHTML = skeleton; window.scrollTo(0, 0);
  }

  function render() {
    document.body.dataset.phase = S ? S.room.phase : 'menu';
    document.body.dataset.turn = myTurn() ? '1' : '0';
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
    const r = S.room;
    screen(`game:${r.phase}:${r.round_no}:${r.phase === 'play' ? r.step + ':' + myTurn() : ''}`, '<div id="r-top"></div><section><div id="r-head"></div><div id="r-pad"></div><div id="r-tools"></div><div id="r-main"></div></section>');
    const v = ({ lobby: lobbyView, play: playView, reveal: revealView }[r.phase])();
    patch('r-top', topbar());
    if (patch('r-head', v.head || '')) paintLive();
    if (patch('r-pad', v.pad || '')) initPad();
    patch('r-tools', v.tools || '');
    patch('r-main', v.main || '');
  }
  window.addEventListener('resize', () => { if (pad && pad.isConnected) { const w = pad.getBoundingClientRect().width; if (Math.abs(w * Math.min(2, window.devicePixelRatio || 1) - pad.width) > 40) { regions['r-pad'] = ''; render(); } } });

  // ------------------------------------------------------------------ touch
  app.addEventListener('submit', (ev) => { if (ev.target.id === 'guess-form') { ev.preventDefault(); handIn(); } });
  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled || (b.form && b.type === 'submit')) return;
    const d = b.dataset;
    switch (d.act) {
      case 'undo': ink.strokes.pop(); repaint(); shareCount(); saveLive(); render(); break;
      case 'done': handIn(); break;
      case 'skip': act('inkc_skip', {}, b); break;
      case 'start': sfx.tap(); act('inkc_start_round', {}, b); break;
      case 'lobby': sfx.tap(); act('inkc_back_to_lobby', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions['r-top'] = ''; regions['r-menu'] = ''; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'Inkception', text: 'Join my Inkception lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (d.sure) { rpc('inkc_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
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
