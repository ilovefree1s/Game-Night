/* Fill It In: game client.
   One hidden phrase, one team. Everyone picks a letter in secret, then all the picks show at once.
   Phones only ever get the letters that are showing; the phrase stays on the server (supabase/fill-it-in/install.sql). */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `fill${params.get('p')}_` : 'fill_';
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
    if (window.GNSay) window.GNSay('fill', state, token);
    if (window.GNAway) window.GNAway('fill', state, (id) => rpc('gnaway_skip', { p_game: 'fill', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    react(prev, state);
    render();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('fill_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('fill-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'fill_pings', filter: `room_id=eq.${roomId}` }, refresh)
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
    if ((S && ['pick', 'reveal', 'done'].includes(S.room.phase)) || beatNo % 3 === 0) refresh();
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
    if (b.phase === 'pick' && (a.phase !== 'pick' || a.turn_no !== b.turn_no)) sfx.go();
    if (b.phase === 'pick' && a.phase === 'pick' && a.turn_no === b.turn_no) { const n = (s) => s.players.filter((p) => p.in && p.id !== s.me).length; if (n(next) > n(prev)) sfx.other(); }
    if (['reveal', 'done'].includes(b.phase) && a.phase === 'pick') {
      if (b.outcome === 'solved') sfx.win();
      else b.result.rows.filter((x) => !['none', 'rest'].includes(x.k)).forEach((x, k) => { const t = 0.25 + k * 0.45; if (x.k === 'hit' || x.k === 'vowel') sfx.ding(t); else if (x.k === 'dup') sfx.dud(t); else sfx.buzz(t); });
    }
    if (b.phase === 'done' && a.phase === 'reveal') b.outcome === 'lost' ? [392, 330, 262].forEach((f, k) => tone(f, k * 0.18, 0.3)) : sfx.win();
    if (b.phase === 'over' && a.phase !== 'over') sfx.win();
  }

  // ------------------------------------------------------------------ this phone's pick
  let G = { turn: 0, sel: '', solving: false, typed: '', busy: false };
  const open = () => S && S.room.phase === 'pick' && me().in_game && !S.room.pick && !G.busy;
  const picker = () => (S.room.pickers || []).includes(S.me);
  const hidden = () => [...S.room.board].filter((c) => c === '_').length; const cash = (n) => '$' + Number(n).toLocaleString('en-US');

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      ${window.GNBox()}
      <div class="gn-sign">
      <p class="tagline">One phrase. One team.<br>Everybody picks at once.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      </div>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>You're all on the <b>same team</b>. There's a category and a hidden phrase.</li>
          <li>Everybody secretly <b>picks a letter</b>. When everyone's in, all the picks show at once.</li>
          <li>A right letter puts <b>$100</b> in the team bank for each one in the phrase. Vowels fill in, but pay nothing.</li>
          <li>Two people on the <b>same letter</b>? One of those picks is wasted.</li>
          <li>A wrong letter costs the team a heart. Run out and you lose the phrase and the money from it.</li>
          <li>Think you've got it? Tap <b>I know it!</b> and fill in the blanks. Right pays <b>$200</b> for every letter still hidden. Wrong costs <b>2 hearts</b>.</li>
          <li>With more than 5 people, 5 pick each turn and it goes around. Anybody can solve it any time.</li>
          <li>Try to beat your group's record.</li>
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
    try { openLobby = await rpc('fill_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('fill_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('fill_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }




  // ------------------------------------------------------------------ pieces of the screen
  const title = () => { const r = S.room; return r.phase === 'lobby' ? 'Lobby' : r.phase === 'over' ? 'Game over' : `Phrase ${r.round_no} of ${r.phrases}`; };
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
      <p class="dim">You're all on one team, and you don't have to be in the same room. Everyone else opens this page and taps <b>Join lobby</b>. 2 to 10 players, or practice by yourself.</p>
      <button class="link" data-act="share">Share the link</button>
      <h3>Players <span>${n}</span></h3>${roster(list, { tag: (p) => (p.id === r.host_id ? '<span class="tag host">Host</span>' : '') })}
      ${host ? `
        <div class="opt"><span>Phrases</span>${seg('phrases', r.phrases, [[3, '3'], [5, '5'], [8, '8']])}</div>
        <div class="opt"><span>Time to pick</span>${seg('secs', r.secs, [[20, '20 seconds'], [40, '40 seconds'], [0, 'No timer']])}</div>
        ${r.best ? `<p class="dim center">Your group's record for ${r.phrases} phrases: <b>${cash(r.best)}</b></p>` : ''}
        <button class="btn primary" data-act="start">${n > 1 ? 'Start' : 'Practice alone'}</button>`
      : `<p class="dim center"><b>${r.phrases}</b> phrases · <b>${r.secs ? `${r.secs} seconds to pick` : 'no timer'}</b>${r.best ? ` · record <b>${cash(r.best)}</b>` : ''}</p><p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start…</p>`}`;
  }

  // The board: words wrapped onto rows of 12 or less. New letters glow; while someone's solving, what they type goes in the blanks.
  function boardHtml(fresh = '', fill = null) {
    const rows = ['']; for (const w of S.room.board.split(' ')) { const last = rows[rows.length - 1]; if (last && last.length + 1 + w.length > 12) rows.push(w); else rows[rows.length - 1] = last ? last + ' ' + w : w; }
    const long = Math.max(...rows.map((x) => x.length)); let k = 0; const at = fill === null ? -1 : fill.length;
    return `<div class="bdx" style="--n:${long}">${rows.map((row) => `<div>${[...row].map((c) => { if (c === ' ') return '<i></i>'; if (/[^A-Z_]/.test(c)) return `<s>${c}</s>`; if (c !== '_') return `<b class="${fresh.includes(c) ? 'nw' : ''}">${c}</b>`; const j = k++; const t = fill !== null && fill[j]; return `<b class="${t ? 'mine' : 'bl'} ${j === at ? 'at' : ''}">${t || ''}</b>`; }).join('')}</div>`).join('')}</div>`;
  }
  const hearts = (n) => { const all = Math.max(n, 4 + ((Math.min(inGame().length, 10) + 1) >> 1)); return `<span class="hs ${all > 6 ? 'many' : ''}">${'<i>❤️</i>'.repeat(n)}${'<i class="off">❤️</i>'.repeat(all - n)}</span>`; };
  const stats = () => `<div class="stats"><div><small>Team bank</small><b>${cash(S.room.bank + S.room.pot)}</b></div><div><small>Misses left</small>${hearts(S.room.hearts)}</div></div>`;
  const nextBtn = (label) => (isHost() ? `<button class="btn primary" data-act="next" ${Date.now() < holdUntil ? 'disabled' : ''}>${label}</button>` : '<p class="dim center">Next one in a moment…</p>');
  const ROWS = ['QWERTYUIOP', 'ASDFGHJKL', 'ZXCVBNM'];
  const keysHtml = () => `<div class="ky">${ROWS.map((row, i) => `<div>${[...row].map((c) => `<button class="${S.room.shown.includes(c) ? 'off' : ''} ${G.sel === c && !G.solving ? 'sel' : ''} ${'AEIOU'.includes(c) ? 'vo' : ''}" data-key="${c}" tabindex="-1">${c}</button>`).join('')}${i === 2 && G.solving ? '<button class="rub" data-key="⌫" tabindex="-1" aria-label="Backspace">⌫</button>' : ''}</div>`).join('')}</div>`;
  const crowdHtml = () => { const ps = S.players.filter((p) => p.in_game && !p.gone); const pk = S.room.pickers || []; const mine = S.room.pick; return `<div class="crowd ${ps.length > 5 ? 'many' : ''}">${ps.map((p) => `<span class="${p.in ? 'ok' : p.skipped ? 'zz' : ''}">${face(p)}<em>${p.id === S.me && mine ? (mine[0] === '!' ? 'solving!' : mine === '-' ? 'pass' : mine) : p.in ? 'in' : p.skipped ? 'away' : pk.includes(p.id) ? 'picking…' : 'resting'}</em></span>`).join('')}</div>`; };
  function pickHtml() {
    const r = S.room; const head = `${stats()}<p class="cat">${esc(r.cat)}</p>`;
    if (G.solving && open()) return `${head}${boardHtml('', G.typed)}<p class="dim center">Fill in the blanks. Wrong costs 2 hearts.</p>${keysHtml()}<div class="two"><button class="btn ghosty" data-act="unsolve">Never mind</button><button class="btn primary" data-act="solve" ${G.typed.length === hidden() ? '' : 'disabled'}>That's it!</button></div>`;
    if (!open()) return `${head}${boardHtml()}<p class="big center">${r.pick ? (r.pick[0] === '!' ? 'You say it\'s…' : r.pick === '-' ? 'You\'re sitting this one out' : `You picked <b>${r.pick}</b>`) : "You're in from the next pick"}</p>${r.pick && r.pick[0] === '!' ? `<p class="said">${esc(r.pick.slice(1))}</p>` : ''}${crowdHtml()}`;
    if (!picker()) return `${head}${boardHtml()}<p class="big center">You're resting this pick</p><p class="dim center">You can still solve it if you know it.</p>${crowdHtml()}<div class="two"><button class="btn ghosty" data-act="pass">Pass</button><button class="btn green" data-act="know">I know it!</button></div>`;
    return `${head}${boardHtml()}${crowdHtml()}${keysHtml()}<div class="two"><button class="btn primary" data-act="lock" ${G.sel ? '' : 'disabled'}>${G.sel ? 'Lock in ' + G.sel : 'Pick a letter'}</button><button class="btn green" data-act="know">I know it!</button></div>`;
  }
  const SAY = { hit: (x) => (x.n > 1 ? `${x.n} of them!` : '1 of them'), vowel: (x) => (x.n > 1 ? `${x.n} of them` : '1 of them'), dup: () => 'Same as somebody else. Wasted!', miss: () => 'Nope', bad: (x) => `“${esc(x.pick)}”? Nope`, solve: () => 'Solved it!', late: () => 'Didn\'t need it', none: () => 'Didn\'t pick', rest: () => '' };
  const rowsHtml = () => `<div class="pks">${S.room.result.rows.filter((x) => x.k !== 'rest').map((x, i) => { const p = player(x.id); const good = ['hit', 'vowel', 'solve'].includes(x.k); const bad = ['miss', 'bad'].includes(x.k); return `<div class="pk ${good ? 'yy' : bad ? 'nn' : 'ww'}" style="--i:${i}">${face(p)}<span class="who">${esc(p.nickname)}</span>${x.pick && x.pick.length === 1 && x.pick !== '-' ? `<b>${x.pick}</b>` : ''}<p>${SAY[x.k](x)}</p><u>${x.k === 'hit' || x.gain ? '+' + cash(x.gain) : x.k === 'vowel' ? '✓' : x.k === 'miss' ? '−1 ❤️' : x.k === 'bad' ? '−2 ❤️' : ''}</u></div>`; }).join('')}</div>`;
  const revealHtml = () => `${stats()}<p class="cat">${esc(S.room.cat)}</p>${boardHtml(S.room.result.new)}${rowsHtml()}<p class="dim center" id="soon"></p>`;
  function doneHtml() {
    const r = S.room; const res = r.result; const who = res.rows.filter((x) => x.k === 'solve').map((x) => (x.id === S.me ? 'You' : esc(player(x.id).nickname))); const last = r.round_no >= r.phrases;
    return `<h1 class="center">${r.outcome === 'solved' ? `${who.join(' and ')} got it!` : r.outcome === 'filled' ? 'You filled it in!' : 'Out of hearts!'}</h1><p class="cat">${esc(r.cat)}</p>${boardHtml()}
      ${r.outcome === 'solved' ? `<div class="bk"><p>${res.hidden} letter${res.hidden === 1 ? ' was' : 's were'} still hidden</p><h2>+${cash(res.hidden * 200)}</h2></div>` : r.outcome === 'lost' ? `<div class="bk bad"><p>${res.gave_up ? 'The money from this phrase is gone' : 'At least there was no money on this one'}</p>${res.gave_up ? `<h2>−${cash(res.gave_up)}</h2>` : ''}</div>` : ''}
      ${r.outcome === 'solved' && res.rows.some((x) => x.k === 'bad') ? res.rows.filter((x) => x.k === 'bad').map((x) => `<p class="dim center">${esc(player(x.id).nickname)} said “${esc(x.pick)}”</p>`).join('') : ''}
      <div class="bk gg"><p>Team bank</p><h2>${cash(r.bank + r.pot)}</h2>${r.best ? `<p>Your group's record is <b>${cash(r.best)}</b></p>` : ''}</div>${nextBtn(last ? 'See how you did' : 'Next phrase')}`;
  }

  function overHtml() {
    const r = S.room; const rec = r.record || {}; const list = [...S.players.filter((p) => p.in_game || p.score)].sort((a, b) => b.score - a.score); const solo = list.length === 1;
    return `<div class="boom"><p class="crown">${rec.new ? '🏆' : '💰'}</p><p class="eyebrow">${solo ? 'You banked' : 'Your team banked'}</p><h1>${cash(r.bank)}</h1></div>
      ${rec.new ? `<p class="rec">New record!${rec.old ? ` It was ${cash(rec.old)}.` : ''}</p>` : `<p class="dim center">The record is <b>${cash(rec.old || 0)}</b>${rec.names ? `, set by ${esc(rec.names)}` : ''}.</p>`}
      ${solo ? '' : `<h3>Who brought in what</h3><ul class="roster">${list.map((p) => `<li class="row">${face(p)}<span class="who">${esc(p.nickname)}${you(p)}</span><small>${[p.solves ? `${p.solves} solved` : '', p.misses ? `${p.misses} wrong` : ''].filter(Boolean).join(' · ')}</small><span class="count">${cash(p.score)}</span></li>`).join('')}</ul>`}
      ${isHost() ? `<button class="btn primary" data-act="again" ${Date.now() < holdUntil ? 'disabled' : ''}>Play again</button>` : `<p class="dim center">Waiting for <b>${esc(player(S.room.host_id).nickname)}</b> to start another game…</p>`}`;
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
    const r = S.room; document.body.dataset.part = r.phase; if (G.turn !== r.turn_no) G = { turn: r.turn_no, sel: '', solving: false, typed: '', busy: false };
    const fresh = screen(`${r.phase}:${r.round_no}:${r.phase === 'pick' || r.phase === 'reveal' ? r.turn_no : ''}`, `<div id="r-top"></div>${r.phase === 'pick' ? '<div class="bar" id="barbox"><i id="bar"></i></div>' : ''}<section><div id="r-main"></div></section>`);
    patch('r-top', topbar()); const bb = $('#barbox'); if (bb) bb.hidden = !r.phase_ends_at;
    if (fresh && ['done', 'over'].includes(r.phase)) { holdUntil = Date.now() + 1000; setTimeout(render, 1050); }      // a tap meant for a key can't skip this
    patch('r-main', { lobby: lobbyHtml, pick: pickHtml, reveal: revealHtml, done: doneHtml, over: overHtml }[r.phase]()); paintClock();
  }

  // Clock work: time to pick, and how long until the next one
  let lastSec = 0;
  function paintClock() {
    const r = S && S.room; if (!r || !r.phase_ends_at) return; const left = Math.max(0, r.phase_ends_at - serverNow()); const s = Math.ceil(left / 1000);
    if (r.phase === 'pick') { const b = $('#bar'); if (b) { b.style.transform = `scaleX(${Math.min(1, left / 1000 / r.secs)})`; b.classList.toggle('low', s <= 7); } if (s !== lastSec) { lastSec = s; if (s <= 7 && s > 0 && open()) sfx.tick(); } if (!left && open()) late(); }
    if (r.phase === 'reveal') { const e = $('#soon'); const t = s ? `${r.outcome ? 'Hang on' : 'Next pick'}… ${s}` : ''; if (e && e.textContent !== t) e.textContent = t; }
    if (left <= 0 && serverNow() > r.phase_ends_at + (r.phase === 'pick' ? 1550 : 50) && Date.now() - asked > 400) { asked = Date.now(); refresh(); }
  }
  setInterval(() => { if (S) paintClock(); }, 60);

  // ------------------------------------------------------------------ picking
  const redo = () => { regions['r-main'] = null; render(); };
  async function pick(p) { if (!open()) return; G.busy = true; const turn = S.room.turn_no; redo(); const res = await act('fill_pick', { p_turn: turn, p_pick: p }); G.busy = false; if (res) { sfx.yes(1); buzz(25); } redo(); }
  // Time's up: a letter you'd tapped but not locked in still counts, and so do blanks you'd finished filling in.
  function late() { if (G.solving && G.typed.length === hidden()) pick(solved()); else if (G.sel && picker()) pick(G.sel); }
  const solved = () => { let k = 0; return '!' + [...S.room.board].map((c) => (c === '_' ? G.typed[k++] || '' : c)).join(''); };
  function key(c) {
    if (!open()) return; if (G.solving) { if (c === '⌫') { if (!G.typed) return; G.typed = G.typed.slice(0, -1); sfx.back(); } else { if (G.typed.length >= hidden() || S.room.shown.includes(c)) return; G.typed += c; sfx.key(); } buzz(6); redo(); return; }
    if (!picker() || !/^[A-Z]$/.test(c) || S.room.shown.includes(c)) return; G.sel = G.sel === c ? '' : c; sfx.key(); buzz(6); redo();
  }
  addEventListener('keydown', (ev) => {                   // on a computer you can just type
    if (!open() || ev.ctrlKey || ev.metaKey || ev.altKey) return; if (ev.key === 'Enter') { ev.preventDefault(); if (G.solving) { if (G.typed.length === hidden()) pick(solved()); } else if (G.sel) pick(G.sel); return; } if (ev.key === 'Backspace') { ev.preventDefault(); key('⌫'); return; }
    const c = ev.key.toUpperCase(); if (/^[A-Z]$/.test(c)) key(c);
  });
  document.addEventListener('pointerdown', (ev) => { const b = ev.target.closest('[data-key]'); if (!b) return; ev.preventDefault(); key(b.dataset.key); });

  // ------------------------------------------------------------------ taps
  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled) return;
    const d = b.dataset;
    if (d.opt) { sfx.tap(); act('fill_set_options', { ['p_' + d.opt]: Number(d.val) }); return; }
    switch (d.act) {
      case 'lock': if (G.sel) pick(G.sel); break;
      case 'pass': pick('-'); break;
      case 'know': sfx.tap(); G.solving = true; G.typed = ''; redo(); break;
      case 'unsolve': sfx.back(); G.solving = false; redo(); break;
      case 'solve': pick(solved()); break;
      case 'next': sfx.tap(); act('fill_next', {}, b); break;
      case 'start': sfx.tap(); act('fill_start_game', {}, b); break;
      case 'again': sfx.tap(); act('fill_play_again', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'Fill It In', text: 'Join my Fill It In lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (d.sure) { rpc('fill_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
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
