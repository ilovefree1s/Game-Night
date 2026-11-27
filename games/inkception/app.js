/* Inkception: game client.
   The chains live in the database (supabase/inkception/schema.sql). Each phone is only ever sent the one
   piece it has to work from: the prompt to draw, or the drawing to guess. Everything else stays hidden
   until the host reveals it.

   A drawing is a list of strokes: { c: color number, w: pen width, p: [x, y, x, y, ...] } on a 1000 x 1000 board. */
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
    const { data, error } = await sb.rpc(fn, args);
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
  let actx = null;
  function tone(freq, start, dur, type = 'triangle', vol = 0.1) {
    if (muted) return;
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
  const INK = ['#ffffff', '#ff4d6d', '#ffd447', '#3ddc84', '#3d9bff', '#c77dff', '#ff9a3d'];
  const PENS = [9, 20, 40];
  const num = (v, lo, hi, d) => (Number.isFinite(Number(v)) ? Math.max(lo, Math.min(hi, Number(v))) : d);

  // A finished drawing as a picture. Everything in it is checked, since it came from someone else's phone.
  function drawingSvg(strokes) {
    let out = '';
    for (const s of Array.isArray(strokes) ? strokes.slice(0, 600) : []) {
      if (!s || !Array.isArray(s.p) || s.p.length < 2) continue;
      const col = INK[num(s.c, 0, INK.length - 1, 0) | 0]; const w = num(s.w, 2, 60, 9);
      const pts = s.p.slice(0, 4000).map((v) => num(v, -50, 1050, 0));
      if (pts.length < 4) out += `<circle cx="${pts[0]}" cy="${pts[1]}" r="${w / 2}" fill="${col}" style="color:${col}"/>`;
      else { let str = ''; for (let i = 0; i + 1 < pts.length; i += 2) str += `${pts[i]},${pts[i + 1]} `; out += `<polyline points="${str}" fill="none" stroke="${col}" stroke-width="${w}" stroke-linecap="round" stroke-linejoin="round" style="color:${col}"/>`; }
    }
    return `<svg class="art" viewBox="0 0 1000 1000" role="img" aria-label="A drawing">${out}</svg>`;
  }
  const isBlank = (strokes) => !Array.isArray(strokes) || strokes.length === 0;

  // The pad being drawn on right now.
  const ink = { strokes: [], color: 0, pen: 0, cur: null };
  let pad = null; let pctx = null;
  function paintStroke(s) {
    if (!pctx) return;
    const k = pad.width / 1000;
    pctx.strokeStyle = pctx.fillStyle = INK[s.c]; pctx.lineWidth = s.w * k; pctx.lineCap = 'round'; pctx.lineJoin = 'round';
    pctx.shadowColor = INK[s.c]; pctx.shadowBlur = 5 * k;
    if (s.p.length < 4) { pctx.beginPath(); pctx.arc(s.p[0] * k, s.p[1] * k, (s.w * k) / 2, 0, Math.PI * 2); pctx.fill(); return; }
    pctx.beginPath(); pctx.moveTo(s.p[0] * k, s.p[1] * k);
    for (let i = 2; i + 1 < s.p.length; i += 2) pctx.lineTo(s.p[i] * k, s.p[i + 1] * k);
    pctx.stroke();
  }
  function repaint() {
    if (!pctx) return;
    pctx.clearRect(0, 0, pad.width, pad.height);
    for (const s of ink.strokes) paintStroke(s);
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
      if (locked()) return;
      ev.preventDefault(); try { pad.setPointerCapture(ev.pointerId); } catch { /* fine */ }
      const [x, y] = where(ev); ink.cur = { c: ink.color, w: PENS[ink.pen], p: [x, y] }; paintStroke(ink.cur);
    });
    pad.addEventListener('pointermove', (ev) => {
      const s = ink.cur; if (!s) return;
      ev.preventDefault();
      const [x, y] = where(ev); const n = s.p.length; const dx = x - s.p[n - 2]; const dy = y - s.p[n - 1];
      if (dx * dx + dy * dy < 36 || n > 3000) return;
      s.p.push(x, y);
      // only the newest bit of line needs painting
      const k = pad.width / 1000;
      pctx.strokeStyle = INK[s.c]; pctx.lineWidth = s.w * k; pctx.lineCap = 'round'; pctx.shadowColor = INK[s.c]; pctx.shadowBlur = 5 * k;
      pctx.beginPath(); pctx.moveTo(s.p[n - 2] * k, s.p[n - 1] * k); pctx.lineTo(x * k, y * k); pctx.stroke();
    });
    const end = () => { if (!ink.cur) return; if (ink.strokes.length < 500) ink.strokes.push(ink.cur); ink.cur = null; render(); };
    pad.addEventListener('pointerup', end); pad.addEventListener('pointercancel', end);
  }

  // ------------------------------------------------------------------ state + sync
  let S = null; let code = store.get('code'); let offset = 0;
  let busy = false; let again = false; let offline = false; let channel = null;
  let openLobby = null;
  let task = null; let taskKey = ''; let sent = false; let sending = false;   // this step's job
  let chain = null; let chainKey = '';                                        // the chain being revealed
  let shownStep = -1;

  const player = (id) => (S && S.players.find((p) => p.id === id)) || { nickname: 'Someone', slot: 0 };
  const me = () => player(S.me);
  const isHost = () => S && S.room.host_id === S.me;
  const serverNow = () => Date.now() + offset;
  const inGame = () => S.players.filter((p) => p.in_game);
  const face = (p) => `<span class="face" style="--c:${COLORS[p.slot % 12]}">${esc((p.nickname || '?').trim().charAt(0).toUpperCase())}</span>`;
  const done = () => sent || me().done || (task && task.done);
  const locked = () => !S || S.room.phase !== 'play' || !task || task.kind !== 'draw' || done() || sending;

  function accept(state) {
    if (S && state.room.id === S.room.id && state.room.version < S.room.version) return;
    const prev = S;
    S = state; offset = state.now - Date.now();
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    react(prev, state);
    loadWork();
    render();
  }

  // Fetches what this phone needs for the current step (my job) or the current reveal (the chain on show).
  async function loadWork() {
    const r = S.room;
    if (r.phase === 'play' && me().in_game) {
      const key = `${r.id}:${r.round_no}:${r.step}`;
      if (key !== taskKey) {
        taskKey = key; task = null; sent = false; sending = false; ink.strokes = []; ink.cur = null;
        try { const t = await rpc('inkc_get_task', { p_code: code, p_token: token }); if (taskKey === key && t && t.step === r.step) { task = t; render(); } else if (taskKey === key) taskKey = ''; }
        catch { if (taskKey === key) taskKey = ''; }
      }
    } else if (r.phase === 'reveal') {
      const key = `${r.id}:${r.round_no}:${r.reveal_chain}`;
      if (key !== chainKey) {
        chainKey = key; chain = null;
        try { const c = await rpc('inkc_get_chain', { p_code: code, p_token: token, p_chain: r.reveal_chain }); if (chainKey === key && c) { chain = c; render(); } else if (chainKey === key) chainKey = ''; }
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
    if (b.phase === 'play' && (a.phase !== 'play' || a.step !== b.step || a.round_no !== b.round_no)) { sfx.deal(); if (navigator.vibrate) navigator.vibrate(60); }
    if (b.phase === 'reveal' && a.phase !== 'reveal') sfx.win();
    if (b.phase === 'reveal' && a.phase === 'reveal' && (a.reveal_step !== b.reveal_step || a.reveal_chain !== b.reveal_chain)) sfx.tap();
  }

  // Hands in this step's work. Also called by the clock when time runs out.
  async function handIn(auto) {
    if (!task || done() || sending) return;
    const step = task.step; const args = { p_step: step };
    if (task.kind === 'draw') {
      if (ink.cur) { ink.strokes.push(ink.cur); ink.cur = null; }
      if (!auto && !ink.strokes.length) { toast('Draw something first.'); return; }
      args.p_drawing = ink.strokes;
    } else {
      const el = $('#guess-in'); const v = el ? el.value.trim() : '';
      if (!auto && !v) { toast('Type a guess first.'); if (el) el.focus(); return; }
      args.p_guess = v;
    }
    sending = true; render();
    try { const st = await rpc('inkc_submit', { p_code: code, p_token: token, ...args }); sent = true; sending = false; sfx.tap(); accept(st); }
    catch (e) { sending = false; toast(e.message); render(); }
  }

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../">← All games</a>
      <h1 class="logo">INKCEPTION</h1>
      <p class="tagline">Draw it. Guess it.<br>Draw the guess.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>Everyone gets a different <b>secret prompt</b> and draws it. Nobody else sees the words, only your drawing.</li>
          <li>The drawings move one player along. You see <b>only a drawing</b> and type what you think it is.</li>
          <li>The guesses move along. Now you <b>draw that guess</b>. Draw, guess, draw, guess…</li>
          <li>At the end the host reveals each chain piece by piece, next to the prompt it started as.</li>
          <li>No points. Just see how badly it went wrong.</li>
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
    if (r.phase === 'reveal') return `Chain ${r.reveal_chain + 1} of ${r.n}`;
    return `Step ${r.step + 1} of ${r.steps_total} · <b id="clock"></b>`;
  }
  const topbar = () => `<header class="topbar">
    <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
    <div class="title">${titleText()}</div>
    <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
  </header>`;

  const roster = (list, mark) => `<ul class="roster">${list.map((p) => `<li class="row">${face(p)}<span class="who">${esc(p.nickname)}${p.id === S.me ? ' <em>(you)</em>' : ''}</span>${mark ? mark(p) : ''}${p.connected ? '' : '<span class="tag">away</span>'}</li>`).join('')}</ul>`;
  const seg = (cur, opts) => `<div class="seg" role="group">${opts.map(([v, label]) => `<button class="${cur === v ? 'on' : ''}" data-secs="${v}" aria-pressed="${cur === v}">${label}</button>`).join('')}</div>`;

  // ------------------------------------------------------------------ screens: each returns { head, pad, tools, main }
  function lobbyView() {
    const r = S.room; const host = isHost();
    const n = Math.min(S.players.filter((p) => p.connected).length, 10);
    return { main: `<p class="eyebrow">Lobby open</p>
      <h1>${host ? 'Get everyone in' : "You're in"}</h1>
      <p class="dim">Everyone else opens this page and taps <b>Join lobby</b>. 3 to 10 players, each on their own phone.</p>
      <button class="link" data-act="share">Share the link</button>
      <h3>Players <span>${S.players.length}</span></h3>
      ${roster(S.players, (p) => (p.id === r.host_id ? '<span class="tag host">Host</span>' : ''))}
      ${host ? `<div class="opt"><span>Time to draw</span>${seg(r.draw_secs, [[45, '45 sec'], [60, '1 min'], [90, '1½ min']])}</div>
        <button class="btn primary" data-act="start" ${n < 3 ? 'disabled' : ''}>${n < 3 ? `Need ${3 - n} more player${3 - n === 1 ? '' : 's'}` : 'Start the chain'}</button>`
      : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start the chain…</p>`}` };
  }

  function playView() {
    const r = S.room; const m = me(); const all = inGame(); const n = all.filter((p) => p.done).length;
    const waitList = roster(all, (p) => (p.done ? '<span class="tag host">Done</span>' : `<span class="tag wait">${r.step % 2 ? 'guessing' : 'drawing'}</span>`));
    if (!m.in_game) return { main: `<h1>A chain is running</h1><p class="dim">You joined after it started, so you're watching this one. You'll be dealt in next round.</p>${waitList}` };
    if (!task) return { main: '<p class="dim center">Getting your next piece…</p>' };
    if (done()) {
      return { main: `<p class="eyebrow center">Handed in</p><h1 class="center">${n === all.length ? 'Passing everything along…' : 'Waiting for the rest'}</h1>
        <p class="dim center">${n} of ${all.length} done. It moves on when everyone's in or the clock runs out.</p>${waitList}` };
    }
    if (task.kind === 'draw') {
      return {
        head: `<div class="brief"><p class="eyebrow">${task.step === 0 ? 'Your secret prompt. Draw it!' : `${esc(task.from || 'Someone')} guessed this. Draw it!`}</p><h2>${esc(task.prompt || 'Anything you like')}</h2></div>`,
        pad: '<div class="pad-wrap"><canvas id="pad" aria-label="Drawing board"></canvas></div>',
        tools: `<div class="tools">${INK.map((c, i) => `<button class="sw ${i === ink.color ? 'on' : ''}" data-color="${i}" style="--c:${c}" aria-label="Color ${i + 1}" aria-pressed="${i === ink.color}"></button>`).join('')}</div>
          <div class="tools"><button class="tool" data-act="pen" aria-label="Pen size"><i style="width:${6 + ink.pen * 7}px;height:${6 + ink.pen * 7}px"></i>Pen</button>
            <button class="tool" data-act="undo" ${ink.strokes.length ? '' : 'disabled'}>↶ Undo</button><button class="tool" data-act="clear" ${ink.strokes.length ? '' : 'disabled'}>Clear</button></div>`,
        main: `<button class="btn primary" data-act="done" ${sending ? 'disabled' : ''}>${sending ? 'Handing in…' : 'Done'}</button>
          <p class="dim center">No words or letters. It hands itself in when the clock runs out.</p>`,
      };
    }
    return {
      head: `<div class="brief"><p class="eyebrow">${esc(task.from || 'Someone')} drew this</p><h2>What is it?</h2></div>
        <div class="art-card">${isBlank(task.drawing) ? '' : drawingSvg(task.drawing)}</div>${isBlank(task.drawing) ? '<p class="dim center">They ran out of time. Guess anyway!</p>' : ''}`,
      main: `<form class="guess-form" id="guess-form" autocomplete="off"><input id="guess-in" maxlength="60" placeholder="Your best guess" aria-label="Your guess" enterkeyhint="done">
        <button class="btn primary" type="submit" ${sending ? 'disabled' : ''}>${sending ? 'Handing in…' : 'Lock it in'}</button></form>`,
    };
  }

  function revealView() {
    const r = S.room; const host = isHost(); const L = r.steps_total;
    if (!chain) return { main: '<p class="dim center">Opening the chain…</p>' };
    const owner = chain.entries[0] ? player(chain.entries[0].player_id) : null;
    let out = `<div class="origin"><p class="eyebrow">${owner ? esc(owner.nickname) + "'s chain started as" : 'It started as'}</p><h2>${esc(chain.prompt)}</h2></div>`;
    chain.entries.slice(0, r.reveal_step).forEach((e, i) => {
      const p = player(e.player_id); const newest = i === r.reveal_step - 1;
      out += `<p class="arrow">↓</p><div class="piece ${newest ? 'pop' : ''}" ${newest ? 'id="newest"' : ''}><div class="by">${face(p)}<span><b>${esc(p.nickname)}</b> ${e.step % 2 ? 'guessed' : 'drew'}</span></div>
        ${e.step % 2 ? (e.guess ? `<p class="said">${esc(e.guess)}</p>` : '<p class="said none">(no guess in time)</p>')
          : (isBlank(e.drawing) ? '<p class="said none">(ran out of time)</p>' : `<div class="art-card">${drawingSvg(e.drawing)}</div>`)}</div>`;
    });
    const more = r.reveal_step < L; const lastChain = r.reveal_chain >= r.n - 1;
    let foot;
    if (host) {
      foot = more ? `<button class="btn primary" data-act="next">${r.reveal_step === 0 ? 'Reveal the chain' : 'Show the next piece'}</button>`
        : !lastChain ? '<button class="btn primary" data-act="next">Next chain</button>'
          : '<button class="btn primary" data-act="start">Play again</button><button class="link" data-act="lobby">Back to the lobby</button>';
    } else {
      foot = `<p class="dim center">${more || !lastChain ? `<b>${esc(player(r.host_id).nickname)}</b> is revealing…` : `That's all of them. Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start another…`}</p>`;
    }
    return { main: `<div class="chain">${out}</div>${foot}` };
  }

  // ------------------------------------------------------------------ render
  let regions = {}; let lastScreen = '';
  function patch(id, html) {
    if (regions[id] === html) return false;
    // Don't wipe a guess someone is in the middle of typing.
    const typing = document.activeElement && document.activeElement.id === 'guess-in' ? document.activeElement.value : null;
    const kept = id === 'r-main' && $('#guess-in') ? $('#guess-in').value : null;
    regions[id] = html;
    const el = document.getElementById(id); if (el) el.innerHTML = html;
    const g = $('#guess-in');
    if (g && kept !== null) { g.value = kept; if (typing !== null) g.focus(); }
    return true;
  }
  function screen(name, skeleton) {
    if (lastScreen === name) return;
    lastScreen = name; regions = {};
    app.innerHTML = skeleton; window.scrollTo(0, 0);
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
    const r = S.room;
    screen(`game:${r.phase}:${r.round_no}:${r.phase === 'play' ? r.step : r.reveal_chain}`, '<div id="r-top"></div><section><div id="r-head"></div><div id="r-pad"></div><div id="r-tools"></div><div id="r-main"></div></section>');
    const v = ({ lobby: lobbyView, play: playView, reveal: revealView }[r.phase])();
    patch('r-top', topbar());
    patch('r-head', v.head || '');
    if (patch('r-pad', v.pad || '')) initPad();
    patch('r-tools', v.tools || '');
    patch('r-main', v.main || '');
    if (r.phase === 'reveal' && chain) {
      const key = r.reveal_chain * 100 + r.reveal_step;
      if (key !== shownStep) { shownStep = key; const el = document.getElementById('newest'); if (el) el.scrollIntoView({ behavior: 'smooth', block: 'center' }); else window.scrollTo(0, 0); }
    }
    tickClock();
  }

  function tickClock() {
    if (!S || S.room.phase !== 'play' || !S.room.phase_ends_at) return;
    const left = S.room.phase_ends_at - serverNow(); const el = $('#clock');
    if (el) { const s = Math.max(0, Math.ceil(left / 1000)); el.textContent = s >= 60 ? `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}` : s + 's'; el.classList.toggle('low', s <= 10); }
    if (left <= 0 && task && !done() && !sending) handIn(true);        // time's up: whatever is on the board goes in
    if (left <= -4500) refresh();
  }
  setInterval(tickClock, 250);
  window.addEventListener('resize', () => { if (pad && pad.isConnected) { const w = pad.getBoundingClientRect().width; if (Math.abs(w * Math.min(2, window.devicePixelRatio || 1) - pad.width) > 40) { regions['r-pad'] = ''; render(); } } });

  // ------------------------------------------------------------------ touch
  app.addEventListener('submit', (ev) => { if (ev.target.id === 'guess-form') { ev.preventDefault(); handIn(false); } });
  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled || (b.form && b.type === 'submit')) return;
    const d = b.dataset;
    if (d.color) { ink.color = Number(d.color); render(); return; }
    if (d.secs) { sfx.tap(); act('inkc_set_draw_time', { p_secs: Number(d.secs) }); return; }
    switch (d.act) {
      case 'pen': ink.pen = (ink.pen + 1) % PENS.length; render(); break;
      case 'undo': ink.strokes.pop(); repaint(); render(); break;
      case 'clear': if (d.sure) { ink.strokes = []; repaint(); render(); } else { d.sure = '1'; b.textContent = 'Sure?'; setTimeout(() => { if (b.isConnected) { delete d.sure; b.textContent = 'Clear'; } }, 2000); } break;
      case 'done': handIn(false); break;
      case 'next': act('inkc_reveal_next', {}, b); break;
      case 'start': sfx.tap(); act('inkc_start_round', {}, b); break;
      case 'lobby': sfx.tap(); act('inkc_back_to_lobby', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (!muted) sfx.tap(); regions['r-top'] = ''; regions['r-menu'] = ''; render(); break;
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
