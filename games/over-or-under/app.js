/* Over or Under: game client.
   All rules, scoring and timers live in the database (supabase/over-or-under/schema.sql).
   This file only draws whatever state the server hands back and sends the player's taps. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `ou${params.get('p')}_` : 'ou_';   // ?p=2 lets one browser act as a second player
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

  const AVATARS = ['🦊', '🐼', '🐸', '🦁', '🐙', '🦄', '🐵', '🐧', '🐯', '🐨', '🦉', '🐷', '🐶', '🐱', '🐻', '🦖', '🐢', '🦋', '🐝', '🦀'];
  const COLORS = ['#ff6b35', '#2ec4b6', '#8ac926', '#ffca3a', '#b388ff', '#ff5d8f', '#4cc9f0', '#f9844a', '#90be6d', '#f72585',
    '#43aa8b', '#ffd166', '#7b9cff', '#ef476f', '#06d6a0', '#ff9f1c', '#c77dff', '#48bfe3', '#e9c46a', '#fb6f92'];
  const WAGERS = [[100, 'Safe'], [200, 'Confident'], [300, 'All In']];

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
  const fmt = (n, unit) => {
    n = Number(n);
    if (!unit && Number.isInteger(n) && n >= 1000 && n <= 2100) return String(n);   // years read better without a comma
    return n.toLocaleString('en-US', { maximumFractionDigits: 4 });
  };
  const plural = (n, w) => `${n} ${w}${n === 1 ? '' : 's'}`;

  // ------------------------------------------------------------------ sound
  let muted = store.get('muted') === '1';
  if (window.GNAudio) window.GNAudio.mute(muted);
  let actx = null;
  function tone(freq, start, dur, type = 'triangle', vol = 0.12) {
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
    tap: () => tone(520, 0, 0.07, 'square', 0.05),
    tick: () => tone(880, 0, 0.06, 'square', 0.05),
    lock: () => { tone(440, 0, 0.09); tone(660, 0.08, 0.14); },
    round: () => { tone(392, 0, 0.12); tone(523, 0.1, 0.12); tone(659, 0.2, 0.2); },
    drum: () => { for (let i = 0; i < 14; i++) tone(180 + i * 12, i * 0.1, 0.08, 'sawtooth', 0.04); },
    good: () => { [523, 659, 784, 1047].forEach((f, i) => tone(f, i * 0.09, 0.2)); },
    bad: () => { tone(300, 0, 0.2, 'sawtooth', 0.07); tone(220, 0.18, 0.35, 'sawtooth', 0.07); },
    fanfare: () => { [523, 523, 523, 659, 784, 1047].forEach((f, i) => tone(f, i * 0.13, 0.28, 'triangle', 0.14)); },
  };

  // ------------------------------------------------------------------ confetti
  const cv = $('#confetti'); const cx = cv.getContext('2d');
  let bits = []; let confettiRaf = 0;
  function confetti(count = 160) {
    if (window.matchMedia('(prefers-reduced-motion: reduce)').matches) return;
    cv.width = innerWidth; cv.height = innerHeight;
    for (let i = 0; i < count; i++) {
      bits.push({ x: Math.random() * cv.width, y: -20 - Math.random() * cv.height * 0.4, vx: (Math.random() - 0.5) * 5,
        vy: 2 + Math.random() * 4, s: 5 + Math.random() * 7, r: Math.random() * 6, vr: (Math.random() - 0.5) * 0.3,
        c: COLORS[(Math.random() * COLORS.length) | 0] });
    }
    cancelAnimationFrame(confettiRaf);
    const step = () => {
      cx.clearRect(0, 0, cv.width, cv.height);
      bits = bits.filter((b) => b.y < cv.height + 30);
      for (const b of bits) {
        b.x += b.vx; b.y += b.vy; b.vy += 0.04; b.r += b.vr;
        cx.save(); cx.translate(b.x, b.y); cx.rotate(b.r); cx.fillStyle = b.c;
        cx.fillRect(-b.s / 2, -b.s / 4, b.s, b.s / 2); cx.restore();
      }
      if (bits.length) confettiRaf = requestAnimationFrame(step); else cx.clearRect(0, 0, cv.width, cv.height);
    };
    step();
  }

  // ------------------------------------------------------------------ toast
  let toastTimer = 0;
  function toast(msg) {
    const t = $('#toast'); t.textContent = msg; t.classList.add('show');
    clearTimeout(toastTimer); toastTimer = setTimeout(() => t.classList.remove('show'), 3200);
  }

  // ------------------------------------------------------------------ state + sync
  let S = null;                       // latest state from the server
  let code = store.get('code');       // room we are in (if any)
  let local = { screen: 'menu' };     // menu | create | join | settings (when not driven by server state)
  let offset = 0;                     // server clock minus this phone's clock
  let busy = false; let again = false; let offline = false;
  let channel = null; let wager = 100;

  const me = () => S && S.players.find((p) => p.id === S.me);
  const player = (id) => S.players.find((p) => p.id === id) || { nickname: 'Someone', slot: 0, score: 0 };
  const isHost = () => S && S.room.host_id === S.me;
  const inHotSeat = () => S && S.room.hot_seat_id === S.me;
  const serverNow = () => Date.now() + offset;

  function accept(state) {
    if (S && state.room.id === S.room.id && state.room.version < S.room.version) return;   // stale reply
    const prev = S;
    S = state; offset = state.now - Date.now();
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    if (window.GNSay) window.GNSay('ou', state, token);
    if (window.GNAway) window.GNAway('ou', state, (id) => rpc('gnaway_skip', { p_game: 'ou', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    onTransition(prev, state);
    render();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('ou_get_state', { p_code: code, p_token: token }));
      setOffline(false);
    } catch (e) {
      if (/not in this room|no longer exists/i.test(e.message)) { leaveLocal(); toast(e.message); } else setOffline(true);
    } finally {
      busy = false;
      if (again) { again = false; refresh(); }
    }
  }

  function setOffline(v) {
    if (offline === v) return;
    offline = v; document.body.classList.toggle('offline', v);
  }

  function subscribe(roomId) {
    if (!sb || (channel && channel.roomId === roomId)) return;
    if (channel) sb.removeChannel(channel);
    channel = sb.channel('ou-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'ou_pings', filter: `room_id=eq.${roomId}` }, refresh)
      .subscribe();
    channel.roomId = roomId;
  }

  function leaveLocal() {
    if (channel && sb) { sb.removeChannel(channel); channel = null; }
    S = null; code = null; store.set('code', null);
    local = { screen: 'menu' }; lastKey = ''; render();
  }

  // Realtime nudges us instantly; this poll is the heartbeat and the safety net.
  setInterval(refresh, 2500);
  document.addEventListener('visibilitychange', () => { if (!document.hidden) refresh(); });
  window.addEventListener('online', refresh);

  async function act(fn, args = {}, btn) {
    if (btn) btn.disabled = true;
    try {
      accept(await rpc(fn, { p_code: code, p_token: token, ...args }));
      return true;
    } catch (e) {
      toast(e.message); refresh(); return false;
    } finally {
      if (btn && btn.isConnected) btn.disabled = false;
    }
  }

  function onTransition(prev, next) {
    const a = prev && prev.room; const b = next.room;
    if (a && a.phase === b.phase && a.round_no === b.round_no && a.match_no === b.match_no) return;
    if (b.phase === 'guess') { wager = 100; sfx.round(); }
    if (b.phase === 'vote') sfx.lock();
    if (b.phase === 'final') { sfx.fanfare(); confetti(260); }
  }

  // ------------------------------------------------------------------ timer
  let lastSecond = null; let lastZeroPoke = 0;
  function tickTimer() {
    requestAnimationFrame(tickTimer);
    const el = $('.timer'); if (!el || !S || !S.room.phase_ends_at) return;
    const total = Number(el.dataset.total) * 1000;
    const left = Math.max(0, S.room.phase_ends_at - serverNow());
    const secs = Math.ceil(left / 1000);
    $('.timer-fill', el).style.transform = `scaleX(${Math.min(1, left / total)})`;
    const num = $('.timer-num', el);
    if (num.textContent !== String(secs)) num.textContent = secs;
    el.classList.toggle('urgent', secs <= 5);
    if (secs !== lastSecond) {
      if (secs <= 5 && secs > 0 && el.dataset.tick === '1') sfx.tick();
      lastSecond = secs;
    }
    if (left <= 0 && Date.now() - lastZeroPoke > 700) { lastZeroPoke = Date.now(); refresh(); }   // ask the server to move on
  }
  requestAnimationFrame(tickTimer);

  const timerHtml = (total, tick = true) => `
    <div class="timer" data-total="${total}" data-tick="${tick ? 1 : 0}">
      <div class="timer-track"><div class="timer-fill"></div></div><div class="timer-num"></div>
    </div>`;

  // ------------------------------------------------------------------ shared bits of UI
  const avatar = (p, cls = '') => `<span class="avatar ${cls}" style="--c:${COLORS[p.slot % 20]}">${AVATARS[p.slot % 20]}</span>`;
  const nameTag = (p) => `<span class="name">${esc(p.nickname)}${p.id === S.me ? ' <em>(you)</em>' : ''}</span>`;

  function topbar() {
    const r = S.room; const m = me();
    return `<header class="topbar">
      <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
      <div class="round-pill">${r.phase === 'lobby' ? '<b>Lobby</b>' : r.phase === 'final' ? '<b>Game over</b>' : `Round <b>${r.round_no}</b> of ${r.rounds}${r.double_round ? ' <span class="x2">2× points</span>' : ''}`}</div>
      <div class="top-right">
        ${r.phase !== 'lobby' && m ? `<span class="chip score">${m.score.toLocaleString()}</span>` : ''}
        <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
      </div></header>`;
  }

  const questionCard = (extra = '') => `
    <section class="q-card">
      <div class="q-cat">${esc(S.question.category)}</div>
      <h2 class="q-text">${esc(S.question.text)}</h2>${extra}
    </section>`;

  // ------------------------------------------------------------------ screens (not in a room)
  let openLobby = null;               // { code, host, players, phase } when someone has a lobby open

  function menuScreen() {
    return { key: 'menu', html: `
      <section class="menu">
        <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      ${window.GNBox()}
      <div class="gn-sign">
      <p class="tagline">One player guesses the number.<br>Everyone else calls it.</p>
        <form id="menu-form" autocomplete="off">
          ${nameField()}
          <button class="btn primary big" id="main-btn" type="submit">Create lobby</button>
        </form>
        <p class="lobby-info" id="lobby-info">&nbsp;</p>
        <button class="chip fresh" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      </div>
        <details class="how"><summary>How to play</summary>
          <ol><li>Each round one player sits in the <b>Hot Seat</b> and guesses a number.</li>
          <li>Everyone else votes: is the real answer <b>OVER</b> or <b>UNDER</b> that guess? Or is it <b>SPOT ON</b>, exactly right?</li>
          <li>Think you know it? Tap <b>I know it</b> and type the real answer instead. Exactly right is <b>+300</b>, wrong is <b>−200</b>.</li>
          <li>Right calls score 100. A close Hot Seat guess scores too: 500 for exact, 300 within 5%, 200 within 10%. For years, it's 300 within 2 years and 200 within 5.</li></ol>
        </details>
        <button class="chip sound-toggle" data-act="mute">${muted ? '🔇 Sound off' : '🔊 Sound on'}</button>
      </section>`,
      mount() {
        paintMenu(); checkLobby();
        
        $('#menu-form').addEventListener('submit', (ev) => { ev.preventDefault(); enter(false); });
      } };
  }

  // Updates the menu in place so typing a name is never interrupted.
  function paintMenu() {
    const btn = $('#main-btn'); if (!btn) return;
    const info = $('#lobby-info'); const fresh = $('#fresh-btn');
    if (openLobby) {
      const n = openLobby.players.length;
      btn.textContent = openLobby.phase === 'lobby' ? 'Join lobby' : 'Join game in progress';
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
    try { openLobby = await rpc('ou_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
    return openLobby;
  }
  setInterval(() => { if (!S && !document.hidden) checkLobby(); }, 3000);

  // Join the open lobby, or create one if there is none (or the player asked for a fresh one).
  async function enter(forceNew) {
    const input = $('#nick-in'); const nickname = input.value.trim();
    if (!nickname) { toast('Type your name first.'); input.focus(); return; }
    saveName(nickname); renaming = false;
    const btn = $('#main-btn'); btn.disabled = true;
    try {
      const lobby = forceNew ? null : await checkLobby();
      const state = lobby
        ? await rpc('ou_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('ou_create_room', { p_nickname: nickname, p_token: token });
      sfx.good(); S = null; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }

  // ------------------------------------------------------------------ lobby + host settings
  function settingsSummary(s) {
    const cats = s.categories.length ? plural(s.categories.length, 'category').replace('categorys', 'categories') : 'All categories';
    return [`${s.rounds} rounds`, `${s.guess_timer}s to guess`, `${s.vote_timer}s to vote`, cats,
      s.kid_only && 'Kid-friendly', s.double_final && 'Double-points finale', s.wagering && 'Confidence wagering',
      s.auto_advance ? 'Auto advance' : 'Host advances'].filter(Boolean);
  }

  function lobbyScreen() {
    const r = S.room; const host = isHost();
    if (local.screen === 'settings' && host) return settingsScreen();
    const online = S.players.filter((p) => p.connected).length;
    const link = `${location.origin}${location.pathname}`;
    return {
      key: 'lobby|' + JSON.stringify([S.players.map((p) => [p.id, p.nickname, p.connected]), r.settings, r.host_id]),
      html: `${topbar()}
      <section class="lobby">
        ${window.GNBox()}
        <p class="eyebrow">Lobby open</p>
        <h1 class="lobby-h">${host ? 'Get everyone in!' : "You're in!"}</h1>
        <p class="lobby-how">Everyone else opens this page, types a name and taps <b>Join lobby</b>.</p>
        <button class="chip share" data-act="share" data-link="${esc(link)}">Share the link</button>
        <h3 class="section-h">Players <span>${S.players.length}/20</span></h3>
        <ul class="player-grid">${S.players.map((p) => `
          <li class="${p.connected ? '' : 'away'} ${p.id === S.me ? 'me' : ''}">${avatar(p)}<span class="name">${esc(p.nickname)}</span>${p.id === r.host_id ? '<span class="tag">Host</span>' : ''}${p.id === S.me ? '<span class="tag dim">You</span>' : ''}${p.connected ? '' : '<span class="tag dim">Away</span>'}</li>`).join('')}
        </ul>
        <div class="settings-summary">${settingsSummary(r.settings).map((x) => `<span>${esc(x)}</span>`).join('')}</div>
        ${host ? `
          <button class="btn ghost" data-go="settings">Game settings</button>
          <button class="btn primary big" data-act="start" ${online < 3 ? 'disabled' : ''}>${online < 3 ? `Need ${3 - online} more player${3 - online === 1 ? '' : 's'}` : 'Start game'}</button>`
        : `<p class="waiting">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start the game…</p>`}
      </section>` };
  }

  function settingsScreen() {
    const s = S.room.settings;
    const cats = S.categories || [];
    const active = (name) => !s.categories.length || s.categories.includes(name);
    const seg = (key, options, suffix = '') => `<div class="seg">${options.map((o) =>
      `<button data-set="${key}" data-val="${o}" class="${s[key] === o ? 'on' : ''}">${o}${suffix}</button>`).join('')}</div>`;
    const toggle = (key, title, sub) => `<button class="toggle ${s[key] ? 'on' : ''}" data-toggle="${key}" role="switch" aria-checked="${!!s[key]}">
      <span><b>${title}</b><small>${sub}</small></span><i></i></button>`;
    return { key: 'settings|' + JSON.stringify([s, cats.length]), html: `${topbar()}
      <section class="settings">
        <button class="chip back" data-go="lobby">← Back to lobby</button>
        <h1>Game settings</h1>
        <h3 class="section-h">Rounds</h3>${seg('rounds', [5, 10, 15, 20, 30])}
        <h3 class="section-h">Hot Seat guess timer</h3>${seg('guess_timer', [10, 15, 20, 30, 45, 60], 's')}
        <h3 class="section-h">Over/Under voting timer</h3>${seg('vote_timer', [5, 10, 15, 20, 30], 's')}
        ${toggle('kid_only', 'Kid-friendly questions only', 'Skips grown-up topics')}
        ${toggle('double_final', 'Double-points final round', 'Everything is worth 2× in the last round')}
        ${toggle('wagering', 'Confidence wagering', 'Bet 100, 200 or 300 on each call. Wrong calls lose points.')}
        ${toggle('auto_advance', 'Advance rounds automatically', 'Off: the host taps to continue')}
        <h3 class="section-h">Categories</h3>
        <div class="cats">${cats.map((c) => `<button class="cat ${active(c.name) ? 'on' : ''}" data-cat="${esc(c.name)}">${esc(c.name)}</button>`).join('')}</div>
      </section>` };
  }

  // ------------------------------------------------------------------ round screens
  function guessScreen() {
    const r = S.room; const hs = player(r.hot_seat_id);
    if (inHotSeat()) {
      return { key: `guess-me|${r.match_no}|${r.round_no}`, html: `${topbar()}
        <section class="round hot">
          <div class="hot-banner">🔥 You're in the Hot Seat!</div>
          ${timerHtml(r.settings.guess_timer)}
          ${questionCard()}
          <form id="guess-form" autocomplete="off">
            <div class="guess-row">
              <input id="guess-in" inputmode="decimal" placeholder="Your guess" aria-label="Your guess" maxlength="20" required>
              ${S.question.unit ? `<span class="unit">${esc(S.question.unit)}</span>` : ''}
            </div>
            <div class="guess-preview" id="guess-preview">&nbsp;</div>
            <button class="btn primary big" type="submit">Lock it in</button>
          </form>
        </section>`,
        mount() {
          const input = $('#guess-in'); input.focus();
          const parse = () => { const v = input.value.replace(/[^0-9.]/g, ''); return v === '' || v === '.' ? NaN : Number(v); };
          input.addEventListener('input', () => {
            const n = parse();
            $('#guess-preview').textContent = Number.isFinite(n) ? `${fmt(n, S.question.unit)} ${S.question.unit || ''}` : ' ';
          });
          $('#guess-form').addEventListener('submit', (ev) => {
            ev.preventDefault();
            const n = parse();
            if (!Number.isFinite(n)) { toast('Type a number first.'); return; }
            sfx.lock(); act('ou_submit_guess', { p_guess: n }, $('button[type=submit]', ev.target));
          });
        } };
    }
    return { key: `guess|${r.match_no}|${r.round_no}`, html: `${topbar()}
      <section class="round">
        <div class="hot-banner other">${avatar(hs)} <b>${esc(hs.nickname)}</b> is in the Hot Seat</div>
        ${timerHtml(r.settings.guess_timer, false)}
        ${questionCard()}
        <p class="waiting pulse">Get ready to call it: <b class="t-over">OVER</b>, <b class="t-under">UNDER</b> or <b class="t-exact">SPOT ON</b>?</p>
      </section>` };
  }

  const CALL = { over: ['▲', 'OVER'], under: ['▼', 'UNDER'], exact: ['🎯', 'SPOT ON'], know: ['🧠', 'I KNOW IT'] };
  const KNOW = { win: 300, lose: 200 };     // typing the answer in instead of calling over or under (the server decides)
  let knowing = '';                         // which round I've opened the answer box in
  const parseNum = (t) => { const v = t.replace(/[^0-9.]/g, ''); return v === '' || v === '.' || !Number.isFinite(Number(v)) ? NaN : Number(v); };
  function voteScreen() {
    const r = S.room; const hs = player(r.hot_seat_id); const unit = S.question.unit;
    const voters = S.players.filter((p) => p.id !== r.hot_seat_id && !p.skipped && !p.gone);
    const done = voters.filter((p) => p.voted).length;
    const progress = `<p class="progress"><b>${done}</b> of ${voters.length} locked in</p>`;
    const guessBlock = `<div class="guess-show"><small>${inHotSeat() ? 'Your guess' : `${esc(hs.nickname)}'s guess`}</small>
      <strong>${fmt(S.guess, unit)}</strong>${unit ? `<span>${esc(unit)}</span>` : ''}</div>`;
    const head = `${topbar()}<section class="round">${timerHtml(r.settings.vote_timer, !inHotSeat() && !S.my_vote)}${questionCard(guessBlock)}`;

    if (inHotSeat()) {
      return { key: `vote-hs|${r.round_no}|${done}|${voters.length}`, html: `${head}
        <p class="waiting pulse">The room is deciding if you went too high, too low, or nailed it…</p>${progress}</section>` };
    }
    if (S.my_vote) {
      const w = WAGERS.find((x) => x[0] === S.my_vote.wager);
      return { key: `vote-done|${r.round_no}|${done}|${voters.length}`, html: `${head}
        <div class="locked ${S.my_vote.choice}">Locked in: <b>${S.my_vote.choice === 'know' ? `🧠 ${fmt(S.my_vote.answer, unit)}` : CALL[S.my_vote.choice][1]}</b>${r.settings.wagering && w && S.my_vote.choice !== 'know' ? ` · ${w[1]} (${w[0]})` : ''}</div>
        ${progress}</section>` };
    }
    const x = r.double_round ? 2 : 1;
    if (knowing === `${r.match_no}|${r.round_no}`) {
      // the key leaves out who has voted, so other people locking in can't wipe what's being typed
      return { key: `vote-know|${r.match_no}|${r.round_no}`, html: `${head}
        <form id="know-form" class="know" autocomplete="off">
          <div class="guess-row">
            <input id="know-in" inputmode="decimal" placeholder="The answer" aria-label="The exact answer" maxlength="20">
            ${unit ? `<span class="unit">${esc(unit)}</span>` : ''}
          </div>
          <div class="guess-preview" id="know-preview">&nbsp;</div>
          <button class="btn primary big" type="submit">Lock it in</button>
          <p class="stakes"><b class="up">Right +${KNOW.win * x}</b> · <b class="down">Wrong −${KNOW.lose * x}</b></p>
          <button class="link" type="button" data-act="unknow">Never mind, go back</button>
        </form></section>`,
        mount() {
          const input = $('#know-in'); input.focus();
          input.addEventListener('input', () => { const n = parseNum(input.value); $('#know-preview').textContent = Number.isFinite(n) ? `${fmt(n, unit)} ${unit || ''}` : '\u00a0'; });
          $('#know-form').addEventListener('submit', (ev) => {
            ev.preventDefault();
            const n = parseNum(input.value);
            if (!Number.isFinite(n)) { toast('Type a number first.'); return; }
            if (n === Number(S.guess)) { toast("That's their guess. Go back and tap SPOT ON."); return; }
            sfx.lock(); act('ou_submit_answer', { p_answer: n }, $('button[type=submit]', ev.target));
          });
        } };
    }
    return { key: `vote|${r.round_no}|${wager}|${done}|${voters.length}`, html: `${head}
        ${r.settings.wagering ? `<div class="wagers" role="radiogroup" aria-label="Confidence">${WAGERS.map(([v, label]) =>
          `<button class="wager ${wager === v ? 'on' : ''}" data-wager="${v}" role="radio" aria-checked="${wager === v}"><b>${label}</b><small>${v * (r.double_round ? 2 : 1)}</small></button>`).join('')}</div>` : ''}
        <div class="ou-buttons">
          <button class="ou over" data-vote="over"><i>▲</i>OVER</button>
          <button class="ou under" data-vote="under"><i>▼</i>UNDER</button>
          <button class="ou exact" data-vote="exact"><i>🎯</i>SPOT ON</button>
        </div>
        <button class="knowbtn" data-act="know">🧠 I know it! <small>Type the answer: right +${KNOW.win * x}, wrong −${KNOW.lose * x}</small></button>${progress}</section>` };
  }

  // How close the Hot Seat was, in words: years for "in what year" questions, percent for everything else.
  const isYear = (res) => res.years_off !== undefined && res.years_off !== null;
  const within = (res) => (isYear(res) ? `${res.pct_off <= 5 ? 2 : 5} years` : `${res.pct_off <= 5 ? 5 : 10}%`);
  const offBy = (res) => (isYear(res) ? `${fmt(res.years_off, 'years')} year${Number(res.years_off) === 1 ? '' : 's'}` : res.pct_off === null ? 'way' : fmt(res.pct_off) + '%');
  function revealScreen() {
    const r = S.room; const res = S.result; const hs = player(r.hot_seat_id); const unit = res.unit;
    const mine = res.votes.find((v) => v.player_id === S.me);
    let verdict;
    if (res.no_guess) verdict = `<div class="verdict none">⏰ ${esc(hs.nickname)} ran out of time. No points this round.</div>`;
    else if (res.exact) verdict = `<div class="verdict exact">🎯 EXACT! ${esc(hs.nickname)} nailed it for +${res.hot_seat_bonus}</div>`;
    else verdict = `<div class="verdict ${res.correct_choice}">The answer was <b>${res.correct_choice.toUpperCase()}</b> ${res.correct_choice === 'over' ? '▲' : '▼'}</div>`;

    let you = '';
    if (inHotSeat() && !res.no_guess && !res.exact) {
      you = res.hot_seat_bonus ? `<div class="you good">Within ${within(res)}! +${res.hot_seat_bonus}</div>`
        : `<div class="you meh">You were ${offBy(res)} off. No bonus.</div>`;
    } else if (mine) {
      you = mine.correct ? `<div class="you good">${mine.choice === 'know' ? 'You knew it!' : 'You called it!'} +${mine.delta}</div>`
        : `<div class="you bad">${mine.choice === 'know' ? `You said ${fmt(mine.answer, unit)}` : 'Wrong call'}${mine.delta < 0 ? ` · ${mine.delta}` : ''}</div>`;
    } else if (!inHotSeat() && !res.no_guess) you = '<div class="you meh">You didn\'t vote in time.</div>';

    const votes = res.votes.length ? `<ul class="vote-list">${res.votes.map((v) => { const p = player(v.player_id); return `
        <li class="${v.correct ? 'right' : 'wrong'}">${avatar(p, 'sm')}${nameTag(p)}
          <span class="pick ${v.choice}">${CALL[v.choice][0]} ${v.choice === 'know' ? fmt(v.answer, unit) : CALL[v.choice][1]}</span>
          <span class="delta">${v.delta > 0 ? '+' + v.delta : v.delta < 0 ? v.delta : '0'}</span></li>`; }).join('')}</ul>` : '';
    const hsBonus = !res.no_guess && !res.exact && res.hot_seat_bonus && !inHotSeat()
      ? `<p class="hs-bonus">${esc(hs.nickname)} was within ${within(res)} and earns +${res.hot_seat_bonus}</p>` : '';

    return { key: `reveal|${r.match_no}|${r.round_no}|${isHost()}`, html: `${topbar()}
      <section class="round reveal">
        ${r.phase_ends_at ? timerHtml(10, false) : ''}
        <div class="q-cat">${esc(S.question.category)}</div>
        <p class="q-small">${esc(S.question.text)}</p>
        <div class="compare">
          <div class="num-box guess"><small>${esc(hs.nickname)} guessed</small><strong>${res.no_guess ? '—' : fmt(res.guess, unit)}</strong></div>
          <div class="num-box answer"><small>Correct answer</small><strong id="answer-num" data-to="${res.answer}">0</strong>${unit ? `<span>${esc(unit)}</span>` : ''}</div>
        </div>
        <div class="after-reveal">
          ${verdict}${you}${hsBonus}
          ${res.fun_fact ? `<p class="fact">💡 ${esc(res.fun_fact)}</p>` : ''}
          ${votes}
          ${res.source ? `<p class="source">Source: ${esc(res.source)}</p>` : ''}
          ${isHost() ? '<button class="btn primary" data-act="next">Show leaderboard</button>' : ''}
        </div>
      </section>`,
      mount() {
        const el = $('#answer-num'); const to = Number(res.answer); const unitNow = unit;
        const decimals = (String(res.answer).split('.')[1] || '').length;
        const t0 = performance.now(); const dur = 1500;
        sfx.drum();
        const step = (t) => {
          if (!el.isConnected) return;
          const k = Math.min(1, (t - t0) / dur); const eased = 1 - Math.pow(1 - k, 3);
          const v = to * eased;
          el.textContent = k < 1 ? fmt(decimals ? v.toFixed(decimals) : Math.round(v), unitNow) : fmt(to, unitNow);
          if (k < 1) { requestAnimationFrame(step); return; }
          $('.reveal').classList.add('done');
          if (res.exact) { confetti(); sfx.fanfare(); }
          else if ((mine && mine.correct) || (inHotSeat() && res.hot_seat_bonus)) sfx.good();
          else if (mine || inHotSeat()) sfx.bad();
        };
        requestAnimationFrame(step);
      } };
  }

  function standingsList(scores) {
    const sorted = [...S.players].sort((a, b) => b.score - a.score);
    const top = Math.max(1, sorted[0] ? sorted[0].score : 1);
    let rank = 0; let prev = null;
    return `<ol class="board">${sorted.map((p, i) => {
      if (p.score !== prev) { rank = i + 1; prev = p.score; }
      return `<li class="${p.id === S.me ? 'me' : ''} ${p.connected ? '' : 'away'}" style="--w:${Math.round((p.score / top) * 100)}%;--i:${i}">
        <span class="rank">${rank}</span>${avatar(p, 'sm')}${nameTag(p)}
        ${scores && p.last_delta ? `<span class="delta ${p.last_delta > 0 ? 'up' : 'down'}">${p.last_delta > 0 ? '+' : ''}${p.last_delta}</span>` : ''}
        <span class="pts">${p.score.toLocaleString()}</span></li>`;
    }).join('')}</ol>`;
  }

  function leaderboardScreen() {
    const r = S.room; const last = r.round_no >= r.rounds;
    return { key: `board|${r.match_no}|${r.round_no}|${isHost()}`, html: `${topbar()}
      <section class="round">
        <h1 class="board-h">Leaderboard</h1>
        ${r.phase_ends_at ? timerHtml(7, false) : ''}
        ${standingsList(true)}
        ${!last && r.settings.double_final && r.round_no === r.rounds - 1 ? '<p class="x2-note">Next round is worth <b>double points</b>!</p>' : ''}
        ${isHost() ? `<button class="btn primary" data-act="next">${last ? 'Final results' : 'Next round'}</button>`
          : (r.phase_ends_at ? '' : `<p class="waiting">Waiting for the host…</p>`)}
      </section>` };
  }

  function finalScreen() {
    const f = S.final; const r = S.room;
    const top3 = f.standings.slice(0, 3);      // ties keep their shared rank number
    const podium = [[top3[1], 's2'], [top3[0], 's1'], [top3[2], 's3']].map(([s, cls]) => {
      if (!s) return `<div class="step ${cls} empty"></div>`;
      const p = player(s.player_id);
      return `<div class="step ${cls}">
        <div class="who">${avatar(p, cls === 's1' ? 'lg' : '')}<span class="name">${esc(p.nickname)}</span></div>
        <div class="block"><b>${s.rank}</b><small>${s.score.toLocaleString()}</small></div></div>`;
    }).join('');
    const icons = { champion: '👑', know_it_all: '🧠', psychic: '🔮', gambler: '🎰', not_even_close: '🙈', lucky_guess: '🍀' };
    return { key: `final|${r.match_no}|${isHost()}`, html: `${topbar()}
      <section class="final">
        <h1>Final results</h1>
        <div class="podium">${podium}</div>
        <h3 class="section-h">Awards</h3>
        <ul class="titles">${f.titles.map((t) => `<li><span class="t-icon">${icons[t.key] || '⭐'}</span>
          <div><b>${esc(t.title)}</b><small>${esc(t.blurb)}</small>
          <span class="t-who">${t.player_ids.map((id) => esc(player(id).nickname)).join(', ')}</span></div></li>`).join('')}</ul>
        <h3 class="section-h">Full standings</h3>
        ${standingsList(false)}
        ${isHost() ? '<button class="btn primary big" data-act="again">Play again</button>'
          : `<p class="waiting">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start a new game…</p>`}
      </section>` };
  }

  // ------------------------------------------------------------------ render
  let lastKey = '';
  // The button that moves on stays gray for a second when its screen appears, so a tap meant for the last screen can't skip this one.
  let holdUntil = 0; const wait = (ms) => { holdUntil = Date.now() + ms; setTimeout(hold, ms + 20); };
  function hold() { const b = $('[data-act="next"], [data-act="again"]'); if (b) b.disabled = Date.now() < holdUntil; }
  function render() {
    document.body.dataset.phase = S ? S.room.phase : 'menu';
    let v;
    if (!S) v = menuScreen();
    else v = ({ lobby: lobbyScreen, guess: guessScreen, vote: voteScreen, reveal: revealScreen, leaderboard: leaderboardScreen, final: finalScreen }[S.room.phase] || lobbyScreen)();
    const key = v.key + '|' + muted + '|' + (S ? (me() || {}).score : '');
    if (key === lastKey) return;       // nothing visible changed: leave the DOM (and any typing) alone
    const samePhase = lastKey.split('|')[0] === v.key.split('|')[0];
    lastKey = key;
    app.innerHTML = v.html;
    app.classList.toggle('enter', !samePhase);
    if (!samePhase) { void app.offsetWidth; window.scrollTo(0, 0); }
    lastSecond = null;
    if (v.mount) v.mount();
    const ph = S && S.room.phase; if (!samePhase && ['reveal', 'leaderboard', 'final'].includes(ph)) wait(ph === 'reveal' ? 2500 : 1000);      // the answer takes 1.5 seconds to count up
    hold();
  }

  // ------------------------------------------------------------------ taps
  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled) return;
    const d = b.dataset;
    if (d.go) { sfx.tap(); local.screen = d.go; render(); return; }
    if (d.act === 'know') { sfx.tap(); knowing = `${S.room.match_no}|${S.room.round_no}`; render(); return; }
    if (d.act === 'unknow') { sfx.tap(); knowing = ''; render(); return; }
    if (d.vote) { sfx.lock(); act('ou_submit_vote', { p_choice: d.vote, p_wager: wager }, b); return; }
    if (d.wager) { sfx.tap(); wager = Number(d.wager); render(); return; }
    if (d.set) { sfx.tap(); act('ou_update_settings', { p_settings: { [d.set]: Number(d.val) } }); return; }
    if (d.toggle) { sfx.tap(); act('ou_update_settings', { p_settings: { [d.toggle]: !S.room.settings[d.toggle] } }); return; }
    if (d.cat) {
      sfx.tap();
      const all = S.categories.map((c) => c.name);
      let on = S.room.settings.categories.length ? [...S.room.settings.categories] : [...all];
      on = on.includes(d.cat) ? on.filter((c) => c !== d.cat) : [...on, d.cat];
      if (!on.length) { toast('Keep at least one category on.'); return; }
      act('ou_update_settings', { p_settings: { categories: on.length === all.length ? [] : on } }); return;
    }
    switch (d.act) {
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); render(); break;
      case 'rename': renaming = true; lastKey = ''; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': sfx.tap(); enter(true); break;
      case 'start': sfx.tap(); local.screen = 'lobby'; act('ou_start_game', {}, b); break;
      case 'next': sfx.tap(); act('ou_next', {}, b); break;
      case 'again': sfx.tap(); local.screen = 'lobby'; act('ou_play_again', {}, b); break;
      case 'share': {
        const url = d.link;
        try {
          if (navigator.share) await navigator.share({ title: 'Over or Under', text: 'Join my Over or Under lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Invite link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (b.dataset.sure) { rpc('ou_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
        else { b.dataset.sure = '1'; b.textContent = 'Leave?'; b.classList.add('danger'); setTimeout(() => { if (b.isConnected) { delete b.dataset.sure; b.textContent = '✕'; b.classList.remove('danger'); } }, 2500); }
        break;
      default:
    }
  });

  // ------------------------------------------------------------------ boot
  render();
  if (code) {
    // Resume our seat, unless a different lobby has opened since: then show the menu so we can join that one.
    checkLobby().then((lobby) => {
      if (lobby && lobby.code !== code) { code = null; store.set('code', null); return; }
      refresh();
    });
  }
})();
