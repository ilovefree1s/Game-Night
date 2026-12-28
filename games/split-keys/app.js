/* Split Keys: game client.
   The keyboard is split up between everybody's phones. A clue shows up and the team types the word together, in order, against one clock.
   The word stays on the server (supabase/split-keys/install.sql); phones get the clue, its length and the letters typed so far. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `skey${params.get('p')}_` : 'skey_';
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
    if (window.GNSay) window.GNSay('skey', state, token);
    if (window.GNAway) window.GNAway('skey', state, (id) => rpc('gnaway_skip', { p_game: 'skey', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    react(prev, state);
    render();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('skey_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('skey-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'skey_pings', filter: `room_id=eq.${roomId}` }, refresh)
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

  function react(prev, next) {
    const a = prev && prev.room; const b = next.room; if (!a || a.id !== b.id) return;
    if (b.phase === 'play' && a.phase === 'play') {
      if (b.round_no > a.round_no && b.last) { if (b.last.skip) sfx.dud(); else { sfx.yes(3); buzz(30); } } else if (b.round_no === a.round_no && (b.shown || '').length > (a.shown || '').length) sfx.other();
      if ((b.frozen_at || 0) > (a.frozen_at || 0)) { sfx.no(); buzz([60, 40, 60]); }
      if (b.stuck === 'you' && a.stuck !== 'you') { sfx.beep(); buzz(60); }
    }
    if (b.phase === 'over' && a.phase !== 'over') sfx.win();
  }

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      ${window.GNBox()}
      <div class="gn-sign">
      <p class="tagline">One keyboard. Everybody's got a piece of it.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      </div>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>You're all on the <b>same team</b>, and the keyboard is split up between your phones.</li>
          <li>A clue comes up. Figure out the word and <b>type it together</b>, one letter at a time, in order.</li>
          <li>You can only hit <b>your own letters</b>. When it's your letter, you'd better notice.</li>
          <li>Hit a wrong letter and your keys <b>lock for 2 seconds</b>.</li>
          <li>Nobody knows it? <b>Skip</b> it. More than half of you have to ask.</li>
          <li>Get as many words as you can before time runs out. At the end you see who held everybody up.</li>
          <li>Try to beat your group's record.</li>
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
    try { openLobby = await rpc('skey_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('skey_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('skey_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }

  // ------------------------------------------------------------------ pieces of the screen
  const title = () => { const r = S.room; return r.phase === 'lobby' ? 'Lobby' : r.phase === 'over' ? "Time's up" : `Word ${r.round_no} · Score ${r.score}`; };
  const topbar = () => `<header class="topbar">
    <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
    <div class="title">${title()}</div>
    <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
  </header>`;
  const seg = (name, cur, opts) => `<div class="seg" role="group">${opts.map(([v, label]) => `<button class="${String(cur) === String(v) ? 'on' : ''}" data-opt="${name}" data-val="${v}" aria-pressed="${String(cur) === String(v)}">${label}</button>`).join('')}</div>`;
  const you = (p) => (p.id === S.me ? ' <em>(you)</em>' : '');
  const roster = (list, mark = {}) => `<ul class="roster">${list.map((p) => `<li class="row ${mark.cls ? mark.cls(p) : ''}">${face(p)}<span class="who">${esc(p.nickname)}${you(p)}</span>${mark.tag ? mark.tag(p) : ''}${p.connected ? '' : '<span class="tag">away</span>'}</li>`).join('')}</ul>`;

  const mins = (s) => `${s / 60} minutes`; const words = (n) => `${n} word${n === 1 ? '' : 's'}`;
  function lobbyHtml() {
    const r = S.room; const host = isHost(); const list = S.players; const n = list.length;
    return `${window.GNBox()}<p class="eyebrow">Lobby open</p>
      <h1>${host ? 'Get everyone in' : "You're in"}</h1>
      <p class="dim">You're all on one team, and you don't have to be in the same room. Everyone else opens this page and taps <b>Join lobby</b>. 2 to 8 players, or practice by yourself.</p>
      <button class="link" data-act="share">Share the link</button>
      <h3>Players <span>${n}</span></h3>${roster(list, { tag: (p) => (p.id === r.host_id ? '<span class="tag host">Host</span>' : '') })}
      ${host ? `
        <div class="opt"><span>Time</span>${seg('secs', r.secs, [[120, '2 min'], [180, '3 min'], [300, '5 min']])}</div>
        ${r.best ? `<p class="dim center">Your group's record for ${mins(r.secs)}: <b>${words(r.best)}</b></p>` : ''}
        <button class="btn primary" data-act="start">${n > 1 ? 'Start' : 'Practice alone'}</button>`
      : `<p class="dim center"><b>${mins(r.secs)}</b>${r.best ? ` · record <b>${words(r.best)}</b>` : ''}</p><p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start…</p>`}`;
  }

  const slots = (w, len, cls = '') => `<div class="sl ${cls}" style="--n:${len}">${[...Array(len).keys()].map((i) => `<b class="${i < w.length ? 'in' : i === w.length ? 'at' : ''}">${w[i] || ''}</b>`).join('')}</div>`;
  const waiting = () => S.room.open_at > serverNow(); const frozen = () => (S.room.frozen_at || 0) > serverNow();
  function countHtml() { return `<div class="track-view"><p class="eyebrow">You've got part of the keyboard</p><b class="big-num" id="cd"></b><p class="dim">The clue shows up on GO.</p></div>`; }
  // The word that just ended, for a second, before the next clue
  function betweenHtml() {
    const l = S.room.last || {}; return `<div class="btw ${l.skip ? 'sk' : ''}"><p>${l.skip ? 'Skipped. It was' : 'Got it!'}</p>${slots(l.w || '', (l.w || '').length)}<h2>${l.skip ? '' : `${S.room.score}`}</h2></div>`;
  }
  function playHtml() {
    const r = S.room; const ps = S.players.filter((p) => p.in_game && !p.gone && !p.skipped); const ask = ps.filter((p) => p.skip && p.id !== S.me).length; const ice = frozen();
    if (!r.keys) return `<div class="clue"><small>The clue</small><p>${esc(r.clue)}</p></div>${slots(r.shown || '', r.len)}<p class="say">You're in from the next word</p>`;
    const alone = ps.length < 2;
    const say = ice ? '<b class="ice">Wrong letter! Keys locked…</b>' : r.stuck === 'you' && !alone ? `Come on, ${esc(me().nickname)}…` : r.stuck === 'other' ? "You don't have it. Somebody does…" : '&nbsp;';
    return `<div class="clue"><small>The clue</small><p>${esc(r.clue)}</p></div>${slots(r.shown, r.len)}<p class="say ${r.stuck === 'you' && !ice ? 'hey' : ''}">${say}</p>
      <div class="skp"><button class="btn ghosty ${r.my_skip ? 'on' : ''}" data-act="skip">${r.my_skip ? 'You want to skip' : ask ? `Skip? ${ask} want${ask === 1 ? 's' : ''} to` : 'Skip this one'}</button></div>
      <p class="yl">Your letters</p>
      <div class="ks k${r.keys.length} ${ice ? 'ice' : ''}">${[...r.keys].map((c) => `<button data-key="${c}" tabindex="-1">${c}</button>`).join('')}</div>`;
  }
  function overHtml() {
    const r = S.room; const rec = r.record || {}; const list = S.players.filter((p) => p.hits != null && (p.in_game || p.hits)); const solo = list.length < 2; const l = r.last || {};
    const by = [...list].sort((a, b) => b.held_ms - a.held_ms); const typed = list.filter((p) => p.hits > 0); const quick = typed.length > 1 ? [...typed].sort((a, b) => a.held_ms / a.hits - b.held_ms / b.hits)[0] : null; const s = (ms) => Math.round(ms / 1000);
    const why = (p) => (p === by[0] && p.worst && s(p.worst.ms) > 1 ? `Sat on the ${p.worst.c} for ${s(p.worst.ms)} seconds` : p === quick ? 'Quickest fingers' : p.wrong > 1 ? `Hit ${p.wrong} wrong letters` : p.worst && s(p.worst.ms) > 2 ? `Sat on the ${p.worst.c} for ${s(p.worst.ms)} seconds` : p.wrong ? 'Hit 1 wrong letter' : p.hits ? `Typed ${p.hits} letter${p.hits === 1 ? '' : 's'}` : 'Never typed a letter');
    return `<div class="boom"><p class="eyebrow">${mins(r.secs)}</p><h1>${solo ? 'You' : 'Your team'} got ${words(r.score)}!</h1></div>
      ${rec.new ? `<p class="rec">New group record!${rec.old ? ` It was ${rec.old}.` : ''}</p>` : `<p class="dim center">The record is <b>${words(rec.old || 0)}</b>${rec.names ? `, set by ${esc(rec.names)}` : ''}.</p>`}
      ${solo ? '' : `<h3>Who held everybody up</h3><ul class="roster hold">${by.map((p, i) => `<li class="row ${i === 0 && s(p.held_ms) > 1 ? 'slow' : ''}">${face(p)}<span class="nm"><b>${esc(p.nickname)}${you(p)}</b><small>${why(p)}</small></span><span class="count">${s(p.held_ms)}s</span></li>`).join('')}</ul>`}
      ${l.w ? `<div class="miss"><small>The one that got you</small><p>${esc(l.clue)}</p>${`<div class="sl sm" style="--n:${l.w.length}">${[...l.w].map((c, i) => `<b class="${i < l.at ? 'in' : 'red'}">${c}</b>`).join('')}</div>`}</div>` : ''}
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
    const r = S.room; const part = r.phase !== 'play' ? r.phase : waiting() ? (r.round_no === 1 ? 'count' : 'between') : 'word'; document.body.dataset.part = part;
    const fresh = screen(`${r.phase}:${part === 'count' ? 'c' : ''}`, `<div id="r-top"></div>${r.phase === 'play' ? '<div class="bar"><i id="bar"></i><b id="clk"></b></div>' : ''}<section><div id="r-main"></div></section>`);
    if (fresh && part === 'over') { holdUntil = Date.now() + 1000; setTimeout(render, 1050); }      // a tap meant for a key can't start a new game
    patch('r-top', topbar()); patch('r-main', { lobby: lobbyHtml, count: countHtml, between: betweenHtml, word: () => (r.clue ? playHtml() : countHtml()), over: overHtml }[part]()); paintClock();
  }

  // Clock work: the countdown, the breath between words, the time left, and unlocking your keys
  let lastSec = 0; let was = '';
  function paintClock() {
    const r = S && S.room; if (!r || r.phase !== 'play') return; const now = serverNow(); const left = Math.max(0, r.phase_ends_at - Math.max(now, r.open_at)); const s = Math.ceil(left / 1000);
    const b = $('#bar'); if (b) { b.style.transform = `scaleX(${Math.min(1, left / 1000 / r.secs)})`; b.parentNode.classList.toggle('low', s <= 15); } const k = $('#clk'); const t = `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`; if (k && k.textContent !== t) k.textContent = t;
    if (s !== lastSec) { lastSec = s; if (s <= 5 && s > 0 && !waiting()) sfx.tick(); }
    const cd = $('#cd'); if (cd) { const n = String(Math.max(1, Math.min(3, Math.ceil((r.open_at - now) / 1000)))); if (cd.textContent !== n) { cd.textContent = n; sfx.beep(); } }
    const st = `${waiting()}${frozen()}`; if (st !== was) { const go = was.startsWith('true') && !waiting(); was = st; if (go && r.round_no === 1) { sfx.go(); refresh(); } render(); }
    if (left <= 0 && Date.now() - asked > 400) { asked = Date.now(); refresh(); }
  }
  setInterval(() => { if (S) paintClock(); }, 60);

  // ------------------------------------------------------------------ typing: one tap at a time, in the order they happened
  let line = Promise.resolve();
  function key(c) {
    if (!S || S.room.phase !== 'play' || waiting() || frozen() || !(S.room.keys || '').includes(c)) return;
    const el = $(`[data-key="${c}"]`); if (el) { el.classList.remove('hit'); void el.offsetWidth; el.classList.add('hit'); } sfx.key(); buzz(8);
    const word = S.room.round_no; const at = S.room.shown.length;
    line = line.then(() => rpc('skey_press', { p_code: code, p_token: token, p_word: word, p_at: at, p_key: c })).then(accept).catch((e) => { toast(e.message); refresh(); });
  }
  addEventListener('keydown', (ev) => { if (ev.ctrlKey || ev.metaKey || ev.altKey || ev.repeat) return; const c = ev.key.toUpperCase(); if (/^[A-Z]$/.test(c)) key(c); });      // on a computer you can just type
  document.addEventListener('pointerdown', (ev) => { const b = ev.target.closest('[data-key]'); if (!b) return; ev.preventDefault(); key(b.dataset.key); });

  // ------------------------------------------------------------------ taps
  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled) return;
    const d = b.dataset;
    if (d.opt) { sfx.tap(); act('skey_set_options', { p_secs: Number(d.val) }); return; }
    switch (d.act) {
      case 'skip': sfx.tap(); act('skey_skip', { p_word: S.room.round_no }); break;
      case 'start': sfx.tap(); act('skey_start_game', {}, b); break;
      case 'again': sfx.tap(); act('skey_play_again', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'Split Keys', text: 'Join my Split Keys lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (d.sure) { rpc('skey_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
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
