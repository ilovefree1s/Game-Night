/* Ballgle: game client.
   Everyone hunts for words in the same tray of 16 letter balls. Swipe across touching balls (or tap them, or type on a computer).
   The phone knows every word hiding in the tray (boards.txt), so it can say yes or no right away; it sends its list to the
   server (supabase/ballgle/install.sql), which keeps everyone's words to itself until time is up. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `ball${params.get('p')}_` : 'ball_';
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
    ball: (n) => tone(420 * 1.09 ** Math.min(n, 12), 0, 0.06, 'triangle', 0.1),
    rattle: () => { for (let k = 0; k < 14; k++) tone(900 + Math.random() * 1500, k * 0.045 + Math.random() * 0.03, 0.03, 'triangle', 0.07, 500); },
    back: () => tone(420, 0, 0.06, 'triangle', 0.07, 320),
    beep: () => tone(440, 0, 0.09, 'square', 0.04),
    go: () => { tone(880, 0, 0.09, 'square', 0.06); tone(1320, 0.09, 0.14, 'square', 0.06); },
    tick: () => tone(1100, 0, 0.05, 'square', 0.05),
    yes: (p) => { tone(659, 0, 0.08); tone(p > 1 ? 1047 : 880, 0.07, 0.14); if (p > 2) tone(1319, 0.16, 0.16); if (p > 4) tone(1568, 0.26, 0.3); },
    dup: () => tone(330, 0, 0.12, 'triangle', 0.09, 300),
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
    lay(state);
    if (S && state.room.id === S.room.id && state.room.version < S.room.version) return;
    const prev = S;
    S = state; const off = state.now - Date.now(); offset = prev && Math.abs(off - offset) < 600 ? offset + (off - offset) * 0.12 : off;      // small wifi hiccups don't make the clock jump
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    if (window.GNSay) window.GNSay('ball', state, token);
    if (window.GNAway) window.GNAway('ball', state, (id) => rpc('gnaway_skip', { p_game: 'ball', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    react(prev, state);
    render();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('ball_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('ball-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'ball_pings', filter: `room_id=eq.${roomId}` }, refresh)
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
    if ((S && ['play', 'words', 'show'].includes(S.room.phase)) || beatNo % 3 === 0) refresh();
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
    if (b.phase === 'words' && a.phase === 'play') sfx.up(); if (b.phase === 'show' && a.phase === 'words') sfx.yes(5);
    if (b.phase === 'over' && a.phase !== 'over') sfx.win();
  }

  // ------------------------------------------------------------------ the words
  const N = 4; const pts = (w) => (w.length >= 8 ? 11 : [0, 0, 0, 1, 1, 2, 3, 5][w.length]); const ball = (c) => (c === 'q' ? 'Qu' : c.toUpperCase());
  const touching = (a, b) => a !== b && Math.abs((a % N) - (b % N)) < 2 && Math.abs((a / N | 0) - (b / N | 0)) < 2;
  let BOARDS = null;                                       // board number -> { letters, easy: everyday words, longest first; all: every word }
  const lay = (state) => { const b = BOARDS && state && BOARDS[state.room.board]; if (state) state.room.letters = b ? b.letters : null; };      // the server says which tray; the letters are on the phone
  async function loadBoards(wait = 800) {
    try {
      const res = await fetch('boards.txt'); if (!res.ok) throw new Error();
      BOARDS = [null, ...(await res.text()).trim().split('\n').map((l) => { const [letters, easy, rare] = l.split(' '); return { letters, easy: easy.toUpperCase().split(','), rare: (rare || '').toUpperCase().split(',') }; })];
      lay(S); render();
    } catch { setTimeout(() => loadBoards(Math.min(wait * 1.6, 6000)), wait); }
  }
  const board = () => { const b = BOARDS && BOARDS[S.room.board]; if (b && !b.all) { b.all = new Set([...b.easy, ...b.rare].filter(Boolean)); if (window.GNWords) window.GNWords.tray(b.all, b.letters, '', true); } return b; };
  // Where a word (or the start of one) lies in the tray: the balls in order, or null
  function trail(word, letters) {
    const L = [...letters].map((c) => ball(c).toUpperCase());
    const go = (path, left) => {
      if (!left) return path; const at = path[path.length - 1];
      for (let k = 0; k < L.length; k++) { if (path.includes(k) || (path.length && !touching(at, k))) continue; const c = L[k]; if (left.startsWith(c) || c.startsWith(left)) { const p = go([...path, k], left.slice(c.length)); if (p) return p; } }
      return null;
    };
    return word ? go([], word) : [];
  }

  // What's on this phone this round
  let G = { key: '', words: [], path: [], typed: '', msg: '', kind: '', done: false, up: false };
  function deal() {
    const r = S.room; const key = r.code + ':' + r.round_no; if (G.key === key) return;
    G = { key, round: r.round_no, words: [...(r.mine || [])].reverse(), path: [], typed: '', msg: '', kind: '', done: !!me().done, up: false }; sfx.go();
  }
  const open = () => S && S.room.phase === 'play' && !!S.room.letters && me().in_game && !G.done && !G.up && serverNow() < S.room.ends_at;
  const spelled = () => G.path.map((k) => ball(S.room.letters[k])).join('').toUpperCase();

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      ${window.GNBox()}
      <div class="gn-sign">
      <p class="tagline">Shake 'em up.<br>Find words nobody else does.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      </div>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>The balls get shaken up and everyone gets the <b>same 16 letters</b> at the same moment.</li>
          <li><b>Swipe across balls that touch</b> (sideways, up and down, or corner to corner) to spell a word. Let go to send it in. Or tap them one at a time, then tap <b>✓</b>.</li>
          <li>Words need <b>3 letters or more</b>. Each ball counts once per word. No names.</li>
          <li>When time's up, everyone's words show at once. <b>If two people found the same word, nobody gets it.</b> (Or the host can let everybody keep it.)</li>
          <li>3 or 4 letters is <b>1</b> point, 5 is <b>2</b>, 6 is <b>3</b>, 7 is <b>5</b>, and 8 or more is <b>11</b>.</li>
          <li>On a computer you can type the words and press Enter.</li>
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
    try { openLobby = await rpc('ball_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('ball_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('ball_create_room', { p_nickname: nickname, p_token: token });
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
  const roster = (list, mark = {}) => `<ul class="roster">${list.map((p) => `<li class="row ${mark.cls ? mark.cls(p) : ''}">${face(p)}<span class="who">${esc(p.nickname)}${you(p)}</span>${mark.tag ? mark.tag(p) : ''}${p.connected ? '' : '<span class="tag">away</span>'}</li>`).join('')}</ul>`;

  function lobbyHtml() {
    const r = S.room; const host = isHost(); const list = S.players; const n = list.length;
    return `${window.GNBox()}<p class="eyebrow">Lobby open</p>
      <h1>${host ? 'Get everyone in' : "You're in"}</h1>
      <p class="dim">Everyone else opens this page and taps <b>Join lobby</b>. Up to 12 players, or practice by yourself.</p>
      <button class="link" data-act="share">Share the link</button>
      <h3>Players <span>${n}</span></h3>${roster(list, { tag: (p) => (p.id === r.host_id ? '<span class="tag host">Host</span>' : '') })}
      ${host ? `
        <div class="opt"><span>Time</span>${seg('secs', r.secs, [[60, '1 min'], [120, '2 min'], [180, '3 min']])}</div>
        <div class="opt"><span>Rounds</span>${seg('rounds', r.rounds, [[1, '1'], [3, '3'], [5, '5']])}</div>
        <div class="opt"><span>Two people find the same word</span>${seg('share', r.share, [[false, 'Nobody gets it'], [true, 'Both keep it']])}</div>
        <button class="btn primary" data-act="start">${n > 1 ? 'Start' : 'Practice alone'}</button>`
      : `<p class="dim center"><b>${r.rounds}</b> round${r.rounds === 1 ? '' : 's'} · <b>${r.secs / 60} minute${r.secs === 60 ? '' : 's'}</b> · <b>${r.share ? 'matching words count' : 'matching words are crossed off'}</b></p><p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start…</p>`}`;
  }

  // 3, 2, 1: the tray gets shaken
  const readyHtml = () => `<div class="ready"><p class="eyebrow">Shake 'em up</p><div class="trayb shaking">${Array.from({ length: N * N }, (_, k) => `<b style="--k:${(k * 7) % 16}"></b>`).join('')}</div><p class="big-num" id="count"></p></div>`;

  const trayHtml = (letters, path = [], cls = '') => `<div class="trayb ${cls}">${[...letters].map((c, k) => `<b data-k="${k}" class="${path.includes(k) ? 'on' : ''}">${ball(c)}</b>`).join('')}<svg viewBox="0 0 ${N} ${N}" aria-hidden="true"><polyline points="${path.map((k) => `${(k % N) + 0.5},${(k / N | 0) + 0.5}`).join(' ')}"/></svg></div>`;
  const chip = (w, s) => `<span class="w ${s ? '' : 'x'}">${w}${s ? `<u>${s}</u>` : ''}</span>`;
  function foundHtml() {
    const t = G.words.reduce((n, w) => n + pts(w), 0);
    return `<div class="fh"><small>Your words · ${G.words.length}${t ? ` · ${t} point${t === 1 ? '' : 's'}` : ''}</small><button class="tool" data-act="done">${G.done ? 'Keep looking' : "I'm done"}</button></div><div class="ws">${G.words.map((w) => chip(w, pts(w))).join('') || '<p class="dim">Swipe across balls that touch.</p>'}</div>`;
  }
  const othersHtml = () => S.players.filter((p) => p.in_game && p.id !== S.me && !p.gone).map((p) => `<span class="o ${p.done ? 'fin' : ''}">${face(p)}<b>${p.n}${p.done ? ' ✓' : ''}</b></span>`).join('');

  let holdUntil = 0;
  const nextBtn = (label) => (isHost() ? `<button class="btn primary" data-act="next" ${Date.now() < holdUntil ? 'disabled' : ''}>${label}</button>` : '<p class="dim center">Next one in a moment…</p>');
  function wordsHtml() {
    const r = S.room; const rows = r.result.rows; const solo = rows.length < 2;
    return `<h1 class="center">Time's up!</h1>${solo ? '' : `<p class="dim center">${r.share ? 'Same word as somebody else? You both keep it.' : 'Same word as somebody else? Nobody gets it.'}</p>`}
      ${rows.map((x) => { const p = player(x.id); return `<div class="wl"><div class="wh">${face(p)}<span class="who">${esc(p.nickname)}${you(p)}</span><b>+${x.gain}</b></div><div class="ws">${x.words.map(([w, s]) => chip(w, s)).join('') || '<p class="dim">Didn\'t find any words.</p>'}</div></div>`; }).join('')}
      ${nextBtn('What did we miss?')}`;
  }
  function showHtml() {
    const r = S.room; const b = r.letters ? board() : null; const last = r.round_no >= r.rounds; const got = new Set(r.result.rows.flatMap((x) => x.words.map((w) => w[0]))); const list = [...inGame()].sort((a, c) => c.score - a.score); let top = '';
    if (b) {
      const left = b.easy.filter((w) => !got.has(w)); const w = left[0];
      top = w ? `<h1 class="center">${list.length > 1 ? 'You all missed this one' : 'You missed this one'}</h1><div class="wbox good"><b>${w}</b><u>${pts(w)}</u></div>${trayHtml(r.letters, trail(w, r.letters), 'small')}<p class="dim center">Also in there: <b>${left.slice(1, 7).join(', ').toLowerCase()}</b></p><p class="dim center">${list.length > 1 ? 'Together you' : 'You'} found <b>${got.size}</b> of <b>${b.all.size}</b> words.</p>` : '<h1 class="center">You found every everyday word!</h1>';
    }
    return `${top}${list.length > 1 ? `<h3>Score</h3><ul class="roster">${list.map((p) => `<li class="row">${face(p)}<span class="who">${esc(p.nickname)}${you(p)}</span><span class="count">${p.score}</span></li>`).join('')}</ul>` : `<p class="eyebrow center">${me().score} points so far</p>`}${nextBtn(last ? (list.length > 1 ? 'See who won' : 'Finish') : 'Shake again')}`;
  }

  function overHtml() {
    const list = [...inGame()].sort((a, b) => b.score - a.score); const best = list.length ? list[0].score : 0; const won = list.filter((p) => p.score === best && best > 0); const names = won.map((p) => (p.id === S.me ? 'You' : esc(p.nickname))); const solo = list.length === 1;
    return `<div class="boom"><p class="crown">${solo ? '🎱' : '👑'}</p><p class="eyebrow">${solo ? 'You scored' : `${best} points`}</p><h1>${solo ? `${best} point${best === 1 ? '' : 's'}!` : !won.length ? 'Nobody scored!' : won.length === 1 ? `${names[0]} win${won[0].id === S.me ? '' : 's'}!` : `${names.slice(0, -1).join(', ')} and ${names[names.length - 1]} tie!`}</h1></div>
      ${solo ? '' : roster(list, { cls: (p) => (won.includes(p) ? 'winner' : ''), tag: (p) => `<span class="count">${p.score}</span>` })}
      ${isHost() ? '<button class="btn primary" data-act="again">Play again</button>' : `<p class="dim center">Waiting for <b>${esc(player(S.room.host_id).nickname)}</b> to start another game…</p>`}`;
  }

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
    const r = S.room; const on = r.phase === 'play' && !!r.letters; document.body.dataset.part = r.phase === 'play' ? (on ? 'hunt' : 'ready') : r.phase;
    const fresh = screen(`${document.body.dataset.part}:${r.round_no}`, `<div id="r-top"></div>${on ? '<div class="bar"><i id="bar"></i><b id="clock"></b></div><div class="line"><button class="tool back" data-act="rub" aria-label="Backspace">⌫</button><div class="wbox" id="wbox"></div><button class="tool ok" data-act="enter" aria-label="Send the word">✓</button></div><div id="r-tray"></div><div id="r-found"></div><div class="os" id="r-others"></div>' : '<section><div id="r-main"></div></section>'}`);
    patch('r-top', topbar());
    if (on) { deal(); patch('r-tray', trayHtml(r.letters)); patch('r-found', foundHtml()); patch('r-others', othersHtml()); if (fresh) paintWord(); paintClock(); return; }
    if (fresh && r.phase === 'play') { sfx.rattle(); setTimeout(() => { if (S && S.room.phase === 'play' && !S.room.letters) sfx.rattle(); }, 1100); buzz([40, 30, 40, 30, 40]); }
    if (fresh && ['words', 'show'].includes(r.phase)) { holdUntil = Date.now() + 1000; setTimeout(render, 1050); }      // a tap meant for the last screen can't skip this one
    patch('r-main', { lobby: lobbyHtml, play: readyHtml, words: wordsHtml, show: showHtml, over: overHtml }[r.phase]()); paintClock();
  }

  // Clock work: 3, 2, 1 and the time bar
  let lastN = 0; let lastSec = 0;
  function paintClock() {
    const r = S && S.room; if (!r || r.phase !== 'play') return; const now = serverNow();
    if (!r.letters) {
      const n = Math.max(1, Math.ceil((r.starts_at - now) / 1000)); const el = $('#count'); if (el) el.textContent = n; if (n !== lastN && now < r.starts_at) { lastN = n; sfx.beep(); }
      if (now >= r.starts_at && !r.board && Date.now() - asked > 120) { asked = Date.now(); refresh(); } return;
    }
    lastN = 0; const left = Math.max(0, r.ends_at - now); const s = Math.ceil(left / 1000); const bar = $('#bar'); if (bar) { bar.style.transform = `scaleX(${Math.min(1, left / 1000 / r.secs)})`; bar.classList.toggle('low', s <= 10); }
    const c = $('#clock'); const t = `${s / 60 | 0}:${String(s % 60).padStart(2, '0')}`; if (c && c.textContent !== t) c.textContent = t;
    if (s !== lastSec) { lastSec = s; if (s <= 10 && s > 0 && open()) sfx.tick(); }
    if (!left && !G.up && G.key) { const w = G.path.length && spelled(); if (w && me().in_game && !G.done && valid(w)) add(w); G.up = true; G.path = []; G.typed = ''; say("Time's up!", 'dup'); flush(); }
    if (now > r.ends_at + 2050 && Date.now() - asked > 400) { asked = Date.now(); refresh(); }
  }
  setInterval(() => { if (S) paintClock(); }, 60);

  // ------------------------------------------------------------------ making words
  function paintWord() {
    const box = $('#wbox'); if (!box) return; const w = G.path.length ? spelled() : ''; const live = !!w;
    box.className = 'wbox ' + (live ? '' : G.kind || 'empty'); box.innerHTML = live ? `<b>${w}</b>` : G.msg || '<b>&nbsp;</b>'; box.style.setProperty('--len', live ? w.length : 9);
    document.querySelectorAll('#r-tray [data-k]').forEach((el) => el.classList.toggle('on', G.path.includes(+el.dataset.k)));
    const line = $('#r-tray polyline'); if (line) line.setAttribute('points', G.path.map((k) => `${(k % N) + 0.5},${(k / N | 0) + 0.5}`).join(' '));
    $('.line').classList.toggle('live', live && !drag);
  }
  let sayTimer = 0;
  function say(html, kind) { G.msg = html; G.kind = kind; clearTimeout(sayTimer); const key = G.key; sayTimer = setTimeout(() => { if (G.key === key && !G.up) { G.msg = ''; G.kind = ''; paintWord(); } }, 1300); paintWord(); }
  const valid = (w) => { const b = board(); return w.length > 2 && !!b && b.all.has(w) && !G.words.includes(w); };
  function add(w) { G.words.unshift(w); render(); flush(); }
  function submit() {
    const w = spelled(); G.path = []; G.typed = ''; if (!w || !open()) { paintWord(); return; }
    if (w.length < 3) { say('Too short', 'bad'); return; }
    if (G.words.includes(w)) { sfx.dup(); say(`<b>${w}</b><i>got it already</i>`, 'dup'); return; }
    if (!valid(w)) { sfx.no(); buzz(60); say(`<b>${w}</b><i>not a word</i>`, 'bad'); return; }
    sfx.yes(pts(w)); buzz(25); add(w); say(`<b>${w}</b><u>+${pts(w)}</u>`, 'good');
  }
  // Send the whole list. One at a time; if more turns up meanwhile, go again.
  let sending = false; let more = false;
  async function flush() {
    if (sending) { more = true; return; } sending = true; more = false; const key = G.key; const args = { p_code: code, p_token: token, p_round: G.round, p_words: [...G.words], p_done: G.done };
    try { accept(await rpc('ball_words', args)); } catch { if (G.key === key) { more = true; await new Promise((d) => setTimeout(d, 700)); } }
    sending = false; if (more && G.key && S && S.room.phase === 'play') flush();
  }

  // Swiping. A ball counts once the finger is well inside it, so going corner to corner doesn't catch its neighbors.
  let drag = null;
  function ballAt(x, y, reach) { const b = drag.box; const cx = (x - b.left) / b.width * N; const cy = (y - b.top) / b.height * N; const c = Math.floor(cx); const r = Math.floor(cy); if (c < 0 || r < 0 || c >= N || r >= N) return -1; return Math.hypot(cx - c - 0.5, cy - r - 0.5) < reach ? r * N + c : -1; }
  function step(k) {
    const p = G.path; if (k < 0 || k === p[p.length - 1]) return; if (k === p[p.length - 2]) { p.pop(); sfx.back(); paintWord(); return; }      // sliding back takes one off
    if (p.includes(k) || (p.length && !touching(p[p.length - 1], k))) return; p.push(k); drag.moved++; sfx.ball(p.length); buzz(8); paintWord();
  }
  document.addEventListener('pointerdown', (ev) => {
    const tray = ev.target.closest('#r-tray .trayb'); if (!tray || drag || !open()) return; ev.preventDefault();
    drag = { id: ev.pointerId, box: tray.getBoundingClientRect(), x: ev.clientX, y: ev.clientY, moved: 0, tap: -1 }; const k = ballAt(ev.clientX, ev.clientY, 0.62); const p = G.path; G.typed = '';
    if (k < 0) return; if (p[p.length - 1] === k) { drag.tap = k; return; }      // tapping the last ball again: that's the word
    if (p.includes(k)) { G.path = p.slice(0, p.indexOf(k) + 1); sfx.back(); paintWord(); return; }
    if (p.length && !touching(p[p.length - 1], k)) G.path = []; step(k); drag.moved = 0;
  });
  document.addEventListener('pointermove', (ev) => {
    if (!drag || ev.pointerId !== drag.id) return; if (!open()) { drag = null; return; } if (!G.path.length && ballAt(ev.clientX, ev.clientY, 0.4) >= 0) { step(ballAt(ev.clientX, ev.clientY, 0.4)); drag.moved = 0; }
    const dx = ev.clientX - drag.x; const dy = ev.clientY - drag.y; const n = Math.max(1, Math.ceil(Math.hypot(dx, dy) / 8)); for (let i = 1; i <= n; i++) step(ballAt(drag.x + dx * i / n, drag.y + dy * i / n, 0.4)); drag.x = ev.clientX; drag.y = ev.clientY;
  });
  const lift = (ev) => { if (!drag || ev.pointerId !== drag.id) return; const d = drag; drag = null; if (!open()) { G.path = []; paintWord(); return; } if (d.moved && ev.type === 'pointerup') submit(); else if (d.tap >= 0 && !d.moved) { if (spelled().length > 2) submit(); else { G.path = []; paintWord(); } } else paintWord(); };
  document.addEventListener('pointerup', lift); document.addEventListener('pointercancel', lift);
  // Swipes belong to the tray alone: otherwise the browser takes one for a scroll and swallows the next tap on a button.
  for (const t of ['touchstart', 'touchmove']) document.addEventListener(t, (ev) => { if (ev.target.closest && ev.target.closest('#r-tray')) ev.preventDefault(); }, { passive: false });
  function rub() { if (!open() || !G.path.length) return; G.path.pop(); G.typed = ''; sfx.back(); paintWord(); }
  addEventListener('keydown', (ev) => {                   // on a computer you can just type
    if (!open() || ev.ctrlKey || ev.metaKey || ev.altKey) return; if (ev.key === 'Enter') { ev.preventDefault(); if (G.path.length) submit(); return; }
    if (ev.key === 'Escape') { G.path = []; G.typed = ''; paintWord(); return; }
    const c = ev.key.toUpperCase(); let t = G.typed || (G.path.length ? spelled() : ''); if (ev.key === 'Backspace') { ev.preventDefault(); t = t.slice(0, -1); } else if (/^[A-Z]$/.test(c)) t += c; else return;
    const p = trail(t, S.room.letters); if (!p) { sfx.no(); return; } G.typed = t; G.path = p; ev.key === 'Backspace' ? sfx.back() : sfx.ball(p.length); paintWord();
  });

  // ------------------------------------------------------------------ taps
  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled) return;
    const d = b.dataset;
    if (d.opt) { sfx.tap(); act('ball_set_options', d.opt === 'share' ? { p_share: d.val === 'true' } : { ['p_' + d.opt]: Number(d.val) }); return; }
    switch (d.act) {
      case 'rub': rub(); break;
      case 'enter': if (G.path.length) submit(); break;
      case 'done': sfx.tap(); if (G.up) break; G.done = !G.done; G.path = []; paintWord(); render(); flush(); break;
      case 'start': sfx.tap(); act('ball_start_game', {}, b); break;
      case 'next': sfx.tap(); act('ball_next', {}, b); break;
      case 'again': sfx.tap(); act('ball_play_again', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'Ballgle', text: 'Join my Ballgle lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (d.sure) { rpc('ball_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
        else { d.sure = '1'; b.textContent = 'Leave?'; b.classList.add('danger'); setTimeout(() => { if (b.isConnected) { delete d.sure; b.textContent = '✕'; b.classList.remove('danger'); } }, 2500); }
        break;
      default:
    }
  });

  // ------------------------------------------------------------------ boot
  loadBoards(); render();
  if (code) {
    checkLobby().then((lobby) => {
      if (lobby && lobby.code !== code) { code = null; store.set('code', null); return; }
      refresh();
    });
  }
})();
