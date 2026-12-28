/* Walled In: game client.
   The rules are enforced in the database (supabase/walled-in/install.sql). This file draws the
   board, previews moves and walls using rules.js, and sends the player's choice to the server. */
(() => {
  'use strict';
  const Rules = window.WalledRules;

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `walls${params.get('p')}_` : 'walls_';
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

  const COLORS = ['#d8392e', '#2f7fd6', '#3c9a45', '#9148bd'];
  const COLOR_NAMES = ['Red', 'Blue', 'Green', 'Purple'];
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
      g.gain.exponentialRampToValueAtTime(vol, t + 0.015);
      g.gain.exponentialRampToValueAtTime(0.0001, t + dur);
      o.connect(g).connect(actx.destination); o.start(t); o.stop(t + dur + 0.05);
    } catch { /* audio is optional */ }
  }
  const sfx = {
    tap: () => tone(500, 0, 0.06, 'square', 0.04),
    move: () => { tone(420, 0, 0.09); tone(560, 0.06, 0.1); },
    wall: () => { tone(140, 0, 0.16, 'square', 0.09); tone(95, 0.05, 0.2, 'square', 0.08); },
    turn: () => { tone(660, 0, 0.12); tone(880, 0.1, 0.2); },
    win: () => { [523, 659, 784, 1047].forEach((f, i) => tone(f, i * 0.12, 0.4)); },
    lose: () => { tone(330, 0, 0.3); tone(247, 0.2, 0.5); },
  };
  let toastTimer = 0;
  function toast(msg) {
    const t = $('#toast'); t.textContent = msg; t.classList.add('show');
    clearTimeout(toastTimer); toastTimer = setTimeout(() => t.classList.remove('show'), 3200);
  }

  // ------------------------------------------------------------------ state + sync
  let S = null; let code = store.get('code'); let offset = 0;
  let busy = false; let again = false; let offline = false; let channel = null;
  let openLobby = null; let seenSeq = -1;
  let mode = 'move';                  // move | wall
  let preview = null;                 // { k, o } in board coordinates: the wall being lined up

  const me = () => S && S.players.find((p) => p.id === S.me);
  const player = (id) => (S && S.players.find((p) => p.id === id)) || { nickname: 'Someone', slot: 0 };
  const isHost = () => S && S.room.host_id === S.me;
  const myTurn = () => S && S.room.phase === 'play' && S.room.turn_id === S.me;
  const serverNow = () => Date.now() + offset;
  const pawns = () => S.players.filter((p) => p.playing);

  function accept(state) {
    if (S && state.room.id === S.room.id && state.room.version < S.room.version) return;
    const prev = S;
    S = state; offset = state.now - Date.now();
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    if (window.GNSay) window.GNSay('walls', state, token);
    if (window.GNAway) window.GNAway('walls', state, (id) => rpc('gnaway_skip', { p_game: 'walls', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    react(prev, state);
    render();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('walls_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('walls-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'walls_pings', filter: `room_id=eq.${roomId}` }, refresh)
      .subscribe();
    channel.roomId = roomId;
  }

  function leaveLocal() {
    if (channel && sb) { sb.removeChannel(channel); channel = null; }
    S = null; code = null; store.set('code', null); regions = {}; lastScreen = ''; render();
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
    if (next.event_seq !== seenSeq) {
      const first = seenSeq === -1; seenSeq = next.event_seq;
      if (!first && next.event) { if (next.event.type === 'wall') sfx.wall(); else if (next.event.type === 'move') sfx.move(); }
    }
    if (a && a.turn_id !== b.turn_id) {
      mode = 'move'; preview = null;
      if (b.turn_id === next.me && b.phase === 'play') { sfx.turn(); if (navigator.vibrate) navigator.vibrate(60); }
    }
    if (a && a.phase !== b.phase && b.phase === 'done') (b.winner_id === next.me ? sfx.win : sfx.lose)();
    if (!a || a.phase !== b.phase) { mode = 'move'; preview = null; }
  }

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      ${window.GNBox()}
      <div class="gn-sign">
      <p class="tagline">Race to the far side.<br>Or build a wall in their way.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      </div>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>Your pawn starts on one edge. Be the first to reach the <b>opposite edge</b>.</li>
          <li>On your turn, either <b>move</b> one square (not diagonally) or <b>place a wall</b>.</li>
          <li>Walls are two squares long and block everyone. You can't jump them, and they never move.</li>
          <li>You may never seal a player off completely. There must always be a way through.</li>
          <li>Face to face with another pawn? You can hop over it.</li>
          <li>Walls each: 10 with 2 players, 7 with 3, 5 with 4.</li>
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
      btn.textContent = openLobby.phase === 'play' ? 'Join (game in progress)' : 'Join lobby';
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
    try { openLobby = await rpc('walls_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('walls_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('walls_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; seenSeq = -1; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }

  // ------------------------------------------------------------------ board geometry
  // Each player sees the board turned so their own pawn starts at the bottom and runs upward.
  const CELL = 9.6; const GAP = 1.7; const STEP = CELL + GAP;
  const rotation = () => ({ bottom: 0, left: 1, top: 2, right: 3 }[(me() || {}).playing ? me().side : 'bottom'] || 0);
  const turn = (r, c, n, rot) => (rot === 1 ? [n - c, r] : rot === 2 ? [n - r, n - c] : rot === 3 ? [c, n - r] : [r, c]);
  const toView = (r, c, n) => turn(r, c, n, rotation());
  const toBoard = (r, c, n) => turn(r, c, n, [0, 3, 2, 1][rotation()]);
  const flips = () => rotation() % 2 === 1;
  const viewO = (o) => (flips() ? (o === 'h' ? 'v' : 'h') : o);

  // A wall is a little plank standing in the groove, a touch wider than the groove itself.
  function wallRect(k, o, cls) {
    const [vr, vc] = toView(Math.floor(k / 8), k % 8, 7); const W = GAP + 1.1; const L = 2 * CELL + GAP - 0.6; const flat = viewO(o) === 'h';
    const x = vc * STEP + (flat ? 0.3 : CELL - 0.55); const y = vr * STEP + (flat ? CELL - 0.55 : 0.3);
    return `<g class="wall ${cls}"><rect class="sh" x="${x + 0.35}" y="${y + 0.75}" width="${flat ? L : W}" height="${flat ? W : L}" rx="0.7"/><rect class="pk" x="${x}" y="${y}" width="${flat ? L : W}" height="${flat ? W : L}" rx="0.7" fill="url(#${flat ? 'pkh' : 'pkv'})"/></g>`;
  }
  const DEFS = `<defs><linearGradient id="pkh" x1="0" y1="0" x2="0" y2="1"><stop stop-color="#fff3cf"/><stop offset="1" stop-color="#e9b45c"/></linearGradient><linearGradient id="pkv" x1="0" y1="0" x2="1" y2="0"><stop stop-color="#fff3cf"/><stop offset="1" stop-color="#e9b45c"/></linearGradient>
    <linearGradient id="sqa" x1="0" y1="0" x2="1" y2="1"><stop stop-color="#c98d52"/><stop offset="1" stop-color="#ad7038"/></linearGradient><linearGradient id="sqb" x1="0" y1="0" x2="1" y2="1"><stop stop-color="#bb7d44"/><stop offset="1" stop-color="#9d622f"/></linearGradient>
    <radialGradient id="shine" cx=".35" cy=".28" r=".75"><stop stop-color="#fff" stop-opacity=".75"/><stop offset=".45" stop-color="#fff" stop-opacity="0"/><stop offset="1" stop-color="#000" stop-opacity=".38"/></radialGradient></defs>`;
  // A turned wooden pawn, standing on its square
  function pawnSvg(p, cx, cy) {
    const c = COLORS[p.slot % 4]; const body = 'M-3.3 3.6C-3.3 1.9 -1.7 1.5 -1.25 -0.9H1.25C1.7 1.5 3.3 1.9 3.3 3.6C3.3 4.7 -3.3 4.7 -3.3 3.6Z';
    return `<g class="pawn ${S.room.turn_id === p.id ? 'active' : ''}"><circle class="ring" cx="${cx}" cy="${cy}" r="4.9"/><g transform="translate(${cx} ${cy})"><ellipse cx="0.7" cy="4.1" rx="3.9" ry="1.1" fill="#000" opacity=".45"/>
      ${[c, 'url(#shine)'].map((f, i) => `<path d="${body}" fill="${f}" ${i ? '' : 'stroke="#1d0d05" stroke-width="0.5"'}/><circle cx="0" cy="-2.2" r="2.15" fill="${f}" ${i ? '' : 'stroke="#1d0d05" stroke-width="0.5"'}/>`).join('')}<ellipse cx="0" cy="-0.35" rx="1.75" ry="0.5" fill="${p.id === S.me ? '#ffd76a' : c}" stroke="#1d0d05" stroke-width="0.3"/></g></g>`;
  }

  function boardSvg() {
    const mine = me(); const canAct = myTurn();
    const h = S.hwalls; const v = S.vwalls; const ev = S.event || {};
    let out = '<svg class="board" viewBox="-4 -4 108 108" role="img" aria-label="Game board">' + DEFS;

    // Goal edges, in each player's color.
    for (const p of pawns()) {
      const side = { 0: { r0: 'top', r8: 'bottom', c0: 'left', c8: 'right' }, 1: { c8: 'top', c0: 'bottom', r0: 'left', r8: 'right' },
        2: { r8: 'top', r0: 'bottom', c8: 'left', c0: 'right' }, 3: { c0: 'top', c8: 'bottom', r8: 'left', r0: 'right' } }[rotation()][p.goal];
      const bar = { top: [0, -3.4, 100, 2], bottom: [0, 101.4, 100, 2], left: [-3.4, 0, 2, 100], right: [101.4, 0, 2, 100] }[side];
      out += `<rect class="goal" x="${bar[0]}" y="${bar[1]}" width="${bar[2]}" height="${bar[3]}" rx="1" fill="${COLORS[p.slot % 4]}"/>`;
    }

    // Cells, with the squares I can move to marked.
    const legal = canAct && mode === 'move' ? S.moves : [];
    for (let vr = 0; vr < 9; vr++) {
      for (let vc = 0; vc < 9; vc++) {
        const [r, c] = toBoard(vr, vc, 8); const id = r * 9 + c;
        const ok = legal.includes(id);
        out += `<rect class="cell ${(vr + vc) % 2 ? 'b' : 'a'} ${ok ? 'legal' : ''} ${ev.type === 'move' && (ev.from === id || ev.to === id) ? 'trail' : ''}" x="${vc * STEP}" y="${vr * STEP}" width="${CELL}" height="${CELL}" rx="1.3" ${ok ? `data-move="${id}"` : ''}/>`;
        if (ok) out += `<circle class="dot" cx="${vc * STEP + CELL / 2}" cy="${vr * STEP + CELL / 2}" r="1.7"/>`;
      }
    }

    // Walls already on the board.
    for (const k of h) out += wallRect(k, 'h', ev.type === 'wall' && ev.k === k && ev.o === 'h' ? 'fresh' : '');
    for (const k of v) out += wallRect(k, 'v', ev.type === 'wall' && ev.k === k && ev.o === 'v' ? 'fresh' : '');

    // Pawns.
    for (const p of pawns()) {
      const [vr, vc] = toView(p.r, p.c, 8);
      const cx = vc * STEP + CELL / 2; const cy = vr * STEP + CELL / 2;
      out += pawnSvg(p, cx, cy);
    }

    // Wall mode: the wall being lined up, plus a tap target on every inner corner.
    if (canAct && mode === 'wall') {
      if (preview) out += wallRect(preview.k, preview.o, Rules.wallLegal(h, v, preview.k, preview.o, pawns()) ? 'preview ok' : 'preview bad');
      for (let vr = 0; vr < 8; vr++) {
        for (let vc = 0; vc < 8; vc++) {
          const [r, c] = toBoard(vr, vc, 7); const k = r * 8 + c;
          if (h.includes(k) || v.includes(k)) continue;
          const x = vc * STEP + CELL + GAP / 2; const y = vr * STEP + CELL + GAP / 2;
          out += `<circle class="corner ${preview && preview.k === k ? 'on' : ''}" cx="${x}" cy="${y}" r="1.5"/><circle class="hit" cx="${x}" cy="${y}" r="5.4" data-corner="${k}"/>`;
        }
      }
    }
    return out + '</svg>';
  }

  // ------------------------------------------------------------------ pieces of the screen
  const topbar = () => `<header class="topbar">
    <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
    <div class="title">${S.room.phase === 'lobby' ? 'Lobby' : 'Walled In'}</div>
    <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
  </header>`;

  const swatch = (p) => `<span class="swatch" style="background:${COLORS[p.slot % 4]}"></span>`;

  function playersHtml() {
    const list = S.room.phase === 'lobby' ? S.players : [...pawns()].sort((a, b) => a.turn_order - b.turn_order);
    return `<ul class="players">${list.map((p) => `
      <li class="${S.room.turn_id === p.id ? 'turn' : ''} ${p.connected ? '' : 'away'}" style="--c:${COLORS[p.slot % 4]}">
        ${swatch(p)}<span class="who">${p.is_bot ? '🤖 ' : ''}${esc(p.nickname)}${p.id === S.me ? ' (you)' : ''}</span>
        ${S.room.phase === 'lobby' ? (p.id === S.room.host_id ? '<span class="tag">Host</span>'
            : p.is_bot ? `<span class="tag lvl">${p.bot_level}</span>${isHost() ? `<button class="x" data-unbot="${p.id}" aria-label="Remove ${esc(p.nickname)}">✕</button>` : ''}` : '')
          : `<span class="wl" aria-label="${p.walls_left} walls left"><i></i>${p.walls_left}</span>`}
      </li>`).join('')}</ul>`;
  }

  function statusHtml() {
    const r = S.room;
    if (r.phase === 'done') {
      const w = player(r.winner_id);
      return `<div class="status done" style="--c:${COLORS[w.slot % 4]}">${r.winner_id === S.me ? '🏆 You win!' : `🏆 ${esc(w.nickname)} wins!`}${S.event && S.event.type === 'quit' ? `<small>${S.event.player_id === S.me ? 'You' : esc(player(S.event.player_id).nickname)} gave up.</small>` : ''}</div>`;
    }
    const t = player(r.turn_id); const ev = S.event;
    const note = ev && ev.type === 'skip' ? `<small>${esc(player(ev.player_id).nickname)}'s turn was skipped.</small>`
      : ev && ev.type === 'left' ? `<small>${esc(player(ev.player_id).nickname)} left the game.</small>` : '';
    return `<div class="status ${myTurn() ? 'mine' : ''}" style="--c:${COLORS[t.slot % 4]}">
      ${myTurn() ? 'Your turn' : t.is_bot ? `🤖 ${esc(t.nickname)} is thinking…` : `${esc(t.nickname)}'s turn`}${r.turn_ends_at ? ' · <b id="turn-clock"></b>' : ''}${note}</div>`;
  }

  // Against nothing but computer players, there's no need to play out a lost game.
  const canQuit = () => S.room.phase === 'play' && !!(me() || {}).playing && pawns().every((p) => p.is_bot || p.id === S.me);
  function controlsHtml() {
    const r = S.room; const mine = me() || {};
    if (r.phase === 'done') {
      return isHost() ? '<button class="btn primary" data-act="again">Play again</button>'
        : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start a new game…</p>`;
    }
    if (!mine.playing) return '<p class="dim center">You\'re watching this game. You\'ll play in the next one.</p>';
    if (!myTurn()) return `<p class="dim center">You are <b style="--mine:${COLORS[mine.slot % 4]}">${COLOR_NAMES[mine.slot % 4]}</b>. Reach the top edge. ${mine.walls_left} wall${mine.walls_left === 1 ? '' : 's'} left.</p>`;
    const tabs = `<div class="tabs">
      <button class="${mode === 'move' ? 'on' : ''}" data-mode="move">Move pawn</button>
      <button class="${mode === 'wall' ? 'on' : ''}" data-mode="wall" ${mine.walls_left ? '' : 'disabled'}>Place wall (${mine.walls_left})</button></div>`;
    if (mode === 'move') return `${tabs}<p class="dim center">Tap a marked square to move there.</p>`;
    if (!preview) return `${tabs}<p class="dim center">Tap a dot where the middle of your wall should go.</p>`;
    const fits = Rules.wallFits(S.hwalls, S.vwalls, preview.k, preview.o);
    const legal = fits && Rules.wallLegal(S.hwalls, S.vwalls, preview.k, preview.o, pawns());
    return `${tabs}
      ${legal ? '' : `<p class="warn center">${fits ? 'That would seal a player off completely.' : 'That overlaps another wall.'}</p>`}
      <div class="row"><button class="btn ghost" data-act="rotate">Rotate</button>
      <button class="btn primary" data-act="place" ${legal ? '' : 'disabled'}>Place wall</button></div>`;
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
    app.innerHTML = skeleton; app.className = 'screen-' + name;
    window.scrollTo(0, 0);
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
    const r = S.room; const host = isHost();
    if (r.phase === 'lobby') {
      const n = S.players.filter((p) => p.connected).length;
      screen('lobby', '<div id="r-top"></div><section class="lobby"><div id="r-lobby"></div></section>');
      patch('r-top', topbar());
      patch('r-lobby', `
        ${window.GNBox()}
        <p class="eyebrow">Lobby open</p>
        <h1>${host ? 'Get everyone in' : "You're in"}</h1>
        <p class="dim">Everyone else opens this page, types a name and taps <b>Join lobby</b>. 2 to 4 players, and the host can add bots.</p>
        <button class="link" data-act="share">Share the link</button>
        ${playersHtml()}
        ${host && S.players.length < 4 ? `<h3>Add a computer player</h3>
          <div class="seg three">${['easy', 'medium', 'hard'].map((l) => `<button data-bot="${l}">+ ${l[0].toUpperCase() + l.slice(1)} bot</button>`).join('')}</div>` : ''}
        ${host ? `<h3>Time limit per turn</h3>
          <div class="seg">${[0, 30, 60, 120].map((v) => `<button data-timer="${v}" class="${r.turn_timer === v ? 'on' : ''}">${v ? v + 's' : 'None'}</button>`).join('')}</div>
          <button class="btn primary" data-act="start" ${n < 2 ? 'disabled' : ''}>${n < 2 ? 'Need 1 more player' : `Start ${Math.min(n, 4)}-player game`}</button>`
        : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start…</p>`}`);
      return;
    }
    screen('game', '<div id="r-top"></div><section class="game"><div id="r-status"></div><div id="r-players"></div><div id="r-board"></div><div id="r-controls"></div><div id="r-quit"></div></section>');
    patch('r-top', topbar());
    patch('r-status', statusHtml());
    patch('r-players', playersHtml());
    patch('r-board', boardSvg());
    patch('r-controls', controlsHtml());
    patch('r-quit', canQuit() ? '<button class="link" data-act="quit">Give up</button>' : '');
    driveBots();
  }

  // ------------------------------------------------------------------ bots
  // When it is a bot's turn, one phone works out its move and sends it in. The host's phone does it
  // after a short "thinking" pause; if the host is away, anyone else's phone steps in a few seconds later.
  let botTimer = 0; let botKey = '';
  function driveBots() {
    const r = S && S.room; const bot = r && r.phase === 'play' ? player(r.turn_id) : null;
    const key = bot && bot.is_bot ? `${r.id}:${r.turn_id}:${S.event_seq}` : '';
    if (key === botKey) return;
    botKey = key; clearTimeout(botTimer);
    if (!key) return;
    botTimer = setTimeout(async () => {
      if (!S || S.room.phase !== 'play' || S.room.turn_id !== bot.id) return;
      const game = { h: S.hwalls, v: S.vwalls,
        pawns: pawns().map((p) => ({ id: p.id, r: p.r, c: p.c, goal: p.goal, walls: p.walls_left, order: p.turn_order })) };
      const a = window.WalledBot.choose(game, bot.id, bot.bot_level || 'medium');
      if (!a) return;                                   // boxed in with no walls: the server skips the turn
      try {
        accept(await rpc('walls_bot_act', { p_code: code, p_token: token, p_bot: bot.id, p_kind: a.kind, p_r: a.r, p_c: a.c, p_o: a.o || null }));
      } catch { botKey = ''; refresh(); }               // someone else's phone got there first, or the board changed
    }, isHost() ? 700 + Math.random() * 600 : 7000 + Math.random() * 2000);
  }

  setInterval(() => {
    if (!S || !S.room.turn_ends_at) return;
    const left = S.room.turn_ends_at - serverNow();
    const el = $('#turn-clock'); if (el) el.textContent = Math.max(0, Math.ceil(left / 1000)) + 's';
    if (left <= 0) refresh();
  }, 250);

  // ------------------------------------------------------------------ taps
  app.addEventListener('click', async (ev) => {
    const t = ev.target;
    if (t.dataset && t.dataset.move !== undefined && myTurn()) {
      const id = Number(t.dataset.move);
      act('walls_move', { p_r: Math.floor(id / 9), p_c: id % 9 }); return;
    }
    if (t.dataset && t.dataset.corner !== undefined && myTurn()) {
      const k = Number(t.dataset.corner); sfx.tap();
      if (preview && preview.k === k) preview = { k, o: preview.o === 'h' ? 'v' : 'h' };   // tap again to turn it
      else {
        // Start lying flat on this player's screen; if that doesn't fit, try upright.
        const flat = flips() ? 'v' : 'h'; const up = flat === 'h' ? 'v' : 'h';
        const keep = preview ? preview.o : flat;
        const first = Rules.wallLegal(S.hwalls, S.vwalls, k, keep, pawns()) ? keep
          : Rules.wallLegal(S.hwalls, S.vwalls, k, keep === flat ? up : flat, pawns()) ? (keep === flat ? up : flat) : keep;
        preview = { k, o: first };
      }
      render(); return;
    }
    const b = t.closest('button'); if (!b || b.disabled) return;
    const d = b.dataset;
    if (d.mode) { sfx.tap(); mode = d.mode; preview = null; render(); return; }
    if (d.bot) { sfx.tap(); act('walls_add_bot', { p_level: d.bot }, b); return; }
    if (d.unbot) { sfx.tap(); act('walls_remove_bot', { p_bot: d.unbot }, b); return; }
    if (d.timer !== undefined) { sfx.tap(); act('walls_set_timer', { p_seconds: Number(d.timer) }); return; }
    switch (d.act) {
      case 'rotate': sfx.tap(); if (preview) preview = { k: preview.k, o: preview.o === 'h' ? 'v' : 'h' }; render(); break;
      case 'place': {
        if (!preview) break;
        const p = preview;
        const ok = await act('walls_place_wall', { p_r: Math.floor(p.k / 8), p_c: p.k % 8, p_o: p.o }, b);
        if (ok) { preview = null; mode = 'move'; render(); }
        break;
      }
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'start': sfx.tap(); act('walls_start_game', {}, b); break;
      case 'again': sfx.tap(); act('walls_play_again', {}, b); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'Walled In', text: 'Join my Walled In lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'quit':
        if (d.sure) act('walls_give_up', {}, b);
        else { sfx.tap(); d.sure = '1'; b.textContent = 'Tap again to give up'; setTimeout(() => { if (b.isConnected) { delete d.sure; b.textContent = 'Give up'; } }, 3000); }
        break;
      case 'leave':
        if (d.sure) { rpc('walls_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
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
