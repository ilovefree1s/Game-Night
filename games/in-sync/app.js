/* One Mind (folder: in-sync): game client.
   The rules live in the database (supabase/in-sync/install.sql). This file draws the state
   the server sends back and reports taps. Hands are private: the server only ever sends
   a phone its own cards. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `insync${params.get('p')}_` : 'insync_';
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

  const AVATARS = ['🦉', '🐺', '🦋', '🐢', '🦊', '🐳', '🦔', '🐝'];
  const COLORS = ['#5eead4', '#fbbf24', '#f472b6', '#60a5fa', '#a78bfa', '#fb923c', '#4ade80', '#f87171'];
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
  function tone(freq, start, dur, type = 'sine', vol = 0.1) {
    if (muted) return;
    vol *= window.GNAudio ? window.GNAudio.sfx() : 1; if (vol < 0.0002) return;      // Settings → sound effects volume
    try {
      actx = actx || new (window.AudioContext || window.webkitAudioContext)();
      if (actx.state === 'suspended') actx.resume();
      const t = actx.currentTime + start;
      const o = actx.createOscillator(); const g = actx.createGain();
      o.type = type; o.frequency.setValueAtTime(freq, t);
      g.gain.setValueAtTime(0.0001, t);
      g.gain.exponentialRampToValueAtTime(vol, t + 0.02);
      g.gain.exponentialRampToValueAtTime(0.0001, t + dur);
      o.connect(g).connect(actx.destination); o.start(t); o.stop(t + dur + 0.05);
    } catch { /* audio is optional */ }
  }
  const sfx = {
    tap: () => tone(440, 0, 0.08),
    card: () => { tone(330, 0, 0.18); tone(495, 0.05, 0.25); },
    miss: () => { tone(160, 0, 0.5, 'sawtooth', 0.09); tone(120, 0.12, 0.6, 'sawtooth', 0.09); },
    ping: () => { [660, 880, 1320].forEach((f, i) => tone(f, i * 0.08, 0.5)); },
    count: () => tone(520, 0, 0.15),
    go: () => tone(780, 0, 0.4),
    clear: () => { [392, 523, 659, 784].forEach((f, i) => tone(f, i * 0.11, 0.35)); },
    win: () => { [523, 659, 784, 1047, 1319].forEach((f, i) => tone(f, i * 0.13, 0.5)); },
  };
  let toastTimer = 0;
  function toast(msg) {
    const t = $('#toast'); t.textContent = msg; t.classList.add('show');
    clearTimeout(toastTimer); toastTimer = setTimeout(() => t.classList.remove('show'), 3000);
  }

  // ------------------------------------------------------------------ state + sync
  let S = null; let code = store.get('code'); let offset = 0;
  let busy = false; let again = false; let offline = false; let channel = null;
  let openLobby = null; let seenSeq = -1; let playing = false;
  const hovering = {};                 // player id -> time their "about to play" signal expires

  const me = () => S && S.players.find((p) => p.id === S.me);
  const player = (id) => (S && S.players.find((p) => p.id === id)) || { nickname: 'Someone', slot: 0 };
  const isHost = () => S && S.room.host_id === S.me;
  const serverNow = () => Date.now() + offset;
  const face = (p, cls = '') => `<span class="face ${cls}" style="--c:${COLORS[p.slot % 8]}">${AVATARS[p.slot % 8]}</span>`;

  function accept(state) {
    if (S && state.room.id === S.room.id && state.room.version < S.room.version) return;
    const prev = S;
    S = state; offset = state.now - Date.now();
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    if (window.GNSay) window.GNSay('insync', state, token);
    if (window.GNAway) window.GNAway('insync', state, (id) => rpc('gnaway_skip', { p_game: 'insync', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    react(prev, state);
    render();
    if (!prev || prev.room.phase !== state.room.phase || lastHolder() && !playing) playOut();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('insync_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('insync-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'insync_pings', filter: `room_id=eq.${roomId}` }, refresh)
      .on('broadcast', { event: 'hover' }, ({ payload }) => setHover(payload.id, payload.on))
      .subscribe();
    channel.roomId = roomId;
  }

  // The digital version of a hand creeping toward the table: holding your card tells everyone you're close.
  function sendHover(on) {
    if (channel && S) channel.send({ type: 'broadcast', event: 'hover', payload: { id: S.me, on } }).catch(() => {});
  }
  function setHover(id, on) {
    if (on) hovering[id] = Date.now() + 6000; else delete hovering[id];
    paintHover();
  }
  function paintHover() {
    document.querySelectorAll('[data-pid]').forEach((el) => {
      const until = hovering[el.dataset.pid];
      el.classList.toggle('hovering', !!until && until > Date.now());
    });
  }
  setInterval(paintHover, 1000);

  function leaveLocal() {
    if (channel && sb) { sb.removeChannel(channel); channel = null; }
    S = null; code = null; store.set('code', null); regions = {}; lastScreen = ''; render();
  }

  setInterval(refresh, 2500);
  document.addEventListener('visibilitychange', () => { if (!document.hidden) refresh(); });
  window.addEventListener('online', refresh);

  async function act(fn, args = {}, btn) {
    if (btn) btn.disabled = true;
    try { accept(await rpc(fn, { p_code: code, p_token: token, ...args })); return true; }
    catch (e) { toast(e.message); refresh(); return false; }
    finally { if (btn && btn.isConnected) btn.disabled = false; }
  }

  // Sounds and flashes for things that just happened.
  function react(prev, next) {
    const a = prev && prev.room; const b = next.room;
    if (next.event_seq !== seenSeq) {
      const first = seenSeq === -1; seenSeq = next.event_seq;
      const ev = next.event;
      if (!first && ev) {
        if (ev.type === 'miss') { sfx.miss(); flash('bad'); if (navigator.vibrate) navigator.vibrate([80, 60, 160]); }
        else if (ev.type === 'play') sfx.card();
        else if (ev.type === 'ping') { sfx.ping(); flash('good'); }
      }
    }
    if (!a || a.phase === b.phase) return;
    if (b.phase === 'play') sfx.go();
    if (b.phase === 'level_done') sfx.clear();
    if (b.phase === 'won') sfx.win();
  }
  function flash(kind) {
    document.body.classList.remove('flash-bad', 'flash-good'); void document.body.offsetWidth;
    document.body.classList.add('flash-' + kind);
  }

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      ${window.GNBox()}
      <div class="gn-sign">
      <p class="tagline">No talking. No signals.<br>Just feel the timing.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      </div>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>Everyone gets cards numbered 1 to 100. Level 1 is one card each, level 2 is two, and so on.</li>
          <li>As a team, play every card in <b>rising order</b>. There are no turns, and <b>no talking</b>.</li>
          <li>Play a card while someone holds a lower one and the team loses a life.</li>
          <li>Press and hold your card to show you're close. Let go to play it, or slide off to back out.</li>
          <li>When only one person has cards left, they play themselves.</li>
          <li>Stuck? Spend a <b>ping</b>: if everyone agrees, each player drops their lowest card.</li>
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
    try { openLobby = await rpc('insync_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('insync_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('insync_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; seenSeq = -1; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }

  // ------------------------------------------------------------------ pieces of the table
  const topbar = () => `<header class="topbar">
    <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
    <div class="hud">${S.room.phase === 'lobby' ? '<b>Lobby</b>' : `
      <span class="lvl">Level <b>${S.room.level}</b>/${S.room.max_level}</span>
      <span class="lives" aria-label="${S.room.lives} lives">${'♥'.repeat(Math.max(0, S.room.lives)) || '<i>0 ♥</i>'}</span>
      <span class="pings" aria-label="${S.room.pings} pings">${'✦'.repeat(S.room.pings) || '<i>0 ✦</i>'}</span>`}</div>
    <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
  </header>`;

  const others = (showReady) => `<ul class="others">${S.players.map((p) => `
    <li data-pid="${p.id}" class="${p.connected ? '' : 'away'} ${p.id === S.me ? 'me' : ''}">
      ${face(p)}
      <span class="who">${esc(p.nickname)}${p.id === S.me ? ' (you)' : ''}</span>
      <span class="count">${showReady ? (p.cards ? (p.ready ? '✓ ready' : '…') : 'watching')
        : (p.cards ? `<i class="backs">${'<b></b>'.repeat(Math.min(p.cards, 12))}</i> ${p.cards}` : 'done')}</span>
    </li>`).join('')}</ul>`;

  // Only one person has cards left? Then there's nothing to time: their cards play themselves, lowest first, so nobody sits there waiting.
  const lastHolder = () => { if (!S || S.room.phase !== 'play') return null; const left = S.players.filter((p) => p.cards > 0); return left.length === 1 ? left[0] : null; };
  let autoT = 0;
  function playOut() {
    clearTimeout(autoT); const p = lastHolder(); if (!p || p.id !== S.me) return;
    autoT = setTimeout(() => {
      const q = lastHolder(); if (!q || q.id !== S.me || !(S.hand || []).length) return; if (playing || held) { playOut(); return; }
      playing = true; act('insync_play_card', { p_card: S.hand[0] }).finally(() => { playing = false; playOut(); });
    }, 1400);
  }

  const handHtml = (playable) => {
    const h = S.hand || [];
    const last = lastHolder();
    if (!h.length) return `<p class="hand-empty">${(me() || {}).cards === 0 && S.room.phase === 'play' ? (last ? (last.connected ? `Only <b>${esc(last.nickname)}</b> has cards left. They'll play themselves.` : `Waiting for <b>${esc(last.nickname)}</b>'s phone to come back.`) : 'You have no cards left. Watch the table.') : 'No cards this level.'}</p>`;
    if (playable && last) playable = 'auto';
    return `<div class="hand">${h.map((c, i) => i === 0
      ? `<button class="card mine low" ${playable ? `data-card="${c}"` : 'disabled'}><b>${c}</b>${playable === 'auto' ? '<small>playing by itself…</small>' : playable ? '<small>hold, then let go to play</small>' : ''}</button>`
      : `<span class="card mine"><b>${c}</b></span>`).join('')}</div>`;
  };

  function eventText() {
    const ev = S.event; if (!ev) return '';
    if (ev.type === 'miss') {
      const lost = ev.burned.map((b) => `${esc(player(b.player_id).nickname)}'s ${b.card}`).join(', ');
      return `<div class="banner bad"><b>Too soon!</b> ${esc(player(ev.player_id).nickname)} played ${ev.card}, but ${lost} ${ev.burned.length === 1 ? 'was' : 'were'} lower. One life lost.</div>`;
    }
    if (ev.type === 'ping') return `<div class="banner good"><b>Ping!</b> Dropped: ${ev.cards.map((c) => `${esc(player(c.player_id).nickname)}'s ${c.card}`).join(', ')}</div>`;
    if (ev.type === 'ping_declined') return `<div class="banner">${esc(player(ev.player_id).nickname)} said no to the ping.</div>`;
    if (ev.type === 'dropped') return `<div class="banner">${ev.players.map((p) => esc(player(p.player_id).nickname)).join(', ')} lost connection, so their cards were set aside.</div>`;
    return '';
  }

  function pileHtml() {
    const pile = S.pile || [];
    if (!pile.length) return '<div class="pile empty"><span>Lowest card goes first</span></div>';
    const top = pile[pile.length - 1];
    return `<div class="pile">
      <div class="trail">${pile.slice(0, -1).map((c) => `<span class="${c.ok ? '' : 'bad'}">${c.card}</span>`).join('')}</div>
      <div class="card top ${top.ok ? '' : 'bad'}" data-n="${S.pile_count}"><b>${top.card}</b></div>
      <p class="by">${esc(player(top.player_id).nickname)}</p>
    </div>`;
  }

  function actionsHtml() {
    const v = S.vote; const mine = me() || {};
    if (v) {
      const iSaidYes = v.yes.includes(S.me);
      const need = S.players.filter((p) => p.cards > 0 && p.connected).length;
      if (iSaidYes || !mine.cards) return `<div class="vote">✦ ${esc(player(v.by).nickname)} wants to use a ping · ${v.yes.length}/${need} agreed</div>`;
      return `<div class="vote ask"><p>✦ <b>${esc(player(v.by).nickname)}</b> wants to use a ping. Everyone drops their lowest card.</p>
        <div class="row"><button class="btn primary" data-ping="yes">Agree</button><button class="btn ghost" data-ping="no">No</button></div></div>`;
    }
    if (S.room.pings > 0 && mine.cards > 0) return '<button class="btn ghost ping-btn" data-ping="yes">✦ Use a ping</button>';
    return '';
  }

  // ------------------------------------------------------------------ render
  // The table is drawn in regions, and a region is only touched when its own content changes.
  // That keeps a finger resting on your card from being interrupted when someone else plays.
  let regions = {}; let lastScreen = '';
  function patch(id, html) {
    if (regions[id] === html) return;
    regions[id] = html;
    const el = document.getElementById(id); if (el) el.innerHTML = html;
  }
  function screen(name, skeleton) {
    if (lastScreen === name) return;
    lastScreen = name; regions = {};
    app.innerHTML = skeleton; app.className = 'screen-' + name.split(':')[0];
    window.scrollTo(0, 0);
  }

  function render() {
    document.body.dataset.phase = S ? S.room.phase : 'menu';
    if (!S) {
      const first = lastScreen !== 'menu';
      screen('menu', '<div id="r-menu"></div>');
      patch('r-menu', menuHtml() + `<!--${muted}-->`);
      if (first || !$('#menu-form').dataset.bound) {
        $('#menu-form').dataset.bound = '1';
        $('#menu-form').addEventListener('submit', (ev) => { ev.preventDefault(); enter(false); });
        
      }
      paintMenu(); if (first) checkLobby();
      return;
    }
    const r = S.room; const host = isHost();
    if (r.phase === 'lobby') {
      const n = S.players.filter((p) => p.connected).length;
      const auto = [12, 12, 10, 8, 7, 6, 5, 5][Math.max(0, Math.min(n, 8) - 1)];
      screen('lobby', '<div id="r-top"></div><section class="lobby"><div id="r-lobby"></div></section>');
      patch('r-top', topbar());
      patch('r-lobby', `
        ${window.GNBox()}
        <p class="eyebrow">Lobby open</p>
        <h1>${host ? 'Get everyone in' : "You're in"}</h1>
        <p class="dim">Everyone else opens this page, types a name and taps <b>Join lobby</b>. 2 to 8 players.</p>
        <button class="link" data-act="share">Share the link</button>
        ${others(false).replace(/<span class="count">.*?<\/span>/gs, '')}
        ${host ? `<h3>Levels to clear</h3>
          <div class="seg">${[0, 4, 6, 8, 10, 12].map((v) => `<button data-levels="${v}" class="${r.levels_setting === v ? 'on' : ''}">${v || `Auto (${auto})`}</button>`).join('')}</div>
          <button class="btn primary" data-act="start" ${n < 2 ? 'disabled' : ''}>${n < 2 ? 'Need 1 more player' : 'Start game'}</button>`
        : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start…</p>`}`);
      return;
    }
    if (r.phase === 'won' || r.phase === 'lost') {
      screen('end:' + r.phase, '<div id="r-top"></div><section class="end"><div id="r-end"></div></section>');
      patch('r-top', topbar());
      patch('r-end', `
        <p class="big-emoji">${r.phase === 'won' ? '🌟' : '💔'}</p>
        <h1>${r.phase === 'won' ? 'You were one mind' : 'Not quite one mind'}</h1>
        <p class="dim center">${r.phase === 'won' ? `You cleared all ${r.max_level} levels with ${r.lives} ${r.lives === 1 ? 'life' : 'lives'} to spare.`
          : `You reached level ${r.level} of ${r.max_level}.`}</p>
        ${eventText()}
        ${host ? '<button class="btn primary" data-act="again">Play again</button>'
          : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start a new game…</p>`}`);
      return;
    }
    if (r.phase === 'level_done') {
      screen('done', '<div id="r-top"></div><section class="end"><div id="r-end"></div></section>');
      patch('r-top', topbar());
      patch('r-end', `
        <p class="big-emoji">✨</p>
        <h1>Level ${r.level} clear</h1>
        ${r.reward === 'life' ? '<p class="reward">Bonus: +1 life ♥</p>' : r.reward === 'ping' ? '<p class="reward">Bonus: +1 ping ✦</p>' : ''}
        <p class="dim center">Level ${r.level + 1} is next: ${r.level + 1} cards each.</p>
        ${host ? '<button class="btn primary" data-act="next">Deal next level</button>' : ''}`);
      return;
    }
    if (r.phase === 'ready' || r.phase === 'countdown') {
      const mine = me() || {};
      screen('ready', '<div id="r-top"></div><section class="table"><div id="r-ready"></div><div id="r-others"></div><div id="r-hand"></div></section>');
      patch('r-top', topbar());
      patch('r-ready', r.phase === 'countdown'
        ? '<div class="countdown"><p class="dim">Focus…</p><div class="count-num" id="count-num">3</div></div>'
        : `<div class="ready-box"><p class="eyebrow">Level ${r.level}</p><h1>Look at your cards</h1>
            <p class="dim center">From here on: no talking, no pointing, no hints.</p>
            ${mine.cards ? (mine.ready ? '<p class="dim center">Waiting for everyone to be ready…</p>'
              : '<button class="btn primary" data-act="ready">I\'m ready</button>') : '<p class="dim center">You joined mid-level. You\'ll get cards next level.</p>'}</div>`);
      patch('r-others', others(true));
      patch('r-hand', handHtml(false));
      return;
    }
    // play
    screen('play', '<div id="r-top"></div><section class="table"><div id="r-others"></div><div id="r-banner"></div><div id="r-pile"></div><div id="r-actions"></div><div id="r-hand"></div></section>');
    patch('r-top', topbar());
    patch('r-others', others(false));
    patch('r-banner', eventText());
    patch('r-pile', pileHtml());
    patch('r-actions', actionsHtml());
    patch('r-hand', handHtml(true));
    paintHover();
  }

  // 3-2-1 countdown and between-level timer
  let lastCount = null;
  setInterval(() => {
    if (!S || !S.room.phase_ends_at) return;
    const left = S.room.phase_ends_at - serverNow();
    if (S.room.phase === 'countdown') {
      const n = Math.max(1, Math.ceil(left / 1000)); const el = $('#count-num');
      if (el && el.textContent !== String(n)) el.textContent = n;
      if (n !== lastCount) { lastCount = n; sfx.count(); }
    }
    if (left <= 0) refresh();
  }, 200);

  // ------------------------------------------------------------------ touch
  // Press and hold your lowest card = "I'm close" (others see you glow).
  // Let go on the card = play it. Slide off before letting go = back out.
  let held = null;
  app.addEventListener('pointerdown', (ev) => {
    const el = ev.target.closest('[data-card]'); if (!el) return;
    held = el; el.classList.add('held'); sendHover(true);
    try { el.setPointerCapture(ev.pointerId); } catch { /* not supported */ }
  });
  const release = (ev, cancelled) => {
    if (!held) return;
    const el = held; held = null; el.classList.remove('held'); sendHover(false);
    if (cancelled || !el.isConnected) return;
    const box = el.getBoundingClientRect();
    const inside = ev.clientX >= box.left && ev.clientX <= box.right && ev.clientY >= box.top && ev.clientY <= box.bottom;
    if (!inside || playing) return;
    playing = true;
    act('insync_play_card', { p_card: Number(el.dataset.card) }).finally(() => { playing = false; });
  };
  app.addEventListener('pointerup', (ev) => release(ev, false));
  app.addEventListener('pointercancel', (ev) => release(ev, true));
  app.addEventListener('contextmenu', (ev) => { if (ev.target.closest('.card')) ev.preventDefault(); });

  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled || b.dataset.card) return;
    const d = b.dataset;
    if (d.ping) { sfx.tap(); act('insync_ping', { p_agree: d.ping === 'yes' }, b); return; }
    if (d.levels !== undefined) { sfx.tap(); act('insync_set_levels', { p_levels: Number(d.levels) }); return; }
    switch (d.act) {
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'start': sfx.tap(); act('insync_start_game', {}, b); break;
      case 'ready': sfx.tap(); act('insync_ready', {}, b); break;
      case 'next': sfx.tap(); act('insync_next', {}, b); break;
      case 'again': sfx.tap(); act('insync_play_again', {}, b); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'One Mind', text: 'Join my One Mind lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (d.sure) { rpc('insync_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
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
