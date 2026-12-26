/* Fake It: game client.
   The secret word and who the imposter is live in the database (supabase/fake-it/schema.sql).
   An imposter's phone is never sent the word, so there is nothing to find by poking at the page. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `fakeit${params.get('p')}_` : 'fakeit_';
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
  function tone(freq, start, dur, type = 'triangle', vol = 0.1) {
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
    tap: () => tone(520, 0, 0.07),
    deal: () => { [392, 523, 659].forEach((f, i) => tone(f, i * 0.09, 0.2)); },
    alarm: () => { for (let i = 0; i < 3; i++) { tone(740, i * 0.22, 0.12, 'square', 0.07); tone(560, i * 0.22 + 0.11, 0.12, 'square', 0.07); } },
    win: () => { [523, 659, 784, 1047].forEach((f, i) => tone(f, i * 0.12, 0.4)); },
    lose: () => { tone(330, 0, 0.3, 'sawtooth', 0.06); tone(220, 0.22, 0.5, 'sawtooth', 0.06); },
  };
  let toastTimer = 0;
  function toast(msg) {
    const t = $('#toast'); t.textContent = msg; t.classList.add('show');
    clearTimeout(toastTimer); toastTimer = setTimeout(() => t.classList.remove('show'), 3200);
  }

  // ------------------------------------------------------------------ state + sync
  let S = null; let code = store.get('code'); let offset = 0;
  let busy = false; let again = false; let offline = false; let channel = null;
  let openLobby = null;
  let picks = [];                     // who I'm accusing, before I lock it in
  let armed = false; let armTimer = 0; // "call the vote" needs a second tap
  let revoting = false;               // changing a vote I already locked in

  const player = (id) => (S && S.players.find((p) => p.id === id)) || { nickname: 'Someone', slot: 0 };
  const isHost = () => S && S.room.host_id === S.me;
  const serverNow = () => Date.now() + offset;
  const inGame = () => S.players.filter((p) => p.in_game);
  const face = (p, cls = '') => `<span class="face ${cls}" style="--c:${COLORS[p.slot % 12]}">${esc((p.nickname || '?').trim().charAt(0).toUpperCase())}</span>`;

  function accept(state) {
    if (S && state.room.id === S.room.id && state.room.version < S.room.version) return;
    const prev = S;
    S = state; offset = state.now - Date.now();
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    react(prev, state);
    render();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('fakeit_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('fakeit-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'fakeit_pings', filter: `room_id=eq.${roomId}` }, refresh)
      .subscribe();
    channel.roomId = roomId;
  }

  function leaveLocal() {
    if (channel && sb) { sb.removeChannel(channel); channel = null; }
    S = null; code = null; store.set('code', null); regions = {}; lastScreen = ''; hidePeek(); render();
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

  function react(prev, next) {
    const a = prev && prev.room; const b = next.room;
    if (a && a.phase === b.phase && a.round_no === b.round_no) return;
    picks = []; armed = false; revoting = false;
    if (!a) return;
    if (b.phase === 'play') sfx.deal();
    if (b.phase === 'vote') { sfx.alarm(); if (navigator.vibrate) navigator.vibrate([100, 60, 100]); }
    if (b.phase === 'result') {
      const iWasImposter = b.result.imposters.includes(next.me);
      (b.result.crew_wins !== iWasImposter ? sfx.win : sfx.lose)();
    }
  }

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../">← All games</a>
      <h1 class="logo">FAKE<span>IT</span></h1>
      <p class="tagline">Everyone knows the word.<br>Except the imposter.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>Everyone gets the same <b>secret word</b> on their phone. The imposter gets nothing but "fake it til you make it".</li>
          <li>Go around the room. Each person says <b>one word</b> that hints they know the secret, without giving it away.</li>
          <li>The imposter has to bluff a hint that sounds right.</li>
          <li>Any player can hit <b>Call the vote</b>, but the group only gets <b>one vote</b>. Call it too early and you're guessing.</li>
          <li>6 players or fewer: one imposter. 7 to 12: two, and you must catch both.</li>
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
      btn.textContent = openLobby.phase === 'lobby' ? 'Join lobby' : 'Join (round in progress)';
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
    try { openLobby = await rpc('fakeit_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('fakeit_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('fakeit_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }

  // ------------------------------------------------------------------ secret card (hold to peek)
  function cardHtml() {
    const my = S.my;
    if (my.is_imposter) {
      return `<div class="secret imposter">
        <p class="eyebrow">You are the</p><h2>IMPOSTER</h2>
        <p class="motto">Fake it til you make it.</p>
        ${my.category ? `<p class="cat">The category is <b>${esc(my.category)}</b></p>` : ''}
        <p class="small">You don't know the word. Listen to the hints and bluff one that fits.</p>
      </div>`;
    }
    return `<div class="secret">
      <p class="eyebrow">The secret word</p><h2>${esc(my.word)}</h2>
      ${my.category ? `<p class="cat">${esc(my.category)}</p>` : ''}
      <p class="small">Give a one-word hint that proves you know it, without handing it to the imposter.</p>
    </div>`;
  }
  function showPeek() { const el = $('#peek'); el.innerHTML = cardHtml(); el.classList.add('show'); }
  function hidePeek() { const el = $('#peek'); el.classList.remove('show'); el.innerHTML = ''; }

  // ------------------------------------------------------------------ pieces of the screen
  const TITLES = { lobby: 'Lobby', play: 'Round', vote: 'The vote', result: 'Result' };
  const topbar = () => `<header class="topbar">
    <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
    <div class="title">${TITLES[S.room.phase]}${S.room.phase === 'lobby' ? '' : ' ' + S.room.round_no}${S.room.phase_ends_at ? ' · <b id="clock"></b>' : ''}</div>
    <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
  </header>`;

  function roster(list, opts = {}) {
    return `<ul class="roster ${opts.pick ? 'pickable' : ''}">${list.map((p) => {
      const inner = `${face(p)}<span class="who">${esc(p.nickname)}${p.id === S.me ? ' <em>(you)</em>' : ''}</span>${opts.mark ? opts.mark(p) : ''}${p.connected ? '' : '<span class="tag">away</span>'}`;
      return opts.pick
        ? `<li><button class="row ${opts.selected.includes(p.id) ? 'on' : ''}" data-pick="${p.id}">${inner}</button></li>`
        : `<li class="row ${opts.cls ? opts.cls(p) : ''}">${inner}</li>`;
    }).join('')}</ul>`;
  }

  const imposterWord = (k) => (k === 1 ? 'imposter' : 'imposters');

  // ------------------------------------------------------------------ screens
  function lobbyHtml() {
    const r = S.room; const host = isHost();
    const n = Math.min(S.players.filter((p) => p.connected).length, 12);
    const k = n <= 6 ? 1 : 2;
    return `<p class="eyebrow">Lobby open</p>
      <h1>${host ? 'Get everyone in' : "You're in"}</h1>
      <p class="dim">Everyone else opens this page, types a name and taps <b>Join lobby</b>. 3 to 12 players.</p>
      <button class="link" data-act="share">Share the link</button>
      <h3>Players <span>${S.players.length}</span></h3>
      ${roster(S.players, { mark: (p) => (p.id === r.host_id ? '<span class="tag host">Host</span>' : '') })}
      <p class="mix">${n < 3 ? 'You need at least 3 players.' : `${n} players: ${k} ${imposterWord(k)}.`}</p>
      ${host ? `
        <button class="toggle ${r.show_category ? 'on' : ''}" data-act="hint" role="switch" aria-checked="${r.show_category}">
          <span><b>Tell the imposter the category</b><small>Off makes it much harder to bluff</small></span><i></i></button>
        <button class="btn primary" data-act="start" ${n < 3 ? 'disabled' : ''}>${n < 3 ? `Need ${3 - n} more player${3 - n === 1 ? '' : 's'}` : 'Deal the word'}</button>`
      : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to deal the word…</p>`}`;
  }

  function playHtml() {
    const r = S.room; const my = S.my; const k = r.imposters;
    if (!my.in_game) return `<h1>Round ${r.round_no} is on</h1><p class="dim">You joined after the word was dealt, so you're watching this one.</p>${roster(inGame())}`;
    return `<p class="eyebrow">Keep your screen to yourself</p>
      <h1>${k === 1 ? 'One of you is faking' : 'Two of you are faking'}</h1>
      <button class="card-back" data-peek="1"><span>🤫</span><b>Hold to see your word</b></button>
      <div class="steps">
        <p><b>${r.starter_id === S.me ? 'You start' : esc(player(r.starter_id).nickname) + ' starts'}.</b> Go around the room: say <b>one word</b> that shows you know the secret, without giving it away.</p>
      </div>
      <h3>In this round <span>${inGame().length}</span></h3>
      ${roster(inGame(), { mark: (p) => (p.id === r.starter_id ? '<span class="tag host">Starts</span>' : '') })}
      <div class="call">
        <button class="btn danger ${armed ? 'armed' : ''}" data-act="call">${armed ? 'Tap again to call it' : 'Call the vote'}</button>
        <p class="dim center">${armed ? 'Sure? This is the only vote the group gets.' : 'Anyone can call it. You only get <b>one vote</b>, so don\'t waste it.'}</p>
      </div>`;
  }

  function voteHtml() {
    const r = S.room; const my = S.my; const k = r.imposters;
    const all = inGame(); const done = all.filter((p) => p.voted).length;
    const head = `<p class="eyebrow">${esc(player(r.caller_id).nickname)} called the vote</p><h1>${k === 1 ? "Who's the imposter?" : 'Who are the imposters?'}</h1>`;
    const foot = `<p class="dim center">${done} of ${all.length} have voted</p>`;
    if (!my.in_game) return `${head}<p class="dim">You're watching this round.</p>${roster(all, { mark: (p) => (p.voted ? '<span class="tag">voted</span>' : '') })}${foot}`;
    if (my.voted && !revoting) {
      return `${head}<div class="note">You accused <b>${my.vote_for.map((id) => esc(player(id).nickname)).join(' and ')}</b>.</div>
        ${roster(all, { mark: (p) => (p.voted ? '<span class="tag">voted</span>' : '<span class="tag wait">thinking</span>') })}
        <button class="link" data-act="revote">Change my vote</button>${foot}`;
    }
    return `${head}<p class="dim">Pick ${k === 1 ? 'the one player' : 'the two players'} you think ${k === 1 ? 'is' : 'are'} faking, then lock it in.</p>
      ${roster(all.filter((p) => p.id !== S.me), { pick: true, selected: picks })}
      <button class="btn primary" data-act="lock" ${picks.length === k ? '' : 'disabled'}>${picks.length === k ? 'Lock in my vote' : `Pick ${k - picks.length} more`}</button>${foot}`;
  }

  function resultHtml() {
    const r = S.room; const res = r.result; const k = res.imposters.length;
    const names = (ids) => ids.map((id) => esc(player(id).nickname)).join(' and ');
    const iWas = res.imposters.includes(S.me);
    const votesFor = (id) => (res.tally.find((t) => t.player_id === id) || { votes: 0 }).votes;
    return `<div class="verdict ${res.crew_wins ? 'caught' : 'escaped'}">
        <p class="eyebrow">${res.crew_wins ? 'Caught!' : res.tie ? 'Split vote' : 'Wrong call'}</p>
        <h1>${res.crew_wins ? `The ${imposterWord(k)} ${k === 1 ? 'is' : 'are'} busted` : `The ${imposterWord(k)} got away`}</h1>
        ${S.my.in_game ? `<p>${res.crew_wins !== iWas ? 'You win this one.' : 'Not this time.'}</p>` : ''}
      </div>
      <div class="reveal-row">
        <div class="reveal"><small>The ${imposterWord(k)}</small><b>${names(res.imposters)}</b></div>
        <div class="reveal word"><small>${esc(res.category)}</small><b>${esc(res.word)}</b></div>
      </div>
      ${res.tie ? '<p class="dim center">The vote didn\'t single anyone out, so nobody was accused.</p>'
        : `<p class="dim center">The group accused <b>${names(res.accused)}</b>.</p>`}
      <h3>Votes received</h3>
      ${roster([...inGame()].sort((a, b) => votesFor(b.id) - votesFor(a.id)), {
        cls: (p) => (res.imposters.includes(p.id) ? 'was-imposter' : ''),
        mark: (p) => `${res.imposters.includes(p.id) ? '<span class="tag bad">Imposter</span>' : ''}<span class="count">${votesFor(p.id)}</span>` })}
      <h3>Who accused whom</h3>
      <ul class="tally">${res.votes.length ? res.votes.map((v) => `<li><span>${esc(player(v.voter_id).nickname)}</span><i>→</i><b>${names(v.targets)}</b></li>`).join('') : '<li>Nobody voted.</li>'}</ul>
      ${isHost() ? '<button class="btn primary" data-act="start">New word, new round</button><button class="link" data-act="lobby">Back to the lobby</button>'
        : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to deal the next word…</p>`}`;
  }

  // ------------------------------------------------------------------ render
  let regions = {}; let lastScreen = '';
  function patch(id, html) {
    if (regions[id] === html) return;
    regions[id] = html;
    const el = document.getElementById(id); if (el) el.innerHTML = html;
  }
  function screen(name, skeleton) {
    if (lastScreen === name) return;
    lastScreen = name; regions = {};
    app.innerHTML = skeleton; window.scrollTo(0, 0);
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
    screen('game:' + ph + ':' + S.room.round_no, '<div id="r-top"></div><section><div id="r-main"></div></section><div id="r-foot"></div>');
    patch('r-top', topbar());
    patch('r-main', ({ lobby: lobbyHtml, play: playHtml, vote: voteHtml, result: resultHtml }[ph])());
    patch('r-foot', ph === 'vote' && S.my.in_game ? '<button class="peek-btn" data-peek="1">Hold to see your word</button>' : '');
  }

  setInterval(() => {
    if (!S || !S.room.phase_ends_at) return;
    const left = S.room.phase_ends_at - serverNow();
    const el = $('#clock');
    if (el) { const s = Math.max(0, Math.ceil(left / 1000)); el.textContent = s >= 60 ? `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}` : s + 's'; }
    if (left <= 0) refresh();
  }, 250);

  // ------------------------------------------------------------------ touch
  // The word only shows while a finger is held down, so nobody can read it off your screen.
  document.addEventListener('pointerdown', (ev) => { if (ev.target.closest('[data-peek]') && S && S.my.in_game && ['play', 'vote'].includes(S.room.phase)) { ev.preventDefault(); showPeek(); } });
  ['pointerup', 'pointercancel'].forEach((t) => document.addEventListener(t, hidePeek));
  window.addEventListener('blur', hidePeek);
  document.addEventListener('contextmenu', (ev) => { if (ev.target.closest('[data-peek], #peek')) ev.preventDefault(); });

  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled || b.dataset.peek) return;
    const d = b.dataset;
    if (d.pick) {
      sfx.tap(); const k = S.room.imposters;
      if (picks.includes(d.pick)) picks = picks.filter((x) => x !== d.pick);
      else picks = k === 1 ? [d.pick] : [...picks, d.pick].slice(-k);
      render(); return;
    }
    switch (d.act) {
      case 'call':
        if (!armed) { armed = true; sfx.tap(); clearTimeout(armTimer); armTimer = setTimeout(() => { armed = false; render(); }, 4000); render(); }
        else { clearTimeout(armTimer); armed = false; act('fakeit_call_vote', {}, b); }
        break;
      case 'lock': sfx.tap(); if (await act('fakeit_vote', { p_targets: picks }, b)) { revoting = false; render(); } break;
      case 'revote': sfx.tap(); picks = [...S.my.vote_for]; revoting = true; render(); break;
      case 'hint': sfx.tap(); act('fakeit_set_category_hint', { p_on: !S.room.show_category }); break;
      case 'start': sfx.tap(); act('fakeit_start_round', {}, b); break;
      case 'lobby': sfx.tap(); act('fakeit_back_to_lobby', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'Fake It', text: 'Join my Fake It lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (d.sure) { rpc('fakeit_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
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
