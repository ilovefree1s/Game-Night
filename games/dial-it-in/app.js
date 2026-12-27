/* Dial It In: game client.
   One player sees a hidden spot on a scale and gives a clue; everyone else drags the needle on their own phone.
   The spot stays on the server (supabase/dial-it-in/install.sql) until the dial opens. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `dial${params.get('p')}_` : 'dial_';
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
  function noise(dur, vol) {
    if (muted) return;
    vol *= window.GNAudio ? window.GNAudio.sfx() : 1; if (vol < 0.0002) return;
    try {
      const a = ctx(); const n = Math.floor(a.sampleRate * dur);
      const buf = a.createBuffer(1, n, a.sampleRate); const d = buf.getChannelData(0);
      for (let i = 0; i < n; i++) d[i] = (Math.random() * 2 - 1) * (1 - i / n) ** 2;
      const src = a.createBufferSource(); src.buffer = buf;
      const f = a.createBiquadFilter(); f.type = 'lowpass'; f.frequency.value = 900;
      const g = a.createGain(); g.gain.value = vol;
      src.connect(f).connect(g).connect(a.destination); src.start();
    } catch { /* audio is optional */ }
  }
  const sfx = {
    tap: () => tone(520, 0, 0.07),
    notch: () => tone(1500, 0, 0.02, 'square', 0.025),
    lock: () => { tone(330, 0, 0.06, 'square', 0.07); tone(200, 0.06, 0.1, 'square', 0.08); },
    other: () => tone(420, 0, 0.07, 'triangle', 0.06),
    turn: () => { tone(660, 0, 0.1); tone(990, 0.1, 0.2); },
    clue: () => { tone(500, 0, 0.09); tone(750, 0.08, 0.16); },
    tick: () => tone(1100, 0, 0.05, 'square', 0.05),
    rise: () => tone(200, 0, 1.0, 'triangle', 0.09, 760),
    open: () => { noise(0.25, 0.4); tone(880, 0, 0.3, 'triangle', 0.1); },
    bull: () => { [784, 1047, 1319, 1568].forEach((f, i) => tone(f, i * 0.09, 0.26)); },
    good: () => { tone(784, 0, 0.1); tone(1047, 0.09, 0.2); },
    miss: () => tone(220, 0, 0.45, 'triangle', 0.09, 110),
    win: () => { [523, 659, 784, 1047, 1319].forEach((f, i) => tone(f, i * 0.12, 0.4)); },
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
  let openLobby = null;
  let spot = 50; let moved = false;     // where my needle is, and whether I've touched it
  let sent = '';                       // the round and phase I've already sent something for

  const player = (id) => (S && S.players.find((p) => p.id === id)) || { nickname: 'Someone', slot: 0, score: 0 };
  const me = () => player(S.me);
  const isHost = () => S && S.room.host_id === S.me;
  const isGiver = () => S && S.room.giver_id === S.me;
  const serverNow = () => Date.now() + offset;
  const inGame = () => S.players.filter((p) => p.in_game);
  const dialers = () => inGame().filter((p) => p.id !== S.room.giver_id);
  const face = (p, cls = '') => `<span class="face ${cls}" style="--c:${COLORS[p.slot % 12]}">${esc((p.nickname || '?').trim().charAt(0).toUpperCase())}</span>`;
  const names = (list) => { const n = list.map((p) => `<b>${p.id === S.me ? 'you' : esc(p.nickname)}</b>`); return n.length < 2 ? n.join('') : `${n.slice(0, -1).join(', ')} and ${n[n.length - 1]}`; };
  const canDial = () => S.room.phase === 'dial' && me().in_game && !isGiver() && S.my_spot === null && sent !== `${S.room.round_no}:dial`;

  function accept(state) {
    if (S && state.room.id === S.room.id && state.room.version < S.room.version) return;
    const prev = S;
    S = state; offset = state.now - Date.now();
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    if (window.GNSay) window.GNSay('dial', state, token);
    if (window.GNAway) window.GNAway('dial', state, (id) => rpc('gnaway_skip', { p_game: 'dial', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    react(prev, state);
    render();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('dial_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('dial-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'dial_pings', filter: `room_id=eq.${roomId}` }, refresh)
      .subscribe();
    channel.roomId = roomId;
  }

  function leaveLocal() {
    if (channel && sb) { sb.removeChannel(channel); channel = null; }
    S = null; code = null; store.set('code', null); regions = {}; lastScreen = ''; sent = ''; render();
  }

  // Check in every second during a round, slower otherwise.
  let beatNo = 0;
  setInterval(() => {
    beatNo++;
    if ((S && ['clue', 'dial', 'reveal'].includes(S.room.phase)) || beatNo % 3 === 0) refresh();
  }, 900);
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
    if (!a || a.round_no !== b.round_no || a.phase !== b.phase) { if (!a || a.round_no !== b.round_no) { spot = 50; moved = false; } sent = ''; }
    if (!a) return;
    if (b.phase === 'clue' && (a.phase !== 'clue' || a.round_no !== b.round_no) && b.giver_id === next.me) { sfx.turn(); buzz([90, 60, 90]); }
    if (b.phase === 'dial' && a.phase === 'clue' && b.giver_id !== next.me) { sfx.clue(); buzz(60); }
    if (b.phase === 'dial' && a.phase === 'dial') {
      const n = (st) => st.players.filter((p) => p.locked && p.id !== st.me).length;
      if (n(next) > n(prev)) sfx.other();
    }
    if (b.phase === 'over' && a.phase !== 'over') sfx.win();
  }

  // ------------------------------------------------------------------ the dial
  // Drawn in a 368 by 212 box: the scale runs 0 (left) to 100 (right) over a half circle.
  const CX = 184; const CY = 188; const R = 164;
  const pt = (v, r) => { const a = Math.PI * (1 - v / 100); return [CX + r * Math.cos(a), CY - r * Math.sin(a)]; };
  const f1 = (n) => n.toFixed(1);
  function wedge(from, to, fill, op) {
    const a = Math.max(0, from); const b = Math.min(100, to); if (b <= a) return '';
    const [x1, y1] = pt(a, R - 8); const [x2, y2] = pt(b, R - 8); const [x3, y3] = pt(b, 54); const [x4, y4] = pt(a, 54);
    return `<path d="M${f1(x1)} ${f1(y1)}A${R - 8} ${R - 8} 0 0 1 ${f1(x2)} ${f1(y2)}L${f1(x3)} ${f1(y3)}A54 54 0 0 0 ${f1(x4)} ${f1(y4)}Z" fill="${fill}" opacity="${op}"/>`;
  }
  const ZONES = [[15, '#7c3cff', 0.62], [9, '#e36bff', 0.8], [3.5, '#fff36b', 1]];      // same widths the server scores with
  function zoneSvg(t) {
    const nums = [[0, 4], [-6.2, 3], [6.2, 3], [-12, 2], [12, 2]].filter(([d]) => t + d > 2 && t + d < 98).map(([d, n]) => {
      const [x, y] = pt(t + d, R - 25);
      return `<text x="${f1(x)}" y="${f1(y + 6)}" text-anchor="middle" class="zn ${n === 4 ? 'b' : ''}">${n}</text>`;
    }).join('');
    return `<g class="zone">${ZONES.map(([w, c, o]) => wedge(t - w, t + w, c, o)).join('')}${nums}</g>`;
  }
  // Everyone's needle with their face on it. Faces that would overlap step in toward the middle.
  function facesSvg(rows) {
    const rings = [136, 100, 64]; const last = [];
    return [...rows].sort((a, b) => a.spot - b.spot).map((x) => {
      const v = Number(x.spot); const p = player(x.id);
      let k = rings.findIndex((r, i) => { if (last[i] === undefined) return true; const [ax, ay] = pt(last[i], r); const [bx, by] = pt(v, r); return Math.hypot(ax - bx, ay - by) >= 33; });
      if (k < 0) k = rings.reduce((m, _, i) => (v - last[i] > v - last[m] ? i : m), 0);
      last[k] = v;
      const [ex, ey] = pt(v, R); const [fx, fy] = pt(v, rings[k]); const id = 'f' + p.slot; const pic = window.GNFaces && window.GNFaces.find(p.nickname);
      return `<path class="ln" d="M${CX} ${CY}L${f1(ex)} ${f1(ey)}"/><g>${pic && pic.src
        ? `<clipPath id="${id}"><circle cx="${f1(fx)}" cy="${f1(fy)}" r="15"/></clipPath><image href="${esc(pic.src)}" x="${f1(fx - 15)}" y="${f1(fy - 15)}" width="30" height="30" preserveAspectRatio="xMidYMid slice" clip-path="url(#${id})"/>`
        : `<circle cx="${f1(fx)}" cy="${f1(fy)}" r="15" fill="${COLORS[p.slot % 12]}"/><text x="${f1(fx)}" y="${f1(fy + 6)}" text-anchor="middle" class="zn">${esc((p.nickname || '?').charAt(0).toUpperCase())}</text>`}<circle cx="${f1(fx)}" cy="${f1(fy)}" r="15" fill="none" stroke="${x.id === S.me ? '#fff36b' : '#fff'}" stroke-width="2.5"/></g>`;
    }).join('');
  }
  const TICKS = Array.from({ length: 21 }, (_, i) => { const [a, b] = pt(i * 5, R - 8); const [c, d] = pt(i * 5, R - (i % 5 ? 16 : 25)); return `<path d="M${f1(a)} ${f1(b)}L${f1(c)} ${f1(d)}" stroke-width="${i % 5 ? 1.5 : 3}"/>`; }).join('');
  function dialHtml({ target = null, needle = null, drag = false, rows = null }) {
    return `<div class="dialbox"><svg class="dial ${drag ? 'drag' : ''}" viewBox="0 0 368 212" ${drag ? `data-dial="1" tabindex="0" role="slider" aria-label="Your needle" aria-valuemin="0" aria-valuemax="100" aria-valuenow="${Math.round(needle)}"` : 'aria-hidden="true"'}>
      <defs><linearGradient id="arc"><stop offset="0" stop-color="#35d6ff"/><stop offset="1" stop-color="#ff4f9a"/></linearGradient></defs>
      <path d="M${CX - R} ${CY}A${R} ${R} 0 0 1 ${CX + R} ${CY}Z" fill="rgba(8,6,12,.82)"/>
      ${target === null ? '' : zoneSvg(target)}
      <g class="tk" stroke="#fff" opacity="${target === null ? 0.55 : 0.28}">${TICKS}</g>
      <path class="arc" d="M${CX - R} ${CY}A${R} ${R} 0 0 1 ${CX + R} ${CY}" fill="none" stroke="url(#arc)" stroke-width="6" stroke-linecap="round"/>
      ${rows ? facesSvg(rows) : ''}
      ${needle === null ? '' : `<g class="needle" id="needle" transform="rotate(${f1((needle - 50) * 1.8)} ${CX} ${CY})"><path d="M${CX} ${CY}V${CY - R + 22}"/><circle cx="${CX}" cy="${CY - R + 22}" r="17"/></g>`}
      <circle cx="${CX}" cy="${CY}" r="19" fill="#120f18" stroke="#fff" stroke-width="3"/></svg>
      <div class="ends"><span>${esc(S.room.l)}</span><span>${esc(S.room.r)}</span></div></div>`;
  }
  function turnTo(v) {
    const was = Math.floor(spot / 5);
    spot = Math.max(0, Math.min(100, v)); moved = true;
    const n = $('#needle'); if (n) n.setAttribute('transform', `rotate(${f1((spot - 50) * 1.8)} ${CX} ${CY})`);
    const d = $('[data-dial]'); if (d) d.setAttribute('aria-valuenow', Math.round(spot));
    if (Math.floor(spot / 5) !== was) { sfx.notch(); buzz(6); }
  }

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  const SIGN = '<svg class="sign" viewBox="0 0 160 110" aria-hidden="true" fill="none" stroke-linecap="round" stroke-linejoin="round"><path d="M24 88A56 56 0 0 1 80 32" stroke="#35d6ff" stroke-width="5"/><path d="M80 32A56 56 0 0 1 136 88" stroke="#ff4f9a" stroke-width="5"/><path d="M80 88L107 52" stroke="#fff" stroke-width="5"/><circle cx="80" cy="88" r="8" stroke="#e36bff" stroke-width="5"/><path d="M42 88h4M53 61l3 3M80 46v4" stroke="#e36bff" stroke-width="4"/></svg>';
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      ${window.GNBox()}
      <div class="gn-sign">
      <p class="tagline">One clue. One needle.<br>How well do you know each other?</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      </div>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>One player gets a question, like <b>Name an accident</b>, and a dial that runs from <b>Paper cut</b> to <b>8-car pile-up</b>. Only they can see the glowing spot on it.</li>
          <li>They answer the question with something that belongs right at that spot. Halfway? Maybe "fell off a ladder". No numbers, and no words from the dial.</li>
          <li>Everyone else drags the needle to where they think the clue belongs, and locks it in.</li>
          <li>The dial opens. A bullseye is <b>4</b> points, then <b>3</b> or <b>2</b> for close, and nothing for a miss.</li>
          <li>The clue giver gets <b>1</b> point for each person who scored.</li>
          <li>Everyone gives the same number of clues. Most points wins.</li>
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
    try { openLobby = await rpc('dial_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('dial_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('dial_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }

  // ------------------------------------------------------------------ pieces of the screen
  const topbar = () => `<header class="topbar">
    <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
    <div class="title">${S.room.phase === 'lobby' ? 'Lobby' : S.room.phase === 'over' ? 'Game over' : `Round ${S.room.round_no} of ${S.room.rounds}`}</div>
    <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
  </header>`;
  const seg = (name, cur, opts) => `<div class="seg" role="group">${opts.map(([v, label]) => `<button class="${String(cur) === String(v) ? 'on' : ''}" data-opt="${name}" data-val="${v}" aria-pressed="${String(cur) === String(v)}">${label}</button>`).join('')}</div>`;
  const roster = (list, mark) => `<ul class="roster">${list.map((p) => `<li class="row ${mark.cls ? mark.cls(p) : ''}">${face(p)}<span class="who">${esc(p.nickname)}${p.id === S.me ? ' <em>(you)</em>' : ''}</span>${mark.tag ? mark.tag(p) : ''}${p.connected ? '' : '<span class="tag">away</span>'}</li>`).join('')}</ul>`;
  const bar = () => (S.room.phase_ends_at ? '<div class="bar"><i id="bar"></i></div>' : '');
  const giverTag = () => { const g = player(S.room.giver_id); return `<div class="by">${face(g)}<span class="who">${esc(g.nickname)}</span><em>${isGiver() ? '(your clue)' : 'gave the clue'}</em></div>`; };

  function lobbyHtml() {
    const r = S.room; const host = isHost(); const n = Math.min(S.players.filter((p) => p.connected).length, 12);
    const clues = `${r.turns} clue${r.turns === 1 ? '' : 's'} each`;
    return `${window.GNBox()}<p class="eyebrow">Lobby open</p>
      <h1>${host ? 'Get everyone in' : "You're in"}</h1>
      <p class="dim">Everyone else opens this page and taps <b>Join lobby</b>. 3 to 12 players.</p>
      <button class="link" data-act="share">Share the link</button>
      <h3>Players <span>${S.players.length}</span></h3>
      ${roster(S.players, { tag: (p) => (p.id === r.host_id ? '<span class="tag host">Host</span>' : '') })}
      ${host ? `
        <div class="opt"><span>Clues each · ${n * r.turns} round${n * r.turns === 1 ? '' : 's'}</span>${seg('turns', r.turns, [[1, '1'], [2, '2'], [3, '3']])}</div>
        <div class="opt"><span>Timer</span>${seg('timed', r.timed ? 1 : 0, [[1, 'On'], [0, 'No timer']])}</div>
        <button class="btn primary" data-act="start" ${n < 3 ? 'disabled' : ''}>${n < 3 ? `Need ${3 - n} more player${n === 2 ? '' : 's'}` : 'Start'}</button>`
      : `<p class="dim center"><b>${clues}</b> · <b>${r.timed ? 'timer on' : 'no timer'}</b></p>
         <p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start…</p>`}`;
  }

  // ------------------------------------------------------------------ giving the clue
  const ask = (cls = '') => (S.room.ask ? `<p class="ask ${cls}">${esc(S.room.ask)}</p>` : '');
  function clueHtml() {
    const r = S.room;
    if (isGiver()) {
      return `${bar()}<p class="eyebrow center">Your turn to give the clue</p>${ask()}
        ${dialHtml({ target: r.target })}
        <p class="dim center hint">Only you can see the glow. Answer with something that belongs right there. No numbers, and no words from the dial.</p>
        <form id="clue-form" autocomplete="off"><input id="clue-in" maxlength="40" placeholder="Your clue" aria-label="Your clue" autocapitalize="sentences" enterkeyhint="send"><button class="btn primary" type="submit">Send it</button></form>
        ${r.swapped ? '' : '<button class="link" data-act="swap">Give me a different one</button>'}`;
    }
    const g = player(r.giver_id);
    return `${bar()}<div class="stage">${face(g, 'big')}<h1 class="who">${esc(g.nickname)}</h1><p class="dim">is thinking of a clue${me().in_game ? '…' : ". You're in from the next round."}</p>
      ${ask('solo')}<div class="ends solo"><span>${esc(r.l)}</span><span>${esc(r.r)}</span></div></div>`;
  }

  // ------------------------------------------------------------------ dialing
  function dialScreen() {
    const live = canDial(); const g = S.room.target;
    const at = isGiver() ? null : live ? spot : S.my_spot !== null ? Number(S.my_spot) : me().in_game && moved ? spot : null;
    return `${bar()}${giverTag()}${ask('sm')}<div class="clue ${S.room.clue.length > 16 ? 'long' : ''}">${esc(S.room.clue)}</div>
      ${dialHtml(isGiver() ? { target: g } : { needle: at, drag: live })}
      ${live ? `<p class="dim center hint">Drag the needle to where ${esc(player(S.room.giver_id).nickname)} means.</p>` : ''}`;
  }
  function dialFoot() {
    const list = dialers(); const left = list.filter((p) => !p.locked && !p.skipped && !p.gone && !(p.id === S.me && sent));
    const lockRow = `<div class="locks ${list.length > 6 ? 'many' : ''}">${list.map((p) => `<div class="${p.locked || (p.id === S.me && sent) ? 'ok' : 'no'}">${face(p)}<span class="who">${esc(p.nickname)}</span></div>`).join('')}</div>`;
    if (canDial()) return `<p class="dim center">${list.length - left.length} of ${list.length} locked in</p><button class="btn primary" data-act="lock">Lock it in</button>`;
    return `<p class="eyebrow center">${isGiver() ? 'They’re dialing it in' : me().in_game ? 'You’re locked in' : "You're in from the next round"}</p>${lockRow}
      <p class="dim center">${left.length ? `Waiting on ${names(left)}` : 'Opening the dial…'}</p>`;
  }

  // ------------------------------------------------------------------ the reveal: needles, then the spot, then the points
  const step = () => { const t = serverNow() - S.room.revealed_at; return S.room.result.skipped || t > 2500 ? 2 : t > 1300 ? 1 : 0; };
  function revealHtml() {
    const r = S.room; const res = r.result; const k = step();
    if (res.skipped) return `<div class="stage">${face(player(r.giver_id), 'big')}<h1>No clue this time</h1><p class="dim">${isGiver() ? 'Time ran out on you.' : `${esc(player(r.giver_id).nickname)} didn't send one.`} Nobody scores.</p></div>`;
    const quiet = dialers().filter((p) => !res.rows.some((x) => x.id === p.id));
    const row = (p, pts, note, cls) => `<li class="r ${cls}">${face(p)}<span class="who">${esc(p.nickname)}${p.id === S.me ? ' <em>(you)</em>' : ''}</span><small>${note}</small><b>${pts ? '+' + pts : '0'}</b><i>${p.score}</i></li>`;
    return `${ask('sm')}<div class="clue sm">${esc(r.clue)}</div>${dialHtml({ target: k ? r.target : null, rows: res.rows })}
      <ul class="list ${k === 2 ? 'on' : ''}"><li class="hd"><small>This round</small><small>Total</small></li>
        ${res.rows.map((x) => row(player(x.id), x.pts, x.pts === 4 ? 'Bullseye' : '', x.pts === 4 ? 'top' : x.pts ? '' : 'z')).join('')}
        ${row(player(r.giver_id), res.giver, 'gave the clue', res.giver ? '' : 'z')}</ul>
      ${quiet.length && k === 2 ? `<p class="dim center">Didn't lock in: ${quiet.map((p) => esc(p.nickname)).join(', ')}</p>` : ''}`;
  }

  function overHtml() {
    const order = [...inGame()].sort((a, b) => b.score - a.score); const best = order.length ? order[0].score : 0; const won = order.filter((p) => p.score === best);
    const mine = won.some((p) => p.id === S.me);
    return `<div class="boom"><p class="crown">👑</p><p class="eyebrow">${best} points</p><h1>${won.length === 1 ? (mine ? 'You win!' : `${esc(won[0].nickname)} wins!`) : `${names(won).replace('<b>you</b>', '<b>You</b>')} tie!`}</h1></div>
      ${roster(order, { cls: (p) => (p.score === best ? 'winner' : ''), tag: (p) => `<span class="count">${p.score}</span>` })}
      ${isHost() ? '<button class="btn primary" data-act="again">Play again</button>' : `<p class="dim center">Waiting for <b>${esc(player(S.room.host_id).nickname)}</b> to start another game…</p>`}`;
  }

  // The host can move a stuck round along.
  function hostHtml() {
    const r = S.room;
    if (!isHost()) return r.phase === 'reveal' && !r.timed && step() === 2 ? `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to go on…</p>` : '';
    if (r.phase === 'reveal') return step() === 2 ? `<button class="btn primary" data-act="next">${r.round_no >= r.rounds ? 'See who won' : 'Next round'}</button>` : '';
    if (r.phase === 'clue' && !isGiver()) return `<button class="link" data-act="next" data-ask="Tap again to skip them">Skip ${esc(player(r.giver_id).nickname)}'s turn</button>`;
    if (r.phase === 'dial' && !canDial()) return '<button class="link" data-act="next" data-ask="Tap again to open it">Open the dial now</button>';
    return '';
  }

  // ------------------------------------------------------------------ fit to the part of the phone that really shows (and above the keyboard)
  function fit() {
    const v = window.visualViewport; const root = document.documentElement;
    const h = Math.min(...[root.clientHeight, window.innerHeight, v && Math.abs(v.scale - 1) < 0.01 ? v.height : 0].filter((x) => x > 200));
    if (!Number.isFinite(h)) return;
    root.style.setProperty('--fit', h + 'px'); root.style.setProperty('--top', (v ? v.offsetTop : 0) + 'px');
    document.body.classList.toggle('mid', h < 620); document.body.classList.toggle('short', h < 520);
  }
  fit(); window.addEventListener('resize', fit); document.addEventListener('visibilitychange', fit);
  if (window.visualViewport) { window.visualViewport.addEventListener('resize', fit); window.visualViewport.addEventListener('scroll', fit); }

  // ------------------------------------------------------------------ render
  let regions = {}; let lastScreen = '';
  function patch(id, html) {
    if (regions[id] === html) return;
    regions[id] = html;
    const el = document.getElementById(id); if (el) el.innerHTML = html;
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
    const ph = S.room.phase;
    screen(`game:${ph}:${S.room.round_no}`, '<div id="r-top"></div><section><div id="r-main"></div><div id="r-foot"></div><div id="r-host"></div></section>');
    patch('r-top', topbar());
    // while a finger is on the dial, leave it alone: only the parts around it change
    if (!(ph === 'dial' && canDial() && regions['r-main'])) patch('r-main', ({ lobby: lobbyHtml, clue: clueHtml, dial: dialScreen, reveal: revealHtml, over: overHtml }[ph])());
    patch('r-foot', ph === 'dial' ? dialFoot() : '');
    patch('r-host', ['clue', 'dial', 'reveal'].includes(ph) ? hostHtml() : '');
  }

  // Clock work: the time bar, last-second sends, and the steps of the reveal.
  let lastSec = 0; let lastStep = '';
  setInterval(() => {
    if (!S) return;
    const r = S.room;
    if ((r.phase === 'clue' || r.phase === 'dial') && r.phase_ends_at) {
      const ms = Math.max(0, r.phase_ends_at - serverNow()); const s = Math.ceil(ms / 1000); const el = $('#bar');
      if (el) { el.style.transform = `scaleX(${Math.min(1, ms / (r.phase === 'clue' ? 60000 : 45000))})`; el.classList.toggle('low', s <= 10); }
      if (s !== lastSec) { lastSec = s; if (s <= 5 && s > 0 && (canDial() || (r.phase === 'clue' && isGiver()))) sfx.tick(); if (!s) refresh(); }
      if (!ms) {                                          // out of time: send what's there
        if (canDial() && moved) lock();
        else if (r.phase === 'clue' && isGiver() && !sent && $('#clue-in') && $('#clue-in').value.trim()) sendClue();
      }
    } else if (r.phase === 'reveal') {
      const k = `${r.round_no}:${step()}`;
      if (k !== lastStep) {
        lastStep = k; render();
        if (r.result.skipped) sfx.miss();
        else if (step() === 0) sfx.rise(); else if (step() === 1) sfx.open();
        else { const x = r.result.rows.find((y) => y.id === S.me); const p = x ? x.pts : isGiver() ? r.result.giver : 0; (x && p === 4 ? sfx.bull : p ? sfx.good : sfx.miss)(); if (x && p === 4) buzz([80, 50, 160]); }
      }
    }
  }, 60);

  // ------------------------------------------------------------------ touch
  async function lock() {
    if (!canDial()) return;
    const round = S.room.round_no; const at = Math.round(spot * 10) / 10;
    moved = true; sent = `${round}:dial`; sfx.lock(); buzz(40); regions['r-main'] = ''; render();
    if (!await act('dial_lock', { p_spot: at, p_round: round }) && S && S.room.phase === 'dial' && S.room.round_no === round) { sent = ''; regions['r-main'] = ''; render(); }
  }
  async function sendClue() {
    const el = $('#clue-in'); const v = el ? el.value.trim() : '';
    if (!S || S.room.phase !== 'clue' || !isGiver() || sent) return;
    if (!v) { toast('Type a clue first.'); if (el) el.focus(); return; }
    const round = S.room.round_no; sent = `${round}:clue`; sfx.lock(); el.blur();
    const b = $('#clue-form button'); if (b) b.disabled = true;
    if (!await act('dial_clue', { p_clue: v, p_round: round })) { sent = ''; if (b && b.isConnected) b.disabled = false; }
  }
  let finger = null;
  function aim(ev) {
    const d = $('[data-dial]'); if (!d) return;
    const b = d.getBoundingClientRect(); const k = 368 / b.width; const x = (ev.clientX - b.left) * k - CX; const y = CY - (ev.clientY - b.top) * k;
    if (Math.hypot(x, y) < 22) return;                    // right on the middle, every direction is a guess
    turnTo(y <= 0 ? (x < 0 ? 0 : 100) : 100 * (1 - Math.atan2(y, x) / Math.PI));
  }
  document.addEventListener('pointerdown', (ev) => { if (ev.target.closest('[data-dial]') && canDial()) { ev.preventDefault(); finger = ev.pointerId; aim(ev); } });
  document.addEventListener('pointermove', (ev) => { if (finger === ev.pointerId && canDial()) aim(ev); });
  ['pointerup', 'pointercancel'].forEach((t) => document.addEventListener(t, (ev) => { if (finger === ev.pointerId) finger = null; }));
  document.addEventListener('keydown', (ev) => {
    if (!S || !canDial() || !['ArrowLeft', 'ArrowRight'].includes(ev.key)) return;
    ev.preventDefault(); turnTo(spot + (ev.key === 'ArrowLeft' ? -1 : 1));
  });
  app.addEventListener('submit', (ev) => { if (ev.target.id === 'clue-form') { ev.preventDefault(); sendClue(); } });

  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled) return;
    const d = b.dataset;
    if (d.opt) { sfx.tap(); act('dial_set_options', d.opt === 'turns' ? { p_turns: Number(d.val) } : { p_timed: d.val === '1' }); return; }
    switch (d.act) {
      case 'start': sfx.tap(); act('dial_start_game', {}, b); break;
      case 'lock': lock(); break;
      case 'swap': sfx.tap(); act('dial_swap', {}, b); break;
      case 'next':
        if (d.ask && !d.sure) { d.sure = '1'; const was = b.textContent; b.textContent = d.ask; setTimeout(() => { if (b.isConnected) { delete d.sure; b.textContent = was; } }, 2500); break; }
        sfx.tap(); act('dial_next', { p_round: S.room.round_no, p_phase: S.room.phase }, b); break;
      case 'again': sfx.tap(); act('dial_play_again', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'Dial It In', text: 'Join my Dial It In lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (d.sure) { rpc('dial_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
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
