/* Snap Answer: game client.
   Everyone sees the question at the same moment and this phone times its own player, so slow wifi can't cost
   anyone the point. The right answer stays on the server (supabase/snap-answer/install.sql) until the reveal. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `snap${params.get('p')}_` : 'snap_';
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
    key: () => tone(760, 0, 0.035, 'triangle', 0.05),
    slap: () => { noise(0.18, 0.9); tone(170, 0, 0.16, 'square', 0.16, 60); },
    other: () => noise(0.08, 0.28),
    go: () => { tone(880, 0, 0.09, 'square', 0.07); tone(1320, 0.09, 0.14, 'square', 0.07); },
    beep: () => tone(440, 0, 0.09, 'square', 0.04),
    tick: () => tone(1100, 0, 0.05, 'square', 0.05),
    flip: () => tone(300, 0, 0.09, 'triangle', 0.12, 520),
    wrong: () => tone(170, 0, 0.16, 'sawtooth', 0.06, 110),
    right: () => { tone(784, 0, 0.1); tone(1047, 0.09, 0.1); tone(1319, 0.18, 0.28); },
    nobody: () => tone(220, 0, 0.5, 'triangle', 0.09, 110),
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
  let buf = '';                       // what I've typed so far
  let shownAt = 0; let shownRound = 0; // when this phone put the question on screen
  let sent = false;                   // my slap is on its way

  const player = (id) => (S && S.players.find((p) => p.id === id)) || { nickname: 'Someone', slot: 0, score: 0 };
  const me = () => player(S.me);
  const isHost = () => S && S.room.host_id === S.me;
  const serverNow = () => Date.now() + offset;
  const inGame = () => S.players.filter((p) => p.in_game);
  const face = (p, cls = '') => `<span class="face ${cls}" style="--c:${COLORS[p.slot % 12]}">${esc((p.nickname || '?').trim().charAt(0).toUpperCase())}</span>`;
  const nth = (n) => n + (n % 100 > 10 && n % 100 < 14 ? 'th' : ['th', 'st', 'nd', 'rd'][n % 10] || 'th');
  const secs = (ms) => (ms / 1000).toFixed(3);
  const slapped = () => inGame().filter((p) => p.ms !== null && p.ms !== undefined && p.id !== S.room.about_id).sort((a, b) => a.ms - b.ms);
  // What part of a question we're in: 'pre' (3-2-1), 'ask' (typing), 'wait' (slapped or watching)
  function part() {
    if (serverNow() < S.room.starts_at) return 'pre';
    return me().in_game && S.my_answer === null && !sent ? 'ask' : 'wait';
  }

  function accept(state) {
    if (S && state.room.id === S.room.id && state.room.version < S.room.version) return;
    const prev = S;
    S = state; offset = state.now - Date.now();
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    if (window.GNAway) window.GNAway('snap', state, (id) => rpc('gnaway_skip', { p_game: 'snap', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    react(prev, state);
    render();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('snap_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('snap-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'snap_pings', filter: `room_id=eq.${roomId}` }, refresh)
      .subscribe();
    channel.roomId = roomId;
  }

  function leaveLocal() {
    if (channel && sb) { sb.removeChannel(channel); channel = null; }
    S = null; code = null; store.set('code', null); regions = {}; lastScreen = ''; buf = ''; sent = false; render();
  }

  // Check in every second during a question, slower otherwise.
  let beatNo = 0;
  setInterval(() => {
    beatNo++;
    if ((S && ['play', 'reveal'].includes(S.room.phase)) || beatNo % 3 === 0) refresh();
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
    if (!a || a.round_no !== b.round_no || b.phase !== 'play') { if (!a || a.round_no !== b.round_no) buf = ''; sent = false; }
    if (!a) return;
    if (b.phase === 'play' && a.phase === 'play' && a.round_no === b.round_no) {
      const n = (st) => st.players.filter((p) => p.ms !== null && p.id !== st.me).length;
      if (n(next) > n(prev)) sfx.other();
    }
    if (b.phase === 'over' && a.phase !== 'over') sfx.win();
  }

  // Personal questions are written both ways: [Does Craig|Do you] own a hat?
  const TF = /\s*T or F\?\s*$/;
  const isTF = () => S.room.kind === 'l' && TF.test(S.room.q || '');
  const say = (a) => (a && isTF() ? { T: 'True', F: 'False' }[a] || a : a);      // T -> True
  function questionText() {
    const r = S.room; const mine = r.about_id === S.me;
    return esc(r.q.replace(TF, '')).replace(/\[([^|\]]*)\|([^\]]*)\]/g, (_, them, you) => (mine ? you : them)).replace(/\{n\}/g, `<b>${esc(player(r.about_id).nickname)}</b>`)
      .replace(/^[a-z]/, (c) => c.toUpperCase());
  }
  const aboutTag = () => (S.room.about_id ? `<div class="about"><em>This one's about</em>${face(player(S.room.about_id))}<span class="who">${esc(player(S.room.about_id).nickname)}${S.room.about_id === S.me ? ' (you)' : ''}</span></div>` : '');

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  const HAND = (cls = '') => `<svg class="hand ${cls}" viewBox="0 0 64 64" aria-hidden="true" fill="none" stroke="currentColor" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><path d="M20 38V17a4 4 0 0 1 8 0v13M28 30V12a4 4 0 0 1 8 0v18M36 30V15a4 4 0 0 1 8 0v17M44 32v-9a4 4 0 0 1 8 0v17c0 11-7 18-17 18-8 0-12-3-16-9l-8-13a4 4 0 0 1 7-4l2 3"/><g class="zap"><path d="M10 14l-5-4M8 24H2M17 7l-3-5"/></g></svg>`;
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      ${window.GNBox()}
      <div class="gn-sign">
      <p class="tagline">Knowing it isn't enough.<br>Be first.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      </div>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>The same question pops up on every phone. The answer is a <b>number</b> or up to <b>4 letters</b>.</li>
          <li>Type it and hit <b>SLAP</b>. Once you slap, you can't change it. For <b>true or false</b>, just tap your answer.</li>
          <li>Answers flip over in the order they landed. The <b>fastest right answer</b> gets the point.</li>
          <li>If nobody gets a number exactly right, the <b>closest</b> one gets the point. Ties go to the faster slap.</li>
          <li>Some questions are <b>about one of you</b>. That player answers for real, and everyone else guesses what they'll say.</li>
          <li>First to the target score wins.</li>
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
    try { openLobby = await rpc('snap_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('snap_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('snap_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }

  // ------------------------------------------------------------------ pieces of the screen
  const topbar = () => `<header class="topbar">
    <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
    <div class="title">${S.room.phase === 'lobby' ? 'Lobby' : S.room.phase === 'over' ? 'Game over' : `First to ${S.room.target}`}</div>
    <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
  </header>`;
  const seg = (name, cur, opts) => `<div class="seg" role="group">${opts.map(([v, label]) => `<button class="${String(cur) === String(v) ? 'on' : ''}" data-opt="${name}" data-val="${v}" aria-pressed="${String(cur) === String(v)}">${label}</button>`).join('')}</div>`;
  const roster = (list, mark) => `<ul class="roster">${list.map((p) => `<li class="row ${mark.cls ? mark.cls(p) : ''}">${face(p)}<span class="who">${esc(p.nickname)}${p.id === S.me ? ' <em>(you)</em>' : ''}</span>${mark.tag ? mark.tag(p) : ''}${p.connected ? '' : '<span class="tag">away</span>'}</li>`).join('')}</ul>`;

  function lobbyHtml() {
    const r = S.room; const host = isHost(); const n = Math.min(S.players.filter((p) => p.connected).length, 12);
    return `${window.GNBox()}<p class="eyebrow">Lobby open</p>
      <h1>${host ? 'Get everyone in' : "You're in"}</h1>
      <p class="dim">Everyone else opens this page and taps <b>Join lobby</b>. 2 to 12 players.</p>
      <button class="link" data-act="share">Share the link</button>
      <h3>Players <span>${S.players.length}</span></h3>
      ${roster(S.players, { tag: (p) => (p.id === r.host_id ? '<span class="tag host">Host</span>' : '') })}
      ${host ? `
        <div class="opt"><span>Play to</span>${seg('target', r.target, [[5, '5'], [10, '10'], [15, '15']])}</div>
        <div class="opt"><span>Questions about each other${n < 3 ? ' · needs 3 players' : ''}</span>${seg('personal', r.personal ? 1 : 0, [[1, 'On'], [0, 'Off']])}</div>
        <button class="btn primary" data-act="start" ${n < 2 ? 'disabled' : ''}>${n < 2 ? 'Need 1 more player' : 'Start'}</button>`
      : `<p class="dim center">First to <b>${r.target}</b> · questions about each other <b>${r.personal ? 'on' : 'off'}</b></p>
         <p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start…</p>`}`;
  }

  // ------------------------------------------------------------------ the question
  // The height that is really on screen: the smallest of what the phone reports (they don't always agree).
  function fit() {
    const v = window.visualViewport;
    const h = Math.min(...[document.documentElement.clientHeight, window.innerHeight, v && v.scale === 1 ? v.height : 0].filter((x) => x > 200));
    if (!Number.isFinite(h)) return;
    document.documentElement.style.setProperty('--fit', h + 'px');
    document.documentElement.style.setProperty('--u', h / 100 + 'px');
  }
  fit(); window.addEventListener('resize', fit); document.addEventListener('visibilitychange', fit);
  if (window.visualViewport) window.visualViewport.addEventListener('resize', fit);
  // The countdown already has the keys in their final spot, so nothing jumps when the question lands.
  function preHtml() {
    if (me().in_game) {
      return `<div class="ask pre"><div class="bar"><i></i></div>${aboutTag()}
        <div class="ready"><p class="eyebrow">${S.room.kind === 'n' ? 'Numbers' : 'Letters'}</p><div class="big-num" id="count">3</div></div>
        ${keysHtml(true)}</div>`;
    }
    return `<div class="stage">${aboutTag()}<p class="eyebrow">${S.room.kind === 'n' ? 'Numbers' : 'Letters'}</p><div class="big-num" id="count">3</div><p class="dim">You're in from the next question.</p></div>`;
  }
  const slotsHtml = () => [0, 1, 2, 3].map((i) => `<div class="slot ${buf[i] ? 'f' : ''}">${esc(buf[i] || '')}</div>`).join('');
  function keysHtml(waiting) {
    // True or false looks like any letters question until it lands, then the keyboard swaps for the two buttons.
    if (isTF() && !waiting) return '<div class="keys tf"><button class="yes" data-tf="T">True</button><button class="nah" data-tf="F">False</button></div>';
    const key = (k, cls = '') => `<button class="k ${cls}" data-key="${k}" ${k === '<' ? 'aria-label="Delete"' : ''}>${k === '<' ? '⌫' : k}</button>`;
    const pad = S.room.kind === 'n'
      ? `<div class="pad">${['1', '2', '3', '4', '5', '6', '7', '8', '9'].map((k) => key(k)).join('')}<span></span>${key('0')}${key('<', 'del')}</div>`
      : `<div class="qw">${['QWERTYUIOP', 'ASDFGHJKL', 'ZXCVBNM<'].map((r) => `<div>${[...r].map((k) => key(k, k === '<' ? 'del' : '')).join('')}</div>`).join('')}</div>`;
    return `<div class="keys">${pad}<button class="slap" id="slap" data-slap="1" disabled>${S.room.about_id === S.me ? 'LOCK IT IN' : 'SLAP'}</button></div>`;
  }
  function askHtml() {
    return `<div class="ask"><div class="bar"><i id="bar"></i></div>${aboutTag()}
      <div class="q">${questionText()}</div>
      ${isTF() ? '' : `<div class="paddle" id="slots">${slotsHtml()}</div>`}
      ${keysHtml(false)}</div>`;
  }
  function waitHtml() {
    const list = inGame(); const order = slapped(); const n = list.length; const rank = (id) => order.findIndex((p) => p.id === id) + 1;
    const mine = rank(S.me); const about = S.room.about_id;
    const note = !me().in_game ? "You're in from the next question."
      : about === S.me ? `You said <b>${esc(S.my_answer || buf)}</b>. Now they guess.`
      : S.my_answer === null && !sent ? "Time's up!" : `You were ${mine ? `<b>${nth(mine)}</b> in` : 'in'} with <b>${esc(say(S.my_answer || buf))}</b>${me().ms ? `<br><b>${secs(me().ms)}</b> seconds` : ''}`;
    return `<div class="q sm">${questionText()}</div>
      <div class="ring ${n > 8 ? 'many' : ''}">${list.map((p, i) => {
        const a = (i / n) * 2 * Math.PI - Math.PI / 2; const k = rank(p.id); const inn = k || (p.id === about && p.ms !== null);
        return `<div class="pl ${inn ? 'in' : 'out'} ${p.id === about ? 'ab' : ''}" style="left:${50 + 38 * Math.cos(a)}%;top:${50 + 40 * Math.sin(a)}%">${k ? `<u>${k}</u>` : ''}${face(p)}<span class="who">${esc(p.nickname)}</span></div>`;
      }).join('')}<div class="hub"><span><b id="left"></b><br>seconds</span></div></div>
      <p class="note">${note}</p>`;
  }

  // ------------------------------------------------------------------ the reveal: answers flip in the order they landed
  const FLIP = 700;
  function revealStep() {
    const res = S.room.result; const t = Math.floor((serverNow() - S.room.revealed_at - 300) / FLIP);
    const hit = res.exact ? res.rows.findIndex((x) => x.id === res.winner_id) + 1 : res.rows.length;
    const shown = Math.max(0, Math.min(t, hit)); const done = t > hit || (res.exact && t >= hit) || !res.rows.length;
    return { shown: done ? res.rows.length : shown, done };
  }
  function scoreHtml(done) {
    const res = S.room.result; const s = (p) => p.score - (!done && p.id === res.winner_id ? 1 : 0);
    const list = [...inGame()].sort((a, b) => s(b) - s(a)); const top = list.length ? s(list[0]) : 0;
    return `<div class="score">${list.map((p) => `<div class="${s(p) === top && top > 0 ? 'l' : ''} ${p.id === S.me ? 'me' : ''}"><b>${s(p)}</b><span>${esc(p.nickname)}</span></div>`).join('')}</div>`;
  }
  function revealHtml() {
    const r = S.room; const res = r.result; const { shown, done } = revealStep(); const about = r.about_id;
    let rows = res.rows.map((x, i) => ({ ...x, i, open: i < shown }));
    if (done && !res.exact && res.winner_id) rows = rows.sort((a, b) => a.off - b.off || a.ms - b.ms);
    else if (done && res.winner_id && rows.length > 6) rows = [...rows].sort((a, b) => (b.id === res.winner_id) - (a.id === res.winner_id));      // big group: winner to the top
    const none = inGame().filter((p) => p.id !== about && !res.rows.some((x) => x.id === p.id));
    const head = res.answer === null ? `<p class="none">${esc(player(about).nickname)} didn't answer, so nobody scores.</p>`
      : done && !res.winner_id ? `<p class="none">${res.rows.length ? 'Nobody got it.' : 'Nobody slapped.'}</p>` : '';
    return `${aboutTag()}<div class="q sm">${questionText()}</div>
      <div class="ans ${done ? 'on' : ''}">${about && res.answer !== null ? `<span>${about === S.me ? 'You' : esc(player(about).nickname)} said</span>` : ''}<b>${done ? esc(say(res.answer) ?? '—') : '?'}</b></div>
      ${head}
      <ul class="list ${rows.length > 5 ? 'tight' : ''}">${rows.map((x) => {
        const p = player(x.id); const win = done && x.id === res.winner_id; const bad = x.open && !x.right && !win;
        const sub = done && !res.exact && r.kind === 'n' && res.answer !== null ? `Off by ${x.off} · ${secs(x.ms)} seconds` : `${nth(x.i + 1)} · ${secs(x.ms)} seconds`;
        return `<li class="r ${x.open ? 'open' : 'shut'} ${win ? 'win' : bad ? 'no' : ''}">${face(p)}<span class="who">${esc(p.nickname)}</span>${win ? `<span class="pt">${res.exact ? '+1' : 'Closest +1'}</span>` : ''}<small>${sub}</small><b>${x.open ? esc(say(x.answer)) : '•••'}</b></li>`;
      }).join('')}</ul>
      ${none.length && done ? `<p class="dim center">No slap: ${none.map((p) => esc(p.nickname)).join(', ')}</p>` : ''}
      ${done && isHost() ? '<button class="link" data-act="next">Next question now</button>' : ''}
      ${scoreHtml(done)}`;
  }

  function overHtml() {
    const r = S.room; const w = player(r.winner_id); const order = [...inGame()].sort((a, b) => b.score - a.score);
    return `<div class="boom"><p class="crown">👑</p><p class="eyebrow">First to ${r.target}</p><h1>${r.winner_id === S.me ? 'You win!' : `${esc(w.nickname)} wins!`}</h1></div>
      ${roster(order, { cls: (p) => (p.id === r.winner_id ? 'winner' : ''), tag: (p) => `<span class="count">${p.score}</span>` })}
      ${isHost() ? '<button class="btn primary" data-act="again">Play again</button>' : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start another game…</p>`}`;
  }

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
    const ph = S.room.phase; const sub = ph === 'play' ? part() : '';
    document.body.dataset.part = sub;
    screen(`game:${ph}:${S.room.round_no}:${sub}`, '<div id="r-top"></div><section><div id="r-main"></div></section>');
    patch('r-top', topbar());
    patch('r-main', ph === 'play' ? { pre: preHtml, ask: askHtml, wait: waitHtml }[sub]() : { lobby: lobbyHtml, reveal: revealHtml, over: overHtml }[ph]());
    if (sub === 'ask') {
      if (shownRound !== S.room.round_no) { shownRound = S.room.round_no; shownAt = performance.now(); buf = ''; sfx.go(); paintSlots(); }
      paintSlots();
    }
  }

  // Clock work: the 3-2-1, the time bar, and the flips.
  let lastCount = 0; let lastSec = 0; let lastStep = '';
  setInterval(() => {
    if (!S) return;
    const r = S.room; const now = serverNow();
    if (r.phase === 'play') {
      if (now < r.starts_at) {
        const n = Math.max(1, Math.min(3, Math.ceil((r.starts_at - now) / 1000))); const el = $('#count'); if (el) el.textContent = n;
        if (n !== lastCount) { lastCount = n; sfx.beep(); }
        return;
      }
      lastCount = 0;
      if (document.body.dataset.part === 'pre') render();
      const ms = Math.max(0, r.ends_at - now); const s = Math.ceil(ms / 1000);
      const bar = $('#bar'); if (bar) { bar.style.transform = `scaleX(${ms / (r.ends_at - r.starts_at)})`; bar.classList.toggle('low', s <= 5); }
      const left = $('#left'); if (left) left.textContent = s;
      if (s !== lastSec) { lastSec = s; if (s <= 5 && s > 0 && part() === 'ask') sfx.tick(); if (!s) refresh(); }
      if (!ms) { const b = $('#slap'); if (b) b.disabled = true; document.querySelectorAll('[data-tf]').forEach((x) => { x.disabled = true; }); }
    } else if (r.phase === 'reveal') {
      const st = revealStep(); const k = `${r.round_no}:${st.shown}:${st.done}`;
      if (k !== lastStep) {
        const fresh = lastStep.split(':')[0] === String(r.round_no); lastStep = k; render();
        if (st.done) (r.result.winner_id ? sfx.right : sfx.nobody)(); else if (fresh && st.shown) { sfx.flip(); sfx.wrong(); }
        if (st.done && r.result.winner_id === S.me) buzz([80, 50, 160]);
      }
    }
  }, 50);

  // ------------------------------------------------------------------ typing + slapping
  function paintSlots() {
    const el = $('#slots'); if (el) el.innerHTML = slotsHtml();
    const b = $('#slap'); if (b) b.disabled = !buf || sent;
  }
  function press(k) {
    if (!S || S.room.phase !== 'play' || part() !== 'ask') return;
    if (k === '<') buf = buf.slice(0, -1); else if (buf.length < 4) buf += k; else return;
    sfx.key(); paintSlots();
  }
  // True / false: one tap is the whole answer.
  function pick(a) { if (!S || S.room.phase !== 'play' || part() !== 'ask' || !isTF()) return;
    if (performance.now() - shownAt < 200) return;      // a finger already coming down on the keyboard isn't an answer
    buf = a; slap(); }
  async function slap() {
    if (!S || S.room.phase !== 'play' || part() !== 'ask' || !buf) return;
    const ms = Math.round(performance.now() - shownAt); const round = S.room.round_no; const word = buf;
    sent = true; sfx.slap(); buzz(40); render();
    const ok = await act('snap_answer', { p_answer: word, p_ms: ms, p_round: round });
    if (!ok && S && S.room.phase === 'play' && S.room.round_no === round && S.my_answer === null) {   // didn't get through: try once more
      const again2 = await act('snap_answer', { p_answer: word, p_ms: ms, p_round: round });
      if (!again2 && S) { sent = false; buf = word; render(); }
    }
  }
  // Keys and SLAP answer the moment a finger lands: every tenth of a second counts.
  document.addEventListener('pointerdown', (ev) => {
    const k = ev.target.closest('[data-key]'); if (k) { ev.preventDefault(); if (!S || part() !== 'ask') return; k.classList.add('hit'); setTimeout(() => k.classList.remove('hit'), 110); press(k.dataset.key); return; }
    const t = ev.target.closest('[data-tf]'); if (t) { ev.preventDefault(); if (!t.disabled) pick(t.dataset.tf); return; }
    const s = ev.target.closest('[data-slap]'); if (s && !s.disabled) { ev.preventDefault(); slap(); }
  });
  document.addEventListener('keydown', (ev) => {
    if (!S || S.room.phase !== 'play' || ev.ctrlKey || ev.metaKey || ev.altKey) return;
    if (isTF()) { if (/^[tf]$/i.test(ev.key) && !ev.repeat) { ev.preventDefault(); pick(ev.key.toUpperCase()); } return; }
    if (ev.key === 'Enter') { ev.preventDefault(); if (!ev.repeat) slap(); } else if (ev.key === 'Backspace') { ev.preventDefault(); press('<'); }
    else if ((S.room.kind === 'n' ? /^[0-9]$/ : /^[a-z]$/i).test(ev.key) && !ev.repeat) press(ev.key.toUpperCase());
  });

  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled) return;
    const d = b.dataset;
    if (d.opt) { sfx.tap(); act('snap_set_options', d.opt === 'target' ? { p_target: Number(d.val) } : { p_personal: d.val === '1' }); return; }
    switch (d.act) {
      case 'start': sfx.tap(); act('snap_start_game', {}, b); break;
      case 'next': sfx.tap(); act('snap_next', {}, b); break;
      case 'again': sfx.tap(); act('snap_play_again', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'Snap Answer', text: 'Join my Snap Answer lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (d.sure) { rpc('snap_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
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
