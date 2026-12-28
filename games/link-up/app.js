/* Word Link: game client.
   Rules live in the database (supabase/link-up/schema.sql). Each new word has to come after the last
   one and make a real phrase with it. The lobby picks who's playing (1v1, Free-for-all, Teams), then the match type. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `link${params.get('p')}_` : 'link_';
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

  const COLORS = ['#ff595e', '#1982c4', '#8ac926', '#ffca3a', '#6a4c93', '#ff924c', '#52a675', '#4267ac', '#c5ca30', '#b5179e', '#36949d', '#f15bb5', '#ff6b6b', '#4ecdc4', '#ffe66d', '#a06cd5'];
  const TEAMS = [{ name: 'Red', c: '#ff4d6d' }, { name: 'Blue', c: '#3aa8ff' }, { name: 'Green', c: '#46e08a' }, { name: 'Gold', c: '#ffc93c' }];
  const $ = (sel, el = document) => el.querySelector(sel);
  const app = $('#app');
  const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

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
    vol *= window.GNAudio ? window.GNAudio.sfx() : 1; if (vol < 0.0002) return;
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
  // a short burst of noise for the potato going off
  function boom() {
    if (muted) return;
    const vol = 0.35 * (window.GNAudio ? window.GNAudio.sfx() : 1); if (vol < 0.001) return;
    try {
      actx = actx || new (window.AudioContext || window.webkitAudioContext)();
      const len = actx.sampleRate * 0.9; const buf = actx.createBuffer(1, len, actx.sampleRate); const d = buf.getChannelData(0);
      for (let i = 0; i < len; i++) d[i] = (Math.random() * 2 - 1) * (1 - i / len) ** 2;
      const src = actx.createBufferSource(); src.buffer = buf;
      const lp = actx.createBiquadFilter(); lp.type = 'lowpass'; lp.frequency.value = 900;
      const g = actx.createGain(); g.gain.value = vol;
      src.connect(lp).connect(g).connect(actx.destination); src.start();
      tone(70, 0, 0.6, 'sine', 0.3);
    } catch { /* sound is optional */ }
  }
  const sfx = {
    tap: () => tone(520, 0, 0.07),
    link: () => { tone(660, 0, 0.1); tone(880, 0.08, 0.15); },
    turn: () => { [523, 784].forEach((f, i) => tone(f, i * 0.1, 0.18)); },
    tick: () => tone(1100, 0, 0.04, 'square', 0.03),
    bad: () => { tone(300, 0, 0.18, 'sawtooth', 0.05); tone(200, 0.12, 0.3, 'sawtooth', 0.05); },
    win: () => { [523, 659, 784, 1047].forEach((f, i) => tone(f, i * 0.12, 0.4)); },
    buzz: () => tone(140, 0, 0.5, 'sawtooth', 0.07),
  };
  let toastTimer = 0;
  function toast(msg) {
    const t = $('#toast'); t.textContent = msg; t.classList.add('show');
    clearTimeout(toastTimer); toastTimer = setTimeout(() => t.classList.remove('show'), 3200);
  }

  // ------------------------------------------------------------------ state + sync
  let S = null; let code = store.get('code');
  let busy = false; let again = false; let offline = false; let channel = null;
  let openLobby = null; let skew = 0;

  const player = (id) => (S && S.players.find((p) => p.id === id)) || { nickname: 'Someone', slot: 0, team: 0 };
  const isHost = () => S && S.room.host_id === S.me;
  const inGame = () => S.players.filter((p) => p.in_game).sort((a, b) => a.ord - b.ord);
  const me = () => player(S.me);
  const team = (t) => (S.teams.find((x) => x.t === t)) || { t, wins: 0, total: 0, last: 0, count: 0 };
  const face = (p, cls = '') => `<span class="face ${cls}" data-n="${esc(p.nickname || '')}" style="--c:${COLORS[p.slot % 16]}">${esc((p.nickname || '?').trim().charAt(0).toUpperCase())}</span>`;
  const myTurn = () => (isBridge() ? me().lane != null && S.room.phase === 'play' : !isTeam() ? S.room.turn_pid === S.me : team(me().team).turn_pid === S.me);
  const duelists = () => inGame().filter((p) => p.duelist);
  const fmtClock = (ms) => (Math.max(0, ms) / 1000).toFixed(1);
  const countLeft = () => (S && S.room.phase === 'play' && S.room.starts_at ? S.room.starts_at - (Date.now() + skew) : 0);
  const isBridge = (m = S && S.room.mode) => m === 'bridge' || m === 'bridge_ffa';
  const canUntime = (m = S && S.room.mode) => ['solo', 'duel', 'bridge', 'bridge_ffa', 'bridge_team'].includes(m);
  const noTimer = () => !!(S && S.room.untimed && canUntime());
  const isTeam = (m = S && S.room.mode) => m === 'team' || m === 'bridge_team';
  const isCoop = (m = S && S.room.mode) => m === 'coop';
  const fmtTime = (sec) => `${Math.floor(sec / 60)}:${String(sec % 60).padStart(2, '0')}`;
  const plural = (n, w) => `${n} ${w}${n === 1 ? '' : 's'}`;
  const crossed = (r = S.room) => (r.pairs || []).filter((p) => p.st === 'done').length;
  const racers = () => inGame().filter((p) => p.lane != null);
  const bestOf = () => ['duel', 'bridge'].includes(S.room.mode);
  const needWins = () => Math.floor(S.room.rounds / 2) + 1;
  const POTATO_SONG = 'hot-potato.mp3';            // the intense song: loud, from the top, speeding up, on the holder's phone
  const POTATO_FROM = 0;                           // the song file already starts just before it hits (soft intro cut out)
  const POTATO_CALM = 'hot-potato-calm.mp3';       // the bouncy song: very quiet, normal speed, for everyone else
  const alive = () => inGame().filter((p) => p.lives > 0);
  const matchOver = () => (S.room.mode === 'potato' ? alive().length <= 1 : bestOf() ? Math.max(0, ...duelists().map((p) => p.score)) >= needWins() : S.room.round >= S.room.rounds);
  const left = () => (S.room.deadline ? Math.max(0, S.room.deadline - (Date.now() + skew)) : 0);

  function accept(state) {
    if (S && state.room.id === S.room.id && state.room.version < S.room.version) return;
    const prev = S;
    S = state; skew = state.now - Date.now();
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    if (window.GNSay) window.GNSay('link', state, token);
    if (window.GNAway) window.GNAway('link', state, (id) => rpc('gnaway_skip', { p_game: 'link', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    react(prev, state);
    render();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('link_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('link-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'link_pings', filter: `room_id=eq.${roomId}` }, refresh)
      .subscribe();
    channel.roomId = roomId;
  }

  function leaveLocal() {
    if (window.GNAudio && window.GNAudio.track) window.GNAudio.track.stop();
    if (channel && sb) { sb.removeChannel(channel); channel = null; }
    S = null; code = null; store.set('code', null); regions = {}; lastScreen = ''; render();
  }

  setInterval(refresh, 2500);
  document.addEventListener('visibilitychange', () => { if (!document.hidden) refresh(); });
  window.addEventListener('online', refresh);

  // Timers: redraw the countdown and ask the server to move on as soon as time runs out.
  let lastSec = -1; let pokedAt = 0;
  let lastCount = -1;
  function paintTimers() {
    if (!S) return;
    const cd = countLeft();
    if (lastScreen.startsWith('count:')) {
      if (cd <= 0) { render(); return; }
      const n = Math.ceil(cd / 1000); const el = $('[data-count]');
      if (el && n !== lastCount) { el.textContent = n; el.classList.remove('pop'); void el.offsetWidth; el.classList.add('pop'); tone(n === 1 ? 660 : 520, 0, 0.15); lastCount = n; }
      return;
    }
    if (!S.room.deadline) return;
    const ms = left(); const sec = Math.ceil(ms / 1000);
    document.querySelectorAll('[data-timer]').forEach((el) => {
      el.textContent = isCoop() ? fmtTime(sec) : sec;
      const hn = el.closest('.hud-n'); if (hn) hn.classList.toggle('low', sec <= 5);
      const bar = el.closest('.timer'); if (bar) { bar.style.setProperty('--p', Math.min(1, ms / Number(el.dataset.timer))); bar.classList.toggle('low', sec <= 5); }
    });
    document.querySelectorAll('[data-clock]').forEach((el) => {
      el.textContent = fmtClock(ms); el.closest('.clock').classList.toggle('low', ms < 5000);
    });
    if (sec !== lastSec) { if (sec <= 5 && sec > 0 && (myTurn() || isTeam() || isBridge() || isCoop()) && S.room.phase === 'play') sfx.tick(); lastSec = sec; }
    if (ms <= 0 && Date.now() - pokedAt > 900) { pokedAt = Date.now(); refresh(); }
  }
  setInterval(paintTimers, 100);

  // Hot Potato: the song speeds up as the hidden fuse burns down, and pauses while a word is being called out.
  // Until the song file is there, a tick that gets faster does the same job.
  // Whoever holds the potato hears the intense song loud, starting from the top each catch and speeding up as the
  // fuse burns. Everyone else hears the bouncy song at 10% volume, at normal speed. Switching is an instant cut.
  // Until the song files are there, a loud tick (holder) or a faint one (everyone else) stands in.
  let potatoOn = false; let tickAt = 0; let wasHolding = null;
  function potatoAudio() {
    const A = window.GNAudio && window.GNAudio.track; if (!A) return;
    const pot = S && S.room.mode === 'potato';
    const live = pot && S.room.phase === 'play' && countLeft() <= 0;
    if (pot && S.room.phase === 'accuse') { A.pause(); return; }
    if (!live) { if (potatoOn) { A.stop(); potatoOn = false; wasHolding = null; } return; }
    potatoOn = true;
    const frac = Math.max(0, Math.min(1, 1 - left() / (S.room.fuse_ms || 75000)));
    const holding = S.room.turn_pid === S.me;
    if (holding) {
      A.rate(1 + 0.6 * frac * frac);
      A.play(POTATO_SONG, { vol: 1, restart: wasHolding !== true, from: POTATO_FROM });
    } else {
      A.rate(1);
      A.play(POTATO_CALM, { vol: 0.1 });
    }
    wasHolding = holding;
    if (!A.ok()) {
      const gap = holding ? 900 - 760 * frac : 900;
      if (Date.now() - tickAt > gap) { tickAt = Date.now(); tone(frac > 0.8 && holding ? 1250 : 950, 0, 0.05, 'square', holding ? 0.045 : 0.006); }
    }
    const el = $('.potato'); if (el) el.dataset.heat = frac < 0.45 ? 0 : frac < 0.7 ? 1 : frac < 0.88 ? 2 : 3;
  }
  setInterval(potatoAudio, 100);

  async function act(fn, args = {}, btn) {
    if (btn) btn.disabled = true;
    try { accept(await rpc(fn, { p_code: code, p_token: token, ...args })); return true; }
    catch (e) { toast(e.message); refresh(); return false; }
    finally { if (btn && btn.isConnected) btn.disabled = false; }
  }

  function react(prev, next) {
    if (!prev) return;
    const a = prev.room; const b = next.room;
    const nl = next.links.length; const pl = prev.links.length;
    if (b.mode === 'potato' && b.phase === 'result' && a.phase !== 'result') { boom(); if (navigator.vibrate) navigator.vibrate([200, 80, 300]); }
    else if (b.mode === 'potato' && b.phase === 'accuse' && a.phase !== 'accuse') sfx.buzz();
    else if (b.phase === 'result' && a.phase !== 'result') sfx.win();
    else if (b.phase === 'done' && a.phase !== 'done') sfx.win();
    else if (b.phase === 'vote' && a.phase !== 'vote') sfx.buzz();
    else if (next.links.filter((l) => l.status === 'bad').length > prev.links.filter((l) => l.status === 'bad').length) {
      sfx.bad();
      if (b.mode === 'duel' && !b.untimed) { const bad = next.links.filter((l) => l.status === 'bad').pop(); toast(`Busted! ${bad.player_id === next.me ? 'You lose' : `${player(bad.player_id).nickname} loses`} 5 seconds`); }
    }
    else if (isCoop(b.mode) && b.phase === 'play' && a.phase === 'play' && (b.pairs || []).length > (a.pairs || []).length) {
      if (crossed(b) > crossed(a)) { sfx.win(); toast(`${a.start} to ${a.finish}, done! That's ${crossed(b)}.`); } else { sfx.tap(); toast('Skipped. Here\'s a new one.'); }
    }
    else if (nl > pl) sfx.link();
    if ((isBridge(b.mode) || b.mode === 'bridge_team') && a.phase === 'review' && b.phase === 'play') {
      sfx.bad();
      toast(b.mode === 'bridge_team' ? `A link got busted! ${TEAMS[player(a.finisher).team].name} keeps racing.` : `A link got busted! ${a.finisher === next.me ? 'You keep' : `${player(a.finisher).nickname} keeps`} racing.`);
    }
    if ((isBridge(b.mode) || b.mode === 'bridge_team') && b.phase === 'review' && a.phase !== 'review') sfx.win();
    if (b.mode === 'potato' && b.phase === 'play' && b.turn_pid === next.me && (a.turn_pid !== prev.me || a.phase !== 'play')) { sfx.turn(); if (navigator.vibrate) navigator.vibrate(120); }
    if (b.mode === 'potato' && a.phase === 'accuse' && b.phase === 'play') toast(b.turn_pid === a.turn_pid ? 'Not enough people backed it. Keep going!' : `Busted! The potato goes back to ${b.turn_pid === next.me ? 'you' : player(b.turn_pid).nickname}.`);
    const wasMine = a.mode === 'solo' || isCoop(a.mode) ? a.turn_pid === prev.me : (prev.teams.find((t) => t.t === player(prev.me).team) || {}).turn_pid === prev.me;
    const isMine = b.mode === 'solo' || isCoop(b.mode) ? b.turn_pid === next.me : (next.teams.find((t) => t.t === player(next.me).team) || {}).turn_pid === next.me;
    if (b.phase === 'play' && isMine && (!wasMine || a.phase !== 'play')) { sfx.turn(); if (navigator.vibrate) navigator.vibrate(80); }
  }

  // ------------------------------------------------------------------ menu
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      ${window.GNBox()}
      <div class="gn-sign">
      <p class="tagline">Merry → Christmas → Break → Out…<br>Keep the chain going.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      </div>
      <button class="btn howto" data-act="howto">▶ How to play (quick demo)</button>
      <details class="how"><summary>Full rules</summary>
        <ol>
          <li>Everyone starts from the same word.</li>
          <li>Each new word has to come <b>after</b> the last one and make a real phrase or compound: <b>Merry → Christmas</b> (merry Christmas) <b>→ Break</b> (Christmas break) <b>→ Out</b> (breakout).</li>
          <li>No repeating a word already in the chain.</li>
          <li><b>Free-for-all · Lives:</b> turns go around the room, 15 seconds each, 3 lives. Every link pops up for 5 seconds so anyone can <b>challenge</b> it, then everyone votes. A good link is +1. A fake link or running out of time costs a life. Last one standing gets +3, and the link with the most ⭐ gets +2.</li>
          <li><b>1v1 · Clock:</b> two players take turns, each with a chess clock (20, 30 or 40 seconds for the whole game). Your clock only runs on your turn and pauses while a word is checked. A busted word costs 5 seconds and you go again. Run out and you lose. Everyone else watches and votes.</li>
          <li><b>1v1 · Bridge:</b> two players race from a start word to a finish word (Merry → … → Shoe), each on their own phone. You need at least one word in between. Undo if you hit a dead end, and if you're both stuck, both tap Skip for a new pair. First to the finish wins, but the other player checks the chain. A busted link gets cut (with everything after it) and the race goes on.</li>
          <li><b>Free-for-all · Hot Potato:</b> 3+ players. Whoever has the potato links a word, then taps a name to throw it to anyone but the person who threw it to them. It blows up at a random time (60 to 90 seconds) and the music speeds up the closer it gets. Whoever's holding it loses 1 of 3 lives, and the last one standing wins. Tap <b>Fake!</b> on the newest word to call it out: everything pauses, and 2 more people have to back you up (everyone else, in a 3-player game). If they do, the word is cut and the potato goes back to the faker.</li>
          <li><b>Free-for-all · Bridge:</b> the same race, but everyone plays. Skip needs more than half of the racers. First to the finish wins the round, and most round wins takes the game.</li>
          <li><b>Teams · Bridge:</b> each team passes its chain around (Pass if you're stuck, Undo on your turn) and races from the start word to the finish word. The first team there gets checked by the others: a busted link is cut and the race goes on. More than half of everyone can Skip a pair.</li>
          <li><b>Teams · Race:</b> each team gets 60 seconds to pass its own chain around its players (Pass if you're stuck). At the reveal, other teams challenge links and everyone votes. Only the busted link is lost. Most good links wins the round.</li>
          <li><b>Co-op · Bridge:</b> 1 or more players, all on the same team, with one clock (3, 5 or 10 minutes). Take turns adding a word to get from the start word to the finish word, then a new pair pops up. Pass if you're stuck, Undo on your turn, and Skip needs more than half of you. When time runs out, everyone checks for fake links. Then try to beat your best.</li>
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
    try { openLobby = await rpc('link_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('link_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('link_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }

  // ------------------------------------------------------------------ pieces
  const TITLES = { accuse: 'Fake?', lobby: 'Lobby', play: 'Play', check: 'New link', vote: 'Vote', review: 'Reveal', result: 'Round over', done: 'Final' };
  const topbar = () => `<header class="topbar">
    <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
    <div class="title">${TITLES[S.room.phase]}${['lobby', 'done'].includes(S.room.phase) ? '' : isCoop() ? ' · Co-op' : (S.room.mode === 'potato' ? ` · Round ${S.room.round}` : bestOf() ? ` · Game ${S.room.round} · first to ${needWins()}` : ` · Round ${S.room.round} of ${S.room.rounds}`)}</div>
    <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
  </header>`;
  const timer = (total) => `<div class="timer"><i></i><b data-timer="${total}"></b></div>`;
  const teamChip = (t) => `<span class="tchip" style="--t:${TEAMS[t].c}">${TEAMS[t].name}</span>`;
  const hearts = (p) => `<span class="hearts">${'♥'.repeat(Math.max(0, p.lives))}<s>${'♥'.repeat(Math.max(0, 3 - p.lives))}</s></span>`;

  function roster(list, opts = {}) {
    return `<ul class="roster">${list.map((p) => `<li class="row ${opts.cls ? opts.cls(p) : ''}" ${opts.attr ? opts.attr(p) : ''}>${face(p)}<span class="who">${esc(p.nickname)}${p.id === S.me ? ' <em>(you)</em>' : ''}</span>${opts.mark ? opts.mark(p) : ''}${p.connected ? '' : '<span class="tag">away</span>'}</li>`).join('')}</ul>`;
  }

  // The chain for one team (0 in solo), with the word each link followed.
  function chainOf(t) {
    const out = []; let prev = S.room.start;
    for (const l of S.links.filter((x) => x.team === t)) { out.push({ ...l, prev }); if (l.status !== 'bad') prev = l.txt; }
    return out;
  }
  function chainHtml(t, opts = {}) {
    const ch = chainOf(t);
    const pills = [`<span class="pill start">${esc(S.room.start)}</span>`].concat(ch.map((l) => {
      const star = opts.star && l.status !== 'bad' && l.player_id !== S.me && l.id !== S.room.pending_id;
      return `<span class="arrow">→</span><span class="pill ${l.status === 'bad' ? 'bad' : ''} ${l.id === S.room.pending_id ? 'pending' : ''}">${esc(l.txt)}${star ? `<button class="star ${l.my_star ? 'on' : ''}" data-star="${l.id}" aria-label="Star ${esc(l.txt)}">★${l.stars || ''}</button>` : (l.stars ? `<small class="stars">★${l.stars}</small>` : '')}</span>`;
    }));
    return `<div class="chain">${pills.join('')}</div>`;
  }
  const tail = (t) => { const ch = chainOf(t).filter((l) => l.status !== 'bad'); return ch.length ? ch[ch.length - 1].txt : S.room.start; };

  // ------------------------------------------------------------------ screens
  function lobbyHtml() {
    const r = S.room; const host = isHost(); const team = isTeam(r.mode);
    const n = S.players.filter((p) => p.connected).length;
    const empty = team && [...Array(r.teams).keys()].some((t) => !S.players.some((p) => p.team === t));
    const duel = r.mode === 'duel' || r.mode === 'bridge';
    const coop = isCoop(r.mode);
    const need = n < 2 && !coop ? 'Need 1 more player' : r.mode === 'potato' && n < 3 ? `Need ${3 - n} more player${3 - n === 1 ? '' : 's'}` : empty ? 'Every team needs a player' : '';
    return `${window.GNBox()}<p class="eyebrow">Lobby open</p>
      <h1>${host ? 'Get everyone in' : "You're in"}</h1>
      <p class="dim">Everyone else opens this page, types a name and taps <b>Join lobby</b>.</p>
      <div class="links-row"><button class="link" data-act="share">Share the link</button><span>·</span><button class="link" data-act="howto">How to play</button></div>
      ${settingsHtml(host)}
      ${team ? teamsHtml(host) : duel ? ringHtml(host) : `<h3>Players <span>${S.players.length}</span></h3>${roster(S.players, { mark: (p) => (p.id === r.host_id ? '<span class="tag host">Host</span>' : '') })}`}
      ${host ? `<button class="btn primary" data-act="start" ${need ? 'disabled' : ''}>${need || (coop && n < 2 ? 'Play by yourself' : 'Start the game')}</button>`
        : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start…</p>`}`;
  }
  const GROUPS = [
    { k: '1v1', label: '1v1', matches: [['duel', 'Clock'], ['bridge', 'Bridge']] },
    { k: 'ffa', label: 'Free-for-all', matches: [['solo', 'Lives'], ['bridge_ffa', 'Bridge'], ['potato', 'Hot Potato']] },
    { k: 'team', label: 'Teams', matches: [['team', 'Race'], ['bridge_team', 'Bridge']] },
    { k: 'coop', label: 'Co-op', matches: [['coop', 'Bridge']] },
  ];
  const GROUP_OF = { duel: '1v1', bridge: '1v1', solo: 'ffa', bridge_ffa: 'ffa', potato: 'ffa', team: 'team', bridge_team: 'team', coop: 'coop' };
  const MATCH_BLURB = {
    coop: 'You\'re all on the same team. Take turns adding a word to get from the start word to the finish word. Get there and a new pair pops up. Do as many as you can before time runs out.',
    duel: 'Take turns on one chain. Each of you has a chess clock, and whoever runs out first loses.',
    bridge: 'Race side by side on your own phones from a start word to a finish word.',
    potato: 'Link a word, then throw the potato to anyone but whoever threw it to you. It blows up at a random time, and the music speeds up as it gets close. Boom costs a life, and the last one standing wins.',
    bridge_ffa: 'Everyone races on their own phone from a start word to a finish word. First to finish wins the round, and most round wins takes the game.',
    solo: 'Turns go around the room, 15 seconds each. Good links score points, and a fake link or a timeout costs 1 of your 3 lives. Last one standing gets +3. Most points after all the rounds wins.',
    team: 'Each team passes its own chain around for 60 seconds. Most good links wins the round.',
    bridge_team: 'Each team passes its chain around and races from a start word to a finish word. First team there wins the round.',
  };
  const NO_TIMER_BLURB = {
    duel: 'Take turns on one chain, no clock. Give up or get caught with a fake word and you lose.',
    solo: 'Turns go around the room, no timer. Good links score points. A fake link or giving up costs 1 of your 3 lives. Last one standing gets +3. Most points after all the rounds wins.',
    bridge: 'Race side by side from a start word to a finish word, no timer. If you\'re both stuck, skip to new words.',
    bridge_ffa: 'Everyone races from a start word to a finish word, no timer. First to finish wins the round. If most of you are stuck, skip to new words.',
    bridge_team: 'Each team passes its chain around and races to a finish word, no timer. If most of you are stuck, skip to new words.',
  };
  function settingsHtml(host) {
    const r = S.room; const dis = host ? '' : 'disabled';
    if (!host) {
      const mode = { solo: 'Free-for-all · Lives', bridge_ffa: 'Free-for-all · Bridge', potato: 'Free-for-all · Hot Potato', duel: '1v1 · Clock', bridge: '1v1 · Bridge', team: 'Teams · Race', bridge_team: 'Teams · Bridge', coop: 'Co-op · Bridge' }[r.mode];
      const extra = (r.mode === 'duel' && !r.untimed ? ` · ${r.clock}s clocks` : isTeam(r.mode) ? ` · ${r.teams} teams` : '') + (noTimer() ? ' · no timer' : '');
      const n = isCoop(r.mode) ? `${r.coop_secs / 60} minutes` : r.mode === 'potato' ? '3 lives' : ['duel', 'bridge'].includes(r.mode) ? `best of ${r.rounds}` : `${r.rounds} round${r.rounds === 1 ? '' : 's'}`;
      return `<div class="settings-ro"><span><b>${mode}</b>${extra} · ${n}</span><small>The host picks the settings</small></div>`;
    }
    // who's playing first, then the match type for that group (each button just picks one of the game's modes)
    const group = GROUP_OF[r.mode];
    return `<div class="seg four"><span>Players</span>${GROUPS.filter((g) => g.k !== 'coop' || r.coop_secs).map((g) => `<button class="${group === g.k ? 'on' : ''}" data-mode="${group === g.k ? r.mode : g.matches[0][0]}" ${dis}>${g.label}</button>`).join('')}</div>
      <div class="seg"><span>Match</span>${GROUPS.find((g) => g.k === group).matches.map(([m, l]) => `<button class="${r.mode === m ? 'on' : ''}" data-mode="${m}" ${dis}>${l}</button>`).join('')}</div>
      <p class="match-blurb">${(noTimer() && NO_TIMER_BLURB[r.mode]) || MATCH_BLURB[r.mode]}</p>
      ${canUntime(r.mode) && r.untimed !== undefined ? `<div class="seg"><span>Timer</span><button class="${r.untimed ? '' : 'on'}" data-timerset="1" ${dis}>On</button><button class="${r.untimed ? 'on' : ''}" data-timerset="0" ${dis}>No timer</button></div>` : ''}
      ${isTeam(r.mode) ? `<div class="seg"><span>Teams</span>${[2, 3, 4].map((k) => `<button class="${r.teams === k ? 'on' : ''}" data-teams="${k}" ${dis}>${k}</button>`).join('')}</div>` : ''}
      ${r.mode === 'duel' && !r.untimed ? `<div class="seg"><span>Clock</span>${[20, 30, 40].map((k) => `<button class="${r.clock === k ? 'on' : ''}" data-clockset="${k}" ${dis}>${k}s</button>`).join('')}</div>` : ''}
      ${isCoop(r.mode) ? `<div class="seg"><span>Time</span>${[3, 5, 10].map((k) => `<button class="${r.coop_secs === k * 60 ? 'on' : ''}" data-minutes="${k * 60}" ${dis}>${k} min</button>`).join('')}</div>${r.best != null ? `<p class="dim center">Your best with ${r.coop_secs / 60} minutes: <b>${r.best}</b></p>` : ''}` : ''}
      ${r.mode === 'potato' || isCoop(r.mode) ? '' : ['duel', 'bridge'].includes(r.mode) ? `<div class="seg"><span>Best of</span>${[1, 3, 5, 7].map((k) => `<button class="${r.rounds === k ? 'on' : ''}" data-rounds="${k}">${k}</button>`).join('')}</div>` : `<div class="seg"><span>Rounds</span><button data-rounds="${r.rounds - 1}" ${host && r.rounds > 1 ? '' : 'disabled'} aria-label="Fewer rounds">−</button><b class="num">${r.rounds}</b><button data-rounds="${r.rounds + 1}" ${host && r.rounds < 9 ? '' : 'disabled'} aria-label="More rounds">+</button></div>`}`;
  }
  function ringHtml(host) {
    const r = S.room; const picked = S.players.filter((p) => p.duelist).length;
    return `<h3>Players <span>${S.players.length}</span></h3>
      <p class="dim">${host ? 'Tap 2 players to put them in the ring. ' : ''}${picked < 2 ? 'If nobody is picked, the first two to join play. ' : ''}Everyone else watches and votes on challenges.</p>
      ${roster(S.players, { cls: (p) => `${host ? 'tap' : ''} ${p.duelist ? 'turn' : ''}`, attr: (p) => (host ? `data-ring="${p.id}" role="button"` : ''),
        mark: (p) => `${p.duelist ? '<span class="tag ok">In the ring</span>' : ''}${p.id === r.host_id ? '<span class="tag host">Host</span>' : ''}` })}`;
  }
  function teamsHtml(host) {
    const r = S.room;
    return `${host ? '<p class="dim">Tap a player to move them to the next team.</p>' : ''}
      ${[...Array(r.teams).keys()].map((t) => {
        const ps = S.players.filter((p) => p.team === t);
        return `<h3 class="th" style="--t:${TEAMS[t].c}">${TEAMS[t].name} team <span>${ps.length}</span></h3>
          ${ps.length ? roster(ps, { cls: () => (host ? 'tap' : ''), attr: (p) => (host ? `data-move="${p.id}" role="button"` : ''), mark: (p) => (p.id === r.host_id ? '<span class="tag host">Host</span>' : '') }) : '<p class="dim">Nobody yet</p>'}`;
      }).join('')}
      ${host ? '<button class="link" data-act="shuffle">Shuffle teams</button>' : ''}`;
  }

  // ----- the billboard: the newest link fills the screen as a phrase (last word in block letters, new word in neon).
  // Older links sit above it in small print. Starring works the same as before.
  const stackSeen = {};
  function stackHtml(t, opts = {}) {
    const ch = chainOf(t).filter((l) => l.status !== 'bad' && l.id !== S.room.pending_id);
    const words = [{ txt: S.room.start, start: true }, ...ch];
    const key = `${S.room.round}:${t}`;
    const lift = stackSeen[key] !== undefined && words.length > stackSeen[key];
    stackSeen[key] = words.length;
    const last = words[words.length - 1]; const prev = words.length > 1 ? words[words.length - 2] : null;
    const starBtn = (w) => (opts.star && !w.start && w.player_id !== S.me
      ? `<button class="star ${w.my_star ? 'on' : ''}" data-star="${w.id}" aria-label="Star ${esc(w.txt)}">★${w.stars || ''}</button>`
      : (w.stars ? `<small class="stars">★${w.stars}</small>` : ''));
    const olderIx = []; for (let i = words.length - 2; i >= 1 && olderIx.length < 3; i--) olderIx.unshift(i);
    const hidden = Math.max(0, words.length - 2 - olderIx.length);
    const older = olderIx.map((i) => `<span class="bb-chip">${esc(words[i - 1].txt)} <b>${esc(words[i].txt)}</b>${starBtn(words[i])}</span>`).join('');
    const fit = (w, k) => `style="--len:${Math.max(4, [...w].length)}"`;
    const by = !last.start && !isBridge() ? esc(player(last.player_id).nickname) : '';
    return `<div class="bb ${lift ? 'lift' : ''}">
        ${older || hidden ? `<div class="bb-old">${hidden ? `<span class="more">+${hidden}</span>` : ''}${older}</div>` : ''}
        ${prev ? `<div class="bb-a" ${fit(prev.txt)}>${esc(prev.txt)}</div>` : '<div class="bb-tag">Start word</div>'}
        <div class="bb-b" ${fit(last.txt)}>${esc(last.txt)}</div>
        ${by || last.stars || (opts.star && !last.start) ? `<div class="bb-by">${by}${starBtn(last)}</div>` : ''}
        ${opts.goal ? `<div class="bb-goal">↓ get to <b>${esc(opts.goal)}</b></div>` : ''}
      </div>`;
  }
  // The typing box: the word you're linking from sits inside it, in neon.
  const wordForm = (t) => `<form id="word-form" class="wf" autocomplete="off">
      <label class="wfield"><span class="pre">${esc(tail(t))}</span><input id="word-in" maxlength="20" placeholder="next word…" aria-label="Next word after ${esc(tail(t))}" autocapitalize="off" autocorrect="off" spellcheck="false" enterkeyhint="send"></label>
      <button class="wgo" type="submit" aria-label="Link it">Link</button></form>`;
  // With no timer, being stuck needs a way out. Two taps, so it can't happen by accident.
  const giveUp = (cost) => (noTimer() ? `<button class="link giveup" data-act="giveup" data-cost="${cost}">Stuck? Give up</button>` : '');
  // Whose turn, a line under it, and a big countdown number.
  const hud = (total, label, sub, cls = '') => `<div class="hud ${cls}"><div class="hud-l"><b>${label}</b>${sub ? `<small>${sub}</small>` : ''}</div>${total && !noTimer() ? `<div class="hud-n"><b data-timer="${total}"></b></div>` : ''}</div>`;
  // Small faces with hearts, in turn order (FFA Lives).
  function chipsHtml(list) {
    return `<div class="pchips kb-hide">${list.map((p) => `<span class="pchip ${p.id === S.room.turn_pid ? 'turn' : ''} ${p.lives <= 0 ? 'out' : ''}">${face(p)}<b>${p.id === S.me ? 'You' : esc(p.nickname)}</b>${hearts(p)}<i>${p.score}</i></span>`).join('')}</div>`;
  }

  // ----- 3-2-1 before every round
  function countHtml() {
    const r = S.room; const first = player(r.turn_pid);
    const who = isBridge(r.mode) ? (me().lane != null ? 'Race to the finish word!' : 'Two players race to the finish') : isTeam(r.mode) ? (me().in_game ? `You're on ${teamChip(me().team)}` : 'Teams get ready')
      : r.turn_pid === S.me ? 'You go first!' : `${esc(first.nickname)} goes first`;
    return `<div class="countdown">
        <p class="eyebrow">${isCoop(r.mode) ? `Co-op · ${r.coop_secs / 60} minutes` : ['duel', 'bridge'].includes(r.mode) ? `Game ${r.round}` : `Round ${r.round}`} · get ready</p>
        <b data-count class="pop">${Math.max(1, Math.ceil(countLeft() / 1000))}</b>
        <p class="who">${who}</p>
        <p class="dim">The word shows up on GO.</p>
      </div>`;
  }

  // ----- head to head
  function clocksHtml() {
    const r = S.room; const running = r.phase === 'play';
    return `<div class="clocks">${duelists().map((p) => {
      const on = running && p.id === r.turn_pid;
      return `<div class="clock ${on ? 'run' : ''} ${p.bank_ms < 5000 && !noTimer() ? 'low' : ''}">${face(p)}<b>${esc(p.nickname)}${p.id === S.me ? ' <em>(you)</em>' : ''}</b>${noTimer() ? (on ? `<small>${p.id === S.me ? 'your turn' : 'their turn'}</small>` : '') : `<span ${on ? 'data-clock' : ''}>${fmtClock(p.bank_ms)}</span>`}${on ? '' : `<small>${running ? 'waiting' : 'paused'}</small>`}</div>`;
    }).join('')}</div>`;
  }
  function duelPlayHtml() {
    const r = S.room; const t = player(r.turn_pid); const mine = myTurn();
    return `${clocksHtml()}
      <p class="eyebrow">${noTimer() ? (mine ? 'Your turn' : `${esc(t.nickname)}'s turn`) : mine ? 'Your clock is running!' : `${esc(t.nickname)}'s clock is running`}</p>
      ${stackHtml(0)}
      ${mine ? `${wordForm(0)}${giveUp('lose the game')}` : ''}
      ${me().duelist ? '' : '<p class="dim center">You\'re watching. Be ready to challenge!</p>'}`;
  }

  // ----- solo
  function soloPlayHtml() {
    const r = S.room; const t = player(r.turn_pid); const mine = myTurn();
    const list = inGame();
    const al = alive(); const nx = al.length > 1 ? al[(al.findIndex((p) => p.id === r.turn_pid) + 1) % al.length] : null;
    const sub = nx ? (nx.id === S.me ? 'You\'re next!' : `${esc(nx.nickname)} next`) : '';
    return `${hud(15000, mine ? 'Your turn' : `${esc(t.nickname)}'s turn`, `${me().in_game ? hearts(me()) + ' · ' : ''}${sub}`, mine ? 'mine' : '')}
      ${stackHtml(0, { star: true })}
      ${mine && me().lives > 0 ? `${wordForm(0)}${giveUp('lose a life')}` : ''}
      ${chipsHtml(list)}`;
  }
  function soloCheckHtml() {
    const l = S.links.find((x) => x.id === S.room.pending_id); if (!l) return soloPlayHtml();
    const prev = chainOf(0).find((x) => x.id === l.id).prev; const mine = l.player_id === S.me;
    return `${timer(5000)}
      <p class="eyebrow">${esc(player(l.player_id).nickname)} says</p>
      <div class="phrase"><span>${esc(prev)}</span> <b>${esc(l.txt)}</b></div>
      ${S.room.mode === 'duel' ? clocksHtml() : ''}
      ${mine || !me().in_game ? '<p class="dim center">Anyone can challenge it for a few seconds…</p>'
        : `<button class="btn danger big" data-challenge="${l.id}">Challenge!</button><p class="dim center">Not a real thing? Call it out. Otherwise it counts.</p>`}
      <h3>The chain so far</h3>${stackHtml(0)}`;
  }
  function soloVoteHtml() {
    const l = S.links.find((x) => x.id === S.room.pending_id); if (!l) return soloPlayHtml();
    const prev = chainOf(0).find((x) => x.id === l.id).prev; const mine = l.player_id === S.me;
    const voters = inGame().filter((p) => p.id !== l.player_id && !p.skipped && !p.gone).length;
    return `${timer(12000)}
      <p class="eyebrow">${esc(player(l.challenger).nickname)} challenged</p>
      <div class="phrase"><span>${esc(prev)}</span> <b>${esc(l.txt)}</b></div>
      ${S.room.mode === 'duel' ? clocksHtml() : ''}
      <p class="center">Is that a real thing?${S.room.mode === 'duel' ? (noTimer() ? ' A fake loses the game.' : ' A fake costs 5 seconds.') : ''}</p>
      ${mine ? '<p class="dim center">The room is voting on your link…</p>' : voteBtns(l)}
      <p class="dim center">${l.real + l.fake} of ${voters} voted · ties go to the link</p>`;
  }
  const voteBtns = (l) => `<div class="votes"><button class="btn ${l.my_vote === true ? 'primary' : ''}" data-vote="${l.id}" data-real="1">✓ Real<small>${l.real}</small></button><button class="btn ${l.my_vote === false ? 'danger' : ''}" data-vote="${l.id}" data-real="0">✗ Fake<small>${l.fake}</small></button></div>`;

  // ----- team
  function teamPlayHtml() {
    const r = S.room; const t = me().team; const tm = team(t); const mine = myTurn();
    if (!me().in_game) return `${timer(60000)}<h1>Teams are racing</h1><p class="dim">You joined mid-game, so you're watching this one.</p>${scoreboard(true)}`;
    return `${hud(60000, mine ? 'Your turn!' : `${esc(player(tm.turn_pid).nickname)}'s turn`, `${teamChip(t)} · ${tm.count} link${tm.count === 1 ? '' : 's'}`, mine ? 'mine' : '')}
      ${stackHtml(t)}
      ${mine ? `${wordForm(t)}
          <button class="link kb-hide" data-act="pass">Stuck? Pass to a teammate</button>` : ''}
      <div class="kb-hide">${scoreboard(true)}</div>`;
  }
  function scoreboard(live) {
    return `<ul class="tboard">${S.teams.map((tm) => `<li style="--t:${TEAMS[tm.t].c}" class="${tm.t === me().team && me().in_game ? 'mine' : ''}"><b>${TEAMS[tm.t].name}</b><span>${live ? `${tm.count} link${tm.count === 1 ? '' : 's'}` : `${tm.wins} win${tm.wins === 1 ? '' : 's'}`}</span></li>`).join('')}</ul>`;
  }
  // ----- bridge
  const lanePlayer = (n) => duelists().find((p) => p.lane === n) || { nickname: '?', slot: 0 };
  function bridgeEnds() { return `<div class="ends"><span class="pill start">${esc(S.room.start)}</span><i>→ … →</i><span class="pill finish">${esc(S.room.finish)}</span></div>`; }
  function bridgeChain(n) {
    const ch = chainOf(n);
    return `<div class="chain"><span class="pill start">${esc(S.room.start)}</span>${ch.map((l) => `<span class="arrow">→</span><span class="pill ${l.status === 'bad' ? 'bad' : ''} ${l.txt.toLowerCase() === (S.room.finish || '').toLowerCase() ? 'finish' : ''}">${esc(l.txt)}</span>`).join('')}${S.room.phase === 'play' ? `<span class="arrow">→ …</span><span class="pill finish ghost">${esc(S.room.finish)}</span>` : ''}</div>`;
  }
  function bridgePlayHtml() {
    const mine = me().lane;
    const others = racers().filter((p) => p.id !== S.me);
    if (mine == null) {
      return `${noTimer() ? '' : timer(90000)}${bridgeEnds()}<h1>The race is on</h1>
        ${roster(racers(), { mark: (p) => `<span class="count">${p.chain_len}</span>` })}
        <p class="dim center">Chains stay hidden until someone finishes. Then you can challenge.</p>`;
    }
    const skipMine = me().ready; const wantSkip = others.filter((p) => p.ready).length;
    return `${hud(90000, 'Race to the finish!', `${chainOf(mine).filter((l) => l.status !== 'bad').length} links so far`, 'mine')}
      ${stackHtml(mine, { goal: S.room.finish })}
      ${wordForm(mine)}
      <div class="row2 kb-hide"><button class="btn" data-act="undo" ${chainOf(mine).length ? '' : 'disabled'}>↩ Undo</button><button class="btn ${skipMine ? 'danger' : ''}" data-act="skip">${skipMine ? 'Skip asked…' : wantSkip ? `Skip? (${others.length === 1 ? 'they want to' : `${wantSkip} want${wantSkip === 1 ? 's' : ''} to`})` : 'Skip pair'}</button></div>
      ${others.length ? `<p class="dim center kb-hide">${others.map((p) => `${esc(p.nickname)} <b>${p.chain_len}</b>`).join(' · ')} link${others.length === 1 && others[0].chain_len === 1 ? '' : 's'} so far</p>` : ''}`;
  }
  function bridgeReviewHtml() {
    const r = S.room; const f = player(r.finisher); const fl = f.lane; const ig = me().in_game;
    const waiting = inGame().filter((p) => !p.ready && !p.skipped && !p.gone).length;
    const others = racers().filter((p) => p.id !== r.finisher);
    return `<div class="verdict caught"><p class="eyebrow">Finished!</p><h1>${r.finisher === S.me ? 'You bridged it!' : `${esc(f.nickname)} bridged it!`}</h1>
        <p>${chainOf(fl).length} links${noTimer() ? '' : ` · ${Math.round((r.remain_ms || 0) / 1000)}s left on the clock`}</p></div>
      <p class="dim">${r.finisher === S.me ? 'The others check your chain.' : 'Tap <b>Challenge</b> on any link that isn\'t a real thing. If it gets voted down, it\'s cut (with everything after it) and the race goes on.'}</p>
      <ul class="pairs">${chainOf(fl).map((l) => `<li class="${l.challenged ? 'hot' : ''}">
          <div class="pr"><span>${esc(l.prev)}</span> <b>${esc(l.txt)}</b></div>
          ${l.challenged ? (ig && l.player_id !== S.me ? voteBtns(l) : `<p class="dim">✓ ${l.real} · ✗ ${l.fake}</p>`) : (ig && l.player_id !== S.me ? `<button class="chal" data-challenge="${l.id}">Challenge</button>` : '')}
        </li>`).join('')}</ul>
      ${others.map((o) => `<h3>${esc(o.nickname)}'s chain</h3>${bridgeChain(o.lane)}`).join('')}
      ${ig ? `<button class="btn primary" data-act="ready" ${me().ready ? 'disabled' : ''}>${me().ready ? `Waiting for ${waiting} more…` : 'Done checking'}</button>` : ''}
      ${isHost() ? '<button class="link" data-act="score">Score it now</button>' : ''}`;
  }
  function bridgeResultHtml() {
    const r = S.room; const last = matchOver(); const f = r.finisher && player(r.finisher);
    return `<div class="verdict ${f ? 'caught' : 'escaped'}"><p class="eyebrow">${bestOf() ? 'Game' : 'Round'} ${r.round}</p>
        <h1>${f ? `${esc(f.nickname)} wins!` : 'Time\'s up!'}</h1>
        <p>${f ? `Bridged <b>${esc(r.start)}</b> to <b>${esc(r.finish)}</b>` : `Nobody reached <b>${esc(r.finish)}</b>`}</p></div>
      ${racers().map((p) => `<h3>${esc(p.nickname)}</h3>${bridgeChain(p.lane)}`).join('')}
      <h3>Wins</h3>${roster([...racers()].sort((a, b) => b.score - a.score), { mark: (p) => `<span class="count">${p.score}</span>` })}
      ${me().in_game ? `<button class="btn primary" data-act="next">${last ? 'See the final score' : bestOf() ? 'Next game' : 'Next round'}</button>` : ''}`;
  }

  // ----- co-op bridge: one team, one clock, as many bridges as you can
  const coopLinks = (i) => { let prev = S.room.pairs[i].s; return S.links.filter((l) => l.team === i).map((l) => { const o = { ...l, prev }; prev = l.txt; return o; }); };
  function coopPlayHtml() {
    const r = S.room; const k = r.pairs.length - 1; const mine = myTurn(); const list = inGame(); const alone = list.filter((p) => !p.skipped && !p.gone).length < 2;
    const wantSkip = list.filter((p) => p.ready && p.id !== S.me).length; const n = crossed();
    return `${hud(r.coop_secs * 1000, mine ? 'Your turn!' : `${esc(player(r.turn_pid).nickname)}'s turn`, `<b class="cc">${n}</b> done${r.best != null ? ` · best is ${r.best}` : ''}`, mine ? 'mine' : '')}
      ${stackHtml(k, { goal: r.finish })}
      ${mine ? wordForm(k) : ''}
      ${me().in_game ? `<div class="row2 kb-hide">${mine ? `<button class="btn" data-act="undo" ${coopLinks(k).length ? '' : 'disabled'}>↩ Undo</button>` : '<span></span>'}<button class="btn ${me().ready ? 'danger' : ''}" data-act="skip">${me().ready ? 'Skip asked…' : wantSkip ? `Skip? (${wantSkip} want${wantSkip === 1 ? 's' : ''} to)` : 'Skip pair'}</button></div>
      ${mine && !alone ? '<button class="link kb-hide" data-act="pass">Stuck? Pass to the next person</button>' : ''}` : '<p class="dim center">You joined late, so you\'re watching this one. You\'re in the next one.</p>'}
      <div class="pchips kb-hide">${list.map((p) => `<span class="pchip ${p.id === r.turn_pid ? 'turn' : ''}">${face(p)}<b>${p.id === S.me ? 'You' : esc(p.nickname)}</b></span>`).join('')}</div>`;
  }
  function coopReviewHtml() {
    const r = S.room; const ig = me().in_game; const waiting = inGame().filter((p) => !p.ready && !p.skipped && !p.gone).length;
    return `<p class="eyebrow">Time's up</p><h1>${plural(crossed(), 'bridge')}. Any fakes?</h1>
      <p class="dim">Tap <b>Challenge</b> on any link that isn't a real thing, then everyone else votes. If it's voted down, that bridge doesn't count. Ties go to the link.</p>
      ${r.pairs.map((p, i) => (p.st !== 'done' ? '' : `<h3>${esc(p.s)} → ${esc(p.f)}</h3><ul class="pairs">${coopLinks(i).map((l) => `<li class="${l.challenged ? 'hot' : ''}">
          <div class="pr"><span>${esc(l.prev)}</span> <b>${esc(l.txt)}</b><small>${esc(player(l.player_id).nickname)}</small></div>
          ${l.challenged ? (ig && l.player_id !== S.me ? voteBtns(l) : `<p class="dim">✓ ${l.real} · ✗ ${l.fake}</p>`) : (ig && l.player_id !== S.me ? `<button class="chal" data-challenge="${l.id}">Challenge</button>` : '')}
        </li>`).join('')}</ul>`)).join('')}
      ${ig ? `<button class="btn primary" data-act="ready" ${me().ready ? 'disabled' : ''}>${me().ready ? `Waiting for ${waiting} more…` : 'Done checking'}</button>` : ''}
      ${isHost() ? '<button class="link" data-act="score">Score it now</button>' : ''}`;
  }
  function coopResultHtml() {
    const r = S.room; const { n, old } = r.res || { n: 0 }; const top = n > 0 && (old == null || n > old);
    const word = { done: '', bad: 'Fake link, doesn\'t count', skip: 'Skipped', open: 'Ran out of time' };
    return `<div class="verdict ${n ? 'caught' : 'escaped'}"><p class="eyebrow">${r.coop_secs / 60} minutes</p>
        <h1>${n ? `You did ${n}!` : 'None this time'}</h1>
        <p>${top ? (old == null ? 'That\'s the score to beat.' : `New best! It was ${old}.`) : old ? (n === old ? `Tied your best of ${old}.` : `Your best is ${old}.`) : 'Get one and it\'s a new best.'}</p></div>
      ${isHost() ? '<button class="btn primary" data-act="start">Play again</button><button class="link" data-act="lobby">Back to the lobby</button>' : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start another one…</p>`}
      ${inGame().length > 1 ? `<h3>Good links</h3>${roster([...inGame()].sort((a, b) => b.score - a.score), { mark: (p) => `<span class="count">${p.score}</span>` })}` : ''}
      <h3>Your bridges</h3>${r.pairs.map((p, i) => `<div class="cbr ${p.st}"><div class="chain"><span class="pill start">${esc(p.s)}</span>${coopLinks(i).map((l) => `<span class="arrow">→</span><span class="pill ${l.status === 'bad' ? 'bad' : ''} ${p.st === 'done' && l.txt.toLowerCase() === p.f.toLowerCase() ? 'finish' : ''}">${esc(l.txt)}</span>`).join('')}${['skip', 'open'].includes(p.st) ? `<span class="arrow">→ …</span><span class="pill finish ghost">${esc(p.f)}</span>` : ''}</div>${word[p.st] ? `<small>${word[p.st]}</small>` : ''}</div>`).join('')}`;
  }

  // ----- hot potato
  function potatoRoster() {
    return roster(inGame(), { cls: (p) => `${p.id === S.room.turn_pid && S.room.phase !== 'result' ? 'turn' : ''} ${p.lives <= 0 ? 'out' : ''}`,
      mark: (p) => `${p.id === S.room.turn_pid && S.room.phase !== 'result' ? '<span class="tag hot">🥔</span>' : ''}${hearts(p)}` });
  }
  function potatoPlayHtml() {
    const r = S.room; const mine = r.turn_pid === S.me; const holder = player(r.turn_pid);
    const newest = [...chainOf(0)].reverse().find((l) => l.status !== 'bad');
    let action = '';
    if (mine && !r.held_link) {
      action = `${wordForm(0)}`;
    } else if (mine) {
      const targets = alive().filter((p) => p.id !== S.me);
      const others = targets.filter((p) => p.id !== r.passer);
      action = `<p class="eyebrow center">Throw it!</p><div class="throw">${(others.length ? others : targets).map((p) => `<button class="tbtn" data-throw="${p.id}">${face(p)}<b>${esc(p.nickname)}</b></button>`).join('')}</div>`;
    } else if (newest && newest.player_id !== S.me && me().in_game) {
      action = `<button class="btn fake" data-fake="${newest.id}">🚩 Fake! <small>${esc(newest.prev)} ${esc(newest.txt)}</small></button>`;
    }
    return `<div class="potato ${mine ? 'mine' : ''}" data-heat="0"><span class="spud">🥔</span>
        <b>${mine ? (r.held_link ? 'Throw it!' : 'You have the potato!') : `${esc(holder.nickname)} has it`}</b>
        ${r.passer ? `<small>from ${esc(player(r.passer).nickname)}</small>` : ''}</div>
      ${stackHtml(0)}
      ${action}
      <div class="kb-hide">${potatoRoster()}</div>`;
  }
  function potatoAccuseHtml() {
    const r = S.room; const l = S.links.find((x) => x.id === r.pending_id); if (!l) return potatoPlayHtml();
    const prev = chainOf(0).find((x) => x.id === l.id).prev;
    const eligible = inGame().filter((p) => p.connected && p.id !== l.player_id).length;
    const need = Math.max(1, Math.min(3, eligible));
    const canBack = me().in_game && l.player_id !== S.me && l.my_vote !== false;
    return `${timer(10000)}
      <p class="eyebrow">⏸ ${esc(player(l.challenger).nickname)} called it out</p>
      <div class="phrase"><span>${esc(prev)}</span> <b>${esc(l.txt)}</b></div>
      <p class="center">Fake? <b>${l.fake} of ${need}</b> people say so.${l.fake < need ? ` Needs ${need - l.fake} more.` : ''}</p>
      ${canBack ? '<button class="btn danger big" data-act="back">Back it up</button>' : l.player_id === S.me ? '<p class="dim center">They\'re calling out your word…</p>' : '<p class="dim center">Waiting for others to back it…</p>'}
      <p class="dim center">The fuse is paused. If not enough people back it, play goes on.</p>`;
  }
  function potatoResultHtml() {
    const r = S.room; const b = player(r.boomed);
    const out = b.lives <= 0; const last = matchOver();
    return `<div class="verdict escaped boom"><p class="eyebrow">Round ${r.round}</p>
        <h1>💥 BOOM!</h1>
        <p>${r.boomed === S.me ? 'You were' : `${esc(b.nickname)} was`} holding it${out ? ' and is out!' : ` (${b.lives} ${b.lives === 1 ? 'life' : 'lives'} left)`}</p></div>
      <h3>The chain</h3>${chainHtml(0)}
      ${potatoRoster()}
      ${me().in_game ? `<button class="btn primary" data-act="next">${last ? 'See who won' : 'Next round'}</button>` : ''}`;
  }

  // ----- teams bridge: each team passes one chain around and races to the finish word
  function teamBridgePlayHtml() {
    const t = me().team; const tm = team(t); const mine = myTurn();
    if (!me().in_game) return `${noTimer() ? '' : timer(90000)}${bridgeEnds()}<h1>Teams are racing</h1><p class="dim">You joined mid-game, so you're watching this one.</p>${scoreboard(true)}`;
    const others = inGame().filter((p) => p.id !== S.me); const wantSkip = others.filter((p) => p.ready).length;
    return `${hud(90000, mine ? 'Your turn!' : `${esc(player(tm.turn_pid).nickname)}'s turn`, `${teamChip(t)} · race to the finish`, mine ? 'mine' : '')}
      ${stackHtml(t, { goal: S.room.finish })}
      ${mine ? `${wordForm(t)}` : ''}
      <div class="row2 kb-hide">${mine ? `<button class="btn" data-act="undo" ${chainOf(t).length ? '' : 'disabled'}>↩ Undo</button>` : '<span></span>'}<button class="btn ${me().ready ? 'danger' : ''}" data-act="skip">${me().ready ? 'Skip asked…' : wantSkip ? `Skip? (${wantSkip} want${wantSkip === 1 ? 's' : ''} to)` : 'Skip pair'}</button></div>
      ${mine ? '<button class="link kb-hide" data-act="pass">Stuck? Pass to a teammate</button>' : ''}
      <div class="kb-hide">${scoreboard(true)}</div>`;
  }
  function teamBridgeReviewHtml() {
    const r = S.room; const ft = player(r.finisher).team; const ig = me().in_game;
    const waiting = inGame().filter((p) => !p.ready && !p.skipped && !p.gone).length;
    const mineTeam = ig && me().team === ft;
    return `<div class="verdict caught"><p class="eyebrow">Finished!</p><h1>${TEAMS[ft].name} bridged it!</h1>
        <p>${chainOf(ft).length} links${noTimer() ? '' : ` · ${Math.round((r.remain_ms || 0) / 1000)}s left on the clock`}</p></div>
      <p class="dim">${mineTeam ? 'The other teams check your chain.' : 'Tap <b>Challenge</b> on any link that isn\'t a real thing. If it gets voted down, it\'s cut (with everything after it) and the race goes on.'}</p>
      <ul class="pairs">${chainOf(ft).map((l) => `<li class="${l.challenged ? 'hot' : ''}">
          <div class="pr"><span>${esc(l.prev)}</span> <b>${esc(l.txt)}</b><small>${esc(player(l.player_id).nickname)}</small></div>
          ${l.challenged ? (ig && l.player_id !== S.me ? voteBtns(l) : `<p class="dim">✓ ${l.real} · ✗ ${l.fake}</p>`) : (ig && !mineTeam ? `<button class="chal" data-challenge="${l.id}">Challenge</button>` : '')}
        </li>`).join('')}</ul>
      ${S.teams.filter((tm) => tm.t !== ft).map((tm) => `<h3 class="th" style="--t:${TEAMS[tm.t].c}">${TEAMS[tm.t].name}'s chain</h3>${bridgeChain(tm.t)}`).join('')}
      ${ig ? `<button class="btn primary" data-act="ready" ${me().ready ? 'disabled' : ''}>${me().ready ? `Waiting for ${waiting} more…` : 'Done checking'}</button>` : ''}
      ${isHost() ? '<button class="link" data-act="score">Score it now</button>' : ''}`;
  }
  function teamBridgeResultHtml() {
    const r = S.room; const last = matchOver(); const ft = r.finisher ? player(r.finisher).team : null;
    return `<div class="verdict ${ft != null ? 'caught' : 'escaped'}"><p class="eyebrow">Round ${r.round}</p>
        <h1>${ft != null ? `${TEAMS[ft].name} wins it!` : 'Time\'s up!'}</h1>
        <p>${ft != null ? `Bridged <b>${esc(r.start)}</b> to <b>${esc(r.finish)}</b>` : `Nobody reached <b>${esc(r.finish)}</b>`}</p></div>
      ${S.teams.map((tm) => `<h3 class="th" style="--t:${TEAMS[tm.t].c}">${TEAMS[tm.t].name}</h3>${bridgeChain(tm.t)}`).join('')}
      <h3>Round wins</h3>${scoreboard(false)}
      ${me().in_game ? `<button class="btn primary" data-act="next">${last ? 'See the final results' : 'Next round'}</button>` : ''}`;
  }

  function reviewHtml() {
    const myT = me().team; const ig = me().in_game;
    const waiting = inGame().filter((p) => !p.ready && !p.skipped && !p.gone).length;
    return `<p class="eyebrow">Time's up</p><h1>Check the chains</h1>
      <p class="dim">Tap <b>Challenge</b> on any link from another team that isn't a real thing. Everyone votes on challenged links. Ties go to the link.</p>
      ${S.teams.map((tm) => `<h3 class="th" style="--t:${TEAMS[tm.t].c}">${TEAMS[tm.t].name} <span>${chainOf(tm.t).length}</span></h3>
        <ul class="pairs">${chainOf(tm.t).map((l) => `<li class="${l.challenged ? 'hot' : ''}">
          <div class="pr"><span>${esc(l.prev)}</span> <b>${esc(l.txt)}</b><small>${esc(player(l.player_id).nickname)}</small></div>
          ${l.challenged ? (ig ? voteBtns(l) : `<p class="dim">✓ ${l.real} · ✗ ${l.fake}</p>`) : (ig && tm.t !== myT ? `<button class="chal" data-challenge="${l.id}">Challenge</button>` : '')}
        </li>`).join('') || '<li class="dim">No links</li>'}</ul>`).join('')}
      ${ig ? `<button class="btn primary" data-act="ready" ${me().ready ? 'disabled' : ''}>${me().ready ? `Waiting for ${waiting} more…` : 'Done checking'}</button>` : ''}
      ${isHost() ? '<button class="link" data-act="score">Score it now</button>' : ''}`;
  }

  // ----- results
  function resultHtml() {
    const r = S.room; const last = matchOver();
    if (r.mode === 'team') {
      const top = Math.max(...S.teams.map((t) => t.last));
      const winners = S.teams.filter((t) => t.last === top && top > 0);
      return `<div class="verdict caught"><p class="eyebrow">Round ${r.round}</p>
          <h1>${winners.length ? winners.map((t) => TEAMS[t.t].name).join(' & ') + (winners.length === 1 ? ' wins it!' : ' tie!') : 'No links!'}</h1>
          <p>${S.teams.map((t) => `${TEAMS[t.t].name} ${t.last}`).join(' · ')}</p></div>
        ${S.teams.map((tm) => `<h3 class="th" style="--t:${TEAMS[tm.t].c}">${TEAMS[tm.t].name} <span>${tm.last} good</span></h3>${chainHtml(tm.t)}`).join('')}
        <h3>Round wins</h3>${scoreboard(false)}
        ${me().in_game ? `<button class="btn primary" data-act="next">${last ? 'See the final results' : 'Next round'}</button>` : ''}`;
    }
    if (r.mode === 'duel') {
      const ds = duelists(); const loser = ds.find((p) => p.bank_ms <= 0) || ds[0]; const winner = ds.find((p) => p.id !== loser.id) || loser;
      return `<div class="verdict caught"><p class="eyebrow">Game ${r.round}</p>
          <h1>${esc(winner.nickname)} wins!</h1>
          <p>${noTimer() ? `${esc(loser.nickname)} ${chainOf(0).slice(-1)[0]?.status === 'bad' ? 'played a fake' : 'gave up'}` : `${esc(loser.nickname)} ran out of time`} · ${((n) => `${n} link${n === 1 ? '' : 's'}`)(chainOf(0).filter((l) => l.status !== 'bad').length)} from <b>${esc(r.start)}</b></p></div>
        <h3>The chain</h3>${chainHtml(0)}
        <h3>Wins</h3>${roster([...ds].sort((a, b) => b.score - a.score), { mark: (p) => `<span class="count">${p.score}</span>` })}
        ${me().in_game ? `<button class="btn primary" data-act="next">${last ? 'See the final score' : 'Next game'}</button>` : ''}`;
    }
    const list = [...inGame()].sort((a, b) => b.score - a.score);
    const stand = inGame().find((p) => p.lives > 0);
    return `<div class="verdict caught"><p class="eyebrow">Round ${r.round}</p>
        <h1>${stand ? `${esc(stand.nickname)} lasted longest!` : 'Round over'}</h1>
        <p>${((n) => `${n} link${n === 1 ? '' : 's'}`)(chainOf(0).filter((l) => l.status !== 'bad').length)} from <b>${esc(r.start)}</b></p></div>
      <h3>The chain</h3>${chainHtml(0)}
      <h3>Scores</h3>${roster(list, { mark: (p) => `<span class="count">${p.score}</span>` })}
      ${me().in_game ? `<button class="btn primary" data-act="next">${last ? 'See the final scores' : 'Next round'}</button>` : ''}`;
  }
  function doneHtml() {
    const r = S.room; let head; let body;
    if (isTeam(r.mode) && S.teams.length) {
      const ts = [...S.teams].sort((a, b) => b.wins - a.wins || b.total - a.total);
      const w = ts.filter((t) => t.wins === ts[0].wins && t.total === ts[0].total);
      head = `${w.map((t) => TEAMS[t.t].name).join(' & ')} win${w.length === 1 ? 's' : ''}!`;
      body = `<ul class="tboard">${ts.map((tm) => `<li style="--t:${TEAMS[tm.t].c}"><b>${TEAMS[tm.t].name}</b><span>${tm.wins} wins · ${tm.total} links</span></li>`).join('')}</ul>
        <h3>Top linkers</h3>${roster([...inGame()].sort((a, b) => b.score - a.score), { mark: (p) => `${teamChip(p.team)}<span class="count">${p.score}</span>` })}`;
    } else {
      const list = [...(['duel', 'bridge'].includes(r.mode) && duelists().length ? duelists() : inGame())].sort((a, b) => (r.mode === 'potato' ? b.lives - a.lives : b.score - a.score)); const top = list.length ? (r.mode === 'potato' ? list[0].lives : list[0].score) : 0;
      const val = (p) => (r.mode === 'potato' ? p.lives : p.score);
      const w = list.filter((p) => val(p) === top);
      head = `${w.map((p) => esc(p.nickname)).join(' & ')} win${w.length === 1 ? 's' : ''}!`;
      body = roster(list, { cls: (p) => (val(p) === top ? 'winner' : ''), mark: (p) => (r.mode === 'potato' ? hearts(p) : `<span class="count">${p.score}</span>`) });
    }
    return `<div class="verdict caught"><p class="eyebrow">Game over</p><h1>${head}</h1></div>
      <h3>Final</h3>${body}
      ${isHost() ? `${settingsHtml(true)}<button class="btn primary" data-act="start">Play again</button><button class="link" data-act="lobby">Back to the lobby</button>`
        : `<p class="dim center">Waiting for <b>${esc(player(S.room.host_id).nickname)}</b> to start another game…</p>`}`;
  }

  // ------------------------------------------------------------------ render
  let regions = {}; let lastScreen = '';
  // The button that moves on stays gray for a second when its screen appears, so a tap meant for the last screen can't skip this one.
  let holdUntil = 0; const wait = (ms) => { holdUntil = Date.now() + ms; setTimeout(hold, ms + 20); };
  function hold() { const b = $('[data-act="next"], .btn.primary[data-act="start"]'); if (b) b.disabled = Date.now() < holdUntil; }
  // Update everything around the word box, leaving the box itself (and what's typed in it) in place.
  function keepBox(old, next) {
    if (old.id === 'word-form') {
      const a = $('#word-in', old); const b = $('#word-in', next);
      a.placeholder = b.placeholder; a.setAttribute('aria-label', b.getAttribute('aria-label'));
      const word = $('.pre', next).textContent; if ($('.pre', old).textContent !== word) $('.pre', old).textContent = word;
      return;
    }
    const has = (n) => n.nodeType === 1 && (n.id === 'word-form' || n.querySelector('#word-form'));
    const o = [...old.childNodes]; const n = [...next.childNodes]; const oi = o.findIndex(has); const ni = n.findIndex(has);
    const swap = (from, to, before) => {
      if (from.length === to.length && from.every((x, k) => x.isEqualNode(to[k]))) return;
      from.forEach((x) => x.remove()); to.forEach((x) => old.insertBefore(x, before));
    };
    swap(o.slice(0, oi), n.slice(0, ni), o[oi]); swap(o.slice(oi + 1), n.slice(ni + 1), null);
    if (o[oi].className !== n[ni].className) o[oi].className = n[ni].className;
    keepBox(o[oi], n[ni]);
  }
  function patch(id, html) {
    if (regions[id] === html) return;
    const el = document.getElementById(id);
    // The word box is never rebuilt while it stays on screen: replacing it makes the phone's keyboard drop and pop back.
    if (el && $('#word-form', el)) {
      const next = document.createElement('div'); next.innerHTML = html;
      if ($('#word-form', next)) { regions[id] = html; keepBox(el, next); return; }
    }
    regions[id] = html; if (el) el.innerHTML = html;
  }
  function screen(name, skeleton) {
    if (lastScreen === name) return;
    lastScreen = name; regions = {};
    if (/^game:(result|done):/.test(name)) wait(1000);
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
    const r = S.room; const ph = r.phase;
    if (countLeft() > 0) {
      screen('count:' + r.round, '<div id="r-top"></div><section><div id="r-main"></div></section>');
      lastCount = -1;
      patch('r-top', topbar());
      patch('r-main', countHtml());
      paintTimers();
      return;
    }
    if (lastScreen.startsWith('count:')) tone(988, 0, 0.3);
    const view = ph === 'lobby' ? lobbyHtml : ph === 'done' ? doneHtml
      : isBridge(r.mode) ? (ph === 'result' ? bridgeResultHtml : ph === 'review' ? bridgeReviewHtml : bridgePlayHtml)
      : isCoop(r.mode) ? (ph === 'result' ? coopResultHtml : ph === 'review' ? coopReviewHtml : coopPlayHtml)
      : r.mode === 'potato' ? (ph === 'result' ? potatoResultHtml : ph === 'accuse' ? potatoAccuseHtml : potatoPlayHtml)
      : r.mode === 'bridge_team' ? (ph === 'result' ? teamBridgeResultHtml : ph === 'review' ? teamBridgeReviewHtml : teamBridgePlayHtml)
      : ph === 'result' ? resultHtml : ph === 'review' ? reviewHtml
      : r.mode === 'team' ? teamPlayHtml : ph === 'check' ? soloCheckHtml : ph === 'vote' ? soloVoteHtml : r.mode === 'duel' ? duelPlayHtml : ph === 'check' ? soloCheckHtml : ph === 'vote' ? soloVoteHtml : soloPlayHtml;
    screen('game:' + ph + ':' + r.round, '<div id="r-top"></div><section><div id="r-main"></div></section>');
    patch('r-top', topbar());
    patch('r-main', view()); if (ph === 'result' || ph === 'done') hold();
    paintTimers();
    // Put the cursor in the box once, when it first appears. After that the player decides if the keyboard is up.
    const inp = $('#word-in'); if (inp && !inp.dataset.seen && myTurn()) { inp.dataset.seen = '1'; inp.focus({ preventScroll: true }); }
  }

  // ------------------------------------------------------------------ keyboard fit
  // While you're typing on a phone, the game screen is pinned to the part of the screen above the keyboard
  // (visualViewport), extras hide, and the billboard shrinks to fit, so nothing is covered or scrolled away.
  // The keyboard counts as up only when the visible area is clearly shorter than the full screen (iPhone shrinks
  // the visual viewport; Android shrinks the window, so we compare with the tallest height seen).
  let fullH = window.innerHeight; let fullW = window.innerWidth;
  function fitKeyboard() {
    const vv = window.visualViewport;
    if (window.innerWidth !== fullW) { fullW = window.innerWidth; fullH = window.innerHeight; }
    const typing = document.activeElement && document.activeElement.id === 'word-in';
    fullH = Math.max(fullH, window.innerHeight, vv ? vv.height : 0);
    const h = vv ? vv.height : window.innerHeight; const top = vv ? vv.offsetTop : 0;
    const on = !!(typing && h < fullH - 120);
    document.body.classList.toggle('kb', on);
    document.documentElement.style.setProperty('--vvh', h + 'px');
    document.documentElement.style.setProperty('--vvt', top + 'px');
  }
  if (window.visualViewport) { window.visualViewport.addEventListener('resize', fitKeyboard); window.visualViewport.addEventListener('scroll', fitKeyboard); }
  document.addEventListener('focusin', () => { fitKeyboard(); setTimeout(fitKeyboard, 350); });
  document.addEventListener('focusout', () => setTimeout(fitKeyboard, 60));

  // ------------------------------------------------------------------ touch + typing
  app.addEventListener('submit', (ev) => {
    ev.preventDefault();
    if (ev.target.id !== 'word-form') return;
    const inp = $('#word-in'); const w = inp.value.trim();
    if (!w) { toast('Type a word first.'); return; }
    if (/\s/.test(w)) { toast('One word at a time.'); return; }
    const btn = ev.target.querySelector('button');
    act('link_word', { p_word: w }, btn).then((ok) => { if (ok) { const el = $('#word-in'); if (el) el.value = ''; } });
  });

  // LINK sends the moment a finger lands. Waiting for the full tap loses it whenever the keyboard closes or the
  // screen redraws in between. preventDefault also keeps the keyboard up and stops a second send from the click.
  app.addEventListener('touchstart', (ev) => {
    const b = ev.target.closest('.wgo'); if (!b) return;
    ev.preventDefault();
    if (!b.disabled) b.form.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
  }, { passive: false });
  app.addEventListener('mousedown', (ev) => { if (ev.target.closest('.wgo')) ev.preventDefault(); });

  app.addEventListener('click', async (ev) => {
    const ring = ev.target.closest('[data-ring]');
    if (ring && isHost()) { sfx.tap(); act('link_pick_duelist', { p_player: ring.dataset.ring }); return; }
    const row = ev.target.closest('[data-move]');
    if (row && isHost()) { sfx.tap(); act('link_set_team', { p_player: row.dataset.move }); return; }
    const b = ev.target.closest('button'); if (!b || b.disabled || (b.type === 'submit' && b.form)) return;
    const d = b.dataset;
    if (d.timerset) { sfx.tap(); act('link_set_timer', { p_on: d.timerset === '1' }, b); return; }
    if (d.minutes) { sfx.tap(); act('link_set_minutes', { p_secs: Number(d.minutes) }, b); return; }
    if (d.clockset) { sfx.tap(); act('link_set_clock', { p_clock: Number(d.clockset) }, b); return; }
    if (d.mode) { sfx.tap(); act('link_settings', { p_mode: d.mode, p_rounds: null, p_teams: null }, b); return; }
    if (d.teams) { sfx.tap(); act('link_settings', { p_mode: null, p_rounds: null, p_teams: Number(d.teams) }, b); return; }
    if (d.rounds) { sfx.tap(); act('link_settings', { p_mode: null, p_rounds: Number(d.rounds), p_teams: null }, b); return; }
    if (d.challenge) { sfx.buzz(); act('link_challenge', { p_link: Number(d.challenge) }, b); return; }
    if (d.vote) { sfx.tap(); act('link_vote', { p_link: Number(d.vote), p_real: d.real === '1' }, b); return; }
    if (d.throw) { sfx.tap(); act('link_throw', { p_to: d.throw }, b); return; }
    if (d.fake) { sfx.buzz(); act('link_fake', { p_link: Number(d.fake) }, b); return; }
    if (d.star) { sfx.tap(); act('link_star', { p_link: Number(d.star) }, b); return; }
    switch (d.act) {
      case 'start': sfx.tap(); act('link_start_game', {}, b); break;
      case 'shuffle': sfx.tap(); act('link_shuffle_teams', {}, b); break;
      case 'pass': sfx.tap(); act('link_pass', {}, b); break;
      case 'howto': if (window.WordLinkTutorial) window.WordLinkTutorial.open(); break;
      case 'giveup':
        if (d.sure) { sfx.tap(); act('link_give_up', {}, b); }
        else { d.sure = '1'; b.textContent = `Tap again to give up and ${d.cost}`; setTimeout(() => { if (b.isConnected) { delete d.sure; b.textContent = 'Stuck? Give up'; } }, 3000); }
        break;
      case 'undo': sfx.tap(); act('link_undo', {}, b); break;
      case 'back': sfx.buzz(); act('link_back', {}, b); break;
      case 'skip': sfx.tap(); act('link_skip', {}, b); break;
      case 'ready': sfx.tap(); act('link_ready', {}, b); break;
      case 'score': sfx.tap(); act('link_score_now', {}, b); break;
      case 'next': sfx.tap(); act('link_next', {}, b); break;
      case 'lobby': sfx.tap(); act('link_back_to_lobby', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'Word Link', text: 'Join my Word Link lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (d.sure) { rpc('link_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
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
