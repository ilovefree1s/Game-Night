/* Sticky Fingers: game client.
   Letters flip over in the middle. Spell a word and it's yours, until somebody makes a longer one out of it.
   The phone knows which words are real (words.txt); the server (supabase/sticky-fingers/install.sql) decides who was first. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `stick${params.get('p')}_` : 'stick_';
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
    key: () => tone(560, 0, 0.045, 'triangle', 0.08),
    flip: () => { tone(300, 0, 0.05, 'triangle', 0.09, 480); },
    back: () => tone(420, 0, 0.06, 'triangle', 0.07, 320),
    beep: () => tone(440, 0, 0.09, 'square', 0.04),
    go: () => { tone(880, 0, 0.09, 'square', 0.06); tone(1320, 0.09, 0.14, 'square', 0.06); },
    tick: () => tone(1100, 0, 0.05, 'square', 0.05),
    thaw: () => tone(700, 0, 0.09, 'triangle', 0.08, 1050),
    yes: (p) => { tone(659, 0, 0.08); tone(p > 1 ? 1047 : 880, 0.07, 0.14); if (p > 2) tone(1319, 0.16, 0.16); if (p > 4) tone(1568, 0.26, 0.3); },
    robbed: () => { tone(494, 0, 0.12, 'square', 0.06, 440); tone(370, 0.12, 0.14, 'square', 0.06, 330); tone(247, 0.27, 0.35, 'square', 0.06, 180); },
    steal: () => { [440, 554, 659, 880].forEach((f, k) => tone(f, k * 0.06, 0.12, 'square', 0.05)); },
    other: () => tone(700, 0, 0.06, 'triangle', 0.05),
    no: () => tone(190, 0, 0.14, 'sawtooth', 0.05, 140),
    up: () => { tone(523, 0, 0.14); tone(415, 0.14, 0.14); tone(330, 0.28, 0.35); },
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
    if (window.GNSay) window.GNSay('stick', state, token);
    if (window.GNAway) window.GNAway('stick', state, (id) => rpc('gnaway_skip', { p_game: 'stick', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    react(prev, state);
    render();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('stick_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('stick-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'stick_pings', filter: `room_id=eq.${roomId}` }, refresh)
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
    if ((S && S.room.phase === 'play') || beatNo % 3 === 0) refresh();
  }, 900);
  document.addEventListener('visibilitychange', () => { if (!document.hidden) refresh(); });
  window.addEventListener('online', refresh);

  async function act(fn, args = {}, btn) {
    if (btn) btn.disabled = true;
    try { const r = await rpc(fn, { p_code: code, p_token: token, ...args }); accept(r); return r; }
    catch (e) { toast(e.message); refresh(); return null; }
    finally { if (btn && btn.isConnected) btn.disabled = false; }
  }

  let flipAt = 0; let seen = 0;                                            // the last grab this phone has already made a noise about
  function react(prev, next) {
    const a = prev && prev.room; const b = next.room; if (!a || a.id !== b.id) return;
    if (b.phase === 'play' && a.phase === 'play' && a.game_no === b.game_no && a.pool !== null) {
      const news = b.feed.filter((e) => e.n > seen); if (b.feed.length) seen = Math.max(seen, b.feed[b.feed.length - 1].n);
      for (const e of news) {
        if (e.by === next.me) continue; if (e.from === next.me) { robbed(e); sfx.robbed(); buzz([90, 50, 160]); } else sfx.other();
      }
      if (b.left < a.left) { sfx.flip(); flipAt = Date.now(); setTimeout(() => { if (S && S.room.phase === 'play') paintGame(); }, 340); }
    } else if (b.phase === 'play' && b.feed.length) seen = b.feed[b.feed.length - 1].n; else if (b.phase !== 'play') seen = 0;
    if (b.phase === 'over' && a.phase !== 'over') sfx.win();
  }

  // ------------------------------------------------------------------ the words
  let WORDS = '';                                          // one long string, "\ncat\ncats\n…": quick to load and quick to look in
  async function loadWords(wait = 800) { try { const res = await fetch('words.txt'); if (!res.ok) throw new Error(); WORDS = '\n' + (await res.text()).trim() + '\n'; } catch { setTimeout(() => loadWords(Math.min(wait * 1.6, 6000)), wait); } }
  const real = (w) => { const x = w.toLowerCase(); const more = window.GNWords; if (more && more.on()) { if (more.has(x)) return true; if (more.dropped(x)) return false; } return WORDS.includes('\n' + x + '\n'); };
  const less = (a, b) => { for (const c of b) { const k = a.indexOf(c); if (k < 0) return null; a = a.slice(0, k) + a.slice(k + 1); } return a; };
  const CHEAP = ['S', 'D', 'ED', 'ES', 'ING'];
  // Whose letters would this word use? The same rules as stick_grab on the server: somebody else's longest word first, then just the middle, then one of my own.
  function plan(t) {
    const pool = S.room.pool || ''; let cheap = null; if (t.length < 3) return null;
    const from = (mine) => { for (const x of S.words.filter((w) => (w.o === S.me) === mine && w.w.length < t.length).sort((a, b) => b.w.length - a.w.length || a.id - b.id)) { const rest = less(t, x.w); if (rest === null || less(pool, rest) === null) continue; if (CHEAP.some((c) => x.w + c === t)) { cheap = { kind: 'cheap', x }; continue; } return { kind: mine ? 'own' : 'steal', x, add: rest }; } return null; };
    return from(false) || (less(pool, t) !== null ? { kind: 'new', add: t } : null) || from(true) || cheap;
  }
  let G = { t: '', msg: '', kind: '', lock: 0, busy: false };
  const open = () => S && S.room.phase === 'play' && S.room.pool !== null && me().in_game;

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      ${window.GNBox()}
      <div class="gn-sign">
      <p class="tagline">Make a word. Take a word.<br>Nothing's really yours.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      </div>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>A new letter flips over in the middle every few seconds. <b>No turns.</b> Everyone sees the same ones.</li>
          <li>Spell a word of <b>3 letters or more</b> with them and send it. First one in takes the letters.</li>
          <li><b>Steal!</b> Use <b>every letter</b> of somebody's word plus at least one from the middle. CART and an E? Spell TRACE and it's yours. The game works out whose word you're taking.</li>
          <li>Just sticking S, D, ED, ES or ING on the end doesn't count. You can build on your own words too.</li>
          <li>A word that isn't real locks you out for <b>2 seconds</b>.</li>
          <li>The middle holds 14 letters. After that the oldest one falls off the table.</li>
          <li>When the letters run out there's a 30-second last call. Then it's <b>1 point for every letter you're still holding</b>.</li>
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
    try { openLobby = await rpc('stick_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('stick_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('stick_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }




  // ------------------------------------------------------------------ pieces of the screen
  const title = () => { const r = S.room; return r.phase === 'lobby' ? 'Lobby' : r.phase === 'over' ? 'Game over' : r.pool === null ? 'Get ready' : r.left ? `${r.left} letter${r.left === 1 ? '' : 's'} left` : 'Last call!'; };
  const topbar = () => `<header class="topbar">
    <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
    <div class="title">${title()}</div>
    <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
  </header>`;
  const seg = (name, cur, opts) => `<div class="seg" role="group">${opts.map(([v, label]) => `<button class="${String(cur) === String(v) ? 'on' : ''}" data-opt="${name}" data-val="${v}" aria-pressed="${String(cur) === String(v)}">${label}</button>`).join('')}</div>`;
  const you = (p) => (p.id === S.me ? ' <em>(you)</em>' : '');
  const roster = (list, mark = {}) => `<ul class="roster">${list.map((p) => `<li class="row ${mark.cls ? mark.cls(p) : ''}">${face(p)}<span class="who">${esc(p.nickname)}${you(p)}</span>${mark.tag ? mark.tag(p) : ''}${p.connected ? '' : '<span class="tag">away</span>'}</li>`).join('')}</ul>`;

  function lobbyHtml() {
    const r = S.room; const host = isHost(); const list = S.players; const n = list.length;
    return `${window.GNBox()}<p class="eyebrow">Lobby open</p>
      <h1>${host ? 'Get everyone in' : "You're in"}</h1>
      <p class="dim">Everyone else opens this page and taps <b>Join lobby</b>. 2 to 8 players, or practice by yourself.</p>
      <button class="link" data-act="share">Share the link</button>
      <h3>Players <span>${n}</span></h3>${roster(list, { tag: (p) => (p.id === r.host_id ? '<span class="tag host">Host</span>' : '') })}
      ${host ? `
        <div class="opt"><span>Letters</span>${seg('letters', r.letters, [[40, '40 · short'], [60, '60'], [80, '80 · long']])}</div>
        <div class="opt"><span>A new letter every</span>${seg('pace', r.pace, [[3, '3 seconds'], [5, '5 seconds'], [8, '8 seconds']])}</div>
        <button class="btn primary" data-act="start">${n > 1 ? 'Start' : 'Practice alone'}</button>`
      : `<p class="dim center"><b>${r.letters}</b> letters · a new one every <b>${r.pace} seconds</b></p><p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start…</p>`}`;
  }

  const readyHtml = () => `<div class="ready"><p class="eyebrow">Get your fingers ready</p><div class="mid">${'<b class="down"></b>'.repeat(5)}</div><p class="big-num" id="count"></p></div>`;

  const tiles = (w, cls = '', add = '') => { let left = add; return `<span class="ww ${cls}">${[...w].reverse().map((c) => { const n = left.includes(c); if (n) left = left.replace(c, ''); return `<b class="${n ? 'n' : ''}">${c}</b>`; }).reverse().join('')}</span>`; };
  // The middle. Letters the word being typed would use light up.
  function poolHtml(p) { let use = p && p.add ? p.add : ''; const pool = S.room.pool; return `<div class="mid ${pool.length > 12 ? 'full' : ''}">${[...pool].map((c, i) => { const u = use.includes(c); if (u) use = use.replace(c, ''); return `<button class="${u ? 'use' : ''} ${i === pool.length - 1 && Date.now() - flipAt < 320 ? 'last' : ''}" data-pool="${c}" tabindex="-1">${c}</button>`; }).join('') || '<p class="dim">Nothing left. Wait for the next one…</p>'}<i id="tick"></i></div>`; }
  function heldHtml(p, mine) {
    const list = S.players.filter((x) => (x.in_game || S.words.some((w) => w.o === x.id)) && (x.id === S.me) === mine);
    return list.map((x) => { const ws = S.words.filter((w) => w.o === x.id); const n = ws.reduce((k, w) => k + w.w.length, 0); return `<div class="rr ${mine ? 'me' : ''} ${x.gone ? 'gone' : ''}">${face(x)}<div class="cs">${ws.map((w) => tiles(w.w, p && p.x && p.x.id === w.id && p.kind !== 'cheap' ? 'hit' : '')).join('') || `<p class="dim">${mine ? 'Your words go here.' : 'Nothing yet'}</p>`}</div><u>${n}</u></div>`; }).join('');
  }
  const name = (id) => (id === S.me ? 'You' : esc(player(id).nickname));
  function feedHtml() { const e = S.room.feed[S.room.feed.length - 1]; if (!e) return ''; return e.kind === 'steal' ? `<b>${name(e.by)}</b> stole ${e.old} from <b>${e.from === S.me ? 'you' : name(e.from)}</b> → <b>${e.w}</b>` : e.kind === 'own' ? `<b>${name(e.by)}</b> turned ${e.old} into <b>${e.w}</b>` : `<b>${name(e.by)}</b> took <b>${e.w}</b>`; }
  const ROWS = ['QWERTYUIOP', 'ASDFGHJKL', 'ZXCVBNM'];
  function keysHtml() { const have = new Set(S.room.pool + S.words.map((w) => w.w).join('')); return ROWS.map((row, i) => `<div>${[...row].map((c) => `<button class="${have.has(c) ? '' : 'off'}" data-key="${c}" tabindex="-1">${c}</button>`).join('')}${i === 2 ? '<button class="rub" data-key="⌫" tabindex="-1" aria-label="Backspace">⌫</button>' : ''}</div>`).join(''); }
  function lineHtml(p) {
    if (G.t) { const say = !p ? '' : p.kind === 'steal' ? `<u class="st">steals ${p.x.w}</u>` : p.kind === 'own' ? `<u>grows ${p.x.w}</u>` : ''; return { cls: p && p.kind === 'steal' ? 'steal' : '', html: `<b>${G.t}</b>${say}` }; }
    const lock = G.lock > Date.now(); if (lock || G.msg) return { cls: G.kind, html: G.msg }; return { cls: 'empty', html: '<i>Spell something</i>' };
  }
  let robT = 0;
  function robbed(e) {
    let el = $('#rob'); if (!el) { el = document.createElement('div'); el.id = 'rob'; document.body.append(el); }
    el.innerHTML = `<h1>You got robbed!</h1><p><b>${esc(player(e.by).nickname)}</b> turned your</p>${tiles(e.old)}<p>into</p>${tiles(e.w, '', e.add)}`; el.className = 'on'; clearTimeout(robT); robT = setTimeout(() => { el.className = ''; }, 2600);
  }

  function overHtml() {
    const list = [...S.players.filter((p) => p.in_game || p.score)].sort((a, b) => b.score - a.score); const best = list.length ? list[0].score : 0; const won = list.filter((p) => p.score === best && best > 0); const names = won.map((p) => (p.id === S.me ? 'You' : esc(p.nickname))); const solo = list.length === 1;
    const top = Math.max(0, ...list.map((p) => p.steals)); const th = list.filter((p) => p.steals === top && top > 0); const long = [...S.words].sort((a, b) => b.w.length - a.w.length)[0];
    return `<div class="boom"><p class="crown">${solo ? '🧤' : '👑'}</p><p class="eyebrow">${solo ? 'You\'re holding' : `${best} letters`}</p><h1>${solo ? `${best} letter${best === 1 ? '' : 's'}!` : !won.length ? 'Nobody got anything!' : won.length === 1 ? `${names[0]} win${won[0].id === S.me ? '' : 's'}!` : `${names.slice(0, -1).join(', ')} and ${names[names.length - 1]} tie!`}</h1></div>
      ${list.map((p) => { const ws = S.words.filter((w) => w.o === p.id).sort((a, b) => b.w.length - a.w.length); return `<div class="wl"><div class="wh">${face(p)}<span class="who">${esc(p.nickname)}${you(p)}</span><b>${p.score}</b></div><div class="cs">${ws.map((w) => tiles(w.w)).join('') || '<p class="dim">Empty-handed.</p>'}</div></div>`; }).join('')}
      ${th.length || long ? `<p class="prize">${th.length ? `🧤 Biggest thief: <b>${th.map((p) => (p.id === S.me ? 'You' : esc(p.nickname))).join(' & ')}</b>, ${top} steal${top === 1 ? '' : 's'}` : ''}${th.length && long ? '<br>' : ''}${long ? `📏 Longest word: <b>${long.w}</b>, ${long.o === S.me ? 'yours' : esc(player(long.o).nickname)}` : ''}</p>` : ''}
      ${isHost() ? `<button class="btn primary" data-act="again" ${Date.now() < holdUntil ? 'disabled' : ''}>Play again</button>` : `<p class="dim center">Waiting for <b>${esc(player(S.room.host_id).nickname)}</b> to start another game…</p>`}`;
  }
  let holdUntil = 0;

  // ------------------------------------------------------------------ render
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
    const r = S.room; const on = r.phase === 'play' && r.pool !== null; document.body.dataset.part = r.phase === 'play' ? (on ? 'grab' : 'ready') : r.phase;
    const fresh = screen(`${document.body.dataset.part}:${r.game_no}`, `<div id="r-top"></div>${on ? '<div id="r-pool"></div><p id="r-feed"></p><div id="r-held"></div><div id="r-mine"></div><div class="line"><button class="tool" data-act="wipe" aria-label="Clear">✕</button><div class="wbox" id="wbox"></div><button class="tool ok" data-act="send">Take it</button></div><div id="r-keys" class="ky"></div>' : '<section><div id="r-main"></div></section>'}`);
    patch('r-top', topbar());
    if (on) { if (fresh) { G = { t: '', msg: '', kind: '', lock: 0, busy: false }; sfx.go(); } paintGame(); paintClock(); return; }
    if (fresh && r.phase === 'over') { const el = $('#rob'); if (el) el.className = ''; holdUntil = Date.now() + 1000; setTimeout(render, 1050); }      // a tap meant for a key can't skip this
    patch('r-main', { lobby: lobbyHtml, play: readyHtml, over: overHtml }[r.phase]()); paintClock();
  }
  function paintGame() {
    if (!$('#wbox')) return; const p = plan(G.t); patch('r-pool', poolHtml(p)); patch('r-feed', feedHtml()); patch('r-held', heldHtml(p, false)); patch('r-mine', heldHtml(p, true)); patch('r-keys', keysHtml());
    app.classList.toggle('tight', S.words.length > 9 || S.words.length > 5 && innerHeight < 680);
    const l = lineHtml(p); const box = $('#wbox'); const cls = 'wbox ' + l.cls; if (box.className !== cls) box.className = cls; if (box.dataset.h !== l.html) { box.dataset.h = l.html; box.innerHTML = l.html; } box.style.setProperty('--len', Math.max(7, G.t.length + (p && p.x ? 5 : 0))); $('.line').classList.toggle('live', !!G.t); document.body.classList.toggle('locked', G.lock > Date.now());
  }

  // Clock work: 3, 2, 1, the line that fills up until the next letter, and the last call
  let lastN = 0; let lastSec = 0;
  function paintClock() {
    const r = S && S.room; if (!r || r.phase !== 'play') return; const now = serverNow();
    if (r.pool === null) {
      const n = Math.max(1, Math.ceil((r.starts_at - now) / 1000)); const el = $('#count'); if (el) el.textContent = n; if (n !== lastN && now < r.starts_at) { lastN = n; sfx.beep(); }
      if (now >= r.starts_at && Date.now() - asked > 120) { asked = Date.now(); refresh(); } return;
    }
    lastN = 0; const last = !r.left; const until = last ? r.ends_at : r.next_at; const span = last ? 30000 : r.pace * 1000; const left = Math.max(0, until - now); const t = $('#tick'); if (t) { t.style.transform = `scaleX(${last ? Math.min(1, left / span) : 1 - Math.min(1, left / span)})`; t.classList.toggle('low', last); }
    if (last) { const s = Math.ceil(left / 1000); const h = $('.title'); const txt = `Last call! ${s}`; if (h && h.textContent !== txt) h.textContent = txt; if (s !== lastSec) { lastSec = s; if (s <= 5 && s > 0) sfx.tick(); } }
    if (!left && Date.now() - asked > 250) { asked = Date.now(); refresh(); }
    if (G.lock && Date.now() >= G.lock) { G.lock = 0; G.msg = ''; sfx.thaw(); paintGame(); }
  }
  setInterval(() => { if (S) paintClock(); }, 60);

  // ------------------------------------------------------------------ spelling
  let sayTimer = 0;
  function say(html, kind) { G.msg = html; G.kind = kind; clearTimeout(sayTimer); sayTimer = setTimeout(() => { if (!G.lock) { G.msg = ''; G.kind = ''; if (S) paintGame(); } }, 1500); }
  function key(c) { if (!open() || G.lock > Date.now() || G.busy) return; if (c === '⌫') { if (!G.t) return; G.t = G.t.slice(0, -1); sfx.back(); } else { if (G.t.length >= 12) return; G.t += c; sfx.key(); buzz(6); } G.msg = ''; paintGame(); }
  async function send() {
    const w = G.t; if (!open() || G.busy || !w) return; if (w.length < 3) { sfx.no(); G.t = ''; say('3 letters or more', 'bad'); paintGame(); return; }
    if (!WORDS) { toast('Still loading the words. Try again in a second.'); return; }
    if (!real(w)) { G.t = ''; G.lock = Date.now() + 2000; say(`<b>${w}</b><i>not a word</i>`, 'bad'); sfx.no(); buzz(120); paintGame(); return; }
    const p = plan(w); if (!p) { G.t = ''; sfx.no(); say('Those letters aren\'t there', 'dup'); paintGame(); return; }
    G.busy = true; let res = null; try { res = await rpc('stick_grab', { p_code: code, p_token: token, p_word: w }); } catch (e) { toast(e.message); } G.busy = false; if (!res) { refresh(); return; }
    G.t = ''; const j = res.judge; if (j === 'steal') { sfx.steal(); buzz([30, 30, 30, 30, 90]); say(`<b>${w}</b><i>stolen!</i>`, 'good'); } else if (j === 'new' || j === 'own') { sfx.yes(w.length - 2); buzz(30); say(`<b>${w}</b><i>it's yours</i>`, 'good'); } else if (j === 'cheap') { sfx.no(); say('Too easy! Change it more than that', 'dup'); } else { sfx.no(); say('Too slow! Those letters are gone', 'dup'); } accept(res); paintGame();
  }
  addEventListener('keydown', (ev) => {                   // on a computer you can just type
    if (!open() || ev.ctrlKey || ev.metaKey || ev.altKey) return; if (ev.key === 'Enter') { ev.preventDefault(); send(); return; } if (ev.key === 'Backspace') { ev.preventDefault(); key('⌫'); return; } if (ev.key === 'Escape') { G.t = ''; paintGame(); return; }
    const c = ev.key.toUpperCase(); if (/^[A-Z]$/.test(c)) key(c);
  });
  document.addEventListener('pointerdown', (ev) => { const b = ev.target.closest('[data-key], [data-pool]'); if (!b) return; ev.preventDefault(); b.classList.add('hit'); setTimeout(() => b.classList.remove('hit'), 110); key(b.dataset.key || b.dataset.pool); });

  // ------------------------------------------------------------------ taps
  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled) return;
    const d = b.dataset;
    if (d.opt) { sfx.tap(); act('stick_set_options', { ['p_' + d.opt]: Number(d.val) }); return; }
    switch (d.act) {
      case 'send': send(); break;
      case 'wipe': if (G.t) { G.t = ''; sfx.back(); paintGame(); } break;
      case 'start': sfx.tap(); act('stick_start_game', {}, b); break;
      case 'again': sfx.tap(); act('stick_play_again', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'Sticky Fingers', text: 'Join my Sticky Fingers lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (d.sure) { rpc('stick_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
        else { d.sure = '1'; b.textContent = 'Leave?'; b.classList.add('danger'); setTimeout(() => { if (b.isConnected) { delete d.sure; b.textContent = '✕'; b.classList.remove('danger'); } }, 2500); }
        break;
      default:
    }
  });

  // ------------------------------------------------------------------ boot
  loadWords(); render();
  if (code) {
    checkLobby().then((lobby) => {
      if (lobby && lobby.code !== code) { code = null; store.set('code', null); return; }
      refresh();
    });
  }
})();
