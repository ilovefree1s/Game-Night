/* Loose Screw: game client.
   Your order is at the top; the button for it is on somebody else's phone. Your own four buttons are underneath.
   The server hands out orders, checks every press and keeps the log (supabase/loose-screw/install.sql). Only the saboteur's own
   phone is ever told who the saboteur is, and their screen looks like everybody else's. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `screw${params.get('p')}_` : 'screw_';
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
  const noise = (dur, vol, low = 800) => {
    if (muted) return; vol *= window.GNAudio ? window.GNAudio.sfx() : 1;
    try { const a = ctx(); const b = a.createBuffer(1, a.sampleRate * dur, a.sampleRate); const x = b.getChannelData(0); for (let i = 0; i < x.length; i++) x[i] = (Math.random() * 2 - 1) * (1 - i / x.length) ** 2; const s = a.createBufferSource(); s.buffer = b; const f = a.createBiquadFilter(); f.type = 'lowpass'; f.frequency.value = low; const g = a.createGain(); g.gain.value = vol; s.connect(f).connect(g).connect(a.destination); s.start(); } catch { /* audio is optional */ }
  };
  const sfx = {
    tap: () => tone(520, 0, 0.07),
    press: (k) => { if (k === 'push') { tone(210, 0, 0.09, 'square', 0.06, 120); noise(0.12, 0.15); } else tone(k === 'flip' ? 380 : 460, 0, 0.05, 'square', 0.05, 300); },
    good: () => { tone(880, 0, 0.07, 'triangle', 0.09); tone(1175, 0.06, 0.12, 'triangle', 0.09); },
    bad: () => { tone(220, 0, 0.22, 'sawtooth', 0.06, 110); noise(0.25, 0.2); },
    alarm: () => { for (let i = 0; i < 3; i++) { tone(740, i * 0.36, 0.16, 'square', 0.04); tone(560, i * 0.36 + 0.17, 0.16, 'square', 0.04); } },
    job: () => { tone(196, 0, 0.3, 'triangle', 0.1); tone(233, 0.28, 0.5, 'triangle', 0.1); },
    gong: () => { tone(330, 0, 0.9, 'triangle', 0.12); tone(247, 0.18, 1, 'triangle', 0.1); },
    beep: () => tone(440, 0, 0.09, 'square', 0.04),
    go: () => { tone(880, 0, 0.09, 'square', 0.06); tone(1320, 0.09, 0.14, 'square', 0.06); },
    boom: () => { noise(1.6, 0.8, 500); tone(110, 0, 1.2, 'sawtooth', 0.12, 30); },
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
    if (window.GNSay) window.GNSay('screw', state, token);
    if (window.GNAway) window.GNAway('screw', state, (id) => rpc('gnaway_skip', { p_game: 'screw', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    react(prev, state);
    render();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('screw_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('screw-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'screw_pings', filter: `room_id=eq.${roomId}` }, refresh)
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
    if ((S && ['job', 'fly', 'meet', 'verdict'].includes(S.room.phase)) || beatNo % 3 === 0) refresh();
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
    if (b.phase !== a.phase || b.round !== a.round) { local = {}; view = 'log'; pick = undefined; }
    if (b.phase === 'fly' && a.phase === 'fly' && b.round === a.round) {
      if (a.order && (!b.order || b.order.id !== a.order.id) && !a.order.fake) { if (next.now < a.order.to) sfx.good(); else { sfx.bad(); buzz(80); } }
      if (b.health < a.health) { const el = $('.ship'); if (el) { el.classList.remove('ouch'); void el.offsetWidth; el.classList.add('ouch'); } if (b.health <= 25 && a.health > 25) sfx.alarm(); }
    }
    if (b.phase === 'job' && a.phase !== 'job') { sfx.job(); buzz(60); }
    if (b.phase === 'meet' && a.phase !== 'meet') { sfx.gong(); buzz([60, 60, 60]); }
    if (b.phase === 'verdict' && a.phase !== 'verdict') b.verdict && b.verdict.out ? sfx.bad() : sfx.tap();
    if (b.phase === 'over' && a.phase !== 'over') { if (b.why === 'blew') { sfx.boom(); buzz([200, 60, 300]); } else sfx.win(); }
  }

  let local = {}; let view = 'log'; let pick;          // a button shows its new setting right away; the log or the vote; who I'm about to vote for
  const waitingOn = () => S.players.filter((p) => p.in_game && !p.done && !p.gone && !p.skipped && p.id !== S.me);
  const waitHtml = () => { const w = waitingOn(); return w.length ? `<p class="wait">${w.slice(0, 6).map((p) => face(p)).join('')}<span>Waiting for ${w.length > 3 ? w.length + ' people' : w.map((p) => esc(p.nickname)).join(w.length === 2 ? ' and ' : ', ')}</span></p>` : '<p class="wait"><span>Here we go…</span></p>'; };
  const ship = () => { const h = S.room.health; return `<div class="ship ${h <= 25 ? 'low' : h <= 55 ? 'mid' : ''}"><i class="mini"></i><u><i style="width:${h}%"></i></u><b>${h}%</b></div>`; };

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      ${window.GNBox()}
      <div class="gn-sign">
      <p class="tagline">Yell. Listen. Trust nobody.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      </div>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>Your phone shows an <b>order to yell</b> and <b>four buttons</b>. The button for your order is on <b>somebody else's phone</b>, so yell it.</li>
          <li>Listen for your own buttons while you yell. Do what you hear, fast. Every order that runs out <b>hurts the ship</b>.</li>
          <li>One person is secretly the <b>saboteur</b>. They want the ship to blow up. They might yell a <b>fake order</b>, or "miss" things on purpose.</li>
          <li>After each round the <b>ship's log</b> shows what went wrong, but not who did it. Argue it out, then everybody votes.</li>
          <li>The crew wins by catching the saboteur or lasting <b>four rounds</b>. Pick the wrong person and the ship takes a hit.</li>
          <li>With 2 or 3 people, or if you'd rather, play as one team with no saboteur.</li>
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
    try { openLobby = await rpc('screw_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('screw_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('screw_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }




  // ------------------------------------------------------------------ pieces of the screen
  const title = () => { const r = S.room; return r.phase === 'lobby' ? 'Lobby' : r.phase === 'over' ? 'Game over' : r.phase === 'job' ? 'Your job' : `Round ${r.round} of 4`; };
  const topbar = () => `<header class="topbar">
    <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
    <div class="title">${title()}</div>
    <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
  </header>`;
  const seg = (name, cur, opts) => `<div class="seg" role="group">${opts.map(([v, label]) => `<button class="${String(cur) === String(v) ? 'on' : ''}" data-opt="${name}" data-val="${v}" aria-pressed="${String(cur) === String(v)}">${label}</button>`).join('')}</div>`;
  const you = (p) => (p.id === S.me ? ' <em>(you)</em>' : '');
  const roster = (list, mark = {}) => `<ul class="roster">${list.map((p) => `<li class="row ${mark.cls ? mark.cls(p) : ''}">${face(p)}<span class="who">${esc(p.nickname)}${you(p)}</span>${mark.tag ? mark.tag(p) : ''}${p.connected ? '' : '<span class="tag">away</span>'}</li>`).join('')}</ul>`;

  function lobbyHtml() {
    const r = S.room; const host = isHost(); const list = S.players; const n = list.length; const sab = r.mode === 'sab'; const need = (sab ? 4 : 2) - n;
    return `${window.GNBox()}<p class="eyebrow">Lobby open</p>
      <h1>${host ? 'Get everyone in' : "You're in"}</h1>
      <p class="dim">Everyone else opens this page and taps <b>Join lobby</b>. Play in the same room. 4 to 10 players for a saboteur, or 2 and up as a team.</p>
      <button class="link" data-act="share">Share the link</button>
      <h3>Players <span>${n}</span></h3>${roster(list, { tag: (p) => (p.id === r.host_id ? '<span class="tag host">Host</span>' : '') })}
      ${host ? `
        <div class="opt"><span>How to play</span>${seg('mode', r.mode, [['sab', 'Saboteur'], ['team', 'One team']])}</div>
        <div class="opt"><span>Speed</span>${seg('level', r.level, [[1, 'Easy'], [2, 'Normal'], [3, 'Hard']])}</div>
        <button class="btn primary" data-act="start" ${need > 0 ? 'disabled' : ''}>${need > 0 ? `Need ${need} more ${need === 1 ? 'player' : 'players'}` : 'Start'}</button>`
      : `<p class="dim center"><b>${sab ? 'One secret saboteur' : 'One team, no saboteur'}</b> · ${['', 'easy', 'normal', 'hard'][r.level]}</p><p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start…</p>`}`;
  }

  function jobHtml() {
    const s = S.room.sab; const m = me(); if (!m.in_game) return "<h1 class='mid'>You're in from the next round</h1>";
    if (m.done) return `<div class="jobcard back"><b>🔒</b><h1>Job hidden</h1><p>Remember what you are.</p></div>${waitHtml()}`;
    return `<p class="eyebrow center">Don't let anyone see this</p>
      <div class="jobcard ${s ? 'bad' : 'good'}"><b>${s ? '🔧' : '🧑‍🚀'}</b><h1>${s ? "You're the saboteur" : "You're on the crew"}</h1><p>${s ? "Make the ship blow up, and don't get caught." : 'Keep the ship alive, and figure out who the saboteur is.'}</p></div>
      ${s ? `<ul class="tips"><li><b>Fake orders:</b> when you see a little <i class="dot on"></i> on your order card, tap the card. It turns into a fake order. Yell it like normal.</li><li><b>Miss things:</b> pretend you didn't hear, or hit the wrong one.</li><li>Do enough good work that nobody suspects you.</li></ul>`
        : `<ul class="tips"><li>Yell your order. The button is on somebody else's phone.</li><li>Listen for your own four buttons.</li><li>Remember <b>who yelled what</b>. You'll need it.</li></ul>`}
      <button class="btn primary" data-act="ready">Got it</button>`;
  }

  // One of my buttons
  const KNOB = {
    flip: (c, v) => c.opts.map((o) => `<button class="key ${v === o ? 'on' : ''}" data-press="${c.id}" data-v="${o}">${o}</button>`).join(''),
    push: (c) => `<button class="key big" data-press="${c.id}" data-v="go">${esc(c.verb)}</button>`,
    num: (c, v) => c.opts.map((o) => `<button class="key n ${v === o ? 'on' : ''}" data-press="${c.id}" data-v="${o}">${o}</button>`).join(''),
    pick: (c, v) => c.opts.map((o) => `<button class="key w ${v === o ? 'on' : ''}" data-press="${c.id}" data-v="${o}">${o}</button>`).join(''),
  };
  const valOf = (c) => (local[c.id] && Date.now() < local[c.id].t ? local[c.id].v : c.val);
  const panelHtml = () => (S.room.panel || []).map((c) => `<div class="unit k-${c.kind}"><h2>${esc(c.n)}</h2><div class="keys">${KNOB[c.kind](c, valOf(c))}</div></div>`).join('');
  function orderHtml() {
    const r = S.room; const o = r.order; const now = serverNow();
    if (now < r.starts_at) return '<small>Read your buttons</small><p class="cnt" id="cnt"></p>';
    return o ? `<small>Yell this</small><p>${esc(o.t)}!</p>${r.sab ? `<i class="dot ${o.fake ? 'fake' : now >= r.fake_at ? 'on' : ''}"></i>` : ''}` : '<small>Hold on</small><p>…</p>';
  }

  const LOG = { stray: ['⚠️', 'Somebody did that. Nobody was told to.'], missed: ['⏰', ''], wrong: ['❌', 'Somebody set it wrong first'] };
  function logHtml() {
    const l = S.room.log || [];
    return l.length ? `<ul class="log">${l.map((x) => `<li class="${x.k}"><i>${LOG[x.k][0]}</i><b>${esc(x.t)}</b><small>${x.k === 'missed' ? `Never got done${x.n > 1 ? ` (${x.n} times)` : ''}` : LOG[x.k][1] + (x.n > 1 ? ` (${x.n} times)` : '')}</small></li>`).join('')}</ul>` : '<p class="dim center">Nothing went wrong. Suspicious.</p>';
  }
  const mineHtml = () => ((S.room.panel || []).length ? `<p class="dim center tiny">You had: ${S.room.panel.map((c) => `<b>${esc(c.n)}</b>`).join(', ')}</p>` : '');
  function meetHtml() {
    const r = S.room; const m = me();
    if (r.mode === 'team') return `${ship()}<h1 class="mid">What went wrong?</h1>${logHtml()}${isHost() ? '<button class="btn primary" data-act="next">Next round</button>' : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to go on…</p>`}`;
    if (!m.in_game) return `${ship()}<h1 class="mid">The ship's log</h1>${logHtml()}${waitHtml()}`;
    if (m.done) return `${ship()}<h1 class="mid">${m.vote === S.me ? "You said you're not sure" : `You voted for ${esc(player(m.vote).nickname)}`}</h1>${waitHtml()}${logHtml()}`;
    if (view === 'log') return `${ship()}<h1 class="mid">What went wrong?</h1>${logHtml()}${mineHtml()}<p class="dim center">Who yelled that? Who has that button? <b>Argue it out.</b></p><button class="btn primary" data-act="tovote">Go vote</button>`;
    const list = inGame().filter((p) => p.id !== S.me && !p.gone);
    return `${ship()}<h1 class="mid">Who's the saboteur?</h1><div class="sus">${list.map((p) => `<button class="${pick === p.id ? 'on' : ''}" data-sus="${p.id}">${face(p)}<span>${esc(p.nickname)}</span></button>`).join('')}<button class="${pick === null ? 'on' : ''}" data-sus=""><span>Not sure yet</span></button></div>
      <p class="dim center">More than half have to agree. Guess wrong and the ship takes a hit.</p>
      <button class="btn primary" data-act="vote" ${pick === undefined ? 'disabled' : ''}>${pick === undefined ? 'Pick someone' : pick === null ? "I'm not sure yet" : `Vote for ${esc(player(pick).nickname)}`}</button><button class="link" data-act="tolog">Back to the log</button>`;
  }

  const votesHtml = (v) => { const by = {}; v.votes.forEach((x) => { (by[x.for || ''] = by[x.for || ''] || []).push(x.who); }); return `<ul class="votes">${Object.keys(by).sort((a, b) => !a - !b || by[b].length - by[a].length).map((k) => `<li>${k ? `${face(player(k))}<span class="who">${esc(player(k).nickname)}</span>` : '<span class="who">Not sure</span>'}<span class="by">${by[k].map((w) => face(player(w))).join('')}</span></li>`).join('')}</ul>`; };
  function verdictHtml() {
    const r = S.room; const v = r.verdict || { votes: [] }; const p = v.out && player(v.out);
    return `${ship()}<div class="jobcard ${p ? 'bad' : 'back'}">${p ? `${face(p, 'big')}<h1>${esc(p.nickname)} is NOT the saboteur</h1><p>The ship took a hit while you argued.</p>` : '<b>🤷</b><h1>Nobody got accused</h1><p>The saboteur is still on board.</p>'}</div>
      ${votesHtml(v)}${isHost() ? `<button class="btn primary" data-act="next">Round ${r.round + 1}</button>` : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to go on…</p>`}`;
  }

  function overHtml() {
    const r = S.room; const crew = r.winner === 'crew'; const t = r.truth; const sp = t && player(t.id); const list = (a) => a.slice(0, 5).map(esc).join(', ') + (a.length > 5 ? ` and ${a.length - 5} more` : '');
    const why = { caught: 'You caught the saboteur', survived: `You lasted all four rounds with ${r.health}% of a ship`, blew: `Round ${r.round} was the end of it`, left: r.winner === 'none' ? 'Not enough people left' : 'The saboteur ran away' }[r.why];
    const head = r.winner === 'none' ? "That's it" : crew ? 'The crew wins!' : t ? `${t.id === S.me ? 'You win' : esc(sp.nickname) + ' wins'}!` : 'The ship blew up!';
    const row = (icon, n, one, many, a) => (n ? `<li><i>${icon}</i><b>${n} ${n === 1 ? one : many}</b><small>${list(a)}</small></li>` : '');
    return `<div class="end ${crew ? 'good' : 'bad'}"><i class="art"></i><h1>${head}</h1><p>${why}</p></div>
      ${t ? `<div class="truth">${face(sp)}<span class="who">${t.id === S.me ? 'You were' : `${esc(sp.nickname)} was`} the saboteur</span></div>
        <ul class="log">${row('🤥', t.fakes.length, 'fake order worked', 'fake orders worked', t.fakes)}${row('🙉', t.ignored.length, 'order "missed" on their buttons', 'orders "missed" on their buttons', t.ignored)}${row('🤐', t.silent.length, 'order of theirs never got done', 'orders of theirs never got done', t.silent)}</ul>` : ''}
      ${isHost() ? '<button class="btn primary" data-act="again">Play again</button>' : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start another game…</p>`}`;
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
    const r = S.room; const fly = r.phase === 'fly' && me().in_game && (r.panel || []).length > 0; document.body.dataset.part = fly ? 'fly' : r.phase;
    screen(`${r.phase}:${r.round}:${fly}`, `<div id="r-top"></div><section>${fly ? '<button class="order" id="order" type="button"><div id="r-order"></div><u><i id="tick"></i></u></button><p class="mine">Your buttons. Listen for these</p><div class="panel" id="r-panel"></div><div class="foot"><div id="r-ship"></div><p class="clock" id="clock"></p></div>' : '<div id="r-main"></div>'}</section>`);
    patch('r-top', topbar());
    if (!fly) { patch('r-main', { lobby: lobbyHtml, job: jobHtml, fly: () => `${ship()}<h1 class="mid">You're in from the next round</h1>`, meet: meetHtml, verdict: verdictHtml, over: overHtml }[r.phase]()); return; }
    patch('r-ship', ship()); patch('r-order', orderHtml()); patch('r-panel', panelHtml()); paintClock();
  }

  // Clock work: the countdown, the bar on the order card, and the seconds left
  let lastBeep = 0;
  function paintClock() {
    const r = S && S.room; if (!r || r.phase !== 'fly' || !$('#order')) return; const now = serverNow(); const card = $('#order');
    if (now < r.starts_at) { const n = Math.max(1, Math.ceil((r.starts_at - now) / 1000)); const el = $('#cnt'); if (el) el.textContent = n; $('#tick').style.transform = 'scaleX(1)'; $('#clock').textContent = ''; if (n !== lastBeep) { lastBeep = n; sfx.beep(); } return; }
    if (lastBeep) { lastBeep = 0; sfx.go(); render(); return; }
    const o = r.order; const k = o ? Math.max(0, Math.min(1, (o.to - now) / (o.to - o.from))) : 0; $('#tick').style.transform = `scaleX(${k})`; card.classList.toggle('hurry', !!o && k < 0.3);
    $('#clock').textContent = `${Math.max(0, Math.ceil((r.ends_at - now) / 1000))}s`;
    if (r.sab && o && !o.fake) { const d = $('.order .dot'); if (d) d.classList.toggle('on', now >= r.fake_at); }
    if ((now >= r.ends_at || (o && now > o.to + 1000)) && Date.now() - asked > 400) { asked = Date.now(); refresh(); }
  }
  setInterval(() => { if (S) paintClock(); }, 60);

  // ------------------------------------------------------------------ taps
  document.addEventListener('pointerdown', (ev) => {            // buttons on the ship answer the moment you touch them
    const b = ev.target.closest('[data-press]'); if (!b || !S || S.room.phase !== 'fly') return; ev.preventDefault();
    const r = S.room; const c = r.panel.find((x) => x.id === +b.dataset.press); const v = b.dataset.v; if (!c || serverNow() < r.starts_at) return;
    b.classList.remove('hit'); void b.offsetWidth; b.classList.add('hit'); buzz(15);
    if (c.kind !== 'push') { if (valOf(c) === v) return; local[c.id] = { v, t: Date.now() + 1500 }; b.parentNode.querySelectorAll('.key').forEach((k) => k.classList.toggle('on', k.dataset.v === v)); }
    else { if (local[c.id] && Date.now() < local[c.id].t) return; local[c.id] = { v: '', t: Date.now() + 500 }; }
    sfx.press(c.kind); act('screw_press', { p_round: r.round, p_ctl: c.id, p_val: v });
  });
  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled || b.dataset.press) return;
    const d = b.dataset; const r = S && S.room; const redo = () => { regions['r-main'] = null; render(); };
    if (b.id === 'order') { if (r.sab && r.order && !r.order.fake && serverNow() >= r.fake_at && serverNow() >= r.starts_at) act('screw_fake'); return; }
    if (d.opt) { sfx.tap(); act('screw_set_options', { ['p_' + d.opt]: d.opt === 'mode' ? d.val : Number(d.val) }); return; }
    if (d.sus !== undefined) { sfx.tap(); pick = d.sus || null; redo(); return; }
    switch (d.act) {
      case 'ready': sfx.tap(); act('screw_ready', {}, b); break;
      case 'tovote': sfx.tap(); view = 'vote'; redo(); window.scrollTo(0, 0); break;
      case 'tolog': sfx.tap(); view = 'log'; redo(); window.scrollTo(0, 0); break;
      case 'vote': sfx.tap(); act('screw_vote', { p_round: r.round, p_for: pick }, b); break;
      case 'start': sfx.tap(); act('screw_start_game', {}, b); break;
      case 'next': sfx.tap(); act('screw_next', {}, b); break;
      case 'again': sfx.tap(); act('screw_play_again', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'Loose Screw', text: 'Join my Loose Screw lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (d.sure) { rpc('screw_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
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
