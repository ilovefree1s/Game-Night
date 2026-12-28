/* Clue Crew: game client.
   Rules live in the database (supabase/clue-crew/schema.sql). The guesser's phone is never sent the word,
   and only gets the clues that survived once it's time to guess. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `crew${params.get('p')}_` : 'crew_';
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
    poof: () => { tone(300, 0, 0.18, 'sawtooth', 0.05); tone(200, 0.1, 0.25, 'sawtooth', 0.05); },
    win: () => { [523, 659, 784, 1047].forEach((f, i) => tone(f, i * 0.12, 0.4)); },
    lose: () => { tone(330, 0, 0.3, 'sawtooth', 0.06); tone(220, 0.22, 0.5, 'sawtooth', 0.06); },
  };
  let toastTimer = 0;
  function toast(msg) {
    const t = $('#toast'); t.textContent = msg; t.classList.add('show');
    clearTimeout(toastTimer); toastTimer = setTimeout(() => t.classList.remove('show'), 3200);
  }

  // ------------------------------------------------------------------ state + sync
  let S = null; let code = store.get('code');
  let busy = false; let again = false; let offline = false; let channel = null;
  let openLobby = null;
  let editing = false;                 // changing a clue I already sent

  const player = (id) => (S && S.players.find((p) => p.id === id)) || { nickname: 'Someone', slot: 0 };
  const isHost = () => S && S.room.host_id === S.me;
  const inGame = () => S.players.filter((p) => p.in_game).sort((a, b) => a.ord - b.ord);
  const me = () => player(S.me);
  const amGuesser = () => S.room.guesser_id === S.me;
  const amGiver = () => me().in_game && !amGuesser();
  const face = (p, cls = '') => `<span class="face ${cls}" data-n="${esc(p.nickname || '')}" style="--c:${COLORS[p.slot % 12]}">${esc((p.nickname || '?').trim().charAt(0).toUpperCase())}</span>`;

  function accept(state) {
    if (S && state.room.id === S.room.id && state.room.version < S.room.version) return;
    const prev = S;
    S = state;
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    if (window.GNSay) window.GNSay('crew', state, token);
    if (window.GNAway) window.GNAway('crew', state, (id) => rpc('gnaway_skip', { p_game: 'crew', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    react(prev, state);
    render();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('crew_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('crew-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'crew_pings', filter: `room_id=eq.${roomId}` }, refresh)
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
    if (a && a.phase === b.phase && a.turn === b.turn) return;
    editing = false;
    if (!a) return;
    if (b.phase === 'clue') sfx.deal();
    if (b.phase === 'guess' && next.room.guesser_id === next.me) sfx.deal();
    if (b.phase === 'check' && next.clues.some((c) => c.auto)) sfx.poof();
    if (b.phase === 'result') (b.result.ok ? sfx.win : sfx.lose)();
    if (b.phase === 'done') sfx.win();
  }

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      ${window.GNBox()}
      <div class="gn-sign">
      <p class="tagline">One word each.<br>Matching clues get tossed.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      </div>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>Each turn, one player is the <b>guesser</b>. Everyone else sees the secret word.</li>
          <li>The crew each types a <b>one-word clue</b> on their own phone, without talking.</li>
          <li><b>Matching clues cancel out.</b> The phone tosses exact matches and forms of the same word (Dog / Dogs, Run / Running), plus anything that is the secret word. The crew can toss near-matches by hand before the guesser looks.</li>
          <li>The guesser sees what's left and gets <b>one guess</b> (or can pass).</li>
          <li>Right: the guesser <b>and</b> everyone whose clue made it through score a point. Most points after everyone has guessed wins.</li>
          <li>3 players: the two clue-givers write <b>two clues</b> each.</li>
          <li>Join late and you're in from the next word, starting with the lowest score at the table.</li>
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
    try { openLobby = await rpc('crew_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('crew_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('crew_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }

  // ------------------------------------------------------------------ pieces of the screen
  const TITLES = { lobby: 'Lobby', clue: 'Clues', check: 'Check', guess: 'Guess', result: 'Result', done: 'Final' };
  const topbar = () => `<header class="topbar">
    <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
    <div class="title">${TITLES[S.room.phase]}${['lobby', 'done'].includes(S.room.phase) ? '' : ` · Word ${S.room.turn + 1} of ${S.room.turns}`}</div>
    <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
  </header>`;

  function roster(list, opts = {}) {
    return `<ul class="roster">${list.map((p) => `<li class="row ${opts.cls ? opts.cls(p) : ''}">${face(p)}<span class="who">${esc(p.nickname)}${p.id === S.me ? ' <em>(you)</em>' : ''}</span>${opts.mark ? opts.mark(p) : ''}${p.connected ? '' : '<span class="tag">away</span>'}</li>`).join('')}</ul>`;
  }
  const scoreStrip = () => `<ul class="scores">${inGame().map((p) => `<li class="${p.id === S.room.guesser_id ? 'g' : ''}">${face(p)}<b>${p.score}</b></li>`).join('')}</ul>`;
  const catChip = (big) => (S.room.cat ? `<p class="category ${big ? 'big' : ''}"><small>Category</small><b>${esc(S.room.cat)}</b></p>` : '');
  const wordCard = () => `<div class="wordcard"><p class="eyebrow">The secret word</p><h2>${esc(S.room.word)}</h2>${S.room.cat ? `<p class="small">${esc(player(S.room.guesser_id).nickname)} will see the category: <b>${esc(S.room.cat)}</b></p>` : ''}<p class="small">Keep it away from <b>${esc(player(S.room.guesser_id).nickname)}</b>.</p></div>`;
  const guesserCard = (msg) => `<div class="wordcard me-guess"><p class="eyebrow">You're guessing</p><h2>?</h2><p class="small">${msg}</p></div>`;
  const why = (c) => (c.auto ? 'tossed' : c.cancelled ? `tossed by ${esc(player(c.cancel_by).nickname)}` : '');
  function clueList(opts = {}) {
    return `<ul class="clues">${S.clues.map((c) => {
      const out = c.auto || c.cancelled;
      const inner = `<span class="txt">${esc(c.txt)}</span><span class="by">${esc(player(c.player_id).nickname)}${out ? ` · ${why(c)}` : ''}</span>`;
      return opts.tap && !c.auto
        ? `<li><button class="clue ${out ? 'out' : ''}" data-toggle="${c.id}" aria-pressed="${c.cancelled}">${inner}<i>${c.cancelled ? 'Keep' : 'Toss'}</i></button></li>`
        : `<li class="clue ${out ? 'out' : ''}">${inner}</li>`;
    }).join('')}</ul>`;
  }

  // ------------------------------------------------------------------ screens
  function lobbyHtml() {
    const r = S.room; const host = isHost();
    const n = Math.min(S.players.filter((p) => p.connected).length, 10);
    return `${window.GNBox()}<p class="eyebrow">Lobby open</p>
      <h1>${host ? 'Get everyone in' : "You're in"}</h1>
      <p class="dim">Everyone else opens this page, types a name and taps <b>Join lobby</b>. 3 to 10 players.</p>
      <button class="link" data-act="share">Share the link</button>
      <h3>Players <span>${S.players.length}</span></h3>
      ${roster(S.players, { mark: (p) => (p.id === r.host_id ? '<span class="tag host">Host</span>' : '') })}
      ${settingsHtml(host)}
      ${host ? `<button class="btn primary" data-act="start" ${n < 3 ? 'disabled' : ''}>${n < 3 ? `Need ${3 - n} more player${3 - n === 1 ? '' : 's'}` : 'Start the game'}</button>`
        : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start…</p>`}`;
  }
  function settingsHtml(host) {
    const r = S.room;
    if (!host) return `<div class="settings-ro"><span><b>${r.pop ? 'Everyday + pop culture & sports' : 'Everyday words'}</b> · everyone guesses ${r.rounds_each}×</span><small>The host picks the settings</small></div>`;
    return `<button class="toggle ${r.pop ? 'on' : ''}" data-act="pop" role="switch" aria-checked="${r.pop}" ${host ? '' : 'disabled'}>
        <span><b>Pop culture &amp; sports</b><small>Adds movies, stars, teams and brands to the everyday words</small></span><i></i></button>
      <div class="seg"><span>Each player guesses</span>${[1, 2, 3].map((k) => `<button class="${r.rounds_each === k ? 'on' : ''}" data-rounds="${k}" ${host ? '' : 'disabled'}>${k}×</button>`).join('')}</div>`;
  }

  // walked in halfway: in from the next word, unless this is the last one
  const soon = () => (me().in_game ? '' : `<p class="note">${S.room.turn + 1 >= S.room.turns ? "This is the last word. You're in the next game." : "<b>You're in from the next word.</b>"}</p>`);
  function clueHtml() {
    const r = S.room; const per = r.per_giver; const givers = inGame().filter((p) => p.id !== r.guesser_id);
    const waiting = roster(givers, { mark: (p) => (p.clues_in >= per ? '<span class="tag ok">✓ in</span>' : '<span class="tag wait">writing…</span>') });
    if (!me().in_game) return `<h1>${esc(player(r.guesser_id).nickname)} is guessing</h1>${soon()}${waiting}`;
    if (amGuesser()) return `${guesserCard('Your crew is writing clues. No peeking at their phones.')}${scoreStrip()}<h3>Clues coming in</h3>${waiting}`;
    const sent = S.mine.length >= per && !editing;
    return `${wordCard()}
      ${sent ? `<div class="note">Your clue${per > 1 ? 's' : ''}: <b>${S.mine.map(esc).join(' · ')}</b><button class="link" data-act="edit">Change</button></div>`
        : `<form id="clue-form" class="clueform" autocomplete="off">
          ${Array.from({ length: per }, (_, k) => `<input class="clue-in" maxlength="24" placeholder="${per > 1 ? `Clue ${k + 1}` : 'One-word clue'}" aria-label="Clue ${k + 1}" value="${esc(S.mine[k] || '')}" autocapitalize="off" autocorrect="off" spellcheck="false" enterkeyhint="send">`).join('')}
          <button class="btn primary" type="submit">Send clue${per > 1 ? 's' : ''}</button>
          <p class="dim center">One word. If someone else writes the same thing, both get tossed.</p></form>`}
      <h3>The crew</h3>${waiting}`;
  }

  function checkHtml() {
    const r = S.room; const givers = inGame().filter((p) => p.id !== r.guesser_id);
    const ready = roster(givers, { mark: (p) => (p.ready ? '<span class="tag ok">✓ ready</span>' : '<span class="tag wait">checking…</span>') });
    if (amGuesser()) return `${guesserCard('Your crew is checking the clues for matches.')}${scoreStrip()}<h3>Checking</h3>${ready}`;
    if (!amGiver()) return `<h1>Checking the clues</h1>${soon()}${ready}`;
    const tossed = S.clues.filter((c) => c.auto).length;
    const here = givers.filter((p) => !p.skipped && !p.gone); const need = Math.floor(here.length / 2) + 1; const got = here.filter((p) => p.ready).length;
    return `${wordCard()}
      <p class="dim">${tossed ? `The phone tossed <b>${tossed}</b> clue${tossed === 1 ? '' : 's'} (matches, or too close to the word). ` : 'No matches. '}Tap <b>Toss</b> on any clue that's basically the same as another one.</p>
      ${clueList({ tap: true })}
      <button class="btn primary" data-act="ready" ${me().ready ? 'disabled' : ''}>${me().ready ? `Waiting for ${Math.max(1, need - got)} more…` : 'Looks good'}</button>
      <h3>Ready · ${got} of ${need} needed</h3>${ready}`;
  }

  // The server sends the guesser's clues in a new random order every time, so nobody can tell who wrote which.
  // Mix them up by their id instead: still not the order they were written in, but it stays put all turn.
  const mixed = (list) => { const h = (id) => { let x = Math.imul(Number(id) + 1, 2654435761) >>> 0; x ^= x >>> 15; return Math.imul(x, 2246822519) >>> 0; }; return [...list].sort((a, b) => h(a.id) - h(b.id)); };
  function guessHtml() {
    const r = S.room; const g = player(r.guesser_id);
    if (amGuesser()) {
      return `${catChip(true)}<p class="eyebrow">Your clues</p>
        ${S.clues.length ? `<ul class="clues big">${mixed(S.clues).map((c) => `<li class="clue"><span class="txt">${esc(c.txt)}</span></li>`).join('')}</ul>` : '<div class="note">Every clue got tossed. Guess anyway, or pass.</div>'}
        <form id="guess-form" class="clueform" autocomplete="off">
          <input id="guess-in" maxlength="40" placeholder="Your guess" aria-label="Your guess" autocapitalize="off" autocorrect="off" spellcheck="false" enterkeyhint="go">
          <button class="btn primary" type="submit">Guess</button>
        </form>
        <button class="link" data-act="pass">Pass (no points this time)</button>`;
    }
    const live = S.clues.filter((c) => !c.auto && !c.cancelled).length;
    return `${me().in_game ? wordCard() : ''}
      <h1>${esc(g.nickname)} is guessing</h1>
      ${me().in_game ? `<p class="dim">${live} clue${live === 1 ? '' : 's'} made it through.</p>` : ''}
      ${soon()}
      ${clueList()}
      ${g.gone && me().in_game ? `<button class="btn" data-act="next">${esc(g.nickname)} left · skip their guess</button>` : ''}`;
  }

  function resultHtml() {
    const r = S.room; const res = r.result || {}; const g = player(r.guesser_id);
    const scored = (p) => res.ok && (p.id === r.guesser_id || S.clues.some((c) => c.player_id === p.id && !c.auto && !c.cancelled));
    return `<div class="verdict ${res.ok ? 'caught' : 'escaped'}">
        <p class="eyebrow">${res.ok ? (res.counted_by ? `Counted by ${esc(player(res.counted_by).nickname)}` : 'Got it!') : res.passed ? 'Passed' : 'Not quite'}</p>
        <h1>${esc(r.word)}</h1>
        ${res.guess != null ? `<p>${esc(g.nickname)} guessed <b>${esc(res.guess)}</b></p>` : `<p>${esc(g.nickname)} passed</p>`}
      </div>
      ${!res.ok && !res.passed && amGiver() ? '<button class="btn" data-act="count">Close enough, count it</button>' : ''}
      ${soon()}
      <h3>The clues</h3>${clueList()}
      <h3>Scores</h3>
      ${roster([...inGame()].sort((a, b) => b.score - a.score), { mark: (p) => `${scored(p) ? '<span class="tag ok">+1</span>' : ''}<span class="count">${p.score}</span>` })}
      ${me().in_game ? `<button class="btn primary" data-act="next">${r.turn + 1 >= r.turns ? 'See the final scores' : 'Next word'}</button>` : ''}`;
  }

  function doneHtml() {
    const list = [...inGame()].sort((a, b) => b.score - a.score);
    const top = list.length ? list[0].score : 0; const winners = list.filter((p) => p.score === top);
    return `<div class="verdict caught"><p class="eyebrow">Game over</p>
        <h1>${winners.map((p) => esc(p.nickname)).join(' & ')} win${winners.length === 1 ? 's' : ''}!</h1>
        <p>${top} point${top === 1 ? '' : 's'}</p></div>
      <h3>Final scores</h3>
      ${roster(list, { cls: (p) => (p.score === top ? 'winner' : ''), mark: (p) => `<span class="count">${p.score}</span>` })}
      ${isHost() ? `${settingsHtml(true)}<button class="btn primary" data-act="start">Play again</button><button class="link" data-act="lobby">Back to the lobby</button>`
        : `<p class="dim center">Waiting for <b>${esc(player(S.room.host_id).nickname)}</b> to start another game…</p>`}`;
  }

  // ------------------------------------------------------------------ render
  let regions = {}; let lastScreen = '';
  function patch(id, html) {
    if (regions[id] === html) return;
    // Don't wipe a half-typed clue or guess when the screen refreshes.
    const typing = document.activeElement && document.activeElement.matches('.clue-in, #guess-in');
    if (typing && document.getElementById(id) && document.getElementById(id).contains(document.activeElement)) return;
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
    screen('game:' + ph + ':' + S.room.turn, '<div id="r-top"></div><section><div id="r-main"></div></section>');
    patch('r-top', topbar());
    patch('r-main', ({ lobby: lobbyHtml, clue: clueHtml, check: checkHtml, guess: guessHtml, result: resultHtml, done: doneHtml }[ph])() + `<!--${editing}-->`);
  }

  // ------------------------------------------------------------------ touch + typing
  app.addEventListener('submit', (ev) => {
    ev.preventDefault();
    const f = ev.target;
    if (f.id === 'clue-form') {
      const clues = [...f.querySelectorAll('.clue-in')].map((i) => i.value.trim());
      if (clues.some((c) => !c)) { toast('Type your clue first.'); return; }
      if (clues.some((c) => /\s/.test(c))) { toast('One word only, no spaces.'); return; }
      document.activeElement.blur(); sfx.tap();
      act('crew_clue', { p_clues: clues }, f.querySelector('button')).then((ok) => { if (ok) { editing = false; regions = {}; render(); } });
    }
    if (f.id === 'guess-form') {
      const g = $('#guess-in').value.trim();
      if (!g) { toast('Type your guess first.'); return; }
      document.activeElement.blur(); sfx.tap();
      act('crew_guess', { p_guess: g, p_pass: false }, f.querySelector('button'));
    }
  });

  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled || (b.type === 'submit' && b.form)) return;
    const d = b.dataset;
    if (d.toggle) { sfx.tap(); act('crew_toggle', { p_clue: Number(d.toggle) }, b); return; }
    if (d.rounds) { sfx.tap(); act('crew_settings', { p_pop: null, p_rounds: Number(d.rounds) }, b); return; }
    switch (d.act) {
      case 'pop': sfx.tap(); act('crew_settings', { p_pop: !S.room.pop, p_rounds: null }, b); break;
      case 'start': sfx.tap(); act('crew_start_game', {}, b); break;
      case 'edit': sfx.tap(); editing = true; regions = {}; render(); { const el = $('.clue-in'); if (el) el.focus(); } break;
      case 'ready': sfx.tap(); act('crew_ready', {}, b); break;
      case 'pass': sfx.tap(); act('crew_guess', { p_guess: null, p_pass: true }, b); break;
      case 'count': sfx.tap(); act('crew_count_it', {}, b); break;
      case 'next': sfx.tap(); act('crew_next', {}, b); break;
      case 'lobby': sfx.tap(); act('crew_back_to_lobby', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'Clue Crew', text: 'Join my Clue Crew lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (d.sure) { rpc('crew_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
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
