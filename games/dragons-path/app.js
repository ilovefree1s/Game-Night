/* Dragon's Path: game client.
   The rules live in the database (supabase/dragons-path/schema.sql): it checks every tile laid and moves
   the dragons. This file draws the board and shows you where a tile would send you before you commit. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `dpath${params.get('p')}_` : 'dpath_';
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


  // ------------------------------------------------------------------ tiles and paths
  // A tile has 8 ports, two per side, numbered clockwise from the top-left: 0,1 top · 2,3 right · 4,5 bottom · 6,7 left.
  const DRAGONS = ['#ff4d6d', '#3d9bff', '#b6ff3d', '#ffd447', '#c77dff', '#ff9a3d', '#2dffd0', '#f4f4ff'];
  const PORT = [[33.3, 0], [66.7, 0], [100, 33.3], [100, 66.7], [66.7, 100], [33.3, 100], [0, 66.7], [0, 33.3]];
  const INWARD = [[0, 1], [-1, 0], [0, -1], [1, 0]];
  const OPP = [5, 4, 7, 6, 1, 0, 3, 2];              // the same point, seen from the square next door
  const turned = (conn, k) => { const r = Array(8); for (let p = 0; p < 8; p++) r[(p + 2 * k) % 8] = (conn[p] + 2 * k) % 8; return r; };

  // The curve joining two ports of a tile whose top-left corner is at (x, y): its four bezier points.
  function curve(a, b, x = 0, y = 0) {
    const A = PORT[a]; const B = PORT[b]; const na = INWARD[a >> 1]; const nb = INWARD[b >> 1]; const pull = 34;
    return [[x + A[0], y + A[1]], [x + A[0] + na[0] * pull, y + A[1] + na[1] * pull], [x + B[0] + nb[0] * pull, y + B[1] + nb[1] * pull], [x + B[0], y + B[1]]];
  }
  const d = (c) => `M${c[0][0].toFixed(1)} ${c[0][1].toFixed(1)}C${c[1][0].toFixed(1)} ${c[1][1].toFixed(1)} ${c[2][0].toFixed(1)} ${c[2][1].toFixed(1)} ${c[3][0].toFixed(1)} ${c[3][1].toFixed(1)}`;
  const at = (c, t) => { const u = 1 - t; return [0, 1].map((i) => u * u * u * c[0][i] + 3 * u * u * t * c[1][i] + 3 * u * t * t * c[2][i] + t * t * t * c[3][i]); };
  const tilePaths = (conn, x, y) => conn.map((q, p) => (p < q ? `<path class="tile-path" d="${d(curve(p, q, x, y))}"/>` : '')).join('');
  const tileSvg = (conn) => `<svg viewBox="-4 -4 108 108" aria-hidden="true"><rect class="tile-bg" x="0" y="0" width="100" height="100" rx="9"/>${tilePaths(conn, 0, 0)}</svg>`;
  const spot = (r, c, p) => [c * 100 + PORT[p][0], r * 100 + PORT[p][1]];

  // Where a dragon ends up from (r, c, port) on a board { square: conn }: the same walk the server does.
  function follow(board, r, c, p) {
    const path = [];
    for (let guard = 0; guard < 90; guard++) {
      const t = board[r * 6 + c];
      if (!t) return { r, c, p, out: false, path };
      const q = t[p]; const side = q >> 1; path.push([r, c, p, q]);
      if ((side === 0 && r === 0) || (side === 1 && c === 5) || (side === 2 && r === 5) || (side === 3 && c === 0)) return { r, c, p: q, out: true, path };
      if (side === 0) r--; else if (side === 1) c++; else if (side === 2) r++; else c--;
      p = OPP[q];
    }
    return { r, c, p, out: false, path };
  }

  // ------------------------------------------------------------------ state + sync
  let S = null; let code = store.get('code'); let offset = 0;
  let busy = false; let again = false; let offline = false; let channel = null;
  let openLobby = null;
  let pickId = null;                  // the tile in my hand I'm thinking of laying
  const rots = {};                    // how far I've turned each tile in my hand
  let seenSeq = -1;                   // last move this phone has animated

  const player = (id) => (S && S.players.find((p) => p.id === id)) || { nickname: 'Someone', slot: 0 };
  const me = () => player(S.me);
  const isHost = () => S && S.room.host_id === S.me;
  const myTurn = () => S && S.room.phase === 'play' && S.room.turn_id === S.me;
  const playing = () => S.players.filter((p) => p.playing).sort((a, b) => a.turn_order - b.turn_order);
  const color = (p) => DRAGONS[p.slot % 8];
  const who = (p) => `${p.is_bot ? '🤖 ' : ''}${esc(p.nickname)}`;
  const dot = (p) => `<span class="dot" style="--c:${color(p)}"></span>`;
  const boardConn = () => Object.fromEntries(Object.entries(S.board).map(([k, v]) => [k, v.conn]));

  function accept(state) {
    if (S && state.room.id === S.room.id && state.room.version < S.room.version) return;
    const prev = S;
    S = state; offset = state.now - Date.now();
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    if (window.GNAway) window.GNAway('dpath', state, (id) => rpc('gnaway_skip', { p_game: 'dpath', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    if (pickId !== null && !S.hand.some((h) => h.id === pickId)) pickId = null;
    render();
    react(prev, state);
    nudgeBot();
  }

  // A bot's move is made by the server shortly after its turn starts, the next time any phone checks in.
  // So when it's a bot's turn, check in again as soon as it has had its moment to "think".
  let botKey = ''; let botTimer = 0;
  function nudgeBot() {
    const t = S && S.room.phase === 'play' ? player(S.room.turn_id) : null;
    const key = t && t.is_bot ? `${S.room.id}:${S.event_seq}` : '';
    if (key === botKey) return;
    botKey = key; clearTimeout(botTimer);
    if (key) botTimer = setTimeout(() => { botKey = ''; refresh(); }, 1400 + Math.random() * 300);
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('dpath_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('dpath-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'dpath_pings', filter: `room_id=eq.${roomId}` }, refresh)
      .subscribe();
    channel.roomId = roomId;
  }

  function leaveLocal() {
    if (channel && sb) { sb.removeChannel(channel); channel = null; }
    S = null; code = null; store.set('code', null); regions = {}; lastScreen = ''; pickId = null; seenSeq = -1; render();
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
    const first = seenSeq < 0;
    if (next.event_seq !== seenSeq) {
      seenSeq = next.event_seq;
      if (!first && next.event && next.event.type === 'lay') {
        sfx.tap(); animate(next.event);
        const mine = next.event.moves.find((m) => m.player_id === next.me);
        if (mine && mine.out) { setTimeout(sfx.lose, 500); if (navigator.vibrate) navigator.vibrate([300, 100, 300]); }
      }
    }
    const a = prev && prev.room; const b = next.room;
    if (!a || a.phase === b.phase) {
      if (a && b.turn_id === next.me && a.turn_id !== next.me && navigator.vibrate) navigator.vibrate(80);
      return;
    }
    if (b.phase === 'play') { sfx.deal(); pickId = null; }
    if (b.phase === 'over' && b.winner_ids.includes(next.me)) setTimeout(sfx.win, 700);
  }

  // Slides each dragon along the path it just took.
  function animate(ev) {
    if (window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches) return;
    for (const m of ev.moves) {
      const el = document.getElementById('d-' + m.player_id); if (!el || !m.path.length) continue;
      const curves = m.path.map(([r, c, a, b]) => curve(a, b, c * 100, r * 100));
      const end = at(curves[curves.length - 1], 1);
      const total = Math.min(2200, 420 * curves.length); const t0 = performance.now();
      const step = (now) => {
        if (!el.isConnected) return;
        const f = Math.max(0, Math.min(1, (now - t0) / total)); const x = f * curves.length; const i = Math.min(curves.length - 1, Math.floor(x));
        const pt = at(curves[i], Math.min(1, x - i));
        el.setAttribute('transform', `translate(${(pt[0] - end[0]).toFixed(1)} ${(pt[1] - end[1]).toFixed(1)})`);
        if (f < 1) requestAnimationFrame(step); else el.removeAttribute('transform');
      };
      el.setAttribute('transform', `translate(${(curves[0][0][0] - end[0]).toFixed(1)} ${(curves[0][0][1] - end[1]).toFixed(1)})`);
      requestAnimationFrame(step);
    }
  }

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  const LOGO_TILE = [1, 0, 5, 6, 7, 2, 3, 4];
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      <svg class="logo-tile" viewBox="-6 -6 112 112" aria-hidden="true"><rect x="0" y="0" width="100" height="100" rx="12" fill="rgba(8,6,12,.6)" stroke="#19e68c" stroke-width="3"/>${tilePaths(LOGO_TILE, 0, 0)}</svg>
      <h1 class="logo"><span>DRAGON'S</span><span>PATH</span></h1>
      <p class="tagline">Lay a tile. Follow the path.<br>Stay on the board.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>Every dragon starts on the edge of the board. You hold <b>3 tiles</b>, each covered in paths.</li>
          <li>On your turn, pick a tile, <b>turn it</b> any way you like, and lay it on the square in front of your dragon.</li>
          <li>Your dragon follows the path to its end. So does <b>any other dragon</b> touching that tile.</li>
          <li>If a path carries you <b>off the board</b>, or straight into another dragon, you're out.</li>
          <li>Last dragon on the board wins.</li>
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
    try { openLobby = await rpc('dpath_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('dpath_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('dpath_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; seenSeq = -1; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }

  // ------------------------------------------------------------------ pieces of the screen
  const topbar = () => `<header class="topbar">
    <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
    <div class="title">${S.room.phase === 'lobby' ? 'Lobby' : S.room.phase === 'over' ? 'Game over' : `${S.room.deck_count} tiles left`}</div>
    <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
  </header>`;

  // What laying my picked tile would do: every dragon touching that square, and where each ends up.
  function preview() {
    const m = me(); const h = S.hand.find((x) => x.id === pickId);
    if (!h || !m.playing || !m.alive || S.room.phase !== 'play') return null;
    const conn = turned(h.conn, rots[h.id] || 0); const sq = m.r * 6 + m.c;
    const board = { ...boardConn(), [sq]: conn };
    const movers = S.players.filter((p) => p.playing && p.alive && p.r === m.r && p.c === m.c);
    const routes = movers.map((p) => {
      const crash = movers.some((o) => o.id !== p.id && o.p === conn[p.p]);
      const f = crash ? { out: true, path: [[p.r, p.c, p.p, conn[p.p]]] } : follow(board, p.r, p.c, p.p);
      return { p, out: f.out, crash, path: f.path };
    });
    return { conn, r: m.r, c: m.c, routes, mine: routes.find((x) => x.p.id === S.me) };
  }

  function boardHtml() {
    const r = S.room; const ev = S.event && S.event.type === 'lay' ? S.event : null; const pv = preview();
    let out = '<rect class="frame" x="-10" y="-10" width="620" height="620" rx="16"/>';
    for (let i = 1; i < 6; i++) out += `<path class="grid" d="M${i * 100} 0V600M0 ${i * 100}H600"/>`;
    for (let i = 0; i < 6; i++) for (const t of [33.3, 66.7]) {
      out += `<circle class="notch" cx="${i * 100 + t}" cy="0" r="2.6"/><circle class="notch" cx="${i * 100 + t}" cy="600" r="2.6"/><circle class="notch" cx="0" cy="${i * 100 + t}" r="2.6"/><circle class="notch" cx="600" cy="${i * 100 + t}" r="2.6"/>`;
    }
    for (const [k, v] of Object.entries(S.board)) {
      const x = (k % 6) * 100; const y = Math.floor(k / 6) * 100;
      out += `<g class="${ev && ev.sq === Number(k) ? 'tile-new' : ''}"><rect class="tile-bg" x="${x + 2}" y="${y + 2}" width="96" height="96" rx="8"/>${tilePaths(v.conn, x, y)}</g>`;
    }
    // the routes taken on the last move
    if (ev && !pv) for (const m of ev.moves) for (const [rr, cc, a, b] of m.path) out += `<path class="trail" style="--c:${color(player(m.player_id))}" d="${d(curve(a, b, cc * 100, rr * 100))}"/>`;
    // the square the current player has to fill
    const t = r.phase === 'play' ? player(r.turn_id) : null;
    if (t && t.alive && !pv) out += `<rect class="aim" style="--c:${color(t)}" x="${t.c * 100 + 4}" y="${t.r * 100 + 4}" width="92" height="92" rx="8"/>`;
    if (pv) {
      const x = pv.c * 100; const y = pv.r * 100;
      out += `<g class="ghost" data-ghost="1"><rect class="tile-bg" x="${x + 2}" y="${y + 2}" width="96" height="96" rx="8"/>${tilePaths(pv.conn, x, y)}</g>`;
      for (const rt of pv.routes) for (const [rr, cc, a, b] of rt.path) out += `<path class="route ${rt.out ? 'dead' : ''}" style="--c:${color(rt.p)}" d="${d(curve(a, b, cc * 100, rr * 100))}"/>`;
      for (const rt of pv.routes) if (rt.out) { const last = rt.path[rt.path.length - 1]; const [ex, ey] = spot(last[0], last[1], last[3]); out += `<path class="end-x" d="M${ex - 9} ${ey - 9}l18 18M${ex + 9} ${ey - 9}l-18 18"/>`; }
    }
    // dragons: living ones, plus anyone knocked out by the last tile (shown where they left the board)
    const justOut = ev ? ev.moves.filter((m) => m.out).map((m) => m.player_id) : [];
    for (const p of playing()) {
      if (!p.alive && !justOut.includes(p.id)) continue;
      const [x, y] = spot(p.r, p.c, p.p);
      out += `<g class="dragon ${p.id === S.me ? 'me' : ''} ${p.alive ? '' : 'out'}" id="d-${p.id}" style="--c:${color(p)}"><g transform="translate(${x.toFixed(1)} ${y.toFixed(1)})">
        ${p.id === S.me ? '<circle class="ring" r="19"/>' : ''}<circle r="13.5"/><text>${esc((p.nickname || '?').trim().charAt(0).toUpperCase())}</text></g></g>`;
    }
    return `<div class="board-wrap"><svg class="board" viewBox="-22 -22 644 644" role="img" aria-label="The board">${out}</svg></div>`;
  }

  const whoRow = () => `<div class="who-row">${playing().map((p) => `<span class="pl ${p.alive ? '' : 'out'} ${S.room.turn_id === p.id ? 'turn' : ''}" style="--c:${color(p)}">${dot(p)}<span>${who(p)}${p.id === S.me ? ' (you)' : ''}</span></span>`).join('')}</div>`;

  function handHtml() {
    const m = me(); if (!m.playing || !m.alive || S.room.phase !== 'play') return '';
    const cells = S.hand.map((h) => `<button class="${h.id === pickId ? 'on' : ''}" data-tile="${h.id}" aria-label="Tile ${h.id}${h.id === pickId ? ', picked. Tap to turn it' : ''}">${tileSvg(turned(h.conn, rots[h.id] || 0))}</button>`);
    while (cells.length < 3) cells.push('<div class="empty"></div>');
    const pv = preview(); let warn = '';
    if (pv && pv.mine && pv.mine.out) warn = pv.mine.crash ? 'That runs you straight into another dragon!' : 'That path takes you off the board!';
    else if (pv) { const victims = pv.routes.filter((x) => x.out && x.p.id !== S.me).map((x) => esc(x.p.nickname)); if (victims.length) warn = `This knocks out ${victims.join(' and ')}.`; }
    return `<div class="hand ${myTurn() ? '' : 'waiting'}">${cells.join('')}</div>
      <p class="warn">${warn}</p>
      <div class="acts"><button class="btn ghost" data-act="turn" ${pickId === null ? 'disabled' : ''}>↻ Turn</button>
        <button class="btn primary" data-act="lay" ${pickId !== null && myTurn() ? '' : 'disabled'}>${!myTurn() ? 'Not your turn yet' : pickId === null ? 'Pick a tile' : 'Lay it here'}</button></div>`;
  }

  // ------------------------------------------------------------------ screens
  const ORD = ['1st', '2nd', '3rd', '4th', '5th', '6th', '7th', '8th'];
  function lobbyHtml() {
    const r = S.room; const host = isHost();
    const n = Math.min(S.players.filter((p) => p.connected).length, 8);
    return `<p class="eyebrow">Lobby open</p>
      <h1>${host ? 'Get everyone in' : "You're in"}</h1>
      <p class="dim">Everyone else opens this page and taps <b>Join lobby</b>. 2 to 8 players, and the host can add bots.</p>
      <button class="link" data-act="share">Share the link</button>
      <h3>Players <span>${S.players.length}</span></h3>
      <ul class="roster">${S.players.map((p) => `<li class="row">${dot(p)}<span class="who">${who(p)}${p.id === S.me ? ' <em>(you)</em>' : ''}</span>${p.id === r.host_id ? '<span class="tag host">Host</span>' : ''}${p.is_bot ? `<span class="tag">${p.bot_level}</span>${host ? `<button class="x" data-unbot="${p.id}" aria-label="Remove ${esc(p.nickname)}">✕</button>` : ''}` : p.connected ? '' : '<span class="tag">away</span>'}</li>`).join('')}</ul>
      ${host ? `${S.players.length < 8 ? `<div class="seg">${['easy', 'medium', 'hard'].map((l) => `<button data-bot="${l}">+ ${l[0].toUpperCase() + l.slice(1)} bot</button>`).join('')}</div>` : ''}
        <button class="btn primary" data-act="start" ${n < 2 ? 'disabled' : ''}>${n < 2 ? 'Add a bot or wait for a player' : 'Start the game'}</button>`
      : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start…</p>`}`;
  }

  function playHtml() {
    const r = S.room; const t = player(r.turn_id); const m = me();
    const status = myTurn() ? '<b>Your turn</b>: pick a tile, turn it, lay it'
      : `<b>${who(t)}</b> is ${t.is_bot ? 'thinking' : 'choosing a tile'}…`;
    const note = !m.playing ? '<p class="dim center">A game is on. You\'ll be dealt in next time.</p>' : !m.alive ? '<p class="dim center">Your dragon left the board. You\'re watching now.</p>' : '';
    return `<p class="status" style="--c:${color(myTurn() ? m : t)}">${status}</p>${boardHtml()}${whoRow()}${note}${handHtml()}`;
  }

  function overHtml() {
    const r = S.room; const w = r.winner_ids.map(player); const iWon = r.winner_ids.includes(S.me);
    const names = w.map(who).join(' & ');
    const survived = w.some((p) => p.alive);
    const order = [...playing()].sort((a, b) => (b.alive - a.alive) || ((b.out_order || 0) - (a.out_order || 0)));
    return `<div class="banner" style="--c:${w[0] ? color(w[0]) : '#19e68c'}"><p class="eyebrow">${survived ? (w.length > 1 ? 'Still on the board' : 'Last dragon flying') : 'They went out together'}</p>
        <h1>${iWon ? (w.length > 1 ? 'You share the win!' : 'You win!') : `${names} win${w.length === 1 ? 's' : ''}!`}</h1></div>
      ${boardHtml()}
      <ul class="roster">${order.map((p) => `<li class="row">${dot(p)}<span class="who">${who(p)}${p.id === S.me ? ' <em>(you)</em>' : ''}</span>${r.winner_ids.includes(p.id) ? '<span class="tag host">Winner</span>' : `<span class="tag">${ORD[(p.out_order || 1) - 1] || ''} out</span>`}</li>`).join('')}</ul>
      ${isHost() ? '<button class="btn primary" data-act="start">Play again</button><button class="link" data-act="lobby">Back to the lobby</button>'
        : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start another game…</p>`}`;
  }

  // ------------------------------------------------------------------ render
  let regions = {}; let lastScreen = '';
  function patch(id, html) {
    if (regions[id] === html) return;
    regions[id] = html;
    const el = document.getElementById(id); if (el) el.innerHTML = html;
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
    const ph = S.room.phase;
    screen('game:' + ph, '<div id="r-top"></div><section><div id="r-main"></div></section>');
    patch('r-top', topbar());
    patch('r-main', ({ lobby: lobbyHtml, play: playHtml, over: overHtml }[ph])());
  }

  // ------------------------------------------------------------------ touch
  function turnPicked() {
    if (pickId === null) return;
    rots[pickId] = ((rots[pickId] || 0) + 1) % 4; sfx.tap(); render();
  }
  app.addEventListener('click', async (ev) => {
    if (ev.target.closest('[data-ghost]')) { turnPicked(); return; }       // tapping the tile on the board turns it too
    const b = ev.target.closest('button'); if (!b || b.disabled || (b.form && b.type === 'submit')) return;
    const ds = b.dataset;
    if (ds.bot) { sfx.tap(); act('dpath_add_bot', { p_level: ds.bot }, b); return; }
    if (ds.unbot) { sfx.tap(); act('dpath_remove_bot', { p_bot: ds.unbot }, b); return; }
    if (ds.tile) {
      const id = Number(ds.tile);
      if (pickId === id) turnPicked(); else { pickId = id; sfx.tap(); render(); }
      return;
    }
    switch (ds.act) {
      case 'turn': turnPicked(); break;
      case 'lay': {
        if (pickId === null || !myTurn()) break;
        const id = pickId; const rot = rots[id] || 0;
        if (await act('dpath_play', { p_tile: id, p_rot: rot }, b)) { delete rots[id]; pickId = null; render(); }
        break;
      }
      case 'start': sfx.tap(); act('dpath_start_game', {}, b); break;
      case 'lobby': sfx.tap(); act('dpath_back_to_lobby', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: "Dragon's Path", text: "Join my Dragon's Path lobby!", url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (ds.sure) { rpc('dpath_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
        else { ds.sure = '1'; b.textContent = 'Leave?'; b.classList.add('danger'); setTimeout(() => { if (b.isConnected) { delete ds.sure; b.textContent = '✕'; b.classList.remove('danger'); } }, 2500); }
        break;
      default:
    }
  });

  // ------------------------------------------------------------------ boot
  window.DragonsPath = { follow, turned };          // handy for testing in the console
  render();
  if (code) {
    checkLobby().then((lobby) => {
      if (lobby && lobby.code !== code) { code = null; store.set('code', null); return; }
      refresh();
    });
  }
})();
