/* Tall Tale: game client.
   Everyone makes up a lie to finish a strange but true fact, then tries to spot the truth among them. Which one is
   true, and who wrote the rest, stays on the server (supabase/tall-tale/install.sql) until every pick is in. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `tale${params.get('p')}_` : 'tale_';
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
    pick: () => { tone(620, 0, 0.05); tone(820, 0.05, 0.07); },
    lock: () => { tone(330, 0, 0.06, 'square', 0.07); tone(200, 0.06, 0.1, 'square', 0.08); },
    other: () => tone(420, 0, 0.07, 'triangle', 0.06),
    ask: () => { tone(660, 0, 0.1); tone(990, 0.1, 0.2); },
    card: () => { noise(0.12, 0.3); tone(300, 0, 0.12, 'triangle', 0.1, 520); },
    tick: () => tone(1100, 0, 0.05, 'square', 0.05),
    roll: () => { for (let i = 0; i < 12; i++) tone(i % 2 ? 190 : 160, i * 0.11, 0.09, 'triangle', 0.08); },
    show: () => { noise(0.25, 0.4); [523, 784, 1047].forEach((f, i) => tone(f, i * 0.07, 0.25)); },
    good: () => { tone(784, 0, 0.1); tone(1047, 0.09, 0.2); },
    miss: () => tone(220, 0, 0.4, 'triangle', 0.08, 120),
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
  let sent = '';                       // the fact I've already sent a lie for
  let draft = '';                      // what I've typed, kept safe if the screen is redrawn
  let warn = '';                       // "too close to the truth", shown by the box until I change it
  let sel = 0; let selFor = '';        // the one I think is true, and which fact that's for
  let locking = false;

  const player = (id) => (S && S.players.find((p) => p.id === id)) || { nickname: 'Someone', slot: 0, score: 0 };
  const me = () => player(S.me);
  const isHost = () => S && S.room.host_id === S.me;
  const serverNow = () => Date.now() + offset;
  const inGame = () => S.players.filter((p) => p.in_game);
  const here = () => inGame().filter((p) => !p.left && !p.skipped);
  const face = (p, cls = '') => `<span class="face ${cls}" style="--c:${COLORS[p.slot % 12]}">${esc((p.nickname || '?').trim().charAt(0).toUpperCase())}</span>`;
  const names = (list) => { const n = list.map((p) => `<b>${p.id === S.me ? 'you' : esc(p.nickname)}</b>`); return n.length < 2 ? n.join('') : `${n.slice(0, -1).join(', ')} and ${n[n.length - 1]}`; };
  const wrote = () => S.my_answer !== null || sent === String(S.room.round_no);
  const spotKey = (r) => `${r.round_no}:${r.a_no}`;
  const locked = () => me().locked || locking;
  // The fact, with a glowing gap (or what goes in it).
  const factHtml = (q, fill) => esc(q).replace('____', fill ? `<u class="on">${esc(fill)}</u>` : '<u aria-label="blank"></u>');

  function accept(state) {
    if (S && state.room.id === S.room.id && state.room.version < S.room.version) return;
    const prev = S;
    S = state; offset = state.now - Date.now();
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    if (window.GNSay) window.GNSay('tale', state, token);
    if (window.GNAway) window.GNAway('tale', state, (id) => rpc('gnaway_skip', { p_game: 'tale', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    react(prev, state);
    render();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('tale_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('tale-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'tale_pings', filter: `room_id=eq.${roomId}` }, refresh)
      .subscribe();
    channel.roomId = roomId;
  }

  function leaveLocal() {
    if (channel && sb) { sb.removeChannel(channel); channel = null; }
    S = null; code = null; store.set('code', null); regions = {}; lastScreen = ''; sent = ''; draft = ''; warn = ''; sel = 0; selFor = ''; locking = false; render();
  }

  // Check in every second during a round, slower otherwise.
  let beatNo = 0;
  setInterval(() => {
    beatNo++;
    if ((S && ['write', 'pick', 'reveal'].includes(S.room.phase)) || beatNo % 3 === 0) refresh();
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
    if (!a || a.round_no !== b.round_no || b.phase !== 'write') { sent = ''; warn = ''; if (!a || a.round_no !== b.round_no) draft = ''; }
    if (b.phase === 'pick') {
      const key = `${b.code}:${b.round_no}`;
      if (selFor !== key) {                                 // new choices, or this page was reloaded in the middle of picking
        selFor = key; sel = 0; locking = false;
        try { const kept = JSON.parse(store.get('sel') || 'null'); if (kept && kept.key === key) sel = kept.sel; } catch { /* start blank */ }
      }
    } else { locking = false; selFor = ''; store.set('sel', null); }
    if (!a) return;
    if (b.phase === 'write' && a.round_no !== b.round_no) { sfx.ask(); buzz(60); }
    if (b.phase === 'pick' && a.phase !== 'pick') { sfx.card(); buzz(40); }
    if (a.phase === b.phase && a.round_no === b.round_no && (b.phase === 'write' || b.phase === 'pick')) {
      const n = (st) => st.players.filter((p) => (b.phase === 'write' ? p.wrote : p.locked) && p.id !== st.me).length;
      if (n(next) > n(prev)) sfx.other();
    }
    if (b.phase === 'over' && a.phase !== 'over') sfx.win();
  }

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  const SIGN = '<svg class="sign" viewBox="0 0 160 110" aria-hidden="true" fill="none" stroke-linecap="round" stroke-linejoin="round"><g stroke="#5ce1ff" stroke-width="4.5"><path d="M66 22c22-12 46 0 46 26 0 14-5 22-15 27v17H62V79c-13-1-18-6-17-15l-1-6"/><path d="M80 46a4 4 0 1 1 .1 0"/></g><path d="M66 38L12 50c-5 1-5 8 0 8l54 0" stroke="#ffd447" stroke-width="4.5"/><path d="M28 47v11M42 44v14" stroke="#ffd447" stroke-width="3"/><path d="M62 72h12" stroke="#5ce1ff" stroke-width="4.5"/><path d="M128 30l10-6M132 46h12M128 62l10 6" stroke="#fff" stroke-width="4"/></svg>';
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      ${window.GNBox()}
      <div class="gn-sign">
      <p class="tagline">Make up a lie.<br>Spot the truth.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      </div>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>Everyone sees a strange but <b>true</b> fact with a piece missing.</li>
          <li>Make up a lie to fill it in. Make it sound true.</li>
          <li>All the lies show up mixed in with the real answer. Pick the one you think is true and lock it in. You can't pick your own.</li>
          <li>Once everyone is locked in, you see who fell for what, then the truth.</li>
          <li>Finding the truth is <b>2</b> points. You get <b>1</b> point for each person who falls for your lie.</li>
          <li>Most points after the last fact wins. Best with 4 or more.</li>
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
    try { openLobby = await rpc('tale_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('tale_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('tale_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }

  // ------------------------------------------------------------------ pieces of the screen
  function titleText() {
    const r = S.room;
    if (r.phase === 'lobby') return 'Lobby';
    if (r.phase === 'over') return 'Game over';
    return `Fact ${r.round_no} of ${r.facts}`;
  }
  const topbar = () => `<header class="topbar">
    <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
    <div class="title">${titleText()}</div>
    <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
  </header>`;
  const seg = (name, cur, opts) => `<div class="seg" role="group">${opts.map(([v, label]) => `<button class="${String(cur) === String(v) ? 'on' : ''}" data-opt="${name}" data-val="${v}" aria-pressed="${String(cur) === String(v)}">${label}</button>`).join('')}</div>`;
  const roster = (list, mark) => `<ul class="roster">${list.map((p) => `<li class="row ${mark.cls ? mark.cls(p) : ''}">${face(p)}<span class="who">${esc(p.nickname)}${p.id === S.me ? ' <em>(you)</em>' : ''}</span>${mark.tag ? mark.tag(p) : ''}${p.connected ? '' : '<span class="tag">away</span>'}</li>`).join('')}</ul>`;
  const bar = () => (S.room.phase_ends_at ? '<div class="bar"><i id="bar"></i></div>' : '');
  const size = (t, a, b) => (t.length > b ? 'xs' : t.length > a ? 'sm' : '');

  function lobbyHtml() {
    const r = S.room; const host = isHost(); const n = Math.min(S.players.filter((p) => p.connected).length, 12);
    return `${window.GNBox()}<p class="eyebrow">Lobby open</p>
      <h1>${host ? 'Get everyone in' : "You're in"}</h1>
      <p class="dim">Everyone else opens this page and taps <b>Join lobby</b>. 3 to 12 players, best with 4 or more.</p>
      <button class="link" data-act="share">Share the link</button>
      <h3>Players <span>${S.players.length}</span></h3>
      ${roster(S.players, { tag: (p) => (p.id === r.host_id ? '<span class="tag host">Host</span>' : '') })}
      ${host ? `
        <div class="opt"><span>Facts</span>${seg('facts', r.facts, [[3, '3'], [5, '5'], [8, '8']])}</div>
        <div class="opt"><span>Timer</span>${seg('timed', r.timed ? 1 : 0, [[1, 'On'], [0, 'No timer']])}</div>
        <button class="btn primary" data-act="start" ${n < 3 ? 'disabled' : ''}>${n < 3 ? `Need ${3 - n} more player${n === 2 ? '' : 's'}` : 'Start'}</button>`
      : `<p class="dim center"><b>${r.facts} facts</b> · <b>${r.timed ? 'timer on' : 'no timer'}</b></p>
         <p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start…</p>`}`;
  }

  // Who's done, as faces.
  const doneRow = (list, ok) => `<div class="locks ${list.length > 6 ? 'many' : ''}">${list.map((p) => `<div class="${ok(p) ? 'ok' : 'no'}">${face(p)}<span class="who">${esc(p.nickname)}</span></div>`).join('')}</div>`;

  // ------------------------------------------------------------------ writing
  function writeHtml() {
    const q = S.room.q; const ask = me().in_game && !wrote(); const mine = S.my_answer || draft;
    return `${bar()}<p class="eyebrow center">${ask ? 'Make up a lie' : me().in_game ? 'Your lie is in' : "You're in from the next fact"}</p>
      <div class="q ${size(q, 70, 95)}">${factHtml(q)}</div>
      ${ask ? `<form id="ans-form" autocomplete="off"><textarea id="ans-in" class="${warn ? 'bad' : ''}" maxlength="40" rows="2" placeholder="Your lie" aria-label="Your lie" autocapitalize="none" enterkeyhint="send"></textarea>
        <p class="center hint ${warn ? 'warn' : 'dim'}" id="hint">${warn ? esc(warn) : 'Make it sound true. You score for everyone who falls for it.'}</p>
        <button class="btn primary" type="submit">Send it</button></form>`
      : mine && me().in_game ? `<div class="note ${size(mine, 18, 30)}">${esc(mine)}</div>` : ''}`;
  }
  function writeFoot() {
    const list = here(); const ok = (p) => p.wrote || (p.id === S.me && wrote()); const left = list.filter((p) => !ok(p));
    if (me().in_game && !wrote()) return `<p class="dim center count-line">${list.length - left.length} of ${list.length} are done</p>`;
    return `${doneRow(list, ok)}<p class="dim center">${left.length ? left.length < 6 ? `Waiting on ${names(left)}` : `Waiting on ${left.length} more` : 'Mixing in the truth…'}</p>`;
  }

  // ------------------------------------------------------------------ picking the truth
  function pickHtml() {
    const r = S.room; const live = me().in_game && !locked(); const on = me().locked ? S.my_pick : sel;
    return `${bar()}<div class="q mini">${factHtml(r.q)}</div>
      <p class="eyebrow center">${!me().in_game ? "You're in from the next fact" : live ? 'Which one is true?' : "You're locked in"}</p>
      <div id="rows" class="${r.choices.length > 7 ? 'lots' : ''}">${r.choices.map((t, i) => {
        const k = i + 1; if (k === r.mine) return `<div class="an own"><span class="tx ${size(t, 18, 28)}">${esc(t)}</span><span class="yours">Yours</span></div>`;
        return `<button class="an ${k === on ? 'sel' : ''}" data-slot="${k}" ${live ? '' : 'disabled'} aria-pressed="${k === on}"><span class="tx ${size(t, 22, 32)}">${esc(t)}</span></button>`;
      }).join('')}</div>`;
  }
  function pickFoot() {
    const list = here(); const ok = (p) => p.locked || (p.id === S.me && locking); const left = list.filter((p) => !ok(p));
    if (!me().in_game || locked()) return `${doneRow(list, ok)}<p class="dim center">${left.length ? left.length < 6 ? `Waiting on ${names(left)}` : `Waiting on ${left.length} more` : 'Here we go…'}</p>`;
    return `<button class="btn primary" data-act="lock" ${sel ? '' : 'disabled'}>${sel ? 'Lock it in' : 'Pick one'}</button>
      <p class="dim center tiny">${list.length - left.length} of ${list.length} locked in</p>`;
  }

  // ------------------------------------------------------------------ the reveal: each lie that fooled someone, then the truth
  const step = () => (serverNow() - S.room.revealed_at > (S.room.result.true ? 1700 : 2400) ? 1 : 0);
  const faceRow = (ids) => `<div class="fs ${ids.length > 5 ? 'many' : ''}">${ids.map((id) => { const p = player(id); return `<div>${face(p)}<span class="who">${esc(p.nickname)}</span></div>`; }).join('')}</div>`;
  function revealHtml() {
    const r = S.room; const x = r.result; const k = step();
    if (!x.true) {
      return `<div class="q mini">${factHtml(r.q)}</div><div class="mid-gap"></div>
        <div class="note lie ${size(x.t, 18, 30)}">${esc(x.t)}</div>
        <p class="eyebrow center">Who fell for it</p>${faceRow(x.who)}
        <div class="after ${k ? 'on' : ''}"><p class="stamp">That's a lie</p><p class="dim center">Made up by</p>
        ${x.by.map((id) => { const p = player(id); return `<div class="r by">${face(p)}<span class="who">${esc(p.nickname)}</span><small>fooled ${x.who.length} ${x.who.length === 1 ? 'person' : 'people'}</small><b>+${x.who.length}</b></div>`; }).join('')}</div><div class="mid-gap"></div>`;
    }
    if (!k) return `<div class="stage"><div class="q">${factHtml(r.q)}</div><p class="eyebrow">And the truth is…</p></div>`;
    const list = [...inGame()].sort((a, b) => b.score - a.score || b.gain - a.gain);
    const why = (p) => { const hit = x.who.includes(p.id); const n = p.gain - (hit ? 2 : 0); return hit && n ? `truth, fooled ${n}` : hit ? 'found the truth' : n ? `fooled ${n}` : ''; };
    return `<div class="q mini tru">${factHtml(r.q, x.t)}</div><p class="stamp tru">It's true</p>
      ${x.note ? `<p class="dim center fact-note">${esc(x.note)}</p>` : ''}
      <p class="dim center tiny">${!x.lies ? 'Nobody wrote a lie this time.' : x.who.length ? '' : 'Nobody found it.'}</p>
      <ul class="list on"><li class="hd"><small>This fact</small><small>Total</small></li>
      ${list.map((p) => `<li class="r ${x.who.includes(p.id) ? 'ok' : ''} ${p.gain ? '' : 'z'}">${face(p)}<span class="who">${esc(p.nickname)}</span><small>${why(p)}</small><b>${p.gain ? '+' + p.gain : '0'}</b><i>${p.score}</i></li>`).join('')}</ul>`;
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
    const shown = r.phase === 'reveal' && step() === 1;
    if (!isHost()) return shown && !r.timed ? `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to go on…</p>` : '';
    if (shown) return `<button class="btn primary" data-act="next">${!r.result.true ? 'Next' : r.round_no < r.facts ? 'Next fact' : 'See who won'}</button>`;
    if (r.phase === 'write' && wrote()) return '<button class="link" data-act="next" data-ask="Tap again to go on without them">Go on without them</button>';
    if (r.phase === 'pick' && (locked() || !me().in_game)) return '<button class="link" data-act="next" data-ask="Tap again to start the reveal">Start the reveal now</button>';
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
    screen(`game:${ph}:${S.room.round_no}:${S.room.a_no}`, '<div id="r-top"></div><section><div id="r-main"></div><div id="r-foot"></div><div id="r-host"></div></section>');
    patch('r-top', topbar());
    const was = $('#rows') ? $('#rows').scrollTop : 0;
    patch('r-main', ({ lobby: lobbyHtml, write: writeHtml, pick: pickHtml, reveal: revealHtml, over: overHtml }[ph])());
    if ($('#rows')) $('#rows').scrollTop = was;
    const box = $('#ans-in'); if (box && !box.value && draft) box.value = draft;
    patch('r-foot', ph === 'write' ? writeFoot() : ph === 'pick' ? pickFoot() : '');
    patch('r-host', ['write', 'pick', 'reveal'].includes(ph) ? hostHtml() : '');
  }

  // Clock work: the time bar, last-second sends, and the steps of the reveal.
  let lastSec = 0; let lastStep = '';
  setInterval(() => {
    if (!S) return;
    const r = S.room;
    if ((r.phase === 'write' || r.phase === 'pick') && r.phase_ends_at) {
      const ms = Math.max(0, r.phase_ends_at - serverNow()); const s = Math.ceil(ms / 1000); const el = $('#bar');
      if (el) { el.style.transform = `scaleX(${Math.min(1, ms / (r.phase === 'write' ? 60000 : 45000))})`; el.classList.toggle('low', s <= 10); }
      const todo = me().in_game && (r.phase === 'write' ? !wrote() : !locked());
      if (s !== lastSec) { lastSec = s; if (s <= 5 && s > 0 && todo) sfx.tick(); if (!s) refresh(); }
      if (!ms && r.phase === 'write' && todo && $('#ans-in') && $('#ans-in').value.trim()) sendAnswer();      // out of time: send what's there
      if (!ms && r.phase === 'pick' && todo && sel) lockIn();
    } else if (r.phase === 'reveal') {
      const k = `${spotKey(r)}:${step()}`;
      if (k !== lastStep) {
        lastStep = k; render();
        const x = r.result; const my = x.who.includes(S.me);
        if (!step()) { if (x.true) sfx.roll(); else { sfx.card(); if (my) buzz(60); } }
        else if (x.true) { sfx.show(); (my ? sfx.good : sfx.miss)(); if (my) buzz([80, 50, 160]); }
        else if (x.by.includes(S.me)) { sfx.good(); buzz([80, 50, 160]); } else sfx.miss();
      }
    }
  }, 60);

  // ------------------------------------------------------------------ touch
  async function sendAnswer() {
    const el = $('#ans-in'); const v = el ? el.value.trim() : '';
    if (!S || S.room.phase !== 'write' || !me().in_game || wrote()) return;
    if (!v) { toast('Make something up first.'); if (el) el.focus(); return; }
    const round = S.room.round_no; draft = v; sent = String(round); sfx.lock(); buzz(40); el.blur(); render();
    try { accept(await rpc('tale_answer', { p_code: code, p_token: token, p_answer: v, p_round: round })); }
    catch (e) {
      if (S && S.room.phase === 'write' && S.room.round_no === round) {
        sent = ''; warn = /too close/i.test(e.message) ? e.message : ''; render();
        const box = $('#ans-in'); if (warn && box) { buzz([40, 40, 40]); sfx.miss(); box.focus(); box.select(); }
      }
      if (!warn) toast(e.message);
      refresh();
    }
  }
  function choose(k) {
    if (!S || S.room.phase !== 'pick' || !me().in_game || locked()) return;
    sel = k; store.set('sel', JSON.stringify({ key: selFor, sel })); sfx.pick(); buzz(25); render();
  }
  async function lockIn() {
    if (!S || S.room.phase !== 'pick' || !me().in_game || locked() || !sel) return;
    const round = S.room.round_no; locking = true; sfx.lock(); buzz(40); render();
    if (!await act('tale_pick', { p_choice: sel, p_round: round }) && S && S.room.phase === 'pick') { locking = false; render(); }
  }
  app.addEventListener('input', (ev) => { if (ev.target.id !== 'ans-in') return; draft = ev.target.value; if (warn) { warn = ''; ev.target.classList.remove('bad'); const h = $('#hint'); if (h) { h.textContent = 'Make it sound true. You score for everyone who falls for it.'; h.className = 'center hint dim'; } } });
  app.addEventListener('submit', (ev) => { if (ev.target.id === 'ans-form') { ev.preventDefault(); sendAnswer(); } });
  app.addEventListener('keydown', (ev) => { if (ev.target.id === 'ans-in' && ev.key === 'Enter' && !ev.shiftKey && !ev.isComposing) { ev.preventDefault(); sendAnswer(); } });

  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled) return;
    const d = b.dataset;
    if (d.slot) { choose(Number(d.slot)); return; }
    if (d.opt) { sfx.tap(); act('tale_set_options', d.opt === 'facts' ? { p_facts: Number(d.val) } : { p_timed: d.val === '1' }); return; }
    switch (d.act) {
      case 'start': sfx.tap(); act('tale_start_game', {}, b); break;
      case 'lock': lockIn(); break;
      case 'next':
        if (d.ask && !d.sure) { d.sure = '1'; const was = b.textContent; b.textContent = d.ask; setTimeout(() => { if (b.isConnected) { delete d.sure; b.textContent = was; } }, 2500); break; }
        sfx.tap(); act('tale_next', { p_round: S.room.round_no, p_a: S.room.a_no, p_phase: S.room.phase }, b); break;
      case 'again': sfx.tap(); act('tale_play_again', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'Tall Tale', text: 'Join my Tall Tale lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (d.sure) { rpc('tale_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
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
