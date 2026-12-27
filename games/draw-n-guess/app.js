/* Draw N Guess: game client.
   One person draws and it shows up live on everyone else's phone while they type guesses. In teams, one person on each side
   draws the same word at the same time. Each phone times its own player, and the word stays on the server
   (supabase/draw-n-guess/install.sql) for anyone still guessing.
   A drawing is a list of strokes: { c: color number, w: pen width, p: [x, y, x, y, ...] } on a 1000 x 750 board. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `draw${params.get('p')}_` : 'draw_';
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
    send: () => tone(640, 0, 0.05, 'triangle', 0.06),
    other: () => tone(430, 0, 0.05, 'triangle', 0.05),
    got: () => { tone(988, 0, 0.09, 'triangle', 0.09); tone(1319, 0.08, 0.16, 'triangle', 0.09); },
    close: () => tone(330, 0, 0.14, 'triangle', 0.09, 420),
    go: () => { tone(880, 0, 0.09, 'square', 0.06); tone(1320, 0.09, 0.14, 'square', 0.06); },
    beep: () => tone(440, 0, 0.09, 'square', 0.04),
    tick: () => tone(1100, 0, 0.05, 'square', 0.05),
    mine: () => { tone(784, 0, 0.1); tone(1047, 0.09, 0.1); tone(1319, 0.18, 0.28); },
    done: () => { tone(523, 0, 0.12); tone(392, 0.12, 0.25); },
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
  let openLobby = null; let judge = null;

  const player = (id) => (S && S.players.find((p) => p.id === id)) || { nickname: 'Someone', slot: 0, score: 0 };
  const me = () => player(S.me);
  const isHost = () => S && S.room.host_id === S.me;
  const serverNow = () => Date.now() + offset;
  const inGame = () => S.players.filter((p) => p.in_game);
  const teams = () => S.room.mode === 'teams';
  const TEAM = ['Red', 'Blue'];
  const drawerOf = (side) => (side ? S.room.drawer2_id : S.room.drawer_id);
  const mySide = () => (teams() ? me().team : 0);
  const drawing = () => !!S && (S.room.drawer_id === S.me || S.room.drawer2_id === S.me);
  const face = (p, cls = '') => `<span class="face ${cls}" data-n="${esc(p.nickname)}" style="--c:${COLORS[p.slot % 12]}">${esc((p.nickname || '?').trim().charAt(0).toUpperCase())}</span>`;
  const nth = (n) => n + (n % 100 > 10 && n % 100 < 14 ? 'th' : ['th', 'st', 'nd', 'rd'][n % 10] || 'th');
  const secs = (ms) => (ms / 1000).toFixed(3);
  const LEVEL = ['', 'Easy', 'Medium', 'Hard']; const TIMES = ['', '', '1.5× points', '2× points'];
  // What part of a drawing we're in: 'pre' (about to start), 'pen' (I'm drawing), 'ask' (guessing), 'got' (I got it, or I'm only watching)
  const part = () => (serverNow() < S.room.starts_at ? 'pre' : drawing() ? 'pen' : me().in_game && S.room.word === null ? 'ask' : 'got');

  function accept(state) {
    if (S && state.room.id === S.room.id && state.room.version < S.room.version) return;
    const prev = S;
    S = state; offset = state.now - Date.now();
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    if (window.GNSay) window.GNSay('draw', state, token);
    if (window.GNAway) window.GNAway('draw', state, (id) => rpc('gnaway_skip', { p_game: 'draw', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    react(prev, state);
    render();
    pullArt();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('draw_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('draw-' + roomId, { config: { broadcast: { self: false } } })
      .on('postgres_changes', { event: '*', schema: 'public', table: 'draw_pings', filter: `room_id=eq.${roomId}` }, refresh)
      .on('broadcast', { event: 'ink' }, (m) => onInk(m.payload))
      .subscribe();
    channel.roomId = roomId;
  }

  function leaveLocal() {
    if (channel && sb) { sb.removeChannel(channel); channel = null; }
    S = null; code = null; store.set('code', null); regions = {}; lastScreen = ''; ink.turn = 0; live.turn = 0; render();
  }

  let beatNo = 0;
  setInterval(() => {
    beatNo++;
    if ((S && ['pick', 'draw', 'reveal'].includes(S.room.phase)) || beatNo % 3 === 0) refresh();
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
    const a = prev && prev.room; const b = next.room;
    if (!a || a.id !== b.id) return;
    if (a.turn_no !== b.turn_no) judge = null;
    if (b.phase === 'draw' && a.phase === 'draw' && a.turn_no === b.turn_no) {
      const got = (st) => st.players.filter((p) => p.got).length; const n = (st) => (st.room.guesses[0] || { n: 0 }).n;
      if (got(next) > got(prev)) { if (!(a.word === null && b.word !== null)) sfx.got(); } else if (n(next) > n(prev) && next.room.guesses[0].who !== next.me) sfx.other();
    }
    if (b.phase === 'pick' && a.phase !== 'pick' && b.drawer_id === next.me) { sfx.go(); buzz(60); }
    if (b.phase === 'reveal' && a.phase === 'draw') { const r = b.result; (next.room.mode === 'teams' ? r.team === (next.players.find((p) => p.id === next.me) || {}).team : r.rows.some((x) => x.ms !== null)) ? sfx.mine() : sfx.done(); }
    if (b.phase === 'over' && a.phase !== 'over') sfx.win();
  }

  // ------------------------------------------------------------------ the drawing
  const PAL = ['#1f1f24', '#d92d20', '#f0801a', '#f7c325', '#2f9e4a', '#2b7de0', '#8443c4', '#f075ae', '#84512a', '#fffdf6'];
  const PENS = [7, 15, 36]; const W = 1000; const H = 750;
  const ink = { turn: 0, strokes: [], cur: null, undo: [] };                // what I'm drawing
  const live = { turn: 0, art: {}, heardAt: 0, asked: 0, final: 0 };        // what this phone is showing of someone else's drawing, by side
  let pen = { c: 0, w: 1 };
  const okStroke = (s) => s && Array.isArray(s.p) && s.p.length >= 2 && PAL[s.c];
  function paintStroke(g, k, st, from = 0) {
    if (!okStroke(st)) return; const p = st.p;
    g.strokeStyle = g.fillStyle = PAL[st.c]; g.lineWidth = Math.max(1, st.w * k); g.lineCap = 'round'; g.lineJoin = 'round';
    if (p.length < 4) { g.beginPath(); g.arc(p[0] * k, p[1] * k, Math.max(0.5, (st.w * k) / 2), 0, Math.PI * 2); g.fill(); return; }
    g.beginPath(); g.moveTo(p[from] * k, p[from + 1] * k);
    for (let i = from + 2; i + 1 < p.length; i += 2) g.lineTo(p[i] * k, p[i + 1] * k);
    g.stroke();
  }
  function paintBoard(cv, strokes) {
    if (!cv) return; const r = cv.getBoundingClientRect(); const px = Math.min(1600, Math.round(r.width * Math.min(2.5, window.devicePixelRatio || 1)));
    if (!px) return; if (cv.width !== px) { cv.width = px; cv.height = Math.round(px * H / W); }
    const g = cv.getContext('2d'); g.fillStyle = PAL[9]; g.fillRect(0, 0, cv.width, cv.height);
    for (const st of strokes) paintStroke(g, cv.width / W, st);
  }
  const strokesOf = (side) => (S && drawerOf(side) === S.me && ink.turn === S.room.turn_no ? [...ink.strokes, ...(ink.cur ? [ink.cur] : [])] : live.turn === (S && S.room.turn_no) ? (live.art[side] || []).filter(Boolean) : []);
  const paintAll = () => { if (S) document.querySelectorAll('canvas[data-side]').forEach((cv) => paintBoard(cv, strokesOf(+cv.dataset.side))); };

  let lastShare = 0; let saveTimer = 0; let saveNo = 0;
  const cast = (m) => { if (channel && sb) { try { channel.send({ type: 'broadcast', event: 'ink', payload: { t: S.room.turn_no, d: S.me, ...m } }); } catch { /* the saved copy still gets through */ } } };
  function shareStroke(force) {
    const st = ink.cur; if (!st) return; const now = Date.now(); if (!force && now - lastShare < 90) return;
    lastShare = now; cast({ i: ink.strokes.length, s: st });
  }
  function save(now) {                          // the whole picture so far, for phones that missed the direct feed
    clearTimeout(saveTimer); const turn = ink.turn;
    const go = () => { if (S && drawing() && turn === S.room.turn_no && turn === ink.turn) { saveNo++; rpc('draw_ink', { p_code: code, p_token: token, p_turn: turn, p_strokes: ink.cur ? [...ink.strokes, ink.cur] : ink.strokes }).catch(() => {}); } };
    if (now) go(); else saveTimer = setTimeout(go, 500);
  }
  function onInk(m) {
    if (!S || !m || S.room.phase !== 'draw' || m.t !== S.room.turn_no || m.d === S.me) return;
    const side = m.d === S.room.drawer_id ? 0 : m.d === S.room.drawer2_id ? 1 : -1; if (side < 0 || (teams() && side !== mySide())) return;      // no peeking at the other team
    if (live.turn !== m.t) { live.turn = m.t; live.art = {}; }
    const art = (live.art[side] = live.art[side] || []);
    if (Array.isArray(m.all)) live.art[side] = m.all.filter(okStroke);
    else if (typeof m.n === 'number') art.length = Math.max(0, Math.min(art.length, m.n));
    else if (typeof m.i === 'number' && m.i >= 0 && m.i < 900 && okStroke(m.s)) { if (m.i > art.length) live.heardAt = 0; art.length = Math.min(art.length, m.i + 1); art[m.i] = m.s; }
    if (live.heardAt || m.i === 0 || m.n === 0) live.heardAt = Date.now(); else { live.heardAt = 1; pullArt(); }
    paintAll();
  }
  async function pullArt() {                    // the saved copy: when nothing has come directly for a moment, and once more for the results
    if (!S || !['draw', 'reveal'].includes(S.room.phase) || document.hidden) return;
    const turn = S.room.turn_no; const end = S.room.phase === 'reveal';
    if (end ? live.final === turn : (drawing() || Date.now() - live.heardAt < 2500 || Date.now() - live.asked < 700)) return;
    live.asked = Date.now(); if (end) live.final = turn;
    try {
      const r = await rpc('draw_art', { p_code: code, p_token: token }); if (!S || S.room.turn_no !== r.turn || (!end && Date.now() - live.heardAt < 2500)) return;
      if (live.turn !== r.turn) { live.turn = r.turn; live.art = {}; }
      for (const k of Object.keys(r.art)) live.art[k] = r.art[k].filter(okStroke);
      paintAll(); if (end && live.twice !== turn) { live.twice = turn; setTimeout(() => { live.final = 0; pullArt(); }, 1500); }      // the very last line may still have been on its way
    } catch { if (end) live.final = 0; }
  }

  function initPad() {
    const cv = $('#pad'); if (!cv || cv.dataset.on) return; cv.dataset.on = '1';
    if (ink.turn !== S.room.turn_no) { ink.turn = S.room.turn_no; ink.strokes = []; ink.cur = null; ink.undo = []; pen = { c: 0, w: 1 }; paintTools(); }
    if (!ink.strokes.length) rpc('draw_art', { p_code: code, p_token: token }).then((r) => { const mine = r.art[drawerOf(1) === S.me ? 1 : 0]; if (r.turn === ink.turn && !ink.strokes.length && !ink.cur && mine) { ink.strokes = mine.filter(okStroke); paintAll(); paintTools(); } }).catch(() => {});      // came back mid-drawing
    paintAll();
    const where = (ev) => { const r = cv.getBoundingClientRect(); const c = (v, m) => Math.max(0, Math.min(m, Math.round(v))); return [c(((ev.clientX - r.left) / r.width) * W, W), c(((ev.clientY - r.top) / r.height) * H, H)]; };
    let finger = null;
    cv.addEventListener('pointerdown', (ev) => {
      if (finger !== null || !S || S.room.phase !== 'draw' || ink.strokes.length >= 800) return; ev.preventDefault(); finger = ev.pointerId; try { cv.setPointerCapture(ev.pointerId); } catch { /* fine */ }
      const [x, y] = where(ev); ink.cur = { c: pen.c, w: PENS[pen.w] * (pen.c === 9 ? 1.6 : 1), p: [x, y] }; paintStroke(cv.getContext('2d'), cv.width / W, ink.cur); shareStroke(true);
    });
    cv.addEventListener('pointermove', (ev) => {
      if (ev.pointerId !== finger || !ink.cur) return; ev.preventDefault(); const st = ink.cur; const from = st.p.length - 2;
      for (const e of ev.getCoalescedEvents ? ev.getCoalescedEvents().concat(ev) : [ev]) { const [x, y] = where(e); const n = st.p.length; const dx = x - st.p[n - 2]; const dy = y - st.p[n - 1]; if (dx * dx + dy * dy >= 16 && n < 1600) st.p.push(x, y); }
      if (st.p.length > from + 2) { paintStroke(cv.getContext('2d'), cv.width / W, st, from); shareStroke(false); if (!saveTimer || Date.now() - lastSave > 900) { lastSave = Date.now(); save(true); } }
    });
    const end = (ev) => { if (ev.pointerId !== finger) return; finger = null; if (!ink.cur) return; shareStroke(true); ink.undo.push(null); ink.strokes.push(ink.cur); ink.cur = null; save(); paintTools(); };
    cv.addEventListener('pointerup', end); cv.addEventListener('pointercancel', end);
  }
  let lastSave = 0;
  function undo() {
    if (ink.cur || !ink.undo.length) return; const was = ink.undo.pop();
    if (was) { ink.strokes = was; cast({ all: ink.strokes }); } else { ink.strokes.pop(); cast({ n: ink.strokes.length }); }      // undoing a Clear brings the picture back
    save(); paintAll(); paintTools();
  }
  function clear() { if (ink.cur || !ink.strokes.length) return; ink.undo.push(ink.strokes); ink.strokes = []; cast({ n: 0 }); save(); paintAll(); paintTools(); }
  function paintTools() {
    document.querySelectorAll('[data-col]').forEach((b) => b.classList.toggle('on', +b.dataset.col === pen.c)); document.querySelectorAll('[data-pen]').forEach((b) => b.classList.toggle('on', +b.dataset.pen === pen.w));
    const u = $('[data-act="undo"]'); if (u) u.disabled = !ink.undo.length; const c = $('[data-act="clear"]'); if (c) c.disabled = !ink.strokes.length;
  }

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      ${window.GNBox()}
      <div class="gn-sign">
      <p class="tagline">You don't have to draw well.<br>You just have to draw fast.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      </div>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>One person gets a word and <b>draws it</b>. It shows up on everyone else's phone as they draw.</li>
          <li>Everyone else <b>types guesses</b>, as many as you want. Spelling doesn't have to be perfect.</li>
          <li><b>Free for all:</b> the sooner you get it, the more points. The person drawing scores for everyone who gets it. Harder words are worth more.</li>
          <li><b>Teams:</b> one person on each team draws the <b>same word at the same time</b>. The first team to type it wins the round.</li>
          <li>No writing words, letters or numbers in your drawing.</li>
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
    try { openLobby = await rpc('draw_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('draw_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('draw_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }


  // ------------------------------------------------------------------ pieces of the screen
  function title() {
    const r = S.room;
    if (r.phase === 'lobby') return 'Lobby'; if (r.phase === 'over') return 'Game over';
    return teams() ? `<b class="t0">Red ${r.wins[0]}</b> <i>–</i> <b class="t1">${r.wins[1]} Blue</b>` : `Drawing ${r.turn_no} of ${Math.max(r.turn_no, r.turns)}`;
  }
  const topbar = () => `<header class="topbar">
    <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
    <div class="title">${title()}</div>
    <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
  </header>`;
  const seg = (name, cur, opts) => `<div class="seg" role="group">${opts.map(([v, label]) => `<button class="${String(cur) === String(v) ? 'on' : ''}" data-opt="${name}" data-val="${v}" aria-pressed="${String(cur) === String(v)}">${label}</button>`).join('')}</div>`;
  const you = (p) => (p.id === S.me ? ' <em>(you)</em>' : '');
  const roster = (list, mark = {}) => `<ul class="roster">${list.map((p) => `<li class="row ${mark.cls ? mark.cls(p) : ''}">${face(p)}<span class="who">${esc(p.nickname)}${you(p)}</span>${mark.tag ? mark.tag(p) : ''}${p.connected ? '' : '<span class="tag">away</span>'}</li>`).join('')}</ul>`;
  const paper = (side, cls = '') => `<div class="paper ${cls} ${teams() ? 's' + side : ''}"><canvas data-side="${side}" width="${W}" height="${H}" aria-label="The drawing"></canvas></div>`;

  function lobbyHtml() {
    const r = S.room; const host = isHost(); const list = S.players; const n = list.length; const tm = r.mode === 'teams'; const by = (t) => list.filter((p) => p.team === t);
    const ok = tm ? by(0).length > 1 && by(1).length > 1 : n > 1; const hostTag = (p) => (p.id === r.host_id ? '<span class="tag host">Host</span>' : '');
    return `${window.GNBox()}<p class="eyebrow">Lobby open</p>
      <h1>${host ? 'Get everyone in' : "You're in"}</h1>
      <p class="dim">Everyone else opens this page and taps <b>Join lobby</b>. 2 to 12 players, or 4 and up for teams.</p>
      <button class="link" data-act="share">Share the link</button>
      ${tm ? `<div class="sides">${[0, 1].map((t) => `<div class="side s${t}"><h3>${TEAM[t]} <span>${by(t).length}</span></h3>${roster(by(t), { tag: hostTag })}${me().team !== t ? '<button class="swap" data-act="swap">Join this team</button>' : ''}</div>`).join('')}</div>
          ${host ? '<button class="link" data-act="shuffle">Shuffle the teams</button>' : ''}`
        : `<h3>Players <span>${n}</span></h3>${roster(list, { tag: hostTag })}`}
      ${host ? `
        <div class="opt"><span>How to play</span>${seg('mode', r.mode, [['ffa', 'Free for all'], ['teams', 'Teams']])}</div>
        ${tm ? `<div class="opt"><span>First team to</span>${seg('target', r.target, [[3, '3'], [5, '5'], [7, '7']])}</div>` : `<div class="opt"><span>Times each person draws</span>${seg('rounds', r.rounds, [[1, '1'], [2, '2'], [3, '3'], [4, '4']])}</div>`}
        <div class="opt"><span>Seconds to draw</span>${seg('secs', r.secs, [[60, '60'], [80, '80'], [120, '120']])}</div>
        <button class="btn primary" data-act="start" ${ok ? '' : 'disabled'}>${ok ? 'Start' : tm ? 'Each team needs 2 players' : 'Need 1 more player'}</button>`
      : `<p class="dim center"><b>${tm ? 'Teams' : 'Free for all'}</b> · ${tm ? `first to <b>${r.target}</b>` : `everyone draws <b>${r.rounds === 1 ? 'once' : r.rounds === 2 ? 'twice' : r.rounds + ' times'}</b>`} · <b>${r.secs}</b> seconds</p>
         <p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start…</p>`}`;
  }

  function pickHtml() {
    const r = S.room;
    if (r.options) return `<div class="pick"><p class="eyebrow">Your turn to draw</p><h1>Pick a word</h1>
      ${r.options.map((o) => `<button class="word l${o.level}" data-word="${o.id}"><b>${esc(o.w)}</b><small>${LEVEL[o.level]}${TIMES[o.level] ? ' · ' + TIMES[o.level] : ''}</small></button>`).join('')}
      <p class="dim center"><span id="left"></span> seconds, or you get the easy one.</p></div>`;
    const d = player(r.drawer_id);
    return `<div class="stage">${face(d, 'big')}<h1>${esc(d.nickname)} is picking a word…</h1><p class="dim">Get your thumbs ready.</p></div>`;
  }
  function preHtml() {
    const r = S.room; const d = player(drawerOf(mySide()));
    if (drawing()) return `<div class="stage"><p class="eyebrow">You're drawing</p><div class="wordcard">${esc(r.word)}</div><div class="big-num" id="count"></div><p class="dim">No words, letters or numbers.</p></div>`;
    return `<div class="stage">${face(d, 'big')}<h1>${esc(d.nickname)} is drawing${teams() ? ` for ${TEAM[mySide()]}` : ''}</h1><div class="big-num" id="count"></div></div>`;
  }
  // The word as blanks, one group per word
  const maskHtml = (m) => (m || '').split(' ').map((w) => `<span>${[...w].map((c) => `<i class="${c === '_' ? '' : 'on'}">${c === '_' ? '' : esc(c)}</i>`).join('')}</span>`).join('');
  function chips() {
    return S.room.guesses.slice(0, 12).map((g) => { const p = player(g.who); const mine = g.who === S.me;
      return `<span class="g ${g.ok ? 'yes' : ''} ${mine ? 'me' : ''}">${face(p)}<b>${g.ok ? `${mine ? 'You' : esc(p.nickname)} got it!` : esc(g.t)}</b></span>`; }).join('');
  }
  function underHtml(sub) {
    const r = S.room;
    if (sub === 'ask') return `<div class="mask" aria-label="The word has ${(r.mask || '').replace(/[^_a-z0-9]/gi, '').length} letters">${maskHtml(r.mask)}</div>`;
    if (!me().in_game) return '<div class="mask know"><em>You can guess starting with the next drawing</em></div>';
    if (sub === 'got') return `<div class="mask know">${me().got ? `<em>You got it${me().ms !== null ? ` in ${secs(me().ms)} seconds` : ''}!</em>` : ''}<strong>${esc(r.word || '')}</strong></div>`;
    return '';
  }

  function revealHtml() {
    const r = S.room; const res = r.result; const host = isHost();
    const go = host ? `<button class="btn primary" data-act="next" ${Date.now() < holdUntil ? 'disabled' : ''}>${teams() ? (Math.max(...r.wins) >= r.target ? 'See who won' : 'Next word') : r.turn_no >= r.turns ? 'See who won' : 'Next drawing'}</button>` : '<p class="dim center">Next one in a moment…</p>';
    if (teams()) {
      const w = res.team; const by = res.by ? player(res.by) : null;
      return `<div class="verdict ${w === null ? 'none' : 's' + w}"><p class="eyebrow">${w === null ? "Time's up. No point" : `${TEAM[w]} gets the point`}</p><h1>${esc(res.word)}</h1>${by ? `<p><b class="who solo">${esc(by.nickname)}</b> got it in <b>${secs(res.ms)}</b> seconds</p>` : '<p>Nobody got it.</p>'}</div>
        <div class="two">${[0, 1].map((s) => `<div>${paper(s)}<p class="by">${face(player(drawerOf(s)))}<span class="who">${esc(player(drawerOf(s)).nickname)}</span></p></div>`).join('')}</div>
        <p class="eyebrow center">First to ${r.target}</p>
        <div class="tally2">${[0, 1].map((t) => `<div class="s${t} ${w === t ? 'up' : ''}"><small>${TEAM[t]}</small><b>${r.wins[t]}</b></div>`).join('')}</div>${go}`;
    }
    const d = player(r.drawer_id); let place = 0;
    return `<div class="was">${paper(0)}<div><p class="eyebrow">It was</p><h1>${esc(res.word)}</h1><p class="dim">drawn by ${esc(d.nickname)}${TIMES[res.level] ? `<br><b>${TIMES[res.level]}</b>` : ''}</p></div></div>
      <ul class="list ${res.rows.length > 6 ? 'tight' : ''}">${res.rows.map((x) => { const p = player(x.id); const got = x.ms !== null; if (got) place++; const n = res.rows.filter((y) => y.ms !== null).length;
        return `<li class="r ${got && place === 1 ? 'win' : ''} ${x.gain ? '' : 'z'}">${face(p)}<span class="who">${esc(p.nickname)}${you(p)}</span><small>${x.drew ? (n ? `Drew it · ${n === 1 ? '1 person' : n + ' people'} got it` : 'Drew it · nobody got it') : got ? `${nth(place)} · ${secs(x.ms)} seconds` : "Didn't get it"}</small><b>${x.gain ? '+' + x.gain : 0}</b><u>${p.score}</u></li>`; }).join('')}</ul>${go}`;
  }

  function overHtml() {
    const r = S.room; const list = [...inGame()].sort((a, b) => b.score - a.score); const best = list.length ? list[0].score : 0; const won = list.filter((p) => p.score === best && best > 0);
    const again2 = isHost() ? '<button class="btn primary" data-act="again">Play again</button>' : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start another game…</p>`;
    if (teams()) {
      const w = r.wins[0] === r.wins[1] ? null : r.wins[0] > r.wins[1] ? 0 : 1;
      return `<div class="boom ${w === null ? '' : 's' + w}"><p class="crown">👑</p><p class="eyebrow">${r.wins[0]} to ${r.wins[1]}</p><h1>${w === null ? "It's a tie!" : `${TEAM[w]} wins!`}</h1></div>
        <div class="sides">${[0, 1].map((t) => `<div class="side s${t}"><h3>${TEAM[t]} <span>${r.wins[t]}</span></h3>${roster(inGame().filter((p) => p.team === t))}</div>`).join('')}</div>${again2}`;
    }
    const names = won.map((p) => (p.id === S.me ? 'You' : esc(p.nickname)));
    return `<div class="boom"><p class="crown">👑</p><p class="eyebrow">${best} points</p><h1>${!won.length ? 'Nobody scored!' : won.length === 1 ? `${names[0]} win${won[0].id === S.me ? '' : 's'}!` : `${names.slice(0, -1).join(', ')} and ${names[names.length - 1]} tie!`}</h1></div>
      ${roster(list, { cls: (p) => (won.includes(p) ? 'winner' : ''), tag: (p) => `<span class="count">${p.score}</span>` })}${again2}`;
  }

  // ------------------------------------------------------------------ render
  let regions = {}; let lastScreen = ''; let holdUntil = 0;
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
  const BOARD = {
    pen: () => `<div class="wordcard slim" id="r-word"></div><div class="board"><div class="paper ${teams() ? 's' + mySide() : ''}"><canvas id="pad" data-side="${drawerOf(1) === S.me ? 1 : 0}" width="${W}" height="${H}" aria-label="Draw here"></canvas></div></div>
      <div class="cols">${PAL.map((c, i) => `<button type="button" data-col="${i}" style="--c:${c}" aria-label="${i === 9 ? 'Eraser' : 'Color ' + (i + 1)}"><i>${i === 9 ? '⌫' : ''}</i></button>`).join('')}</div>
      <div class="tools">${PENS.map((_, i) => `<button type="button" class="tool" data-pen="${i}" aria-label="${['Thin', 'Medium', 'Thick'][i]} pen"><i class="d${i}"></i></button>`).join('')}<button type="button" class="tool wide" data-act="undo">↩ Undo</button><button type="button" class="tool wide" data-act="clear">Clear</button></div>
      <div class="gs" id="r-gs"></div>`,
    ask: () => `<div class="board">${paper(mySide())}</div><div id="r-under"></div><div class="gs one" id="r-gs"></div>
      <form class="say" id="guess" autocomplete="off"><input id="g-in" maxlength="32" placeholder="Type your guess" aria-label="Your guess" enterkeyhint="send" autocomplete="off" autocorrect="off" autocapitalize="off" spellcheck="false"><button class="go" type="submit">Guess</button></form>`,
    got: () => `<div class="board">${paper(mySide())}</div><div id="r-under"></div><div class="gs" id="r-gs"></div>`,
  };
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
    const r = S.room; const ph = r.phase; const sub = ph === 'draw' ? part() : ''; const play = ['pen', 'ask', 'got'].includes(sub);
    document.body.dataset.part = sub;
    const fresh = screen(`game:${ph}:${r.turn_no}:${sub}`, `<div id="r-top"></div>${play ? '<div class="bar"><i id="bar"></i></div>' : ''}<section class="${play ? 'play ' + sub : ''}">${play ? BOARD[sub]() : '<div id="r-main"></div>'}</section>`);
    patch('r-top', topbar());
    if (fresh && ph === 'reveal') { holdUntil = Date.now() + 1000; setTimeout(render, 1050); }      // a tap meant for the Guess button does nothing here
    if (!play) { patch('r-main', { lobby: lobbyHtml, pick: pickHtml, draw: preHtml, reveal: revealHtml, over: overHtml }[ph]()); if (ph === 'reveal') paintAll(); return; }
    if (sub === 'pen') patch('r-word', esc(r.word)); else patch('r-under', underHtml(sub));
    patch('r-gs', chips() || (sub === 'pen' ? '<p class="rule">No words, letters or numbers.</p>' : ''));
    if (fresh) {
      if (shownTurn !== r.turn_no) { shownTurn = r.turn_no; shownAt = performance.now() - Math.max(0, serverNow() - r.starts_at > 1500 ? serverNow() - r.starts_at : 0); sfx.go(); }
      fit(); if (sub === 'pen') { initPad(); paintTools(); } else paintAll();
      if (sub === 'ask') { $('#guess').addEventListener('submit', (ev) => { ev.preventDefault(); guess(); }); try { $('#g-in').focus({ preventScroll: true }); } catch { /* the phone wants a tap first */ } }
    }
  }
  let shownAt = 0; let shownTurn = 0;            // when this phone put the drawing on screen

  async function guess() {
    const input = $('#g-in'); if (!input || !S || S.room.phase !== 'draw') return; const text = input.value.trim(); if (!text) return;
    const ms = Math.round(performance.now() - shownAt); const turn = S.room.turn_no; input.value = ''; sfx.send();
    const args = { p_guess: text, p_ms: ms, p_turn: turn };
    const r = await act('draw_guess', args) || await act('draw_guess', args);      // didn't get through: try once more
    if (!r) { const el = $('#g-in'); if (el && !el.value) el.value = text; return; }
    if (r.judge === 'right') { sfx.mine(); buzz([60, 40, 120]); if (document.activeElement) document.activeElement.blur(); }
    else if (r.judge === 'close') { sfx.close(); buzz(40); toast(`"${text}" is close!`); }
  }

  // The part of the phone you can really see: with the keyboard up, everything squeezes in above it.
  function fit() {
    const v = window.visualViewport; const h = Math.min(v ? v.height : Infinity, window.innerHeight || Infinity); if (!Number.isFinite(h)) return;
    document.documentElement.style.setProperty('--fit', h + 'px'); document.documentElement.style.setProperty('--top', (v ? v.offsetTop : 0) + 'px');
    document.body.classList.toggle('low', h < 560); requestAnimationFrame(paintAll);
  }
  fit(); window.addEventListener('resize', fit); if (window.visualViewport) { window.visualViewport.addEventListener('resize', fit); window.visualViewport.addEventListener('scroll', fit); }

  // Clock work: the countdown and the time bar
  let lastCount = 0; let lastSec = 0;
  setInterval(() => {
    if (!S) return; const r = S.room; const now = serverNow();
    if (r.phase === 'pick') { const el = $('#left'); if (el) el.textContent = Math.max(0, Math.ceil((r.phase_ends_at - now) / 1000)); return; }
    if (r.phase !== 'draw') return;
    if (now < r.starts_at) { const n = Math.max(1, Math.ceil((r.starts_at - now) / 1000)); const el = $('#count'); if (el) el.textContent = n; if (n !== lastCount) { lastCount = n; sfx.beep(); } return; }
    lastCount = 0; if (document.body.dataset.part === 'pre') render();
    const left = Math.max(0, r.starts_at + r.secs * 1000 - now); const s = Math.ceil(left / 1000); const bar = $('#bar');
    if (bar) { bar.style.transform = `scaleX(${left / (r.secs * 1000)})`; bar.classList.toggle('low', s <= 10); }
    if (s !== lastSec) { lastSec = s; if (s <= 5 && s > 0 && part() !== 'got') sfx.tick(); if (!s) { if (part() === 'ask') guess(); refresh(); } }      // time's up: whatever they'd typed goes in as their last guess (the server waits a second and a half for it)
  }, 60);

  // ------------------------------------------------------------------ taps
  document.addEventListener('pointerdown', (ev) => {
    const c = ev.target.closest('[data-col]'); if (c) { ev.preventDefault(); pen.c = +c.dataset.col; paintTools(); return; }
    const w = ev.target.closest('[data-pen]'); if (w) { ev.preventDefault(); pen.w = +w.dataset.pen; paintTools(); return; }
    if (ev.target.closest('#guess .go')) ev.preventDefault();                       // tapping Guess doesn't drop the keyboard
  });
  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled) return;
    const d = b.dataset;
    if (d.opt) { sfx.tap(); act('draw_set_options', { ['p_' + d.opt]: d.opt === 'mode' ? d.val : Number(d.val) }); return; }
    if (d.word) { sfx.tap(); act('draw_pick', { p_word: Number(d.word) }, b); return; }
    switch (d.act) {
      case 'start': sfx.tap(); act('draw_start_game', {}, b); break;
      case 'swap': sfx.tap(); act('draw_set_team', {}, b); break;
      case 'shuffle': sfx.tap(); act('draw_set_team', { p_shuffle: true }, b); break;
      case 'undo': undo(); break;
      case 'clear': clear(); break;
      case 'next': sfx.tap(); act('draw_next', {}, b); break;
      case 'again': sfx.tap(); act('draw_play_again', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'Draw N Guess', text: 'Join my Draw N Guess lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (d.sure) { rpc('draw_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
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
