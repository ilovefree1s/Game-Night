/* Euchre: game client.
   Two on two. The server (supabase/euchre/install.sql) deals, knows the rules and plays for the computer; each phone only ever gets its own cards. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `euch${params.get('p')}_` : 'euch_';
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
    cash: () => { [1319, 1568, 2093].forEach((f, k) => tone(f, k * 0.07, 0.16, 'sine', 0.12)); },
    fall: (k = 0) => { tone(900, k, 1.1, 'sine', 0.1, 120); tone(90, k + 1.1, 0.25, 'square', 0.08, 50); },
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
  const face = (p, cls = '') => (p.is_bot ? `<span class="face emp ${cls}">🤖</span>` : person(p, cls));
  const person = (p, cls = '') => `<span class="face ${cls}" data-n="${esc(p.nickname)}" style="--c:${COLORS[p.slot % 12]}">${esc((p.nickname || '?').trim().charAt(0).toUpperCase())}</span>`;
  function accept(state) {
    if (S && state.room.id === S.room.id && state.room.version < S.room.version) return;
    const prev = S;
    S = state; const off = state.now - Date.now(); offset = prev && Math.abs(off - offset) < 600 ? offset + (off - offset) * 0.12 : off;      // small wifi hiccups don't make the clock jump
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    if (window.GNSay) window.GNSay('euch', state, token);
    if (window.GNAway) window.GNAway('euch', state, (id) => rpc('gnaway_skip', { p_game: 'euch', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    react(prev, state);
    render();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('euch_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('euch-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'euch_pings', filter: `room_id=eq.${roomId}` }, refresh)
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
    if ((S && !['lobby', 'over'].includes(S.room.phase)) || beatNo % 3 === 0) refresh();
  }, 900);
  document.addEventListener('visibilitychange', () => { if (!document.hidden) refresh(); });
  window.addEventListener('online', refresh);

  async function act(fn, args = {}, btn) {
    if (btn) btn.disabled = true;
    try { const r = await rpc(fn, { p_code: code, p_token: token, ...args }); accept(r); return r; }
    catch (e) { toast(e.message); refresh(); return null; }
    finally { if (btn && btn.isConnected) btn.disabled = false; }
  }

  const seatOf = (st) => { const p = st.players.find((x) => x.id === st.me); return p && p.in_game ? p.seat : null; };
  function react(prev, next) {
    const a = prev && prev.room; const b = next.room; if (!a || a.id !== b.id) return; const m = seatOf(next); const team = m === null || m === undefined ? 0 : m % 2;
    if (b.phase === 'play' && a.hand_no !== b.hand_no) { [0, 0.09, 0.18, 0.27, 0.36].forEach((k) => tone(300, k, 0.05, 'triangle', 0.09, 420)); }
    if (b.trick.length > (a.trick_no === b.trick_no ? a.trick.length : 0)) { const c = b.trick[b.trick.length - 1]; if (c.s !== m) sfx.other(); }
    if (b.step === 'trick' && a.step !== 'trick') { if (b.turn % 2 === team) sfx.yes(2); else sfx.dud(0.1); }
    if (b.trump && !a.trump) sfx.go();
    if (b.step === 'score' && a.step !== 'score') { if (b.last.team === team) sfx.cash(); else sfx.up(); }
    const yours = (r) => ['order', 'name', 'discard', 'card'].includes(r.step) && r.turn === m && m !== null; if (yours(b) && (!yours(a) || a.step !== b.step || a.trick_no !== b.trick_no)) { sfx.ding(0.1); buzz(40); }
    if (b.phase === 'over' && a.phase !== 'over') sfx.win();
  }

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      ${window.GNBox()}
      <div class="gn-sign">
      <p class="tagline">Two on two. Call it, or get euchred.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      </div>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>You and the person <b>across from you</b> are partners. Everyone gets 5 cards, 9s up to aces.</li>
          <li>One card gets turned up. Going around, say <b>yes</b> to make that suit trump (the dealer picks the card up and puts one back), or <b>pass</b>. If everyone passes, you go around again and can name any other suit.</li>
          <li><b>The jack of trump is the best card.</b> The other jack the same color is second best, and counts as trump. They're called bowers.</li>
          <li>Highest card takes the trick, and trump beats everything. You have to follow the suit that was led if you can. Cards you can't play go dark.</li>
          <li>Called it and took 3 or 4 tricks: <b>1 point</b>. All 5: <b>2 points</b>. Fewer than 3 and you're <b>euchred</b>: the other team gets 2.</li>
          <li><b>Go alone</b> and your partner sits out. Take all 5 by yourself for <b>4 points</b>.</li>
          <li>First team to 10 wins. Computer players fill any empty seats.</li>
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
    try { openLobby = await rpc('euch_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('euch_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('euch_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }

  // ------------------------------------------------------------------ pieces of the screen
  const SUIT = { s: '♠', h: '♥', d: '♦', c: '♣' }; const SNAME = { s: 'spades', h: 'hearts', d: 'diamonds', c: 'clubs' }; const RANK = { T: '10' }; const MATE = { h: 'd', d: 'h', s: 'c', c: 's' }; const RNAME = { 9: '9', T: '10', J: 'Jack', Q: 'Queen', K: 'King', A: 'Ace' };
  const red = (u) => u === 'h' || u === 'd'; const sym = (u) => `<span class="su ${red(u) ? 'rd' : ''}">${SUIT[u]}</span>`;
  const isLeft = (c, t) => t && c[0] === 'J' && c[1] === MATE[t]; const suitOf = (c, t) => (isLeft(c, t) ? t : c[1]);
  const card = (c, cls = '', attr = '', tag = 'div') => { const t = S.room.trump; return `<${tag} class="k ${red(c[1]) ? 'rd' : ''} ${cls}" ${attr} aria-label="${RNAME[c[0]]} of ${SNAME[c[1]]}${isLeft(c, t) ? `, counts as ${SNAME[t]}` : ''}"><b>${RANK[c[0]] || c[0]}</b><i>${SUIT[c[1]]}</i><u>${SUIT[c[1]]}</u>${isLeft(c, t) ? `<em class="${red(t) ? 'rd' : ''}">${SUIT[t]}</em>` : ''}</${tag}>`; };
  const mySeat = () => seatOf(S); const playing = () => mySeat() !== null && mySeat() !== undefined; const base = () => (playing() ? mySeat() : 0); const rel = (x) => (x - base() + 4) % 4; const at = (x) => S.players.find((p) => p.seat === x && (p.in_game || S.room.phase === 'lobby'));
  const nick = (x) => { const p = at(x); return esc(p ? p.nickname : 'Someone'); }; const You = (x) => (playing() && x === mySeat() ? 'You' : nick(x)); const mineTeam = () => base() % 2;
  const teamName = (t) => (playing() ? (t === mineTeam() ? 'Us' : 'Them') : `${nick(t)} & ${nick(t + 2)}`); const auto = (p) => p && (p.is_bot || p.gone || p.skipped); const myTurn = () => playing() && S.room.turn === mySeat();
  const sitsOut = (x) => S.room.alone && S.room.maker !== null && x === (S.room.maker + 2) % 4; const tricksOf = (t) => S.room.won[t] + S.room.won[t + 2];
  const title = () => { const r = S.room; if (r.phase === 'lobby') return 'Lobby'; if (r.phase === 'over') return 'Game over'; const a = mineTeam(); return `<span class="sc"><span class="us">${playing() ? 'Us' : esc(nick(0).slice(0, 7))} <b>${r.score[a]}</b></span><span class="th"><b>${r.score[1 - a]}</b> ${playing() ? 'Them' : esc(nick(1).slice(0, 7))}</span></span>`; };
  const topbar = () => `<header class="topbar">
    <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
    <div class="title">${title()}</div>
    <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
  </header>`;
  const seg = (name, cur, opts) => `<div class="seg" role="group">${opts.map(([v, label]) => `<button class="${String(cur) === String(v) ? 'on' : ''}" data-opt="${name}" data-val="${v}" aria-pressed="${String(cur) === String(v)}">${label}</button>`).join('')}</div>`;

  function lobbyHtml() {
    const r = S.room; const host = isHost(); const me_ = me(); const b0 = me_.seat === null || me_.seat === undefined ? 0 : me_.seat; const people = S.players.filter((p) => p.seat !== null && p.seat !== undefined).length; const watch = S.players.filter((p) => p.seat === null || p.seat === undefined);
    const chair = (x) => { const p = at(x); const w = ['dn', 'lf', 'up', 'rt'][(x - b0 + 4) % 4]; const mine = p && p.id === S.me; return `<button class="ch ${w} t${(x - b0 + 4) % 2}" data-sit="${x}" ${mine ? 'disabled' : ''}>${p ? face(p) : '<span class="face emp">🤖</span>'}<span>${p ? (mine ? 'You' : esc(p.nickname)) : 'Computer'}</span>${p && p.id === r.host_id ? '<small>Host</small>' : ''}${p && !p.connected ? '<small>away</small>' : ''}</button>`; };
    return `${window.GNBox()}<p class="eyebrow">Lobby open</p>
      <h1>${host ? 'Get everyone in' : "You're in"}</h1>
      <p class="dim">Everyone else opens this page and taps <b>Join lobby</b>. The person across from you is your partner.</p>
      <button class="link" data-act="share">Share the link</button>
      <div class="tb lob">${[0, 1, 2, 3].map(chair).join('')}<p>Tap a seat<br>to move there</p></div>
      ${watch.length ? `<p class="dim center">Watching: ${watch.map((p) => (p.id === S.me ? 'you' : esc(p.nickname))).join(', ')}</p>` : ''}
      ${host ? `${people > 1 ? '<button class="btn" data-act="mix">Mix up the teams</button>' : ''}
        <div class="opt"><span>Play to</span>${seg('goal', r.goal, [[5, '5 points'], [10, '10 points']])}</div>
        <div class="opt"><span>If everyone passes twice</span>${seg('stick', r.stick, [[true, 'Dealer has to call'], [false, 'Deal again']])}</div>
        <button class="btn primary" data-act="start">${people > 1 ? 'Deal the cards' : 'Practice alone'}</button>${people < 4 ? `<p class="dim center">${4 - people === 1 ? 'A computer player takes the empty seat.' : 'Computer players take the empty seats.'}</p>` : ''}`
      : `<p class="dim center">To ${r.goal} points. Waiting for <b>${esc(player(r.host_id).nickname)}</b> to deal…</p>`}`;
  }

  // Who said what, next to their picture
  function tagOf(x) {
    const r = S.room; const b = r.bids[x];
    if (r.trump) { if (r.maker === x) return `<em class="call">${r.alone ? 'Alone' : 'Called'} ${sym(r.trump)}</em>`; if (sitsOut(x)) return '<em>Sitting out</em>'; return ''; }
    if (r.step === 'name' || r.step === 'redeal') return b === 'pass2' ? '<em>Passed</em>' : ''; return b ? '<em>Passed</em>' : '';
  }
  function tableHtml() {
    const r = S.room; const who = [0, 1, 2, 3].filter((x) => !playing() || x !== mySeat()); const last = r.trick.length - 1;
    const seat = (x) => { const p = at(x); if (!p) return ''; const w = ['dn', 'lf', 'up', 'rt'][rel(x)]; return `<div class="s ${w} t${rel(x) % 2} ${r.turn === x && r.step !== 'trick' ? 'go' : ''} ${sitsOut(x) ? 'sit' : ''}">${face(p)}${r.dealer === x ? '<i class="dl" aria-label="Dealer">D</i>' : ''}<span>${esc(p.nickname)}</span>${tagOf(x) || (p.gone ? '<em>Left</em>' : p.skipped || !p.connected ? '<em>Away</em>' : '')}</div>`; };
    const trick = r.trick.map((c, i) => `<div class="pl ${['dn', 'lf', 'up', 'rt'][rel(c.s)]} ${i === last && r.step === 'card' ? 'new' : ''} ${r.step === 'trick' ? (c.s === r.turn ? 'win' : 'lost') + ' to' + ['dn', 'lf', 'up', 'rt'][rel(r.turn)] : ''}">${card(c.c)}</div>`).join('');
    const mid = r.up ? `<div class="mid ${r.step === 'order' ? '' : 'down'}">${card(r.up, 'big')}${r.step === 'order' ? '' : '<p>Turned down</p>'}</div>` : r.step === 'deal' ? `<div class="mid"><h2>${r.dealer === base() && playing() ? 'You deal' : `${nick(r.dealer)} deals`}</h2></div>` : trick;
    return `<div class="tb ${playing() ? '' : 'wat'}">${r.trump ? `<div class="tr">Trump<b>${sym(r.trump)}</b></div>` : ''}${playing() && r.dealer === mySeat() ? '<div class="yd"><i class="dl">D</i> You deal</div>' : ''}${who.map(seat).join('')}${mid}</div>`;
  }
  const ORDER = { s: 0, h: 1, c: 2, d: 3 }; const POW = '9TJQKA';
  const sorted = (h) => { const t = S.room.trump; const v = (c) => (t && suitOf(c, t) === t ? 100 : 0) - ORDER[suitOf(c, t)] * 20 + (t && c === 'J' + t ? 15 : isLeft(c, t) ? 14 : POW.indexOf(c[0])); return [...h].sort((a, b) => v(b) - v(a)); };
  function handHtml() {
    const r = S.room; const list = sorted(r.hand || []).filter((c) => c !== laid); const n = list.length; const pick = myTurn() && !laid && (r.step === 'card' || r.step === 'discard'); const ok = r.step === 'card' ? r.legal || [] : list;
    return `<div class="hd n${n} ${pick ? 'pick' : ''} ${sitsOut(mySeat()) ? 'sit' : ''}">${list.map((c, i) => { const f = i - (n - 1) / 2; const can = pick && ok.includes(c); return `<div style="--r:${f * 4.5}deg;--y:${Math.round(f * f * 3.2)}px">${card(c, pick ? (can ? 'can' : 'no') : '', `data-card="${c}" ${can ? '' : 'disabled'}`, 'button')}</div>`; }).join('')}</div>`;
  }
  function talkHtml() {
    const r = S.room; const t = r.turn; const p = t === null || t === undefined ? null : at(t); const partner = playing() ? (mySeat() + 2) % 4 : -1; const count = r.trump ? `<p class="cnt"><span class="us">${esc(teamName(mineTeam()))} <b>${tricksOf(mineTeam())}</b></span> tricks <span class="th"><b>${tricksOf(1 - mineTeam())}</b> ${esc(teamName(1 - mineTeam()))}</span></p>` : '';
    if (!playing()) { const free = S.players.filter((x) => x.in_game && x.seat !== null && (x.is_bot || x.gone)); return `${count}<p class="say">${p && r.step !== 'trick' ? `${esc(p.nickname)}'s turn` : 'You\'re watching'}</p>${free.map((x) => `<button class="btn sec" data-sit="${x.seat}">Take ${esc(x.nickname)}'s seat</button>`).join('')}`; }
    if (r.step === 'deal') return '<p class="say">Dealing…</p>'; if (r.step === 'redeal') return '<p class="say">Everybody passed. New deal!</p>';
    if (r.step === 'trick') return `${count}<p class="say">${t === mySeat() ? 'You take it!' : `${nick(t)} takes it`}</p>`;
    if (sitsOut(mySeat())) return `${count}<p class="say">${nick(partner)} is going alone. Sit back.</p>`;
    if (!myTurn()) return `${count}<p class="say">${p && !auto(p) && !p.connected ? `${esc(p.nickname)} is away. Waiting…` : `${esc(p ? p.nickname : '')} is ${r.step === 'order' ? 'deciding' : r.step === 'name' ? 'picking a suit' : r.step === 'discard' ? 'putting one back' : 'up'}…`}</p>`;
    if (laid) return `${count}<p class="say">&nbsp;</p>`;
    if (held) return held.sent ? '<p class="say">&nbsp;</p>' : `<p class="say">${held.say}</p><button class="btn sec undo" data-act="undo"><i></i><span>↩ Undo</span></button><p class="say sm">Nobody sees it until the bar runs out.</p>`;
    const tog = `<button class="al ${solo ? 'on' : ''}" data-act="solo" role="switch" aria-checked="${solo}"><i></i>Go alone</button>`;
    if (r.step === 'order') { const d = r.dealer; const u = r.up[1];
      return `<p class="say sm">${d === mySeat() ? 'You get this card if you say yes.' : d === partner ? `${nick(d)}, your partner, would get it.` : `Careful: ${nick(d)} is on the other team.`}</p><div class="two"><button class="btn primary" data-act="order">${SUIT[u]} ${d === mySeat() ? 'Pick it up' : 'Order it up'}</button><button class="btn sec" data-act="pass">Pass</button></div>${tog}`; }
    if (r.step === 'name') { const stuck = r.stick && r.dealer === mySeat();
      return `<p class="say sm">${stuck ? "You're the dealer, so you have to call it." : 'Name a suit, or pass.'}</p><div class="four">${['s', 'h', 'c', 'd'].map((u) => `<button class="${want === u ? 'on' : ''} ${red(u) ? 'rd' : ''}" data-suit="${u}" ${u === r.up[1] ? 'disabled' : ''} aria-label="${SNAME[u]}">${SUIT[u]}</button>`).join('')}</div><div class="two"><button class="btn primary" data-act="name" ${want ? '' : 'disabled'}>${want ? `Call ${SNAME[want]}` : 'Tap a suit'}</button>${stuck ? '' : '<button class="btn sec" data-act="pass">Pass</button>'}</div>${tog}`; }
    if (r.step === 'discard') return '<p class="say">You picked it up. Tap a card to <b>put back</b>.</p>';
    const led = r.trick.length ? suitOf(r.trick[0].c, r.trump) : null; const must = led && (r.hand || []).some((c) => suitOf(c, r.trump) === led);
    return `${count}<p class="say">Your turn. ${led ? (must ? `You have to follow ${sym(led)}` : `No ${sym(led)}? Play anything.`) : 'Lead anything you want.'}</p>`;
  }
  const playHtml = () => `${tableHtml()}${playing() ? handHtml() : ''}<div class="talk">${talkHtml()}</div>`;

  function scoreHtml() {
    const r = S.room; const l = r.last; const us = mineTeam(); const good = l.team === us; const maker = playing() && l.maker % 2 === us; const bar = (t, c) => `<div class="sbar ${c}"><span>${esc(teamName(t))}</span><i>${Array.from({ length: r.goal }, (_, i) => `<u class="${i < r.score[t] ? 'on' : ''} ${t === l.team && i < r.score[t] && i >= r.score[t] - l.pts ? 'nw' : ''}"></u>`).join('')}</i><b>${r.score[t]}</b></div>`;
    const head = !l.made ? (playing() ? (maker ? "You got euchred!" : 'You euchred them!') : 'Euchred!') : l.alone && l.n === 5 ? `${You(l.maker)} did it alone!` : l.n === 5 ? (playing() ? (good ? 'You took all 5!' : 'They took all 5') : 'All 5!') : playing() ? (good ? 'You made it!' : 'They made it') : 'Made it';
    const wait = S.players.filter((p) => p.in_game && p.seat !== null && !auto(p) && !p.ok); const done = Math.max(...r.score) >= r.goal;
    return `<div class="tb res"><h1>${head}</h1><p>${You(l.maker)} called ${sym(l.trump)}${l.alone ? ' and went alone' : ''}</p><div class="tk"><div class="us"><b>${tricksOf(us)}</b><span>${playing() ? 'Your tricks' : esc(teamName(us))}</span></div><div class="th"><b>${tricksOf(1 - us)}</b><span>${playing() ? 'Their tricks' : esc(teamName(1 - us))}</span></div></div><h2>+${l.pts} for ${playing() ? (good ? 'you' : 'them') : esc(teamName(l.team))}</h2>${bar(us, 'us')}${bar(1 - us, 'th')}</div>
      ${playing() ? `<button class="btn primary" data-act="ok" ${me().ok ? 'disabled' : ''}>${me().ok ? `Waiting for ${wait.map((p) => esc(p.nickname)).join(', ') || 'the deal'}…` : done ? 'See who won' : 'Next hand'}</button>` : ''}<div class="cdn thin"><i id="cdn"></i></div>`;
  }
  function overHtml() {
    const r = S.room; const w = r.winner; const us = mineTeam(); const pair = (t) => [t, t + 2].map((x) => { const p = at(x); return p ? `<div>${face(p, 'big')}<b>${p.id === S.me ? 'You' : esc(p.nickname)}</b></div>` : ''; }).join('<i>&</i>');
    return `<div class="tb res"><p class="eyebrow">${r.score[w]} to ${r.score[1 - w]}</p><h1>${playing() ? (w === us ? 'You win!' : 'They win') : 'We have winners'}</h1><div class="vs">${pair(w)}</div><p class="ls">Beat ${[1 - w, 3 - w].map((x) => (at(x) ? (at(x).id === S.me ? 'you' : nick(x)) : '')).join(' & ')} in ${r.hand_no} hands</p></div>
      ${isHost() ? `<button class="btn primary" data-act="again" ${Date.now() < holdUntil ? 'disabled' : ''}>Play again</button>` : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start another…</p>`}`;
  }

  let holdUntil = 0;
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
    const r = S.room; const part = r.phase === 'play' && r.step === 'score' ? 'score' : r.phase; document.body.dataset.part = part;
    const key = `${r.hand_no}:${r.step}:${r.turn}:${r.trick_no}`; if (key !== asking) { asking = key; want = null; solo = false; clearTimeout(heldT); held = null; } if (laid && !(r.hand || []).includes(laid)) laid = null;
    const fresh = screen(part, '<div id="r-top"></div><section><div id="r-main"></div></section>');
    if (fresh && part === 'over') { holdUntil = Date.now() + 1000; setTimeout(render, 1050); }
    patch('r-top', topbar()); patch('r-main', { lobby: lobbyHtml, play: playHtml, score: scoreHtml, over: overHtml }[part]()); paintClock();
  }

  // Clock work: nudging the server when a computer player is up or a step is over
  let asking = ''; let want = null; let solo = false; let laid = null; let held = null; let heldT = 0;
  function paintClock() {
    const r = S && S.room; if (!r || r.phase !== 'play' || !r.phase_ends_at) return; const left = r.phase_ends_at - serverNow();
    const b = $('#cdn'); if (b) b.style.transform = `scaleX(${Math.max(0, Math.min(1, left / 12000))})`;
    const due = !['order', 'name', 'discard', 'card'].includes(r.step) || auto(at(r.turn)); if (due && left <= -20 && Date.now() - asked > 350) { asked = Date.now(); refresh(); }
  }
  setInterval(() => { if (S) paintClock(); }, 60);

  // ------------------------------------------------------------------ taps
  const doIt = (what, more = {}, btn) => act('euch_act', { p_do: what, ...more }, btn);
  // Calls and passes wait 3 seconds on this phone first, so a wrong tap can be undone. Leaving the screen sends it right away.
  const UNDO = 3000;
  function hold(what, more, say) { clearTimeout(heldT); held = { what, more, say, at: Date.now() }; heldT = setTimeout(sendHeld, UNDO); render(); }
  async function sendHeld() { clearTimeout(heldT); const h = held; if (!h || h.sent) return; if (!S || !myTurn()) { held = null; render(); return; } h.sent = true; render(); await doIt(h.what, h.more); if (held === h) held = null; render(); }
  document.addEventListener('visibilitychange', () => { if (document.hidden) sendHeld(); });
  document.addEventListener('click', async (ev) => {
    const b = ev.target.closest('[data-card]'); if (!b || b.disabled || laid || !myTurn()) return; const c = b.dataset.card; const toss = S.room.step === 'discard';
    laid = c; sfx.key(); buzz(15); render(); await doIt(toss ? 'toss' : 'play', { p_card: c }); laid = null; render();
  });
  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled) return;
    const d = b.dataset;
    if (d.opt) { sfx.tap(); act('euch_set_options', d.opt === 'goal' ? { p_goal: Number(d.val) } : { p_stick: d.val === 'true' }); return; }
    if (d.sit) { sfx.tap(); act('euch_sit', { p_seat: Number(d.sit) }, b); return; }
    if (d.suit) { sfx.tap(); want = d.suit; render(); return; }
    switch (d.act) {
      case 'pass': sfx.back(); hold('pass', {}, 'You passed.'); break;
      case 'undo': if (held && !held.sent && Date.now() - held.at > 350) { clearTimeout(heldT); held = null; sfx.back(); render(); } break;
      case 'order': sfx.tap(); hold('order', { p_alone: solo }, `${S.room.dealer === mySeat() ? 'You picked it up' : 'You ordered it up'}${solo ? ', alone' : ''}. ${sym(S.room.up[1])} is trump.`); break;
      case 'name': if (want) { sfx.tap(); hold('name', { p_suit: want, p_alone: solo }, `You called ${sym(want)}${solo ? ', alone' : ''}.`); } break;
      case 'solo': solo = !solo; sfx.tap(); render(); break;
      case 'ok': sfx.tap(); doIt('ok', {}, b); break;
      case 'mix': sfx.tap(); act('euch_set_options', { p_mix: true }, b); break;
      case 'start': sfx.tap(); act('euch_start_game', {}, b); break;
      case 'again': sfx.tap(); act('euch_play_again', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'Euchre', text: 'Join my Euchre lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (d.sure) { rpc('euch_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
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
