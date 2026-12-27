/* Scrambled: game client.
   Everyone gets the same mixed-up letters at the same second. Tap tiles to spell the answer; the last one sends it in.
   Each phone times its own player, and the answer stays on the server (supabase/scrambled/install.sql) until you've got it. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `scram${params.get('p')}_` : 'scram_';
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
    tile: () => tone(600, 0, 0.05, 'triangle', 0.09, 760),
    back: () => tone(420, 0, 0.06, 'triangle', 0.07, 320),
    other: () => { tone(740, 0, 0.07, 'triangle', 0.06); tone(620, 0.07, 0.1, 'triangle', 0.06); },
    beep: () => tone(440, 0, 0.09, 'square', 0.04),
    go: () => { tone(880, 0, 0.09, 'square', 0.06); tone(1320, 0.09, 0.14, 'square', 0.06); },
    tick: () => tone(1100, 0, 0.05, 'square', 0.05),
    hint: () => { tone(1047, 0, 0.08); tone(1397, 0.08, 0.16); },
    wrong: () => { tone(200, 0, 0.16, 'sawtooth', 0.07, 130); tone(150, 0.15, 0.25, 'sawtooth', 0.07, 80); },
    thaw: () => tone(700, 0, 0.09, 'triangle', 0.08, 1050),
    mine: () => { tone(784, 0, 0.1); tone(1047, 0.09, 0.1); tone(1319, 0.18, 0.28); },
    got: () => { tone(659, 0, 0.1); tone(880, 0.1, 0.2); },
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
    if (window.GNSay) window.GNSay('scram', state, token);
    if (window.GNAway) window.GNAway('scram', state, (id) => rpc('gnaway_skip', { p_game: 'scram', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    react(prev, state);
    render();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('scram_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('scram-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'scram_pings', filter: `room_id=eq.${roomId}` }, refresh)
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
    if ((S && ['play', 'show'].includes(S.room.phase)) || beatNo % 3 === 0) refresh();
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
    if (b.phase === 'play' && a.phase === 'play' && a.round_no === b.round_no) { const n = (s) => s.players.filter((p) => p.got && p.id !== s.me).length; if (n(next) > n(prev)) sfx.other(); }
    if (b.phase === 'show' && a.phase === 'play') { const m = next.players.find((p) => p.id === next.me); m && m.got ? sfx.got() : sfx.done(); }
    if (b.phase === 'over' && a.phase !== 'over') sfx.win();
  }

  const CAT = { people: ['People', '🧑'], numbers: ['Numbers', '🔢'], places: ['Places & things', '🌎'], first: ['First letter given', '🔤'], none: ['No clue!', '🤷'] };
  const nth = (n) => n + (n % 100 > 10 && n % 100 < 14 ? 'th' : ['th', 'st', 'nd', 'rd'][n % 10] || 'th'); const secs = (ms) => (ms / 1000).toFixed(3);
  // What's on this phone for this puzzle: the tiles in the order they're lying, and which tile sits in each spot of the answer
  let T = { round: 0, tiles: [], spots: [], lock: 0, shownAt: 0, sending: false };
  function deal() {
    const r = S.room; if (!r.letters) return;
    if (T.round !== r.round_no || T.code !== r.code) {
      const late = serverNow() - r.starts_at; T = { round: r.round_no, code: r.code, tiles: [...r.letters].map((c, i) => ({ c, i })), spots: Array(r.letters.length).fill(null), lock: 0, shownAt: performance.now() - (late > 1500 ? late : 0), sending: false }; sfx.go();
    }
    if (r.first && !T.lock) {                              // the first letter is given: it goes in its place and stays there
      T.lock = 1; const k = T.spots.findIndex((s) => s !== null && T.tiles.find((t) => t.i === s).c === r.first); const have = T.spots[0];
      const free = T.tiles.find((t) => t.c === r.first && !T.spots.includes(t.i)); const use = k >= 0 ? T.spots[k] : free ? free.i : T.tiles.find((t) => t.c === r.first).i;
      if (k > 0) T.spots[k] = null; if (have !== use && have !== null && k !== 0) { const e = T.spots.indexOf(null, 1); T.spots[0] = null; if (e > 0) T.spots[e] = have; } T.spots[0] = use; if (r.cat !== 'first') { sfx.hint(); buzz(30); }
    }
  }
  const frozen = () => Math.max(0, (me().thaw || 0) - serverNow()); const open = () => { const m = me(); return S.room.phase === 'play' && !!S.room.letters && m.in_game && !m.got && !m.out && !T.sending && !frozen(); };

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      ${window.GNBox()}
      <div class="gn-sign">
      <p class="tagline">Same letters. Same second.<br>Who sees it first?</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      </div>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>Everyone gets the same <b>mixed-up letters or numbers</b> at the same moment, usually with a clue.</li>
          <li><b>Tap the tiles</b> to spell the answer. Fill the last spot and it's sent in. <b>⌫</b> takes back the last one, or tap any letter in your answer to take that one back.</li>
          <li>A wrong answer <b>freezes you for 4 seconds</b>. (Or the host can give everyone just one guess.)</li>
          <li>After 30 seconds, everybody gets the <b>first letter</b>.</li>
          <li>First to get it scores <b>5</b>, then <b>3</b>, <b>2</b>, and <b>1</b> for the rest. Once somebody has it, everyone else has 12 seconds left.</li>
          <li>Playing by yourself? Go ahead. It's good practice.</li>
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
    try { openLobby = await rpc('scram_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('scram_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('scram_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }




  // ------------------------------------------------------------------ pieces of the screen
  const title = () => { const r = S.room; return r.phase === 'lobby' ? 'Lobby' : r.phase === 'over' ? 'Game over' : `Puzzle ${r.round_no} of ${r.puzzles}`; };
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
        <div class="opt"><span>Puzzles</span>${seg('puzzles', r.puzzles, [[10, '10'], [15, '15'], [20, '20']])}</div>
        <div class="opt"><span>Guesses</span>${seg('one', r.one_guess, [[false, 'Keep trying'], [true, 'Just one']])}</div>
        <button class="btn primary" data-act="start">${n > 1 ? 'Start' : 'Practice alone'}</button>`
      : `<p class="dim center"><b>${r.puzzles}</b> puzzles · <b>${r.one_guess ? 'one guess each' : 'keep trying until you get it'}</b></p><p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start…</p>`}`;
  }

  const readyHtml = () => { const c = CAT[S.room.cat] || ['', '']; return `<div class="ready"><p class="eyebrow">Next up</p><i>${c[1]}</i><h1>${c[0]}</h1><p class="big-num" id="count"></p></div>`; };

  // The answer, one spot for each letter, with a gap between words
  function spotsHtml() {
    let k = 0; const shape = S.room.shape || []; const n = T.spots.length;
    return `<div class="spots" style="--n:${n + (shape.length - 1) * 0.6}">${shape.map((len) => `<div class="word">${Array.from({ length: len }, () => { const s = T.spots[k]; const t = s === null ? null : T.tiles.find((x) => x.i === s); const h = `<button class="spot ${t ? 'full' : ''} ${k === 0 && T.lock ? 'lock' : ''}" data-spot="${k}" ${t ? '' : 'tabindex="-1"'}>${t ? t.c : ''}</button>`; k++; return h; }).join('')}</div>`).join('')}</div>`;
  }
  const trayHtml = () => `<div class="tray ${T.tiles.length > 10 ? 'many' : ''}">${T.tiles.map((t) => `<button class="tile ${T.spots.includes(t.i) ? 'used' : ''}" data-tile="${t.i}">${t.c}</button>`).join('')}</div>`;
  const gotHtml = () => { const g = S.players.filter((p) => p.got || p.out); return g.map((p) => `<span class="g ${p.got ? 'yes' : 'no'}">${face(p)}<b>${p.got ? 'got it!' : 'is out'}</b></span>`).join(''); };
  function workHtml() {
    const m = me(); if (m.got) return `<div class="done"><h1>${esc(S.room.answer || '')}</h1><p>You got it in <b>${secs(m.ms || 0)}</b> seconds!</p></div>`;
    if (m.out) return `${spotsHtml()}<p class="dim center">That was your one guess. Watch the others sweat.</p>`; if (!m.in_game) return `${spotsHtml()}${trayHtml()}`;
    return `${spotsHtml()}${trayHtml()}<div class="keys"><button class="tool" data-act="shuffle">🔀 Shuffle</button><button class="tool" data-act="wipe">Clear</button><button class="tool back" data-act="rub" aria-label="Backspace">⌫</button></div>`;
  }

  const tilesOf = (a) => `<div class="ans" style="--n:${a.replace(/ /g, '').length + (a.split(' ').length - 1) * 0.6}">${a.split(' ').map((w) => `<div class="word">${[...w].map((c) => `<b>${c}</b>`).join('')}</div>`).join('')}</div>`;
  let holdUntil = 0;
  function showHtml() {
    const r = S.room; const res = r.result; let place = 0; const last = r.round_no >= r.puzzles; const any = res.rows.some((x) => x.ms !== null);
    return `<p class="eyebrow center">${esc(res.clue || CAT[res.cat][0])}</p>${tilesOf(res.answer)}${any ? '' : '<p class="dim center">Nobody got it!</p>'}
      <ul class="list ${res.rows.length > 6 ? 'tight' : ''}">${res.rows.map((x) => { const p = player(x.id); const got = x.ms !== null; if (got) place++; return `<li class="r ${got && place === 1 ? 'win' : ''} ${got ? '' : 'z'}">${face(p)}<span class="who">${esc(p.nickname)}${you(p)}</span><small>${got ? `${nth(place)} · ${secs(x.ms)} seconds` : p.out ? 'Guessed wrong' : "Didn't get it"}</small><b>${got ? '+' + x.gain : 0}</b><u>${p.score}</u></li>`; }).join('')}</ul>
      ${isHost() ? `<button class="btn primary" data-act="next" ${Date.now() < holdUntil ? 'disabled' : ''}>${last ? 'See who won' : 'Next puzzle'}</button>` : '<p class="dim center">Next one in a moment…</p>'}`;
  }

  function overHtml() {
    const list = [...inGame()].sort((a, b) => b.score - a.score); const best = list.length ? list[0].score : 0; const won = list.filter((p) => p.score === best && best > 0); const names = won.map((p) => (p.id === S.me ? 'You' : esc(p.nickname))); const solo = list.length === 1;
    return `<div class="boom"><p class="crown">${solo ? '🍳' : '👑'}</p><p class="eyebrow">${best} points</p><h1>${solo ? `${best / 5 | 0} of ${S.room.puzzles} solved` : !won.length ? 'Nobody scored!' : won.length === 1 ? `${names[0]} win${won[0].id === S.me ? '' : 's'}!` : `${names.slice(0, -1).join(', ')} and ${names[names.length - 1]} tie!`}</h1></div>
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
    const r = S.room; const on = r.phase === 'play' && !!r.letters; document.body.dataset.part = r.phase === 'play' ? (on ? 'work' : 'ready') : r.phase;
    const fresh = screen(`${document.body.dataset.part}:${r.round_no}`, `<div id="r-top"></div>${on ? '<div class="bar"><i id="bar"></i></div>' : ''}<section>${on ? `<div class="clue"><small>${CAT[r.cat][0]}</small><b>${esc(r.clue || (r.cat === 'first' ? 'It starts with ' + r.first : 'You\'re on your own'))}</b></div><div id="r-work"></div><p class="ice" id="ice"></p><div class="gs" id="r-got"></div>` : '<div id="r-main"></div>'}</section>`);
    patch('r-top', topbar());
    if (on) { deal(); patch('r-work', workHtml()); patch('r-got', gotHtml()); paintClock(); return; }
    if (fresh && r.phase === 'show') { holdUntil = Date.now() + 1000; setTimeout(render, 1050); }      // a tap meant for a tile can't skip the results
    patch('r-main', { lobby: lobbyHtml, play: readyHtml, show: showHtml, over: overHtml }[r.phase]()); paintClock();
  }

  // Clock work: 3, 2, 1, the time bar, and thawing out
  let lastN = 0; let lastSec = 0; let wasIced = false;
  function paintClock() {
    const r = S && S.room; if (!r || r.phase !== 'play') return; const now = serverNow();
    if (!r.letters) {
      const n = Math.max(1, Math.ceil((r.starts_at - now) / 1000)); const el = $('#count'); if (el) el.textContent = n; if (n !== lastN && now < r.starts_at) { lastN = n; sfx.beep(); }
      if (now >= r.starts_at && Date.now() - asked > 120) { asked = Date.now(); refresh(); } return;
    }
    lastN = 0; const left = Math.max(0, r.ends_at - now); const bar = $('#bar'); if (bar) { bar.style.transform = `scaleX(${Math.min(1, left / 60000)})`; bar.classList.toggle('low', left <= 12000); }
    const s = Math.ceil(left / 1000); if (s !== lastSec) { lastSec = s; if (s <= 5 && s > 0 && open()) sfx.tick(); }
    const f = frozen(); const ice = $('#ice'); if (ice) { const t = f && !me().got ? `Nope! Frozen for ${Math.ceil(f / 1000)}` : ''; if (ice.textContent !== t) ice.textContent = t; } document.body.classList.toggle('iced', f > 0 && !me().got); if (wasIced && !f) sfx.thaw(); wasIced = f > 0;
    if (((!r.first && now >= r.hint_at) || now > r.ends_at + 1500) && Date.now() - asked > 400) { asked = Date.now(); refresh(); }
  }
  setInterval(() => { if (S) paintClock(); }, 60);

  // ------------------------------------------------------------------ moving the tiles
  const redo = () => { regions['r-work'] = null; render(); };
  function put(i) {
    if (!open() || T.spots.includes(i)) return; const k = T.spots.indexOf(null); if (k < 0) return; T.spots[k] = i; sfx.tile(); buzz(8); redo(); if (!T.spots.includes(null)) send();
  }
  function rub() { for (let k = T.spots.length - 1; k >= (T.lock ? 1 : 0); k--) if (T.spots[k] !== null) { lift(k); return; } }      // backspace: the last letter comes off
  function lift(k) { if (!open() || T.spots[k] === null || (k === 0 && T.lock)) return; T.spots[k] = null; sfx.back(); redo(); }
  async function send() {
    const text = T.spots.map((s) => T.tiles.find((t) => t.i === s).c).join(''); const args = { p_round: T.round, p_text: text, p_ms: Math.round(performance.now() - T.shownAt) }; const round = T.round; T.sending = true;
    const res = await act('scram_guess', args) || await act('scram_guess', args);      // didn't get through: try once more
    if (T.round !== round) return; T.sending = false; if (!res) { redo(); return; }
    if (res.judge === 'right') { sfx.mine(); buzz([60, 40, 120]); } else { if (res.judge === 'wrong') { sfx.wrong(); buzz(120); const el = $('.spots'); if (el) { el.classList.add('shake'); await new Promise((d) => setTimeout(d, 420)); } } if (T.round === round) { T.spots = T.spots.map((s, k) => (k === 0 && T.lock ? s : null)); redo(); } }
  }
  addEventListener('keydown', (ev) => {                   // on a computer you can just type
    if (!S || S.room.phase !== 'play' || !S.room.letters || ev.ctrlKey || ev.metaKey || ev.altKey) return;
    if (ev.key === 'Backspace') { ev.preventDefault(); rub(); return; }
    const c = ev.key.toUpperCase(); if (!/^[A-Z0-9]$/.test(c)) return; const t = T.tiles.find((x) => x.c === c && !T.spots.includes(x.i)); if (t) put(t.i);
  });

  // ------------------------------------------------------------------ taps
  document.addEventListener('pointerdown', (ev) => { const t = ev.target.closest('[data-tile]'); if (t) { ev.preventDefault(); put(+t.dataset.tile); return; } const s = ev.target.closest('[data-spot]'); if (s) { ev.preventDefault(); lift(+s.dataset.spot); } });
  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled) return;
    const d = b.dataset;
    if (d.opt) { sfx.tap(); act('scram_set_options', d.opt === 'one' ? { p_one: d.val === 'true' } : { p_puzzles: Number(d.val) }); return; }
    switch (d.act) {
      case 'shuffle': sfx.back(); for (let i = T.tiles.length - 1; i > 0; i--) { const j = Math.floor(Math.random() * (i + 1)); [T.tiles[i], T.tiles[j]] = [T.tiles[j], T.tiles[i]]; } redo(); break;
      case 'rub': rub(); break;
      case 'wipe': if (open()) { sfx.back(); T.spots = T.spots.map((s, k) => (k === 0 && T.lock ? s : null)); redo(); } break;
      case 'start': sfx.tap(); act('scram_start_game', {}, b); break;
      case 'next': sfx.tap(); act('scram_next', {}, b); break;
      case 'again': sfx.tap(); act('scram_play_again', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'Scrambled', text: 'Join my Scrambled lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (d.sure) { rpc('scram_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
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
