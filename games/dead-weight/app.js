/* Dead Weight: game client.
   Trivia with one shared pot, a vote after every round, and ghosts. The right answer stays on the server (supabase/dead-weight/install.sql) until the
   question is over, or for a ghost until they've picked. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `dead${params.get('p')}_` : 'dead_';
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
  const face = (p, cls = '') => `<span class="face ${cls}" data-n="${esc(p.nickname)}" style="--c:${COLORS[p.slot % 12]}">${esc((p.nickname || '?').trim().charAt(0).toUpperCase())}</span>`;
  function accept(state) {
    if (S && state.room.id === S.room.id && state.room.version < S.room.version) return;
    const prev = S;
    S = state; const off = state.now - Date.now(); offset = prev && Math.abs(off - offset) < 600 ? offset + (off - offset) * 0.12 : off;      // small wifi hiccups don't make the clock jump
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    if (window.GNSay) window.GNSay('dead', state, token);
    if (window.GNAway) window.GNAway('dead', state, (id) => rpc('gnaway_skip', { p_game: 'dead', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    react(prev, state);
    render();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('dead_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('dead-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'dead_pings', filter: `room_id=eq.${roomId}` }, refresh)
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

  function react(prev, next) {
    const a = prev && prev.room; const b = next.room; if (!a || a.id !== b.id) return;
    if (b.phase === 'duel' && b.step === 'show' && a.step !== 'show') { const w = [b.duel.am, b.duel.bm].map((l) => l[l.length - 1]); const mine = b.duel.a === next.me ? w[0] : b.duel.b === next.me ? w[1] : w[0] || w[1]; if (mine) sfx.yes(3); else sfx.no(); }
    if (b.phase === 'duel' && b.step === 'ask' && a.step !== 'ask') sfx.go();
    if (b.step === 'show' && b.said && (a.step !== 'show' || !a.said)) { if (b.said.ok) sfx.yes(b.said.auto ? 5 : 2 + b.chain); else { sfx.no(); if (b.said.lost) { sfx.up(); buzz([80, 50, 120]); } } }
    if (b.said && b.said.banked && !(a.said && a.said.banked)) sfx.cash();
    if (b.step === 'bank' && b.turn_pid === next.me && (a.step !== 'bank' || a.turn_pid !== next.me)) { sfx.go(); buzz([60, 40, 60]); }
    if (b.phase !== a.phase) { if (b.phase === 'vote') sfx.up(); if (b.phase === 'over' || b.phase === 'back') sfx.win(); if (b.phase === 'duel') sfx.go(); if (b.phase === 'votes' && !(b.votes || {}).quick) b.votes.rows.forEach((x, i) => (x.for === b.out_pid ? sfx.dud(1.2 + i * 1.3) : sfx.ding(1.2 + i * 1.3))); if (b.phase === 'votes' && b.out_pid) { const t = b.votes.quick ? 0.3 : 1.6 + b.votes.rows.length * 1.3; sfx.fall(t); } }
    if (b.phase === 'vote' && a.phase === 'vote') { const n = (s) => s.players.filter((p) => p.voted && p.id !== s.me).length; if (n(next) > n(prev)) sfx.other(); }
  }

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      ${window.GNBox()}
      <div class="gn-sign">
      <p class="tagline">Somebody's going over the side.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      </div>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>You're all in one sinking balloon, answering questions one at a time against the clock.</li>
          <li>Every right answer in a row makes the pot bigger: $100, $200, $400, $800, $1,500, $2,500. One miss and <b>it's all gone</b>.</li>
          <li>At the start of your turn you get a second to hit <b>BANK IT</b>. Banked money is safe, but the pot starts over. Anything not banked when time runs out is lost.</li>
          <li>After each round everybody <b>votes somebody out</b>. The votes show one at a time. On a tie, whoever did best that round decides.</li>
          <li>Thrown out? You're a <b>ghost</b>. <b>Play</b> your own questions at your own speed, or just <b>watch</b>. With 5 or more players, the ghost with the most right gets back in before the last round.</li>
          <li>The last two go head to head on the <b>same 5 questions</b>. You both answer in secret, then it shows. Most right takes <b>the whole bank</b>. Tied? Keep going until somebody's ahead.</li>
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
    try { openLobby = await rpc('dead_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('dead_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('dead_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }

  // ------------------------------------------------------------------ pieces of the screen
  const cash = (n) => '$' + Number(n || 0).toLocaleString('en-US'); const WORTH = [100, 200, 400, 800, 1500, 2500];
  const solo = () => S.room.g_mode === 'play' && !!S.room.g_q;      // a ghost on their own questions, not watching
  const ghost = () => me().ghost; const alive = () => S.players.filter((p) => p.in_game && !p.ghost && !p.gone); const ghosts = () => S.players.filter((p) => p.in_game && p.ghost && !p.gone); const nick = (id) => esc(player(id).nickname);
  const title = () => { const r = S.room; return r.phase === 'lobby' ? 'Lobby' : r.phase === 'over' ? 'Game over' : r.phase === 'duel' ? 'The final' : ghost() && r.phase === 'play' && solo() ? '👻 Ghost round' : r.phase === 'back' ? 'Back from the dead' : r.started_with < 3 ? 'Dead Weight' : `Round ${r.round_no} of ${r.rounds}`; };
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
      <p class="dim">Everyone else opens this page and taps <b>Join lobby</b>. 3 to 10 players, and it's best with 5 or more, because then a ghost can come back.</p>
      <button class="link" data-act="share">Share the link</button>
      <h3>Players <span>${n}</span></h3>${roster(list, { tag: (p) => (p.id === r.host_id ? '<span class="tag host">Host</span>' : '') })}
      ${host ? `
        <div class="opt"><span>First round</span>${seg('secs', r.secs, [[90, '1:30'], [120, '2:00'], [150, '2:30']])}</div><p class="dim center">Each round is 15 seconds shorter than the last.</p>
        <button class="btn primary" data-act="start">${n > 1 ? 'Start' : 'Practice alone'}</button>${n === 2 ? '<p class="dim center">With 2 it\'s one round, then straight to the final.</p>' : ''}`
      : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start…</p>`}`;
  }

  const clock = () => `<div class="st"><div><small>Time</small><b id="clk"></b></div><div><small>Safe in the bank</small><b class="gr">${cash(S.room.bank)}</b></div></div>`;
  const rope = (burnt) => `<div class="lad ${burnt ? 'burnt' : ''}">${WORTH.map((v, i) => `<b class="${i < S.room.chain ? 'on' : ''} ${i === S.room.chain - 1 ? 'top' : ''}">${cash(v)}</b>`).reverse().join('')}</div>`;
  const crowd = () => { const l = S.players.filter((p) => p.in_game && !p.gone).sort((a, b) => a.ghost - b.ghost || a.slot - b.slot); return `<div class="cw ${l.length > 5 ? 'many' : ''}">${l.map((p) => `<span class="${p.id === S.room.turn_pid && !p.ghost ? 'cur' : ''} ${p.ghost ? 'gh' : ''} ${p.skipped ? 'zz' : ''}">${face(p)}<em>${p.ghost ? `👻 ${p.g_hits}` : p.id === S.me ? 'You' : esc(p.nickname)}</em></span>`).join('')}</div>`; };
  // Four answers. mine: they can be tapped. Colors once it's over.
  function answers(mine) {
    const r = S.room; const done = r.right != null; const my = sent;
    return `<div class="q4 ${done ? 'done' : ''} ${mine && !my ? '' : 'dead'}">${(r.opts || []).map((o, i) => { const k = i + 1; const pick = r.pick; return `<button data-pick="${k}" class="${done && k === r.right ? 'yes' : done && k === pick ? 'no' : ''} ${my === k ? 'pk' : ''}" ${mine && !my && !done ? '' : 'disabled'}>${esc(o)}</button>`; }).join('')}</div>`;
  }
  const qbox = (label) => `<div class="clue"><small>${label}</small><p>${esc(S.room.q)}</p></div>`;
  function verdict() {
    const r = S.room; const x = r.said; if (r.step !== 'show' || !x) return ''; const who = r.turn_pid === S.me ? 'You' : nick(r.turn_pid);
    if (x.ok) return `<p class="vd good">${x.auto ? `Top of the rope! ${cash(x.auto)} banked` : r.phase === 'duel' ? 'Right!' : `Right! The pot's at ${cash(WORTH[r.chain - 1])}`}</p>`;
    return `<p class="vd bad">${r.pick === 0 ? `${who} ran out of time.${x.lost ? ` ${cash(x.lost)} gone` : ''}` : x.lost ? `${who} just lost ${cash(x.lost)}` : `${who} got it wrong`}</p>`;
  }
  function getHtml() {
    const r = S.room; const duel = r.phase === 'duel'; const n = alive().length;
    if (duel) return `<div class="big-card"><p class="eyebrow">Head to head for</p><h1>${cash(r.bank)}</h1><div class="vs">${[r.duel.a, r.duel.b].map((id) => `<div>${face(player(id), 'big')}<b>${id === S.me ? 'You' : nick(id)}</b></div>`).join('<i>vs</i>')}</div><p>You both get the same 5 questions, and answer in secret.</p></div>`;
    return `<div class="big-card"><p class="eyebrow">${r.started_with < 3 ? 'Get ready' : `Round ${r.round_no}`}</p><h1>${r.started_with === 1 ? 'Bank all you can' : r.started_with === 2 ? 'Build the bank' : `${n} left in the balloon`}</h1><div class="cl">${alive().map((p) => face(p)).join('')}</div><p>${r.started_with > 2 && !ghost() ? 'After this, somebody goes over the side.' : ghost() ? "You're a ghost now. Play your own questions, or just watch." : 'One miss burns the pot.'}</p><b class="big-num" id="cd"></b><p>${r.turn_pid === S.me ? '<b class="hot">You go first!</b>' : `<b>${nick(r.turn_pid)}</b> goes first`}</p></div>`;
  }
  // Thrown out: play your own questions, or watch the real game. Flip it any time.
  const gwaiting = () => (S.room.g_wait || 0) > serverNow();
  const gswitch = () => `<div class="seg gsw" role="group" aria-label="You're a ghost">${[['play', '👻 Play'], ['watch', '👀 Watch']].map(([m, t]) => `<button class="${S.room.g_mode === m ? 'on' : ''}" data-gmode="${m}" aria-pressed="${S.room.g_mode === m}">${t}</button>`).join('')}</div>`;
  function playHtml() {
    const r = S.room; const mine = r.turn_pid === S.me && !ghost(); const pot = WORTH[r.chain - 1] || 0;
    if (ghost() && solo()) {
      const list = [...ghosts()].sort((a, b) => b.g_hits - a.g_hits || a.out_round - b.out_round); const can = r.started_with >= 5; const lead = list[0] && list[0].id === S.me && list[0].g_hits > 0; const back = can && !S.players.some((p) => p.in_game && p.out_round && !p.ghost && !p.gone);
      const l = r.g_last && gwaiting() ? r.g_last : null; const q = l || { q: r.g_q, opts: r.g_opts }; const mine_ = gsent && gsent.q === q.q ? gsent.pick : 0;
      return `${clock()}${gswitch()}<div class="clue"><small>Your own question</small><p>${esc(q.q)}</p></div><div class="q4 ${l ? 'done' : ''} ${mine_ ? 'dead' : ''}">${q.opts.map((o, i) => { const k = i + 1; return `<button data-gpick="${k}" class="${l && k === l.right ? 'yes' : l && k === l.pick ? 'no' : ''} ${!l && mine_ === k ? 'pk' : ''}" ${l || mine_ ? 'disabled' : ''}>${esc(o)}</button>`; }).join('')}</div>
        <p class="gsay ${l ? (l.pick === l.right ? 'y' : 'n') : ''}">${l ? (l.pick === l.right ? 'Right!' : 'Nope. Next one in a few seconds…') : back ? (lead ? "You'd be back in!" : 'Most right gets back in before the last round') : can ? 'Somebody already came back, so this is for bragging rights' : 'Bragging rights only. Ghosts come back in games of 5 or more'}</p>
        <ul class="roster gl">${list.slice(0, 3).map((p, i) => `<li class="row ${i === 0 && p.g_hits ? 'win' : ''}">${face(p)}<span class="who">${esc(p.nickname)}${you(p)}</span><span class="count">${p.g_hits}</span></li>`).join('')}</ul>`;
    }
    const right = r.step === 'bank'
      ? (mine ? `<h1 class="up">You're up!</h1>${r.said && r.said.banked ? `<div class="bankd">${cash(r.said.banked)}<em>Banked!</em></div>` : pot ? `<button class="bank" data-act="bank"><small>There's</small>${cash(pot)}<em>BANK IT</em></button><div class="cdn"><i id="cdn"></i></div><p class="dim center">Tap it now, or let it ride.</p>` : '<p class="nx">Nothing in the pot yet. Get one right!</p>'}`
        : `<h1 class="up">${nick(r.turn_pid)}'s up</h1>${face(player(r.turn_pid), 'huge')}<p class="nx">${r.said && r.said.banked ? `Banked ${cash(r.said.banked)}!` : pot ? `Bank ${cash(pot)} or risk it?` : 'Starting a new pot'}</p>`)
      : `${qbox(mine ? (r.step === 'ask' ? `For ${cash(WORTH[Math.min(5, r.chain)])}` : 'Your question') : `${nick(r.turn_pid)}'s question`)}${answers(mine)}${r.step === 'ask' ? '<div class="cdn thin"><i id="cdn"></i></div>' : ''}${verdict()}`;
    return `${clock()}${ghost() && r.g_mode ? gswitch() : ''}<div class="mid">${rope(r.step === 'show' && r.said && r.said.lost)}<div class="rt">${right}</div></div>${crowd()}`;
  }
  const line = (p) => `${p.asked ? `${p.hits} for ${p.asked}` : 'Never got a question'}${p.banked ? ` · banked ${cash(p.banked)}` : ''}${p.lost ? ` · <i>lost ${cash(p.lost)}</i>` : ''}`;
  let want = null;
  function voteHtml() {
    const r = S.room; const list = alive(); const burned = r.said && r.said.burned; const wait = list.filter((p) => !p.voted && !p.skipped);
    const head = `${burned ? `<p class="vd bad">Time ran out with ${cash(burned)} not banked!</p>` : ''}`;
    if (ghost()) return `${head}<h1 class="center">Who's going over?</h1><p class="dim center">They're voting. You're already out, so enjoy it.</p>${roster(list, { tag: (p) => `<span class="tag ${p.voted ? 'ok' : ''}">${p.voted ? 'Voted' : 'Thinking…'}</span>` })}`;
    if (r.my_vote) return `${head}<h1 class="center">You picked ${nick(r.my_vote)}</h1><p class="dim center">${wait.length ? `Waiting for ${wait.map((p) => esc(p.nickname)).join(', ')}…` : 'Counting…'}</p>${roster(list, { tag: (p) => `<span class="tag ${p.voted ? 'ok' : ''}">${p.voted ? 'Voted' : 'Thinking…'}</span>` })}`;
    return `${head}<h1 class="center">Who are you throwing out?</h1><p class="dim center">Votes stay hidden until everybody's in.</p><div class="vl ${list.length > 6 ? 'many' : ''}">${list.filter((p) => p.id !== S.me).map((p) => `<button class="vb ${want === p.id ? 'on' : ''}" data-want="${p.id}">${face(p)}<span><b>${esc(p.nickname)}</b><small>${line(p)}</small></span></button>`).join('')}</div><p class="dim center you">You: ${line(me())}</p><button class="btn primary" data-act="vote" ${want ? '' : 'disabled'}>${want ? `Throw out ${nick(want)}` : 'Pick somebody'}</button>`;
  }
  const BYE = ['Watch your step on the way down.', 'Should have banked it.', 'The balloon feels lighter already.', 'Hope you packed a parachute.', 'Nothing personal. Okay, a little personal.'];
  function votesHtml() {
    const r = S.room; const v = r.votes; const rows = v.rows; const q = v.quick; const t = q ? 0 : 1.4 + rows.length * 1.3; const o = r.out_pid; const n = rows.filter((x) => x.for === o).length;
    return `<div class="vts ${rows.length > 6 ? 'many' : ''}">${rows.map((x, i) => `<div class="vt ${x.for === o ? 'h' : ''}" style="--d:${q ? 0 : 0.7 + i * 1.3}s">${face(player(x.by))}<span>${x.by === S.me ? 'You' : nick(x.by)} voted for</span><b>${x.for === S.me ? 'you' : nick(x.for)}</b>${face(player(x.for))}</div>`).join('')}</div>
      ${o ? `<div class="out" style="--d:${t}s"><div class="fly">${face(player(o), 'big')}</div><h1>${o === S.me ? "You're" : `${nick(o)} is`} dead weight!</h1><p>${q ? `${nick(r.best_pid)} broke the tie. ` : v.split ? `It was a tie, and ${r.best_pid === S.me ? 'you' : nick(r.best_pid)} did best, so ${r.best_pid === S.me ? 'your' : 'their'} pick wins. ` : `${n} vote${n === 1 ? '' : 's'}. `}${BYE[(r.round_no + n) % BYE.length]}</p></div>`
        : `<div class="out tie" style="--d:${t}s"><h1>It's a tie!</h1><p>${r.best_pid === S.me ? 'You did' : `${nick(r.best_pid)} did`} best this round, so ${r.best_pid === S.me ? 'you decide' : 'they decide'}.</p></div>`}`;
  }
  function tieHtml() {
    const r = S.room; const mine = r.best_pid === S.me;
    return `<h1 class="center">${mine ? "It's a tie. You decide!" : `${nick(r.best_pid)} is deciding…`}</h1><p class="dim center">${mine ? 'You did best this round, so you break it.' : `${nick(r.best_pid)} did best this round.`}</p><div class="vl">${r.tied.map((id) => { const p = player(id); return `<button class="vb ${mine ? '' : 'flat'}" ${mine ? `data-toss="${id}"` : 'disabled'}>${face(p)}<span><b>${esc(p.nickname)}</b><small>${line(p)}</small></span></button>`; }).join('')}</div>`;
  }
  const backHtml = () => { const p = player(S.room.turn_pid); return `<div class="big-card gh"><p class="eyebrow">👻 Back from the dead</p>${face(p, 'big')}<h1>${p.id === S.me ? "You're" : `${esc(p.nickname)} is`} back in!</h1><p>${p.g_hits} right as a ghost. One more round, and one more person goes.</p></div>`; };
  const marks = (l) => `<div class="mk">${[...Array(Math.max(5, l.length)).keys()].slice(-Math.max(5, Math.min(7, l.length))).map((i) => `<i class="${l[i] === true ? 'y' : l[i] === false ? 'n' : ''}">${l[i] === true ? '✓' : l[i] === false ? '✕' : ''}</i>`).join('')}</div>`;
  // The final: the same question for both, picked in secret, shown together
  function duelHtml() {
    const r = S.room; const d = r.duel; const inIt = [d.a, d.b].includes(S.me); const sudden = d.am.length >= 5 && d.bm.length >= 5 && r.step !== 'show' || d.am.length > 5; const show = r.step === 'show'; const my = r.d_pick || sent; const n = d.am.length + (show ? 0 : 1);
    const at = (k) => [['a', d.ap], ['b', d.bp]].filter(([, p]) => show && p === k).map(([w]) => face(player(d[w]))).join('');
    const other = d.a === S.me ? d.b : d.a; const both = show && [d.am, d.bm].map((l) => l[l.length - 1]);
    return `<div class="dl"><p class="eyebrow">For ${cash(r.bank)}${sudden ? ' · sudden death' : ''}</p>${[['a', 'am'], ['b', 'bm']].map(([k, m]) => `<div class="dr ${r.step === 'ask' && d[k + '_in'] ? 'cur' : ''}">${face(player(d[k]))}<b>${d[k] === S.me ? 'You' : nick(d[k])}</b>${r.step === 'ask' && d[k + '_in'] ? '<span class="tag ok">Locked in</span>' : ''}${marks(d[m])}</div>`).join('')}</div>
      ${r.step === 'bank' ? `<h1 class="up center">${sudden ? 'Sudden death!' : `Question ${n}`}</h1><p class="dim center">Same question for both of you.</p>`
        : `${qbox(sudden ? 'Next one wins it' : `Question ${n} · both answer`)}<div class="q4 ${show ? 'done' : ''} ${inIt && !my && !show ? '' : 'dead'}">${r.opts.map((o, x) => { const k = x + 1; return `<button data-pick="${k}" class="${show && k === r.right ? 'yes' : show && [d.ap, d.bp].includes(k) ? 'no' : ''} ${!show && inIt && my === k ? 'pk' : ''}" ${inIt && !my && !show ? '' : 'disabled'}><span>${esc(o)}</span>${show ? `<i class="who2">${at(k)}</i>` : ''}</button>`; }).join('')}</div>
        ${show ? `<p class="vd ${both[0] || both[1] ? 'good' : 'bad'}">${both[0] && both[1] ? 'Both right!' : both[0] || both[1] ? `${(both[0] ? d.a : d.b) === S.me ? 'You got it' : `${nick(both[0] ? d.a : d.b)} got it`}!` : 'Neither of you!'}</p>` : `<div class="cdn thin"><i id="cdn"></i></div><p class="dim center">${inIt ? (my ? `Locked in. Waiting for ${nick(other)}…` : 'Pick in secret. It shows when you\'re both in.') : 'They\'re picking in secret…'}</p>`}`}`;
  }
  function overHtml() {
    const r = S.room; const w = player(r.winner_id); const list = S.players.filter((p) => p.in_game || p.t_asked).sort((a, b) => (b.id === r.winner_id) - (a.id === r.winner_id) || b.t_banked - a.t_banked || b.t_hits - a.t_hits); const solo = r.started_with === 1; const d = r.duel; const sc = (l) => l.filter(Boolean).length;
    const worst = [...list].sort((a, b) => b.t_lost - a.t_lost)[0]; const banker = [...list].sort((a, b) => b.t_banked - a.t_banked)[0];
    return `<div class="boom"><p class="crown">${solo ? '💰' : '🏆'}</p>${solo ? `<p class="eyebrow">You banked</p><h1>${cash(r.bank)}</h1><p>${w.t_hits} right out of ${w.t_asked}</p>` : `${face(w, 'big')}<h1>${w.id === S.me ? 'You win' : `${esc(w.nickname)} wins`} ${cash(r.bank)}!</h1>${d && sc(d.am) !== sc(d.bm) ? `<p>Beat ${nick(d.a === r.winner_id ? d.b : d.a)} ${Math.max(sc(d.am), sc(d.bm))} to ${Math.min(sc(d.am), sc(d.bm))} in the final</p>` : ''}`}</div>
      ${solo ? '' : `${banker && banker.t_banked ? `<p class="aw">Saved the most: <b>${banker.id === S.me ? 'You' : esc(banker.nickname)}</b>, ${cash(banker.t_banked)}</p>` : ''}${worst && worst.t_lost ? `<p class="aw bad">Burned the most: <b>${worst.id === S.me ? 'You' : esc(worst.nickname)}</b>, ${cash(worst.t_lost)}</p>` : ''}
      <h3>How everybody did</h3><ul class="roster">${list.map((p) => `<li class="row ${p.id === r.winner_id ? 'win' : ''}">${face(p)}<span class="nm"><b>${esc(p.nickname)}${you(p)}</b><small>${p.t_asked ? `${p.t_hits} for ${p.t_asked}` : 'Watched'}${p.t_banked ? ` · banked ${cash(p.t_banked)}` : ''}${p.t_lost ? ` · lost ${cash(p.t_lost)}` : ''}${p.g_hits ? ` · 👻 ${p.g_hits}` : ''}</small></span>${p.id === r.winner_id ? '<span class="count">🏆</span>' : ''}</li>`).join('')}</ul>`}
      ${isHost() ? `<button class="btn primary" data-act="again" ${Date.now() < holdUntil ? 'disabled' : ''}>Play again</button>` : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start another game…</p>`}`;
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
    const r = S.room; const part = ['play', 'duel'].includes(r.phase) && r.step === 'get' ? 'get' : r.phase; document.body.dataset.part = part; document.body.classList.toggle('ghosty', !!ghost() && !['lobby', 'over'].includes(r.phase));
    const at = `${r.phase}:${r.round_no}:${r.turn_pid}:${r.q || ''}`; if (at !== asking) { asking = at; sent = 0; } if (r.phase !== 'vote') want = null;
    const fresh = screen(`${part}:${r.phase === 'votes' ? r.round_no + String(!!(r.votes || {}).quick) : ''}`, '<div id="r-top"></div><section><div id="r-main"></div></section>');
    if (fresh && part === 'over') { holdUntil = Date.now() + 1000; setTimeout(render, 1050); }      // a tap meant for an answer can't start a new game
    patch('r-top', topbar()); patch('r-main', { lobby: lobbyHtml, get: getHtml, play: playHtml, vote: voteHtml, votes: votesHtml, tie: tieHtml, back: backHtml, duel: duelHtml, over: overHtml }[part]()); paintClock();
  }

  // Clock work: the round, your second to bank, and nudging the server when a step is due
  let lastSec = 0; let asking = ''; let sent = 0; let gsent = null; let gwas = false;
  function paintClock() {
    const r = S && S.room; if (!r) return; const now = serverNow();
    const k = $('#clk'); if (k && r.ends_at) { const s = Math.max(0, Math.ceil((r.ends_at - now) / 1000)); const t = `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`; if (k.textContent !== t) { k.textContent = t; k.classList.toggle('low', s <= 15); } if (s !== lastSec) { lastSec = s; if (s <= 10 && s > 0) sfx.tick(); } }
    if (r.g_mode && gwaiting() !== gwas) { gwas = !gwas; if (r.phase === 'play') render(); }
    if (!r.phase_ends_at) return; const left = r.phase_ends_at - now;
    const c = $('#cd'); if (c) { const n = String(Math.max(1, Math.ceil(left / 1000))); if (c.textContent !== n) { c.textContent = n; sfx.beep(); } }
    const b = $('#cdn'); if (b) b.style.transform = `scaleX(${Math.max(0, Math.min(1, left / (r.step === 'ask' ? 15000 : 2400)))})`;
    if ((left <= (r.step === 'ask' ? -1050 : -20) || (r.ends_at && now > r.ends_at && ['bank', 'ask'].includes(r.step))) && Date.now() - asked > 350) { asked = Date.now(); refresh(); }
  }
  setInterval(() => { if (S) paintClock(); }, 60);

  // ------------------------------------------------------------------ taps
  // Answers and the bank count the moment your finger lands.
  document.addEventListener('pointerdown', (ev) => {
    const b = ev.target.closest('[data-pick], [data-act="bank"]'); if (!b || b.disabled) return; ev.preventDefault();
    if (b.dataset.act === 'bank') { b.disabled = true; sfx.tap(); buzz(25); act('dead_bank'); return; }
    if (sent) return; sent = Number(b.dataset.pick); sfx.key(); buzz(15); const q = S.room.q; regions['r-main'] = null; render(); act('dead_answer', { p_q: q, p_pick: sent });
  });
  document.addEventListener('pointerdown', async (ev) => {
    const b = ev.target.closest('[data-gpick]'); if (!b || b.disabled || gwaiting()) return; ev.preventDefault(); const q = S.room.g_q; if (gsent && gsent.q === q) return;
    gsent = { q, pick: Number(b.dataset.gpick) }; sfx.key(); buzz(12); render(); const n = me().g_hits; const got = await act('dead_ghost_answer', { p_q: q, p_pick: gsent.pick }); if (got) { if (me().g_hits > n) sfx.yes(2); else sfx.no(); } else { gsent = null; render(); }
  });
  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled) return;
    const d = b.dataset;
    if (d.opt) { sfx.tap(); act('dead_set_options', { p_secs: Number(d.val) }); return; }
    if (d.want) { sfx.tap(); want = want === d.want ? null : d.want; render(); return; }
    if (d.gmode) { sfx.tap(); act('dead_ghost_mode', { p_mode: d.gmode }); return; }
    if (d.toss) { sfx.tap(); act('dead_vote', { p_player: d.toss }, b); return; }
    switch (d.act) {
      case 'vote': if (want) { sfx.yes(1); buzz(25); act('dead_vote', { p_player: want }, b); } break;
      case 'start': sfx.tap(); act('dead_start_game', {}, b); break;
      case 'again': sfx.tap(); act('dead_play_again', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'Dead Weight', text: 'Join my Dead Weight lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (d.sure) { rpc('dead_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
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
