/* Wrong Question: game client.
   Who got the different question is decided in the database (supabase/wrong-question/schema.sql).
   Each phone is only ever sent its own question, so the odd one out can't be found by poking at the page,
   and the odd one out doesn't know it's them until the real question is shown. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `wrongq${params.get('p')}_` : 'wrongq_';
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
  let changing = false;               // re-doing an answer I already gave

  const player = (id) => (S && S.players.find((p) => p.id === id)) || { nickname: 'Someone', slot: 0 };
  const isHost = () => S && S.room.host_id === S.me;
  const inGame = () => S.players.filter((p) => p.in_game);
  const face = (p, cls = '') => `<span class="face ${cls}" style="--c:${COLORS[p.slot % 12]}">${esc((p.nickname || '?').trim().charAt(0).toUpperCase())}</span>`;
  // An answer as people should read it: for "who here…" questions the answer is a player.
  const shown = (a) => (a == null ? '—' : S.room.cur_style === 'person' ? esc(player(a).nickname) : S.room.cur_style === 'rate' ? `${esc(a)}<small>/10</small>` : esc(a));

  function accept(state) {
    if (S && state.room.id === S.room.id && state.room.version < S.room.version) return;
    const prev = S;
    S = state; offset = state.now - Date.now();
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    if (window.GNSay) window.GNSay('wrongq', state, token);
    if (window.GNAway) window.GNAway('wrongq', state, (id) => rpc('gnaway_skip', { p_game: 'wrongq', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    react(prev, state);
    render();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('wrongq_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('wrongq-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'wrongq_pings', filter: `room_id=eq.${roomId}` }, refresh)
      .subscribe();
    channel.roomId = roomId;
  }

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

  function react(prev, next) {
    const a = prev && prev.room; const b = next.room;
    if (a && a.phase === b.phase && a.round_no === b.round_no) return;
    changing = false;
    if (!a) return;
    if (b.phase === 'answer') sfx.deal();
    if (b.phase === 'reveal') { sfx.alarm(); if (navigator.vibrate) navigator.vibrate([100, 60, 100]); }
    if (b.phase === 'result' && next.my.in_game) {
      const iWasOdd = b.result.odd_id === next.me;
      const good = iWasOdd ? !b.result.caught : next.my.vote === b.result.odd_id;
      (good ? sfx.win : sfx.lose)();
    }
  }

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      ${window.GNBox()}
      <div class="gn-sign">
      <p class="tagline">Everyone answers.<br>One of you got a different question.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      </div>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>Everyone gets a question on their phone and answers it in secret.</li>
          <li>One player was asked a <b>slightly different question</b>. Nobody is told who, <b>not even them</b>.</li>
          <li>The real question and everyone's answers are shown. One answer might look a little off…</li>
          <li>Talk it over. Everyone explains their answer. If it was you, bluff!</li>
          <li>Vote for who had the wrong question. <b>+1</b> if you're right. The odd one out gets <b>+2</b> for getting away with it.</li>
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
    try { openLobby = await rpc('wrongq_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('wrongq_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('wrongq_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }

  // ------------------------------------------------------------------ pieces of the screen
  const TITLES = { lobby: 'Lobby', answer: 'Round', reveal: 'Round', result: 'Round' };
  const topbar = () => `<header class="topbar">
    <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
    <div class="title">${TITLES[S.room.phase]}${S.room.phase === 'lobby' ? '' : ' ' + S.room.round_no}</div>
    <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
  </header>`;

  function roster(list, opts = {}) {
    return `<ul class="roster">${list.map((p) => {
      const inner = `${face(p)}<span class="who">${esc(p.nickname)}${p.id === S.me ? ' <em>(you)</em>' : ''}</span>${opts.mark ? opts.mark(p) : ''}${p.connected ? '' : '<span class="tag">away</span>'}`;
      return opts.pick && opts.pick(p)
        ? `<li><button class="row ${opts.cls ? opts.cls(p) : ''}" data-${opts.attr}="${p.id}">${inner}</button></li>`
        : `<li class="row ${opts.cls ? opts.cls(p) : ''}">${inner}</li>`;
    }).join('')}</ul>`;
  }

  const STYLES = [
    ['mix', 'Mix it up', 'A bit of everything'],
    ['number', 'Numbers', '"How many…?"'],
    ['person', 'Point at someone', '"Who here…?"'],
    ['rate', 'Rate it', 'From 1 to 10'],
    ['pick', 'Pick one', 'Choose from a list'],
  ];
  const styleName = (s) => (STYLES.find((x) => x[0] === s) || STYLES[0])[1];

  // ------------------------------------------------------------------ screens
  function lobbyHtml() {
    const r = S.room; const host = isHost();
    const n = Math.min(S.players.filter((p) => p.connected).length, 12);
    return `${window.GNBox()}<p class="eyebrow">Lobby open</p>
      <h1>${host ? 'Get everyone in' : "You're in"}</h1>
      <p class="dim">Everyone else opens this page and taps <b>Join lobby</b>. 3 to 12 players.</p>
      <button class="link" data-act="share">Share the link</button>
      <h3>Players <span>${S.players.length}</span></h3>
      ${roster(S.players, { mark: (p) => (p.id === r.host_id ? '<span class="tag host">Host</span>' : '') })}
      ${host ? `<h3>Kind of questions</h3>
        <div class="styles">${STYLES.map(([v, name, eg]) => `<button class="style ${r.style === v ? 'on' : ''}" data-style="${v}" aria-pressed="${r.style === v}"><b>${name}</b><small>${eg}</small></button>`).join('')}</div>
        <button class="btn primary" data-act="start" ${n < 3 ? 'disabled' : ''}>${n < 3 ? `Need ${3 - n} more player${3 - n === 1 ? '' : 's'}` : 'Ask the first question'}</button>`
      : `<p class="dim center">Questions: <b>${styleName(r.style)}</b></p>
         <p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to ask the first question…</p>`}`;
  }

  function answerInput() {
    const r = S.room; const cur = S.my.answer;
    if (r.cur_style === 'number') {
      return `<form class="num-form" id="num-form" autocomplete="off"><input id="num-in" type="text" inputmode="numeric" pattern="[0-9]*" maxlength="6" placeholder="0" aria-label="Your answer" value="${cur != null ? esc(cur) : ''}"><button class="btn primary" type="submit">Lock in</button></form>`;
    }
    if (r.cur_style === 'rate') {
      return `<div class="rate">${Array.from({ length: 10 }, (_, i) => `<button class="${String(i + 1) === cur ? 'on' : ''}" data-ans="${i + 1}">${i + 1}</button>`).join('')}</div>
        <p class="rate-ends"><span>1 = not at all</span><span>10 = totally</span></p>`;
    }
    if (r.cur_style === 'pick') {
      return `<div class="choices">${(r.options || []).map((o) => `<button class="${o === cur ? 'on' : ''}" data-ans="${esc(o)}">${esc(o)}</button>`).join('')}</div>`;
    }
    return roster(inGame(), { pick: () => true, attr: 'ans', cls: (p) => (p.id === cur ? 'on' : '') });
  }

  // "Waiting on Brad and Jeff": the people the round can't move on without. Anyone who's only away is waited for, unless the host skips them.
  function waitingOn(list, isIn, doneText) {
    const left = list.filter((p) => !p.skipped && !p.gone && !isIn(p));
    if (!left.length) return `<p class="waiting-on done">${doneText}</p>`;
    const names = left.map((p) => `<b>${p.id === S.me ? 'you' : esc(p.nickname)}</b>`);
    return `<p class="waiting-on">Waiting on ${names.length > 1 ? names.slice(0, -1).join(', ') + ' and ' + names[names.length - 1] : names[0]}</p>`;
  }
  // Who has voted so far. Never who they voted for: that stays secret until the results.
  function votersHtml(list) {
    return `<div class="voters"><h3>Votes <span>${list.filter((p) => p.voted).length}/${list.length} in</span></h3>
      <ul>${list.map((p) => `<li class="${p.voted ? 'in' : ''} ${p.connected ? '' : 'gone'}">${face(p)}<span class="name">${esc(p.nickname)}</span><i>${p.voted ? '✓' : p.connected ? '…' : 'away'}</i></li>`).join('')}</ul>
      ${waitingOn(list, (p) => p.voted, 'All the votes are in')}</div>`;
  }

  function answerHtml() {
    const r = S.room; const my = S.my; const all = inGame(); const done = all.filter((p) => p.answered).length;
    if (!my.in_game) {
      return `<h1>Round ${r.round_no} is on</h1><p class="dim">You joined after the question went out, so you're watching this one.</p>
        ${roster(all, { mark: (p) => (p.answered ? '<span class="tag host">Answered</span>' : '<span class="tag wait">thinking</span>') })}`;
    }
    const waiting = my.answer != null && !changing;
    return `<p class="eyebrow center">Keep your screen to yourself</p>
      <div class="q-card"><h2>${esc(my.question)}</h2></div>
      ${waiting
        ? `<div class="note">You answered <b>${shown(my.answer)}</b></div>
           <button class="link" data-act="change">Change my answer</button>
           ${roster(all, { mark: (p) => (p.answered ? '<span class="tag host">Answered</span>' : '<span class="tag wait">thinking</span>') })}`
        : answerInput()}
      <p class="dim center">${done} of ${all.length} have answered</p>
      ${waitingOn(all, (p) => p.answered, 'All the answers are in')}
      ${isHost() && done >= 2 && done < all.length ? '<button class="link" data-act="advance">Stop waiting and show the answers</button>' : ''}`;
  }

  function revealHtml() {
    const r = S.room; const my = S.my; const all = inGame(); const done = all.filter((p) => p.voted).length;
    const num = r.cur_style === 'number' || r.cur_style === 'rate';
    const oddMe = my.in_game && my.question !== r.question;
    return `<div class="q-card small"><p class="eyebrow">The question was</p><h2>${esc(r.question)}</h2></div>
      ${oddMe ? '<p class="whisper">🤫 That\'s not what you were asked. Act natural and explain your answer.</p>' : ''}
      <h3>${my.in_game ? 'Who had a different question?' : 'The answers'}</h3>
      ${roster(all, {
        pick: (p) => my.in_game && p.id !== S.me, attr: 'vote',
        cls: (p) => (p.id === my.vote ? 'accused' : ''),
        mark: (p) => `${p.id === my.vote ? '<span class="tag bad">Your vote</span>' : ''}<span class="ans ${num ? 'num' : ''}">${shown(p.answer)}</span>` })}
      <p class="dim center">${!my.in_game ? "You're watching this round." : my.vote ? 'Vote locked. Tap someone else to change it.' : 'Talk it over, then tap the player you suspect.'}</p>
      ${votersHtml(all)}
      ${isHost() && done >= 1 && done < all.length ? '<button class="link" data-act="advance">Stop waiting and count the votes</button>' : ''}`;
  }

  function resultHtml() {
    const r = S.room; const res = r.result; const odd = player(res.odd_id); const iWas = res.odd_id === S.me;
    const num = r.cur_style === 'number' || r.cur_style === 'rate';
    const votesFor = (id) => (res.tally.find((t) => t.player_id === id) || { votes: 0 }).votes;
    const votedFor = (id) => (res.votes.find((v) => v.voter_id === id) || {}).target_id;
    const gain = (p) => (p.id === res.odd_id ? (res.caught ? 0 : 2) : 0) + (votedFor(p.id) === res.odd_id ? 1 : 0);
    const board = [...S.players].filter((p) => p.in_game || p.score > 0).sort((a, b) => b.score - a.score);
    return `<div class="verdict ${res.caught ? 'caught' : 'escaped'}">
        <p class="eyebrow">${res.caught ? 'Busted' : 'Got away with it'}</p>
        <h1>${iWas ? 'You' : esc(odd.nickname)} had the wrong question</h1>
        ${S.my.in_game ? `<p>${iWas ? (res.caught ? 'They saw right through you.' : 'Nobody pinned it on you. +2') : (S.my.vote === res.odd_id ? 'You called it. +1' : 'You missed it.')}</p>` : ''}
      </div>
      <div class="versus">
        <div><small>Everyone else was asked</small><b>${esc(r.question)}</b></div>
        <div class="theirs"><small>${iWas ? 'You were' : esc(odd.nickname) + ' was'} asked</small><b>${esc(res.odd_question)}</b></div>
      </div>
      <h3>Answers <span>votes</span></h3>
      ${roster([...inGame()].sort((a, b) => votesFor(b.id) - votesFor(a.id)), {
        cls: (p) => (p.id === res.odd_id ? 'was-odd' : ''),
        mark: (p) => `<span class="ans ${num ? 'num' : ''}">${shown(p.answer)}</span><span class="count">${votesFor(p.id)}</span>` })}
      <h3>Scores</h3>
      ${roster(board, { mark: (p) => `${p.in_game && gain(p) ? `<span class="plus">+${gain(p)}</span>` : ''}<span class="count">${p.score}</span>` })}
      ${isHost() ? '<button class="btn primary" data-act="start">Next question</button><button class="link" data-act="lobby">Back to the lobby (change the kind of questions)</button>'
        : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to ask the next question…</p>`}`;
  }

  // ------------------------------------------------------------------ render
  let regions = {}; let lastScreen = '';
  function patch(id, html) {
    if (regions[id] === html) return;
    // Don't wipe a number someone is in the middle of typing.
    const typing = document.activeElement && document.activeElement.id === 'num-in' ? document.activeElement.value : null;
    regions[id] = html;
    const el = document.getElementById(id); if (el) el.innerHTML = html;
    if (typing !== null) { const n = $('#num-in'); if (n) { n.value = typing; n.focus(); } }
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
    screen('game:' + ph + ':' + S.room.round_no, '<div id="r-top"></div><section><div id="r-main"></div></section>');
    patch('r-top', topbar());
    patch('r-main', ({ lobby: lobbyHtml, answer: answerHtml, reveal: revealHtml, result: resultHtml }[ph])());
  }

  // ------------------------------------------------------------------ touch
  async function sendAnswer(v, btn) {
    sfx.tap();
    if (await act('wrongq_answer', { p_answer: String(v) }, btn)) { changing = false; render(); }
  }
  app.addEventListener('submit', (ev) => {
    if (ev.target.id !== 'num-form') return;
    ev.preventDefault();
    const v = $('#num-in').value.trim();
    if (!/^\d{1,6}$/.test(v)) { toast('Type a whole number.'); return; }
    $('#num-in').blur(); sendAnswer(v);
  });

  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled || (b.form && b.type === 'submit')) return;
    const d = b.dataset;
    if (d.ans) { sendAnswer(d.ans, b); return; }
    if (d.vote) { sfx.tap(); act('wrongq_vote', { p_target: d.vote }); return; }
    if (d.style) { sfx.tap(); act('wrongq_set_style', { p_style: d.style }); return; }
    switch (d.act) {
      case 'change': sfx.tap(); changing = true; render(); break;
      case 'advance': sfx.tap(); act('wrongq_advance', {}, b); break;
      case 'start': sfx.tap(); act('wrongq_start_round', {}, b); break;
      case 'lobby': sfx.tap(); act('wrongq_back_to_lobby', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'Wrong Question', text: 'Join my Wrong Question lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (d.sure) { rpc('wrongq_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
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
