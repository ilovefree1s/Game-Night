/* Photo Finish: game client.
   Bet on a horse in secret, watch the race, and tamper with it at three stops. The server works out how far each horse gets in
   each quarter (supabase/photo-finish/install.sql) and every phone plays the same race off the same clock.
   art/: each horse is two pictures side by side (legs out, legs in); track.webp is the track and its mirror image, so it can go on forever. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `race${params.get('p')}_` : 'race_';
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
    cash: () => { tone(1319, 0, 0.07, 'triangle', 0.08); tone(1760, 0.07, 0.2, 'triangle', 0.08); },
    call: () => { [[392, 0], [523, 0.13], [659, 0.26], [784, 0.39], [659, 0.6], [784, 0.73]].forEach(([f, t], i) => tone(f, t, i === 5 ? 0.5 : 0.14, 'sawtooth', 0.035)); },
    bell: () => { for (let i = 0; i < 6; i++) tone(1568, i * 0.07, 0.09, 'square', 0.04); },
    hoof: (b) => { tone(b ? 150 : 118, 0, 0.05, 'triangle', 0.09, 60); tone(b ? 170 : 130, 0.055, 0.04, 'triangle', 0.06, 70); },
    whistle: () => { tone(1900, 0, 0.12, 'square', 0.03, 2300); tone(2300, 0.14, 0.2, 'square', 0.03, 1800); },
    yum: () => { tone(440, 0, 0.09, 'triangle', 0.1, 700); tone(660, 0.1, 0.14, 'triangle', 0.1, 1050); },
    slip: () => { tone(1200, 0, 0.42, 'sine', 0.09, 180); tone(90, 0.42, 0.14, 'triangle', 0.14, 50); },
    camera: () => { tone(2600, 0, 0.03, 'square', 0.06); tone(1400, 0.05, 0.05, 'square', 0.05); tone(3200, 0.12, 0.5, 'sine', 0.02, 5200); },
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
    S = state; const off = state.now - Date.now(); offset = prev && Math.abs(off - offset) < 600 ? offset + (off - offset) * 0.12 : off;      // small wifi hiccups don't make the horses jump
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    if (window.GNSay) window.GNSay('race', state, token);
    if (window.GNAway) window.GNAway('race', state, (id) => rpc('gnaway_skip', { p_game: 'race', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    react(prev, state);
    render();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('race_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('race-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'race_pings', filter: `room_id=eq.${roomId}` }, refresh)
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
    if ((S && ['bet', 'run', 'stop', 'finish'].includes(S.room.phase)) || beatNo % 3 === 0) refresh();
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
    if (b.phase === 'bet' && a.phase !== 'bet') { pick = { h: 0, amt: 0 }; sfx.call(); }
    if (b.phase === 'stop' && a.phase !== 'stop') { toy = { k: 'carrot', h: 0 }; sfx.whistle(); buzz(60); }
    if (b.phase === 'over' && a.phase !== 'over') sfx.win();
  }

  // ------------------------------------------------------------------ the horses
  const HORSES = [['Biscuit', 'biscuit', '#f2c230'], ['Thunder', 'thunder', '#e0372b'], ['Couch Potato', 'potato', '#f0801a'], ['Lady Luck', 'lady', '#3fae55'], ['Old Gus', 'gus', '#8d55d6'], ['Hot Sauce', 'sauce', '#3b83e6']];
  const hn = (h) => HORSES[h - 1][0]; const money = (n) => '$' + Math.round(n).toLocaleString('en-US'); const ICON = { carrot: '🥕', banana: '🍌' };
  const pic = (h, cls = '') => `<i class="hp ${cls}" style="background-image:url(art/${HORSES[h - 1][1]}.webp)" role="img" aria-label="${hn(h)}"></i>`;
  let pick = { h: 0, amt: 0 }; let toy = { k: 'carrot', h: 0 };
  const waitingOn = () => S.players.filter((p) => p.in_game && !p.done && !p.gone && !p.skipped && p.id !== S.me);
  const waitHtml = () => { const w = waitingOn(); return w.length ? `<p class="wait">${w.slice(0, 6).map((p) => face(p)).join('')}<span>Waiting for ${w.length > 3 ? w.length + ' people' : w.map((p) => esc(p.nickname)).join(w.length === 2 ? ' and ' : ', ')}</span></p>` : '<p class="wait"><span>Here we go…</span></p>'; };

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      ${window.GNBox()}
      <div class="gn-sign">
      <p class="tagline">Bet on a horse.<br>Then cheat.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      </div>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>Everyone starts with <b>$1,000</b> and bets on a horse <b>in secret</b>. Horses that pay more are less likely to win.</li>
          <li>The race stops <b>three times</b>. At each stop, secretly give any horse a <b>carrot</b> (a big burst ahead) or a <b>banana</b> (a big wipeout). They add up, and one of each cancels out.</li>
          <li>You see what hit each horse, but not who did it.</li>
          <li>The board shows every horse's <b>chance to win</b> right now, and it moves the whole race. Carrots and bananas can flip it in a second.</li>
          <li>If your horse <b>wins</b>, you get paid. If it comes in <b>second</b>, you get your bet back.</li>
          <li>After the race, every bet and every banana gets shown, <b>with names</b>.</li>
          <li>Most money after the last race wins. If you go broke, the house gives you $100.</li>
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
    try { openLobby = await rpc('race_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('race_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('race_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }



  // ------------------------------------------------------------------ pieces of the screen
  const title = () => { const r = S.room; return r.phase === 'lobby' ? 'Lobby' : r.phase === 'over' ? 'Game over' : `Race ${r.race_no} of ${r.races}`; };
  const topbar = () => `<header class="topbar">
    <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
    <div class="title">${title()}</div>
    <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
  </header>`;
  const seg = (name, cur, opts) => `<div class="seg" role="group">${opts.map(([v, label]) => `<button class="${String(cur) === String(v) ? 'on' : ''}" data-opt="${name}" data-val="${v}" aria-pressed="${String(cur) === String(v)}">${label}</button>`).join('')}</div>`;
  const you = (p) => (p.id === S.me ? ' <em>(you)</em>' : '');
  const roster = (list, mark = {}) => `<ul class="roster">${list.map((p) => `<li class="row ${mark.cls ? mark.cls(p) : ''}">${face(p)}<span class="who">${esc(p.nickname)}${you(p)}</span>${mark.tag ? mark.tag(p) : ''}${p.connected ? '' : '<span class="tag">away</span>'}</li>`).join('')}</ul>`;

  function lobbyHtml() {
    const r = S.room; const host = isHost(); const list = S.players; const n = list.length; const bots = list.filter((p) => p.is_bot).length;
    return `${window.GNBox()}<p class="eyebrow">Lobby open</p>
      <h1>${host ? 'Get everyone in' : "You're in"}</h1>
      <p class="dim">Everyone else opens this page and taps <b>Join lobby</b>. 2 to 12 players.</p>
      <button class="link" data-act="share">Share the link</button>
      <h3>Players <span>${n}</span></h3>${roster(list, { tag: (p) => (p.id === r.host_id ? '<span class="tag host">Host</span>' : p.is_bot ? '<span class="tag">Computer</span>' : '') })}
      ${host ? `
        <div class="opt"><span>Computer players</span>${seg('bots', bots, [0, 1, 2, 3, 4, 5].map((x) => [x, x]))}</div>
        <div class="opt"><span>Races</span>${seg('races', r.races, [[3, '3'], [6, '6'], [9, '9']])}</div>
        <button class="btn primary" data-act="start" ${n > 1 ? '' : 'disabled'}>${n > 1 ? 'Start' : 'Need 1 more player'}</button>`
      : `<p class="dim center"><b>${r.races}</b> races</p><p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start…</p>`}`;
  }

  function betHtml() {
    const r = S.room; const m = me(); const locked = m.bet !== null || !m.in_game; const h = locked ? m.bet_h : pick.h; const amt = locked ? m.bet : pick.amt || Math.min(m.score, 200);
    const base = chances([0, 0, 0, 0, 0, 0], 1, 3); const grid = `<div class="field ${locked ? 'shut' : ''}">${HORSES.map((x, i) => `<button class="hc ${h === i + 1 ? 'on' : ''}" data-horse="${i + 1}" ${locked ? 'disabled' : ''} aria-pressed="${h === i + 1}">${pic(i + 1)}<b>${x[0]}</b><small>wins <u>${base[i]}%</u> · pays <u>${r.pays[i]}×</u></small></button>`).join('')}</div>`;
    if (!m.in_game) return `<h1 class="mid">You're in from the next race</h1>${grid}`;
    if (locked) return `<h1 class="mid">${money(amt)} on ${hn(h)}</h1>${grid}<p class="dim center">Win and you get back <b>${money(amt * r.pays[h - 1])}</b>. Keep a straight face.</p>${waitHtml()}`;
    return `<h1 class="mid">Who are you betting on?</h1>${grid}
      <div class="amt"><button class="tool" data-act="less" aria-label="Bet less" ${amt <= 100 ? 'disabled' : ''}>−</button><b>${money(amt)}</b><button class="tool" data-act="more" aria-label="Bet more" ${amt >= m.score ? 'disabled' : ''}>+</button><button class="tool all" data-act="allin">All in</button></div>
      <p class="dim center">You have <b>${money(m.score)}</b>${h ? ` · win and you get back <b>${money(amt * r.pays[h - 1])}</b>` : ''}</p>
      <button class="btn primary" data-act="bet" ${h ? '' : 'disabled'}>${h ? `Bet ${money(amt)} on ${hn(h)}` : 'Tap a horse'}</button>`;
  }

  const stageHtml = () => `<div class="track-view" id="stage"><i class="line start"></i><i class="line end"></i>
    ${HORSES.map((x, i) => `<button class="lane" data-lane="${i + 1}" style="--n:${i};--c:${x[2]}" aria-label="${x[0]}"><span class="tagn"><b>${i + 1}</b><span> ${x[0]}</span></span></button>`).join('')}
    ${HORSES.map((x, i) => `<div class="runner" data-run="${i + 1}" style="--n:${i};z-index:${i + 3}"><i class="shade"></i><i class="hp" style="background-image:url(art/${x[1]}.webp)"></i><span class="hit"></span></div>`).join('')}
    <i class="flash"></i><p class="snap">PHOTO FINISH</p></div>`;

  // ---- each horse's chance to win, from how far apart they are, how good each one is today, and how much can still happen.
  // Every phone uses the same made-up races, so everybody sees the same numbers. gaps: how far behind; f: how much of this stretch is left; legs: stretches after it
  const FORM = { 2: 2.7, 3: 1.6, 4: 0.3, 5: -0.6, 7: -1.4, 10: -2.4 }; const NONE = [0, 0, 0, 0, 0, 0];
  const DICE = (() => { let x = 20260; const u = () => (x = (x * 16807) % 2147483647) / 2147483647; return Float32Array.from({ length: 700 * 24 }, () => Math.sqrt(-2 * Math.log(u())) * Math.cos(6.2832 * u())); })();
  function chances(gaps, f, legs) {
    const form = S.room.pays.map((x) => (FORM[x] || 0) / 4); const won = [0, 0, 0, 0, 0, 0]; const sd = 1.75 * Math.sqrt(f); const later = Math.hypot(1.75, 2.3);
    for (let q = 0; q < 700; q++) { let top = -1e9; let who = 0; for (let h = 0; h < 6; h++) { let v = (-gaps[h] / 0.9) * (legs < 3 ? 1 - 0.3 * f : 1) + form[h] * f + DICE[q * 24 + h] * sd; for (let l = 1; l <= legs; l++) v = v * 0.7 + form[h] + DICE[q * 24 + l * 6 + h] * later; if (v > top) { top = v; who = h; } } won[who]++; }
    const pct = won.map((x) => Math.round(x / 7)); return !f && !legs ? pct : pct.map((x) => Math.max(1, Math.min(99, x)));
  }
  // The board: six horses, their chances right now, and everything that's hit them so far
  const boardHtml = () => HORSES.map((x, i) => `<button class="ch" data-lane="${i + 1}" style="--c:${x[2]}" aria-label="${x[0]}">${pic(i + 1)}<b class="pc">–</b><i class="ar"></i><small><span>${x[0]}</span><em class="ht"></em></small></button>`).join('');
  let odds = []; let oddsWas = []; let oddsKey = ''; let oddsAt = 0;
  function paintOdds(gaps, t) {
    const r = S.room; const b = $('#r-board'); if (!b || !b.children.length) return; const now = Date.now(); if (now - oddsAt < 280) return; oddsAt = now;
    const key = `${r.race_no}:${r.leg}`; odds = chances(gaps, 1 - t, 4 - r.leg); if (oddsKey !== key) { oddsWas = r.leg === 1 ? chances(NONE, 1, 3) : odds; oddsKey = key; }
    const top = Math.max(...odds); const seen = serverNow() > r.starts_at - 700 ? r.hits.length : Math.max(0, r.hits.length - 1); const sum = (k, i) => r.hits.slice(0, seen).reduce((a, x) => a + x[k][i], 0);
    [...b.children].forEach((el, i) => {
      const d = odds[i] - oddsWas[i]; const set = (q, v) => { const n = $(q, el); if (n.textContent !== v) n.textContent = v; }; const c = sum('c', i); const n = sum('b', i);
      set('.pc', odds[i] + '%'); set('.ar', Math.abs(d) < 3 || odds[i] === 100 ? '' : d > 0 ? '▲' : '▼'); $('.ar', el).className = 'ar ' + (d > 0 ? 'up' : 'dn');
      set('.ht', (c ? ICON.carrot + (c > 1 ? c : '') : '') + (n ? ICON.banana + (n > 1 ? n : '') : '')); el.classList.toggle('top', odds[i] === top);
    });
  }
  // The announcer
  let lines = []; let lineAt = 0; let first = 0; let called = ''; const say = (t, now) => { if (now) lines = []; lines.push(t); };
  function announce(gaps, t, early) {
    const r = S.room; const el = $('#say'); if (!el) return; const stop = r.phase === 'stop'; const key = `${r.race_no}:${r.leg}:${stop}`; const hit = r.leg > 1 ? r.hits[r.leg - 2] : null; const order = gaps.map((g, i) => [g, i]).sort((a, b) => a[0] - b[0]); const nm = (i) => `<b>${hn(i + 1)}</b>`;
    if (called !== key && r.phase !== 'finish' && (stop || early > (hit ? 550 : 1000))) {
      called = key; first = order[0][1]; lineAt = 0;
      if (stop) say(`Stop ${r.leg} of 3. ${nm(first)} is in front.`, true);
      else if (!hit) say("And they're off!", true);
      else { lines = []; HORSES.map((_, i) => [hit.c[i] - hit.b[i], hit.c[i] + hit.b[i], i]).filter((x) => x[1]).sort((a, b) => Math.abs(b[0]) - Math.abs(a[0])).slice(0, 3).forEach(([d, , i]) => say(`${nm(i)} ${d > 1 ? 'is absolutely flying!' : d > 0 ? 'takes off!' : d < -1 ? 'is flat on its face!' : d < 0 ? 'wipes out!' : 'got both. Nothing doing!'}`)); if (r.leg === 4) say('Here comes the finish line!'); }
    }
    if (r.phase === 'run' && t > 0.24 && t < 0.97) {
      const lead = order[0][1]; const [g2, second] = order[1];
      if (lead !== first && g2 > 0.25) { first = lead; say(`${nm(lead)} takes the lead!`, true); }
      else if (!lines.length && Date.now() - lineAt > 1700) { const mine = me().bet_h; const at = order.findIndex((x) => x[1] + 1 === mine); say(g2 < 1.2 ? `${nm(lead)} and ${nm(second)}, neck and neck!` : mine && at > 0 && Math.floor(Date.now() / 1700) % 2 ? `Your horse, ${nm(mine - 1)}, is ${['', 'second', 'third', 'fourth', 'fifth', 'dead last'][at]}.` : g2 > 5 ? `${nm(lead)} is way out in front!` : `${nm(lead)} leads, ${nm(second)} second.`); }
    }
    if (lines.length && Date.now() - lineAt > 1000) { el.innerHTML = `<span>${lines.shift()}</span>`; lineAt = Date.now(); el.classList.remove('pop'); void el.offsetWidth; el.classList.add('pop'); }
  }

  // What's under the board
  function panelHtml() {
    const r = S.room; const m = me(); if (!m.in_game) return `<p class="dim center">You're in from the next race.</p>${r.phase === 'stop' ? waitHtml() : ''}`;
    if (r.phase !== 'stop') return m.bet_h ? `<p class="mybet">${pic(m.bet_h)}<span>${money(m.bet)} on ${hn(m.bet_h)}<small>Win and you get back ${money(m.bet * r.pays[m.bet_h - 1])}</small></span></p>` : '';
    const got = (m.picks || [])[r.leg - 1]; if (m.done) return `<p class="gave">${got && got.k ? `<span>${ICON[got.k]}</span> for ${hn(got.h)}` : 'Picked'}</p>${waitHtml()}`;
    const k = toy.k; const h = toy.h;
    return `<div class="toys">${[['carrot', 'Carrot', 'big burst'], ['banana', 'Banana', 'big wipeout']].map(([v, n, s]) => `<button class="toy ${v} ${k === v ? 'on' : ''}" data-toy="${v}" aria-pressed="${k === v}"><span>${ICON[v]}</span><b>${n}</b><small>${s}</small></button>`).join('')}</div>
      <button class="btn primary" data-act="give" ${h ? '' : 'disabled'}>${h ? `${ICON[k]} ${k === 'carrot' ? 'Feed' : 'Trip up'} ${hn(h)}` : 'Tap a horse'}</button>`;
  }

  function finishHtml() {
    const r = S.room; const [w, s2] = r.places; const gap = 100 - r.pos[4][s2 - 1]; const by = gap < 0.9 ? 'by a nose' : gap < 2 ? 'by a head' : gap < 4 ? 'by half a length' : gap < 8 ? 'by a length' : 'by a mile';
    const list = inGame().filter((p) => p.bet !== null).sort((a, b) => b.gain - a.gain || b.score - a.score);
    return `<div class="won">${pic(w)}<div><p class="eyebrow">${by}</p><h1>${hn(w)} wins!</h1><p>${hn(s2)} was second</p></div></div>
      <ul class="slips ${list.length > 6 ? 'tight' : ''}">${list.map((p) => `<li class="slip ${p.gain > 0 ? 'up' : p.gain < 0 ? 'down' : ''}">${face(p)}<span class="who">${esc(p.nickname)}${you(p)}</span><b>${p.gain > 0 ? '+' + money(p.gain) : p.gain < 0 ? '−' + money(-p.gain) : 'even'}</b><u>${money(p.score)}</u>
        <small>${money(p.bet)} on <b>${hn(p.bet_h)}</b>${p.helped ? ' · went broke, the house gave $100' : ''}</small><small class="did">${(p.picks || []).filter((x) => x.k).map((x) => `<span class="${x.k}">${ICON[x.k]} ${hn(x.h)}</span>`).join('')}</small></li>`).join('')}</ul>
      ${isHost() ? `<button class="btn primary" data-act="next">${r.race_no >= r.races ? 'See who won' : 'Next race'}</button>` : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to go on…</p>`}`;
  }

  function overHtml() {
    const list = [...inGame()].sort((a, b) => b.score - a.score); const best = list.length ? list[0].score : 0; const won = list.filter((p) => p.score === best); const names = won.map((p) => (p.id === S.me ? 'You' : esc(p.nickname)));
    return `<div class="boom"><p class="crown">🏆</p><p class="eyebrow">${money(best)}</p><h1>${won.length === 1 ? `${names[0]} win${won[0].id === S.me ? '' : 's'}!` : `${names.slice(0, -1).join(', ')} and ${names[names.length - 1]} tie!`}</h1></div>
      ${roster(list, { cls: (p) => (won.includes(p) ? 'winner' : ''), tag: (p) => `<span class="count">${money(p.score)}</span>` })}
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
  // Which screen: the track stays up through the whole race, and a moment longer for the photo.
  const PHOTO = 2600;
  function part() { const r = S.room; if (r.phase === 'run' || r.phase === 'stop') return 'track'; if (r.phase === 'finish' && serverNow() < r.ends_at + PHOTO) return 'track'; return r.phase; }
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
    const r = S.room; const w = part(); document.body.dataset.part = w;
    const fresh = screen(`${w}:${r.race_no}`, `<div id="r-top"></div><section>${w === 'track' ? `${stageHtml()}<p id="say" aria-live="polite"></p><div id="r-board"></div><div id="r-panel"></div>` : '<div id="r-main"></div>'}</section>`);
    patch('r-top', topbar());
    if (w !== 'track') { patch('r-main', { lobby: lobbyHtml, bet: betHtml, finish: finishHtml, over: overHtml }[w]()); if (fresh && w === 'finish') { const g = me().gain; if (g > 0) { sfx.mine(); buzz([60, 40, 120]); } else sfx.done(); } return; }
    patch('r-board', boardHtml()); patch('r-panel', panelHtml()); markLanes(); if (fresh) { lines = []; called = ''; oddsKey = ''; oddsAt = 0; } frame();
  }
  function markLanes() {
    const r = S.room; const m = me(); const open = r.phase === 'stop' && m.in_game && !m.done; const st = $('#stage'); if (!st) return; st.classList.toggle('open', open); st.classList.toggle('bananas', toy.k === 'banana');
    const bd = $('#r-board'); bd.classList.toggle('open', open); bd.classList.toggle('bananas', toy.k === 'banana'); [...st.querySelectorAll('.lane'), ...bd.children].forEach((l) => { const h = +l.dataset.lane; l.classList.toggle('on', open && toy.h === h); l.classList.toggle('mine', m.bet_h === h); l.disabled = !open; });
  }

  // ------------------------------------------------------------------ the race itself, drawn from the server's clock
  // Between stops each horse goes from one saved spot to the next, surging and fading along the way. The camera stays with whoever leads.
  const surge = (h, leg, t) => Math.sin(t * Math.PI) * 2.6 * Math.sin(h * 2.4 + leg * 1.7 + S.room.race_no) + Math.sin(t * Math.PI * 2) * 1.1 * Math.cos(h * 1.3 + leg * 2.9);
  let step = 0; let photoAt = 0; let went = '';
  function frame() {
    const st = $('#stage'); if (!st || !S) return; const r = S.room; const now = serverNow(); const leg = r.leg; const last = leg === 4;
    const run = r.phase === 'run' || r.phase === 'finish'; const t = run ? Math.max(0, Math.min(1, (now - r.starts_at) / (r.ends_at - r.starts_at))) : 1; const going = t > 0 && t < 1;
    const k = last ? 0.5 * t + 0.5 * t * t : t - (Math.sin(t * Math.PI * 2) / (Math.PI * 2)) * 0.6;      // eases out of a stop and into the next one; the last stretch only gets faster
    const hits = leg > 1 ? r.hits[leg - 2] : null; const from = Math.max(...r.pos[leg - 1]); const to = Math.max(...r.pos[leg]); const lead = from + (to - from) * k;
    // How far behind each one is. What hit it at the stop lands all at once, right out of the gate; its own running fills in the rest.
    const early = now - (r.starts_at - 1200); const j = Math.max(0, Math.min(1, (t * (last ? 7 : 5) - 0.15) / 1.25)); const jolt = j * j * (3 - 2 * j);
    const real = HORSES.map((_, i) => { const a = from - r.pos[leg - 1][i]; const b = to - r.pos[leg][i]; const e = hits ? (hits.u || 0) * (hits.c[i] - hits.b[i]) : 0; return a - e * jolt + (b - a + e) * k; });
    const gaps = real.map((g, i) => g - (going ? surge(i + 1, leg, t) * 1.15 * (last ? 1 - t * t : 1) : 0)); const front = Math.min(...gaps); const realFront = Math.min(...real);
    // Every stretch they run right across the screen, left to right. Coming out of a stop the camera swings back round in front of them.
    const W = st.clientWidth; const pan = leg === 1 || t > 0 ? 1 : Math.max(0, Math.min(1, early / 1150)); const nose = W * (t > 0 ? 0.42 + (last ? 0.46 * k ** 2.2 : 0.48 * k) : 0.9 - 0.48 * pan * pan * (3 - 2 * pan)); const world = lead * 64 - nose; const room = nose - W * 0.2;
    st.style.backgroundPositionX = `${-world}px`; $('.line.end', st).style.transform = `translateX(${last ? nose + (100 - lead) * 24 : -99}px)`; $('.line.start', st).style.transform = `translateX(${nose - lead * 64 + 6}px)`; st.classList.toggle('going', going); st.classList.toggle('bare', r.phase === 'run' && early > 150);
    const beat = Math.floor(now / 105) % 2;
    st.querySelectorAll('.runner').forEach((el, i) => {
      const x = nose - room * (1 - Math.exp(-((gaps[i] - front) * 9.5) / room)); const off = hits ? hits.c[i] - hits.b[i] : 0; const show = hits && r.phase === 'run' && early > 500 && early < 3400 && (hits.c[i] || hits.b[i]);
      const b = going ? (beat + i) % 2 : 0; el.classList.toggle('two', going ? !!b : false); el.classList.toggle('trip', !!(show && off < 0)); el.classList.toggle('dash', !!(show && off > 0));
      el.style.transform = `translate3d(${x}px, ${going ? -Math.abs(Math.sin(now / 130 * 1.57 + i)) * 4 : 0}px, 0)`;
      const hit = el.lastElementChild; const txt = show ? [(hits.c[i] ? `🥕${hits.c[i] > 1 ? '×' + hits.c[i] : ''}` : '') + (hits.b[i] ? `🍌${hits.b[i] > 1 ? '×' + hits.b[i] : ''}` : ''), off > 0 ? 'ZOOM!' : off < 0 ? 'SPLAT!' : 'EVEN'].join('\n') : ''; if (hit.textContent !== txt) hit.textContent = txt;
    });
    announce(gaps.map((g) => g - front), t, early); paintOdds(real.map((g) => g - realFront), t);
    const key = `${r.race_no}:${leg}`; if (hits && r.phase === 'run' && early > 500 && early < 1700 && went !== key) { went = key; hits.b.some(Boolean) ? sfx.slip() : sfx.yum(); } else if (leg === 1 && t > 0 && t < 0.2 && went !== key) { went = key; sfx.bell(); }
    if (going && now - step > 130) { step = now; sfx.hoof(beat); }
    const shot = last && t >= 1; if (shot && !st.classList.contains('shot')) { st.classList.add('shot'); if (now < r.ends_at + PHOTO) { photoAt = now; sfx.camera(); buzz(90); } }
  }
  (function loop() { requestAnimationFrame(loop); if (S && lastScreen.startsWith('track')) { if (part() !== 'track') { render(); return; } frame(); if (S.room.phase === 'run' && serverNow() >= S.room.ends_at && Date.now() - asked > 300) { asked = Date.now(); refresh(); } } }());

  // ------------------------------------------------------------------ taps
  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled) return;
    const d = b.dataset; const r = S && S.room; const redo = () => { regions['r-main'] = regions['r-panel'] = null; render(); };
    if (d.opt) { sfx.tap(); act('race_set_options', { ['p_' + d.opt]: Number(d.val) }); return; }
    if (d.horse) { sfx.tap(); pick.h = +d.horse; redo(); return; }
    if (d.toy) { sfx.tap(); toy.k = d.toy; redo(); return; }
    if (d.lane) { sfx.tap(); toy.h = +d.lane; redo(); return; }
    switch (d.act) {
      case 'less': case 'more': case 'allin': { sfx.tap(); const top = me().score; const cur = pick.amt || Math.min(top, 200); pick.amt = d.act === 'allin' ? top : d.act === 'more' ? Math.min(top, Math.floor(cur / 100) * 100 + 100) : Math.max(100, Math.ceil(cur / 100) * 100 - 100); redo(); break; }
      case 'bet': sfx.cash(); act('race_bet', { p_race: r.race_no, p_horse: pick.h, p_amount: pick.amt || Math.min(me().score, 200) }, b); break;
      case 'give': toy.k === 'carrot' ? sfx.yum() : sfx.slip(); act('race_pick', { p_race: r.race_no, p_leg: r.leg, p_horse: toy.h, p_kind: toy.k }, b); break;
      case 'start': sfx.tap(); act('race_start_game', {}, b); break;
      case 'next': sfx.tap(); act('race_next', {}, b); break;
      case 'again': sfx.tap(); act('race_play_again', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'Photo Finish', text: 'Join my Photo Finish lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (d.sure) { rpc('race_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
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
