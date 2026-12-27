/* Full Moon: game client.
   Roles and rules live in the database (supabase/full-moon/install.sql). The server only sends
   a phone what that player is allowed to know, so nothing secret is ever hidden "in the page". */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `wolf${params.get('p')}_` : 'wolf_';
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

  // `night` is what this role's tap does after dark. It is only shown on the hold-to-peek card.
  const ROLES = {
    wolf: { name: 'Werewolf', icon: '🐺', team: 'Pack', text: 'By day, blend in and don\'t get caught.',
      night: 'At night: pick the villager your pack attacks. Paw prints show who your packmates picked.' },
    seer: { name: 'Seer', icon: '🔮', team: 'Village', text: 'Share what you learn carefully. The wolves will want you gone.',
      night: 'At night: pick a player to learn whether they are a werewolf. The answer appears on this card at dawn.' },
    doctor: { name: 'Doctor', icon: '🩺', team: 'Village', text: 'Keep the village alive long enough to find the wolves.',
      night: 'At night: pick a player to protect from the wolves. You may pick yourself, but never the same player two nights running.' },
    villager: { name: 'Villager', icon: '🧑‍🌾', team: 'Village', text: 'Watch, listen, and vote the werewolves out.',
      night: 'At night: you have no power, but pick a name anyway. It has no effect and keeps your role hidden.' },
  };
  const COLORS = ['#f4a261', '#2a9d8f', '#e76f51', '#8ab17d', '#e9c46a', '#7b9acc', '#d4a5a5', '#b08ea2',
    '#9bc1bc', '#f6bd60', '#84a59d', '#f28482', '#a3b18a', '#cdb4db', '#90be6d', '#ffb4a2'];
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
  function tone(freq, start, dur, type = 'sine', vol = 0.1, endFreq) {
    if (muted) return;
    vol *= window.GNAudio ? window.GNAudio.sfx() : 1; if (vol < 0.0002) return;      // Settings → sound effects volume
    try {
      actx = actx || new (window.AudioContext || window.webkitAudioContext)();
      if (actx.state === 'suspended') actx.resume();
      const t = actx.currentTime + start;
      const o = actx.createOscillator(); const g = actx.createGain();
      o.type = type; o.frequency.setValueAtTime(freq, t);
      if (endFreq) o.frequency.exponentialRampToValueAtTime(endFreq, t + dur);
      g.gain.setValueAtTime(0.0001, t);
      g.gain.exponentialRampToValueAtTime(vol, t + 0.03);
      g.gain.exponentialRampToValueAtTime(0.0001, t + dur);
      o.connect(g).connect(actx.destination); o.start(t); o.stop(t + dur + 0.05);
    } catch { /* audio is optional */ }
  }
  const sfx = {
    tap: () => tone(480, 0, 0.07),
    night: () => { tone(196, 0, 0.9, 'sine', 0.09); tone(147, 0.25, 1.2, 'sine', 0.08); },
    howl: () => { tone(300, 0, 1.3, 'triangle', 0.08, 620); tone(620, 1.2, 0.9, 'triangle', 0.06, 380); },
    dawn: () => { [523, 659, 784].forEach((f, i) => tone(f, i * 0.14, 0.5)); },
    vote: () => { tone(330, 0, 0.12, 'square', 0.05); tone(330, 0.16, 0.12, 'square', 0.05); },
    gavel: () => { tone(120, 0, 0.25, 'square', 0.1); tone(90, 0.2, 0.4, 'square', 0.09); },
    win: () => { [523, 659, 784, 1047].forEach((f, i) => tone(f, i * 0.13, 0.5)); },
  };
  let toastTimer = 0;
  function toast(msg) {
    const t = $('#toast'); t.textContent = msg; t.classList.add('show');
    clearTimeout(toastTimer); toastTimer = setTimeout(() => t.classList.remove('show'), 3200);
  }

  // ------------------------------------------------------------------ state + sync
  let S = null; let code = store.get('code'); let offset = 0;
  let busy = false; let again = false; let offline = false; let channel = null;
  let openLobby = null; let peeked = false;

  const player = (id) => (S && S.players.find((p) => p.id === id)) || { nickname: 'Nobody', slot: 0 };
  const isHost = () => S && S.room.host_id === S.me;
  const serverNow = () => Date.now() + offset;
  const living = () => S.players.filter((p) => p.in_game && p.alive);
  const face = (p, cls = '') => `<span class="face ${cls}" style="--c:${COLORS[p.slot % 16]}">${esc((p.nickname || '?').trim().charAt(0).toUpperCase())}</span>`;
  // Roles only appear on screen for players who are out (or once the game ends, or once you are out yourself),
  // so a glance at a living player's phone never gives anything away. Your own role is behind hold-to-peek.
  const roleTag = (p) => (p.role && p.in_game && (!p.alive || S.room.phase === 'over' || (S.my.in_game && !S.my.alive))
    ? `<span class="role-tag ${p.role}">${ROLES[p.role].icon} ${ROLES[p.role].name}</span>` : '');

  function accept(state) {
    if (S && state.room.id === S.room.id && state.room.version < S.room.version) return;
    const prev = S;
    S = state; offset = state.now - Date.now();
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    if (window.GNSay) window.GNSay('wolf', state, token);
    if (window.GNAway) window.GNAway('wolf', state, (id) => rpc('gnaway_skip', { p_game: 'wolf', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    react(prev, state);
    render();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('wolf_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('wolf-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'wolf_pings', filter: `room_id=eq.${roomId}` }, refresh)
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
    if (a && a.phase === b.phase && a.day_no === b.day_no) return;
    if (b.phase === 'roles') peeked = false;
    if (!a) return;
    if (b.phase === 'night') { sfx.night(); if (navigator.vibrate) navigator.vibrate(120); }
    if (b.phase === 'dawn') (b.last_night && b.last_night.victim_id ? sfx.howl : sfx.dawn)();
    if (b.phase === 'vote') sfx.vote();
    if (b.phase === 'verdict') sfx.gavel();
    if (b.phase === 'over') sfx.win();
  }

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      ${window.GNBox()}
      <div class="gn-sign">
      <p class="tagline">Someone at this table is a werewolf.<br>Find them before the village falls.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      </div>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>Sit together. Everyone gets a <b>secret role</b> on their own phone. No moderator needed.</li>
          <li><b>Night:</b> everyone taps a name at the same time, so no one can tell who has a power. The werewolves pick a victim, the seer checks a suspect, the doctor protects someone.</li>
          <li><b>Day:</b> see who didn't survive, then argue it out loud and <b>vote</b> someone out.</li>
          <li>The village wins when every werewolf is gone. The wolves win when they are no longer outnumbered.</li>
          <li>Once you're out, you can see everyone's role. Stay quiet and enjoy the show.</li>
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
    try { openLobby = await rpc('wolf_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('wolf_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('wolf_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }

  // ------------------------------------------------------------------ role card (hold to peek)
  function roleCardHtml() {
    const my = S.my; const r = ROLES[my.role]; if (!r) return '';
    const pack = S.players.filter((p) => p.role === 'wolf' && p.id !== S.me && p.in_game);
    const log = my.seer_log || [];
    return `<div class="role-card ${my.role}">
      <div class="role-icon">${r.icon}</div>
      <p class="eyebrow">${r.team}</p>
      <h2>${r.name}</h2>
      <p>${r.text}</p>
      <p class="night-job">${r.night}</p>
      ${my.role === 'wolf' ? `<p class="extra">${pack.length ? `Your pack: <b>${pack.map((p) => esc(p.nickname) + (p.alive ? '' : ' (out)')).join(', ')}</b>` : 'You hunt alone.'}</p>` : ''}
      ${my.role === 'seer' && log.length ? `<div class="extra"><b>Your visions</b>${log.map((v) =>
        `<span>Night ${v.night}: ${esc(player(v.target_id).nickname)} is ${v.is_wolf ? '<b class="bad">a werewolf 🐺</b>' : '<b class="good">not a werewolf</b>'}</span>`).join('')}</div>` : ''}
    </div>`;
  }
  function showPeek() { peeked = true; const el = $('#peek'); el.innerHTML = roleCardHtml(); el.classList.add('show'); const b = $('[data-act=seen]'); if (b) b.disabled = false; }
  function hidePeek() { const el = $('#peek'); el.classList.remove('show'); el.innerHTML = ''; }
  // The button reads the same for every role, so it gives nothing away.
  const peekButton = () => (S.my.in_game && S.my.role ? '<button class="peek-btn" data-peek="1">Hold to see your role</button>' : '');

  // ------------------------------------------------------------------ pieces of the screen
  const TITLES = { lobby: 'Lobby', roles: 'Roles', night: 'Night', dawn: 'Dawn', day: 'Day', vote: 'Vote', verdict: 'Verdict', over: 'Game over' };
  const topbar = () => `<header class="topbar">
    <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
    <div class="title">${TITLES[S.room.phase]}${['night', 'dawn', 'day', 'vote', 'verdict'].includes(S.room.phase) ? ' ' + S.room.day_no : ''}${S.room.phase_ends_at ? ' · <b id="clock"></b>' : ''}</div>
    <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
  </header>`;

  // A list of people. opts.pick = name of the action each row triggers; opts.disabled(p) greys a row out.
  function roster(list, opts = {}) {
    return `<ul class="roster ${opts.pick ? 'pickable' : ''}">${list.map((p) => {
      const dead = p.in_game && !p.alive && S.room.phase !== 'lobby';
      const inner = `${face(p)}<span class="who">${esc(p.nickname)}${p.id === S.me ? ' <em>(you)</em>' : ''}</span>
        ${opts.mark ? opts.mark(p) : ''}${roleTag(p)}${dead ? `<span class="tag dead">${p.died_how === 'vote' ? 'voted out' : p.died_how === 'left' ? 'left' : 'killed'}</span>` : ''}
        ${!p.connected && !dead ? '<span class="tag">away</span>' : ''}`;
      if (opts.pick) {
        const off = opts.disabled && opts.disabled(p);
        return `<li><button class="row ${opts.selected === p.id ? 'on' : ''}" data-${opts.pick}="${p.id}" ${off ? 'disabled' : ''}>${inner}</button></li>`;
      }
      return `<li class="row ${dead ? 'is-dead' : ''} ${p.connected ? '' : 'away'}">${inner}</li>`;
    }).join('')}</ul>`;
  }

  const hostNext = (label) => (isHost() ? `<button class="btn primary" data-act="next">${label}</button>` : '');
  const progress = (word) => { const l = living().filter((p) => !p.skipped && !p.gone); return `<p class="dim center">${l.filter((p) => p.acted).length} of ${l.length} have ${word}</p>`; };

  function mixText(n) {
    const s = S.room.settings; n = Math.min(n, 16);
    if (n < 5) return 'Roles are dealt once 5 players are here.';
    let w = s.wolves || (n <= 6 ? 1 : n <= 11 ? 2 : n <= 15 ? 3 : 4);
    w = Math.max(1, Math.min(w, Math.floor((n - 1) / 2)));
    const seer = s.seer ? 1 : 0; const doc = s.doctor && w + seer < n - 1 ? 1 : 0;
    const v = n - w - seer - doc;
    return `With ${n} players: ${w} werewol${w === 1 ? 'f' : 'ves'}${seer ? ', 1 seer' : ''}${doc ? ', 1 doctor' : ''}, ${v} villager${v === 1 ? '' : 's'}.`;
  }

  // ------------------------------------------------------------------ screens
  function lobbyHtml() {
    const r = S.room; const host = isHost(); const s = r.settings;
    const n = S.players.filter((p) => p.connected).length;
    const seg = (key, opts, label) => `<div class="seg">${opts.map((o) => `<button data-set="${key}" data-val="${o}" class="${s[key] === o ? 'on' : ''}">${label(o)}</button>`).join('')}</div>`;
    const toggle = (key, title, sub) => `<button class="toggle ${s[key] ? 'on' : ''}" data-toggle="${key}" role="switch" aria-checked="${!!s[key]}"><span><b>${title}</b><small>${sub}</small></span><i></i></button>`;
    return `${window.GNBox()}<p class="eyebrow">Lobby open</p>
      <h1>${host ? 'Gather the village' : "You're in"}</h1>
      <p class="dim">Everyone else opens this page, types a name and taps <b>Join lobby</b>. 5 to 16 players.</p>
      <button class="link" data-act="share">Share the link</button>
      <h3>Players <span>${S.players.length}</span></h3>
      ${roster(S.players, { mark: (p) => (p.id === r.host_id ? '<span class="tag host">Host</span>' : '') })}
      <p class="mix">${mixText(n)}</p>
      ${host ? `
        <h3>Werewolves</h3>${seg('wolves', [0, 1, 2, 3, 4], (o) => o || 'Auto')}
        ${toggle('seer', 'Seer', 'Learns one player\'s side each night')}
        ${toggle('doctor', 'Doctor', 'Protects one player each night')}
        ${toggle('reveal', 'Reveal roles on death', 'Off: nobody learns what the dead were')}
        <h3>Discussion timer</h3>${seg('discuss_timer', [0, 120, 180, 300], (o) => (o ? o / 60 + ' min' : 'None'))}
        <button class="btn primary" data-act="start" ${n < 5 ? 'disabled' : ''}>${n < 5 ? `Need ${5 - n} more player${5 - n === 1 ? '' : 's'}` : 'Deal the roles'}</button>`
      : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to deal the roles…</p>`}`;
  }

  function rolesHtml() {
    const my = S.my; const inGame = S.players.filter((p) => p.in_game);
    if (!my.in_game) return `<h1>Roles are out</h1><p class="dim">You joined after the deal, so you're watching this one.</p>${roster(inGame)}`;
    return `<p class="eyebrow">Keep your screen to yourself</p>
      <h1>Your role is ready</h1>
      <p class="dim">Press and hold the card to look. Let go and it hides again. You can check it any time during the game.</p>
      <button class="card-back" data-peek="1"><span>🌕</span><b>Hold to reveal</b></button>
      ${my.ready ? '<p class="dim center">Waiting for the others…</p>' : `<button class="btn primary" data-act="seen" ${peeked ? '' : 'disabled'}>I've seen it</button>`}
      <p class="dim center">${inGame.filter((p) => p.ready).length} of ${inGame.length} ready</p>
      ${isHost() ? '<button class="link" data-act="next">Skip the wait and start the night</button>' : ''}`;
  }

  function nightHtml() {
    const my = S.my;
    if (!my.in_game || !my.alive) {
      return `<div class="scene"><div class="moon small"></div><h1>Night ${S.room.day_no}</h1></div>
        <p class="dim center">${my.in_game ? 'You are out of the game. You can see every role now, so keep a straight face.' : 'You\'re watching this game.'}</p>
        ${roster(S.players.filter((p) => p.in_game))}${progress('chosen')}`;
    }
    const pack = S.pack || [];
    const list = living().filter((p) => p.id !== S.me || my.role === 'doctor');
    return `<div class="scene"><div class="moon small"></div><h1>Night ${S.room.day_no}</h1></div>
      <p class="prompt">Everyone: choose a player. Not sure what your choice does? Hold the button at the bottom to check your role.</p>
      ${roster(list, {
        pick: 'night', selected: my.night_target,
        disabled: (p) => (my.role === 'wolf' && p.role === 'wolf') || (my.role === 'doctor' && p.id === my.last_protected),
        mark: (p) => { const n = pack.filter((x) => x.target_id === p.id).length; return n ? `<span class="tag paw">${'🐾'.repeat(n)}</span>` : (my.role === 'doctor' && p.id === my.last_protected ? '<span class="tag">last night</span>' : ''); },
      })}
      ${my.night_target ? `<p class="dim center">You chose <b>${esc(player(my.night_target).nickname)}</b>. You can change it until everyone is done.</p>` : ''}
      ${progress('chosen')}`;
  }

  function dawnHtml() {
    const v = S.room.last_night && S.room.last_night.victim_id; const p = v && player(v);
    return `<div class="scene"><div class="sun"></div><h1>Dawn of day ${S.room.day_no}</h1></div>
      ${v ? `<div class="news bad">${face(p, 'lg')}<h2>${esc(p.nickname)} did not survive the night.</h2>${p.role ? `<p>They were ${p.role === 'wolf' ? 'a' : 'the'} <b>${ROLES[p.role].name}</b> ${ROLES[p.role].icon}</p>` : ''}</div>`
        : '<div class="news good"><h2>A quiet night.</h2><p>Nobody died.</p></div>'}
      ${hostNext('Start the day')}`;
  }

  function dayHtml() {
    return `<div class="scene"><div class="sun"></div><h1>Day ${S.room.day_no}</h1></div>
      <p class="prompt">Talk it out. Who's lying? When you're ready, the host calls the vote.</p>
      <h3>Still standing <span>${living().length}</span></h3>${roster(living())}
      ${S.players.some((p) => p.in_game && !p.alive) ? `<h3>Out</h3>${roster(S.players.filter((p) => p.in_game && !p.alive))}` : ''}
      ${isHost() ? '<button class="btn primary" data-act="next">Call the vote</button>' : `<p class="dim center">${esc(player(S.room.host_id).nickname)} will call the vote.</p>`}`;
  }

  function voteHtml() {
    const my = S.my;
    if (!my.in_game || !my.alive) return `<h1>The village votes</h1><p class="dim">You don't get a vote, but you can watch.</p>${roster(living())}${progress('voted')}`;
    return `<h1>Who gets voted out?</h1>
      <p class="prompt">Most votes is eliminated. A tie means nobody goes.</p>
      ${roster(living().filter((p) => p.id !== S.me), { pick: 'vote', selected: my.vote_cast ? my.vote_target : undefined })}
      <button class="btn ghost ${my.vote_cast && !my.vote_target ? 'on' : ''}" data-vote="skip">Skip: vote for nobody</button>
      ${my.vote_cast ? `<p class="dim center">You voted for <b>${my.vote_target ? esc(player(my.vote_target).nickname) : 'nobody'}</b>. You can change it until everyone is done.</p>` : ''}
      ${progress('voted')}`;
  }

  function verdictHtml() {
    const lv = S.room.last_vote || { votes: [] }; const out = lv.eliminated_id && player(lv.eliminated_id);
    return `<h1>The verdict</h1>
      ${out ? `<div class="news bad">${face(out, 'lg')}<h2>${esc(out.nickname)} was voted out.</h2>${out.role ? `<p>They were ${out.role === 'wolf' ? 'a' : 'the'} <b>${ROLES[out.role].name}</b> ${ROLES[out.role].icon}</p>` : ''}</div>`
        : `<div class="news"><h2>${lv.tie ? 'A tie.' : 'No decision.'}</h2><p>Nobody was voted out.</p></div>`}
      <h3>How everyone voted</h3>
      <ul class="tally">${lv.votes.length ? lv.votes.map((v) => `<li><span>${esc(player(v.voter_id).nickname)}</span><i>→</i><b>${v.target_id ? esc(player(v.target_id).nickname) : 'nobody'}</b></li>`).join('') : '<li>Nobody voted.</li>'}</ul>
      ${hostNext('Night falls')}`;
  }

  function overHtml() {
    const wolves = S.room.winner === 'wolves'; const mine = S.my.in_game && ((S.my.role === 'wolf') === wolves);
    const all = S.players.filter((p) => p.in_game);
    return `<div class="scene"><div class="${wolves ? 'moon' : 'sun'} small"></div><h1>${wolves ? 'The werewolves win' : 'The village wins'}</h1></div>
      <p class="prompt">${S.my.in_game ? (mine ? 'That includes you. Well played.' : 'Not your night. Better luck next time.') : ''}</p>
      <h3>The pack</h3>${roster(all.filter((p) => p.role === 'wolf'))}
      <h3>The village</h3>${roster(all.filter((p) => p.role !== 'wolf'))}
      ${isHost() ? '<button class="btn primary" data-act="again">Play again</button>'
        : `<p class="dim center">Waiting for <b>${esc(player(S.room.host_id).nickname)}</b> to start a new game…</p>`}`;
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
    screen('game:' + ph + ':' + S.room.day_no, '<div id="r-top"></div><section><div id="r-main"></div></section><div id="r-foot"></div>');
    patch('r-top', topbar());
    patch('r-main', ({ lobby: lobbyHtml, roles: rolesHtml, night: nightHtml, dawn: dawnHtml, day: dayHtml, vote: voteHtml, verdict: verdictHtml, over: overHtml }[ph])());
    patch('r-foot', ['night', 'dawn', 'day', 'vote', 'verdict'].includes(ph) ? peekButton() : '');
  }

  setInterval(() => {
    if (!S || !S.room.phase_ends_at) return;
    const left = S.room.phase_ends_at - serverNow();
    const el = $('#clock');
    if (el) { const s = Math.max(0, Math.ceil(left / 1000)); el.textContent = s >= 60 ? `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}` : s + 's'; }
    if (left <= 0) refresh();
  }, 250);

  // ------------------------------------------------------------------ touch
  // The role card only shows while a finger is held down, so a glance from a neighbour reveals nothing.
  document.addEventListener('pointerdown', (ev) => { if (ev.target.closest('[data-peek]') && S && S.my.role) { ev.preventDefault(); showPeek(); } });
  ['pointerup', 'pointercancel'].forEach((t) => document.addEventListener(t, hidePeek));
  window.addEventListener('blur', hidePeek);
  document.addEventListener('contextmenu', (ev) => { if (ev.target.closest('[data-peek], #peek')) ev.preventDefault(); });

  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled || b.dataset.peek) return;
    const d = b.dataset;
    if (d.night) { sfx.tap(); act('wolf_night_pick', { p_target: d.night }); return; }
    if (d.vote) { sfx.tap(); act('wolf_vote', { p_target: d.vote === 'skip' ? null : d.vote }); return; }
    if (d.set) { sfx.tap(); act('wolf_update_settings', { p_settings: { [d.set]: Number(d.val) } }); return; }
    if (d.toggle) { sfx.tap(); act('wolf_update_settings', { p_settings: { [d.toggle]: !S.room.settings[d.toggle] } }); return; }
    switch (d.act) {
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'start': sfx.tap(); act('wolf_start_game', {}, b); break;
      case 'seen': sfx.tap(); act('wolf_ready', {}, b); break;
      case 'next': sfx.tap(); act('wolf_next', {}, b); break;
      case 'again': sfx.tap(); act('wolf_play_again', {}, b); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'Full Moon', text: 'Join my Full Moon lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (d.sure) { rpc('wolf_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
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
