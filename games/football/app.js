/* 17-0 Auction: game client.
   Justin's fantasy football auction draft for 2-4 players, each bidding from their own phone. The rules and the clock live
   in the database (supabase/football/schema.sql) so every phone agrees; this file draws the card and the bids. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `fb${params.get('p')}_` : 'fb_';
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


  sfx.bid = () => tone(660, 0, 0.08, 'square', 0.06);
  sfx.mine = () => { [523, 659, 784].forEach((f, i) => tone(f, i * 0.08, 0.22)); };
  sfx.theirs = () => { tone(300, 0, 0.18, 'triangle', 0.08); tone(240, 0.12, 0.25, 'triangle', 0.08); };

  // ------------------------------------------------------------------ the legends
  // [name, season, pos, games, fantasy points (per game x 17), actual points that season, {stat line}]. Kept on the server so every phone reads the same list.
  let L = null;
  const SLOTS = 9;
  const POSS = ['QB', 'RB', 'WR', 'TE', 'K', 'DEF'];
  // The stat bars for each position: [label, key, color]. Each bar fills to the best in the pool at that position.
  const BARS = {
    QB: [['PASS YDS', 'py', '#ffd400'], ['PASS TD', 'ptd', '#ff3b3b'], ['RUSH YDS', 'ry', '#38b6ff'], ['RUSH TD', 'rtd', '#3cff72']],
    RB: [['RUSH YDS', 'ry', '#38b6ff'], ['RUSH TD', 'rtd', '#3cff72'], ['CATCHES', 'rec', '#ff7ad9'], ['REC YDS', 'rcy', '#ffd400']],
    WR: [['CATCHES', 'rec', '#ff7ad9'], ['REC YDS', 'rcy', '#ffd400'], ['REC TD', 'rctd', '#ff3b3b']],
    TE: [['CATCHES', 'rec', '#ff7ad9'], ['REC YDS', 'rcy', '#ffd400'], ['REC TD', 'rctd', '#ff3b3b']],
    K: [['FG MADE', 'fg', '#ffd400'], ['40-49 FG', 'f40', '#38b6ff'], ['50+ FG', 'f50', '#ff3b3b'], ['XP', 'xp', '#3cff72']],
    DEF: [['SACKS', 'sk', '#ff3b3b'], ['INTS', 'int', '#38b6ff'], ['FUM REC', 'fl', '#ffd400'], ['DEF TD', 'td', '#3cff72']],
  };
  let MAX = {};
  async function loadLegends() {
    if (L) return;
    const list = await rpc('fb_legends', {});
    MAX = {}; list.forEach((l) => { const m = (MAX[l[2]] ||= {}); Object.entries(l[6]).forEach(([k, v]) => { m[k] = Math.max(m[k] || 0, v); }); });
    L = list; regions = {}; render();
  }

  // ------------------------------------------------------------------ state + sync
  let S = null; let code = store.get('code'); let offset = 0;
  let busy = false; let again = false; let offline = false; let channel = null;
  let openLobby = null; let showRos = false; let showBoard = false; let openPick = null;
  let pressed = null; let priceAt = 0; let lastPrice = null;

  const now = () => Date.now() + offset;
  const me = () => (S && S.players.find((p) => p.id === S.me)) || null;
  const TEAM = ['Red', 'Blue', 'Green', 'Yellow'];
  const seat = (i) => (S && S.players.find((p) => p.seat === i)) || { nickname: TEAM[i] || 'Team', money: 0, ros: [], open: SLOTS, max: 0, seat: i };
  const nSeats = () => (S && S.room.nseats) || 2;
  const seats = () => [...Array(nSeats()).keys()];
  const mySeat = () => { const m = me(); return m && m.seat !== null && m.seat !== undefined ? m.seat : -1; };
  const isHost = () => S && S.room.host_id === S.me;
  const col = (i) => ['var(--r)', 'var(--b)', 'var(--g)', 'var(--y)'][i] || '#555';
  const names = (list) => { const n = list.map((i) => esc(seat(i).nickname)); return n.length <= 1 ? n.join('') : n.slice(0, -1).join(', ') + ' and ' + n[n.length - 1]; };

  let wake = 0;
  function accept(state) {
    if (S && state.room.id === S.room.id && state.room.version < S.room.version) return;
    if (state.room.phase === 'closed') { leaveLocal(); toast('The host left, so that game closed.'); return; }
    const prev = S;
    S = state; offset = state.now - Date.now();
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    if (window.GNSay) window.GNSay('fb', state, token);
    if (S.room.phase !== 'auction') { showRos = false; showBoard = false; }
    render(); react(prev, state);
    // check in with the server the moment the clock runs out, and when the "Sold!" moment is over
    clearTimeout(wake);
    const r = S.room; let at = 0;
    if (r.phase === 'auction' && r.sold) at = r.sold_at + 1650;
    else if (r.phase === 'auction' && r.lead >= 0 && r.ends_at) at = r.ends_at + 150;
    else if (r.phase === 'done' && r.closes_at) at = r.closes_at + 150;
    if (at) wake = setTimeout(refresh, Math.max(120, at - now()));
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try { accept(await rpc('fb_get_state', { p_code: code, p_token: token })); setOffline(false); }
    catch (e) { if (/not in this lobby|no longer exists|game closed/i.test(e.message)) { leaveLocal(); toast(e.message); } else setOffline(true); }
    finally { busy = false; if (again) { again = false; refresh(); } }
  }
  function setOffline(v) { if (offline !== v) { offline = v; document.body.classList.toggle('offline', v); } }
  function subscribe(roomId) {
    if (!sb || (channel && channel.roomId === roomId)) return;
    if (channel) sb.removeChannel(channel);
    channel = sb.channel('fb-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'fb_pings', filter: `room_id=eq.${roomId}` }, refresh)
      .subscribe();
    channel.roomId = roomId;
  }
  function leaveLocal() {
    if (channel && sb) { sb.removeChannel(channel); channel = null; }
    clearTimeout(wake); S = null; code = null; store.set('code', null); regions = {}; lastScreen = ''; render();
  }
  setInterval(refresh, 2500);
  setInterval(() => { const el = document.querySelector('[data-closes]'); if (el && S && S.room.closes_at) el.textContent = Math.max(0, Math.ceil((S.room.closes_at - now()) / 1000)); }, 250);
  document.addEventListener('visibilitychange', () => { if (!document.hidden) refresh(); });
  window.addEventListener('online', refresh);

  async function act(fn, args = {}, btn) {
    if (btn) btn.disabled = true;
    try { accept(await rpc(fn, { p_code: code, p_token: token, ...args })); return true; }
    catch (e) { toast(e.message); refresh(); return false; }
    finally { if (btn && btn.isConnected) btn.disabled = false; }
  }

  // "BIDDING WAR!": once per legend, when at least two people have traded 3 or more bids on him.
  // A phone can miss a bid in between, so it goes by what it can see: the lead has changed hands at least twice,
  // between at least two people, and the bid is $3 or more (each bid adds at least $1, so that's 3+ bids).
  let war = { pick: null, changes: 0, who: new Set(), shown: false };
  function warWatch(a, b) {
    if (war.pick !== b.pick) war = { pick: b.pick, changes: 0, who: new Set(), shown: false };
    if (a.pick === b.pick && a.lead >= 0) war.who.add(a.lead);
    if (b.lead >= 0) war.who.add(b.lead);
    if (b.lead !== a.lead) war.changes++;
    if (!war.shown && war.changes >= 2 && war.who.size >= 2 && b.bid >= 3) { war.shown = true; flash('BIDDING WAR!'); }
  }
  function flash(text) {
    const el = document.createElement('div'); el.className = 'callout'; el.textContent = text; el.setAttribute('aria-hidden', 'true');
    document.body.appendChild(el); setTimeout(() => el.remove(), 1700);
  }

  function react(prev, next) {
    if (!prev) return;
    const a = prev.room; const b = next.room;
    if (b.phase === 'auction' && b.bid !== a.bid && b.lead >= 0) { sfx.bid(); warWatch(a, b); }
    if (b.sold && !a.sold) { if (b.sold.who < 0) sfx.tap(); else if (b.sold.who === mySeat()) sfx.mine(); else sfx.theirs(); }
    if (a.phase !== b.phase) {
      if (b.phase === 'auction') sfx.deal();
      if (b.phase === 'done' && b.res) setTimeout(b.res.champ === mySeat() ? sfx.win : sfx.lose, 400);
    }
  }

  // ------------------------------------------------------------------ pictures
  // Arcade title screen header.
  const title = (sub) => `<div class="title"><div class="t1">17-0</div><div class="t2">AUCTION</div><div class="press">${sub}</div></div>`;

  const howHtml = () => `<ol class="how">
      <li><b>1</b><span>A legend comes up for auction. Anyone can open the bidding, from their own phone. Every team gets $25 for each player in the draft: $50 each with 2 players, $75 with 3, $100 with 4.</span></li>
      <li><b>2</b><span>Every bid restarts a 6-second clock. If nobody tops it before it runs out, the high bidder gets him.</span></li>
      <li><b>3</b><span>Fill 9 spots: QB, RB, WR, TE, three FLEX (any RB, WR or TE), K and DEF. You must keep $1 for each empty spot, so your max bid shrinks as you spend.</span></li>
      <li><b>4</b><span>Once every team is full, add up the fantasy points (PPR). Most points wins.</span></li>
    </ol>`;

  const ERAS = [['all', 'All-Time', 'Every decade'], ['new', 'New School', '2000 and later']];
  const eraCount = (id) => (L ? L.filter((l) => id === 'all' || l[1] >= 2000).length : 0);
  const eraName = () => (ERAS.find((e) => e[0] === (S && S.room.era)) || ERAS[0])[1];
  const modeName = () => eraName() + (S && S.room.fifty ? ' · Board of ' + boardSize() : '');
  // The Board holds 15 legends per player: 30 with 2, 45 with 3, 60 with 4.
  const boardSize = () => (S && S.room.board ? S.room.board.length : 15 * Math.max(2, Math.min(4, S ? (S.room.phase === 'lobby' ? S.players.filter((p) => !p.has_left).length : nSeats()) : 2)));
  const fiftyPick = () => `<h3 class="sub">Pool</h3><div class="eras">${[[false, 'Every legend', 'Anyone in the mode can come up'], [true, 'Board of ' + boardSize(), '15 random legends per player · last one drafting picks for $1']].map(([on, t, sub]) => `<button type="button" data-fifty="${on ? 1 : 0}" class="${!!S.room.fifty === on ? 'on' : ''}" ${isHost() ? '' : 'disabled'}>${t}<small>${sub}</small></button>`).join('')}</div>`;
  const eraPick = () => `<h3 class="sub">Mode</h3><div class="eras">${ERAS.map(([id, t, sub]) => `<button type="button" data-era="${id}" class="${(S.room.era || 'all') === id ? 'on' : ''}" ${isHost() ? '' : 'disabled'}>${t}<small>${sub}${eraCount(id) ? ' · ' + eraCount(id) + ' legends' : ''}</small></button>`).join('')}</div>`;

  const topbar = (right) => `<div class="top"><h1 class="logo">17<b>–</b>0 AUCTION</h1>${right}</div>`;

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `<div class="top"><a class="hub" href="../../" aria-label="Back to all games">← BACK</a></div><main class="wrap"><section class="hero">${window.GNBox()}<div class="hin"><div class="gn-sign"><h2>Fantasy football auction for 2–4</h2>
      <form id="menu-form" autocomplete="off">${nameField()}<button class="go" id="main-btn" type="submit">Create lobby</button></form>
      <p class="mut lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" type="button" hidden>Start a new lobby instead</button>
      </div>${howHtml()}</div></section></main>`;
  }
  function paintMenu() {
    const btn = $('#main-btn'); if (!btn) return;
    const info = $('#lobby-info'); const fresh = $('#fresh-btn');
    if (openLobby) {
      const n = openLobby.players.length;
      btn.textContent = openLobby.phase === 'auction' ? 'Join (draft in progress)' : 'Join lobby';
      info.textContent = `${openLobby.host || 'Someone'}'s lobby is open · ${n} player${n === 1 ? '' : 's'}: ${openLobby.players.join(', ')}`;
      fresh.hidden = false;
    } else { btn.textContent = 'Create lobby'; info.textContent = 'No lobby open yet. Create one and everyone else can join.'; fresh.hidden = true; }
  }
  async function checkLobby() {
    if (S) return openLobby;
    try { openLobby = await rpc('fb_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
      const state = lobby ? await rpc('fb_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('fb_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }

  // ------------------------------------------------------------------ screens
  const leaveBtn = '<button id="leaveBtn" type="button" data-act="leave">Leave</button>';

  function lobbyHtml() {
    const ps = S.players.filter((p) => !p.has_left);
    const n = Math.min(ps.length, 4);
    const slot = (i) => { const p = ps[i]; return `<div class="nm${p ? '' : ' empty'}" style="--c:${col(i)}">${p && p.id === S.room.host_id ? '<span class="tag">HOST</span>' : ''}
      ${p ? `<span class="face"></span><span class="who">${esc(p.nickname)}</span>` : '<span class="face open">?</span><span class="waiting">OPEN</span>'}
      <label>${TEAM[i]}${p && p.id === S.me ? ' · YOU' : ''}${p && !p.connected ? ' · AWAY' : ''}</label></div>`; };
    const ready = ps.length >= 2 && ps.every((p) => p.connected);
    return `<div class="top">${leaveBtn}</div><main class="wrap"><section class="hero">${window.GNBox()}<div class="hin"><h2>${ps.length >= 2 ? `Ready to draft · ${n} teams` : 'Waiting for players'}</h2>
      <div class="names">${[0, 1, 2, 3].map(slot).join('')}</div>
      <p class="mut center money">${ps.length >= 2 ? `${n} players · $${25 * n} each` : '$25 a team for every player · up to 4'}</p>
      ${eraPick()}
      ${fiftyPick()}
      ${isHost() ? `<button class="go" type="button" data-act="start" ${ready ? '' : 'disabled'}>Start the draft</button>
        ${ps.length < 4 ? '<p class="mut center">Everyone else opens Game Night, picks 17-0 Auction and taps Join.</p>' : ''}`
        : `<p class="mut center">Waiting for ${esc((S.players.find((p) => p.id === S.room.host_id) || {}).nickname || 'the host')} to start the draft…</p>`}
      ${howHtml()}</div></section></main>`;
  }

  // Each block is a tenth of the best in the pool at that position; the bar fills to the exact number, partial blocks included.
  const num = (v) => (Number.isInteger(v) ? v.toLocaleString('en-US') : Number(v).toFixed(1));
  const stat = (k, v, m, c) => { const f = v == null || !m ? 0 : Math.max(0, Math.min(10, v / m * 10)); return `<div class="sr${v == null ? ' na' : ''}" style="--c:${c}"><span>${k}</span><div class="blk">${Array.from({ length: 10 }, (_, j) => { const x = Math.max(0, Math.min(1, f - j)); return x >= 1 ? '<i class="on"></i>' : x > 0 ? `<i class="pt" style="--f:${(x * 100).toFixed(0)}%"></i>` : '<i></i>'; }).join('')}</div><span class="v">${v == null ? 'N/A' : num(v)}</span></div>`; };
  const bars = (p) => (BARS[p[2]] || []).map(([k, key, c]) => stat(k, p[6][key], (MAX[p[2]] || {})[key], c)).join('');
  // The points line under the name: fantasy points over 17 games, and what he actually scored if the season was a different length.
  // Fantasy points stay hidden until the final screen (knowing them turns the draft into a math problem): just the games played.
  const ptsLine = (p) => `<p class="gms">${p[3]} games${p[3] !== 17 ? ' · counted over 17' : ''}</p>`;
  const extra = (p) => (p[2] === 'DEF' ? `<p class="estn">${p[6].pa} points allowed a game</p>` : p[2] === 'QB' ? `<p class="estn">${p[6].int} interceptions</p>` : '');

  const skips = () => (S.room.skips || []);
  const posOf = (id) => (L && L[id] ? L[id][2] : null);
  const upPos = () => (S.room.up != null ? posOf(S.room.up) : null);
  const nPos = (i, pos) => seat(i).ros.filter((x) => posOf(x.id) === pos).length;
  const FLEXP = ['RB', 'WR', 'TE'];
  const flexUsed = (i) => FLEXP.reduce((t, q) => t + Math.max(0, nPos(i, q) - 1), 0);
  // A spot that fits: QB, K and DEF one each; RB, WR and TE their own spot, then the three FLEX spots.
  const fits = (i, pos) => seat(i).open > 0 && !!pos && (['QB', 'K', 'DEF'].includes(pos) ? nPos(i, pos) === 0 : nPos(i, pos) === 0 || flexUsed(i) < 3);
  // An extra RB, WR or TE only while enough are left for every team that has none yet (same rule as the server).
  const avail = (pos) => { const tk = takenBy(); return L.filter((l, id) => l[2] === pos && (S.room.era !== 'new' || l[1] >= 2000) && (!S.room.board || S.room.board.includes(id)) && !tk[id]).length; };
  const lacking = (pos) => seats().filter((i) => nPos(i, pos) === 0).length;
  const enoughLeft = (i, pos) => !FLEXP.includes(pos) || nPos(i, pos) === 0 || avail(pos) - 1 >= lacking(pos);
  const canFit = (i, pos) => fits(i, pos) && enoughLeft(i, pos);
  const canTake = (i) => !!L && canFit(i, upPos());
  const whyNot = (i, pos) => (fits(i, pos) ? `Every team needs a ${pos} · can't take an extra` : `No spot left for a ${pos}`);
  const stillDrafting = () => seats().filter((i) => seat(i).open > 0);
  const drafting = () => seats().filter(canTake);
  const othersDrafting = () => { const ms = mySeat(); return drafting().filter((i) => i !== ms); };
  const onlyMe = () => { const ms = mySeat(); return ms >= 0 && canTake(ms) && othersDrafting().length === 0 && stillDrafting().length > 1; };
  const othersSkipped = () => { const o = othersDrafting(); return (mySeat() >= 0 && o.length > 0 && o.every((i) => skips().includes(i))) || onlyMe(); };
  const iSkipped = () => { const ms = mySeat(); return ms >= 0 && skips().includes(ms); };
  const soloLeft = () => { const ms = mySeat(); return !S.room.fifty && ms >= 0 && seat(ms).open > 0 && stillDrafting().length === 1 ? Math.max(0, 1 - (S.room.solo_skips || 0)) : -1; };
  function skipLine() {
    const ms = mySeat(); const solo = soloLeft();
    const others = seats().filter((i) => i !== ms);
    if (solo >= 0) return `${others.length === 1 ? esc(seat(others[0]).nickname) + '\'s team is' : 'Every other team is'} full · ${solo ? '1 skip left' : 'no skips left'}`;
    if (picking()) return '';
    if (ms >= 0 && seat(ms).open > 0 && !canTake(ms)) return whyNot(ms, upPos());
    if (onlyMe()) return `Nobody else has room for a ${upPos()} · take him for $1 or skip`;
    if (ms < 0 || !skips().length) return '';
    if (othersSkipped()) return `${othersDrafting().length === 1 ? names(othersDrafting()) : 'Everyone else'} skipped · take him for $1 or skip too`;
    const waiting = othersDrafting().filter((i) => !skips().includes(i));
    if (iSkipped()) return `You skipped · waiting on ${names(waiting)}`;
    return `${names(skips())} skipped`;
  }
  const totalPicks = () => SLOTS * nSeats();

  function cardHtml() {
    const r = S.room; const p = L ? L[r.up] : null; const lead = r.lead;
    if (!p) return '<section class="pc"><h2>Loading…</h2></section>';
    const picks = seats().reduce((t, i) => t + seat(i).ros.length, 0) + 1;
    return `<section class="pc"><div class="hd"><h2>${esc(p[0])}</h2><span class="yr"><b class="pos">${esc(p[2])}</b>${p[1]}</span></div>
      ${ptsLine(p)}<div class="sts">${bars(p)}</div>${extra(p)}
      <div class="block ${lead >= 0 ? 'l' + lead : ''}">
        <svg class="ring" viewBox="0 0 80 80" aria-hidden="true"><circle cx="40" cy="40" r="34" stroke="#ffffff33"/><circle id="clk" cx="40" cy="40" r="34" stroke="#fff" stroke-dasharray="213.6" stroke-dashoffset="${lead >= 0 ? 0 : 213.6}" transform="rotate(-90 40 40)"/></svg>
        <div class="bi"><div class="px">${lead >= 0 ? '$' + r.bid + ' ' + esc(seat(lead).nickname).toUpperCase() : 'NO BIDS'}</div><small id="clkt">${lead >= 0 ? 'Going…' : skipLine() || modeName() + ' · pick ' + picks + ' of ' + totalPicks()}</small></div>
      </div></section>`;
  }

  // A team's 9 spots in lineup order: QB, RB, WR, TE, FLEX x3, K, DEF. Each player goes in his own spot first, extras in FLEX.
  const SLOT_NAMES = ['QB', 'RB', 'WR', 'TE', 'FLEX', 'FLEX', 'FLEX', 'K', 'DEF'];
  function lineup(ros) {
    const out = Array(SLOTS).fill(null); const flex = [4, 5, 6];
    ros.forEach((x) => {
      const ps = posOf(x.id); const k = SLOT_NAMES.indexOf(ps);
      if (k >= 0 && !out[k]) out[k] = x; else { const f = flex.find((j) => !out[j]); if (f !== undefined) out[f] = x; }
    });
    return out;
  }
  // Your own panel has the bid buttons. One box per roster spot, lit up once it's filled.
  function pipsHtml(i) {
    const lu = lineup(seat(i).ros);
    return SLOT_NAMES.map((nm, k) => { const x = lu[k]; return `<span class="${x ? 'on' : ''}"><b>${k >= 4 && k <= 6 && x ? esc(posOf(x.id)) : nm}</b><i></i></span>`; }).join('');
  }

  function teamHtml(i, small) {
    const r = S.room; const t = seat(i); const mine = i === mySeat();
    const o = t.open; const m = t.max; const lead = r.lead === i; const blocked = o > 0 && !canTake(i) && !picking(); const canTop = o > 0 && m > r.bid && !blocked;
    const cap = o <= 0 ? 'Roster full' : picking() ? 'Picking from the board' : blocked ? whyNot(i, upPos()) : lead ? 'Leading' : !canTop ? 'Can\'t go higher' : `Max bid $${m}`;
    let pad = '';
    if (mine) {
      const ok = !r.sold && !lead && canTop && !picking(); const nb = (n) => Math.min(r.bid + n, m);
      let prev = r.bid;
      if (ok && othersSkipped()) pad = `<div class="pad"><button type="button" class="one" data-bid="1" style="background:${col(i)}">Take him · $1</button></div>`;
      else pad = `<div class="pad">${[[1, ''], [2, ''], [5, ''], [0, 'All in ']].map(([n, lab]) => {
        const a = n ? nb(n) : m; const on = ok && a > prev; if (on) prev = a;
        return `<button type="button" data-bid="${a}" style="background:${col(i)}" ${on ? '' : 'disabled'}>${on ? lab + '$' + a : (n ? '+$' + n : 'All in')}</button>`;
      }).join('')}</div>`;
    } else {
      const what = t.connected === false ? 'Not connected' : blocked ? '' : !r.sold && r.bid === 0 && skips().includes(i) ? 'Skipped this one' : (r.sellnow || []).includes(i) ? 'Tapped Sold now' : small ? '' : 'Bidding on their phone';
      pad = small ? (what ? `<div class="cap st">${what}</div>` : '') : `<div class="rival">${what}</div>`;
    }
    return `<div class="tp ${mine ? 'mine' : ''}${small ? ' small' : ''}" style="border-top-color:${col(i)}"><div class="th"><span class="face"></span><h3 class="who">${esc(t.nickname)}</h3><span class="num">$${t.money}</span></div>
      <div class="pips lab nine">${pipsHtml(i)}</div>
      <div class="cap">${mine ? 'You · ' : ''}${cap}</div>${pad}</div>`;
  }

  // Board: once every other team is full, the last one drafting picks from what's left for $1.
  const picking = () => !!S.room.fifty && !!S.room.board && stillDrafting().length === 1;
  const takenBy = () => { const m = {}; S.players.forEach((p) => p.seat != null && p.ros.forEach((x) => { m[x.id] = { seat: p.seat, price: x.price }; })); return m; };
  const statLine = (id) => {
    const p = L[id]; const s = p[6];
    if (p[2] === 'QB') return `${num(s.py)} pass yds · ${s.ptd} TD`;
    if (p[2] === 'RB') return `${num(s.ry)} rush yds · ${s.rec} catches`;
    if (p[2] === 'K') return `${s.fg} FG · ${s.f50} from 50+`;
    if (p[2] === 'DEF') return `${s.sk} sacks · ${s.int + s.fl} takeaways`;
    return `${s.rec} catches · ${num(s.rcy)} yds`;
  };
  const byBest = (a, b) => POSS.indexOf(posOf(a)) - POSS.indexOf(posOf(b)) || L[a][0].localeCompare(L[b][0]);
  function pickHtml() {
    const who = stillDrafting()[0]; const mine = who === mySeat(); const tk = takenBy();
    const left = S.room.board.filter((id) => !tk[id]).sort((a, b) => (canFit(who, posOf(a)) ? 0 : 1) - (canFit(who, posOf(b)) ? 0 : 1) || byBest(a, b));
    if (!mine) return `<section class="pc picking"><h2>BOARD</h2><p class="pk-note">Everyone else is full. <span class="who">${esc(seat(who).nickname)}</span> is picking from the board for $1 each.</p></section>`;
    return `<section class="pc picking"><h2>PICK FROM THE BOARD</h2><p class="pk-note">Everyone else is full. Take anyone left for $1 each · ${seat(who).open} to go · tap a name for his stats</p>
      <ul class="pk">${left.map((id) => { const no = !canFit(who, posOf(id)); const p = L[id]; const open = openPick === id; return `<li class="${no ? 'no' : ''}${open ? ' open' : ''}">
        <button type="button" class="pkrow" data-open="${id}" aria-expanded="${open}"><b class="pos">${esc(posOf(id) || '')}</b><span><strong>${esc(p[0])}</strong><small>${p[1]} · ${statLine(id)}</small></span><i class="chev">${open ? '▾' : '▸'}</i></button>
        <button type="button" data-pick="${id}" ${no || S.room.sold ? 'disabled' : ''}>${no ? 'No spot' : '$1'}</button>
        ${open ? `<div class="pkx">${ptsLine(p)}<div class="sts">${bars(p)}</div>${extra(p)}</div>` : ''}</li>`; }).join('')}</ul></section>`;
  }
  function boardHtml() {
    const tk = takenBy();
    const ids = [...S.room.board].sort((a, b) => (tk[a] ? 1 : 0) - (tk[b] ? 1 : 0) || byBest(a, b));
    const left = ids.filter((id) => !tk[id]).length;
    return `<div class="ov"><div style="border-top-color:var(--ball)"><h2>BOARD</h2><p class="mut">${left} of ${S.room.board.length} still on the board</p>
      <ul class="bd">${ids.map((id) => `<li class="${tk[id] ? 'gone' : ''}"><b class="pos">${esc(posOf(id) || '')}</b><span>${esc(L[id][0])}<small>${L[id][1]} · ${statLine(id)}</small></span>${tk[id] ? `<em style="background:${col(tk[id].seat)}"><span class="who">${esc(seat(tk[id].seat).nickname)}</span> $${tk[id].price}</em>` : ''}</li>`).join('')}</ul>
      <button type="button" class="close" data-act="closeboard">Back to the draft</button></div></div>`;
  }

  // The scoreboard: every team's money, roster spots and what they're up to.
  function scoreboardHtml() {
    const r = S.room; const picks = seats().reduce((t, i) => t + seat(i).ros.length, 0);
    const tile = (i) => {
      const t = seat(i);
      const st = t.connected === false ? 'AWAY' : t.open <= 0 ? 'FULL' : picking() ? 'PICKING' : r.lead === i && !r.sold ? 'LEADS' : !r.sold && r.bid === 0 && skips().includes(i) ? 'SKIPPED'
        : (r.sellnow || []).includes(i) ? 'SOLD NOW ✓' : L && !canTake(i) ? 'NO ' + upPos() + ' SPOT' : '';
      const dots = Array.from({ length: SLOTS }, (_, k) => `<i class="${k < t.ros.length ? 'on' : ''}"></i>`).join('');
      return `<div class="tm${i === mySeat() ? ' me' : ''}${r.lead === i && !r.sold ? ' lead' : ''}" style="--c:${col(i)}"><span class="face"></span><b class="who">${esc(t.nickname)}</b><span class="m">$${t.money}</span><span class="dots">${dots}</span><span class="st">${st}</span></div>`;
    };
    return `<section class="sb"><div class="row" style="--n:${nSeats()}">${seats().map(tile).join('')}</div><div class="led">PICK ${Math.min(picks + 1, totalPicks())} OF ${totalPicks()}${r.fifty ? ' · BOARD OF ' + boardSize() : ''}</div></section>`;
  }

  const rosterList = (i) => { const lu = lineup(seat(i).ros); return lu.map((x, k) => (x ? `<li><span><small class="pp">${SLOT_NAMES[k]}</small> ${esc(L[x.id][0])}</span><b>$${x.price}</b></li>` : '')).join(''); };

  function auctionHtml() {
    const r = S.room; const ms = mySeat(); const L0 = r.lead;
    const tapped = (r.sellnow || []).includes(ms);
    const sellOk = L0 >= 0 && !r.sold && ms >= 0 && ms !== L0 && !tapped;
    const teams = ms >= 0 ? `<div class="teams">${teamHtml(ms)}</div>` : '';
    const pk = picking() && L;
    return `${topbar(leaveBtn)}<main class="wrap">${scoreboardHtml()}${pk ? pickHtml() : cardHtml()}
      ${teams}
      <div class="acts${r.fifty ? ' four' : ''}"><button type="button" data-act="skip" ${pk || r.bid > 0 || r.sold || ms < 0 || iSkipped() || soloLeft() === 0 || (ms >= 0 && !canTake(ms)) ? 'disabled' : ''}>${soloLeft() >= 0 ? `Skip (${soloLeft()} left)` : iSkipped() ? 'Skipped' : othersSkipped() ? 'Skip too' : 'Skip'}</button><button type="button" data-act="ros">Rosters</button>${r.fifty ? '<button type="button" data-act="board">Board</button>' : ''}<button type="button" data-act="sellnow" ${sellOk ? '' : 'disabled'}>${tapped ? 'Sold now ✓' : 'Sold now'}</button></div>
      ${r.sold && L ? `<div class="ov"><div style="border-top-color:${col(r.sold.who)}"><h2>${r.sold.who < 0 ? 'SKIP' : 'SOLD!'}</h2><p>${esc(L[r.sold.id][0])}${r.sold.who < 0 ? '' : ' to ' + esc(seat(r.sold.who).nickname) + ' for $' + r.sold.price}</p></div></div>` : ''}
      ${showBoard && L && r.board ? boardHtml() : ''}
      ${showRos && L ? `<div class="ov"><div style="border-top-color:var(--ball)"><h2>ROSTERS</h2><div class="rl">${seats().map((i) => `<div><h4 style="color:${col(i)}">${esc(seat(i).nickname)}</h4><ul>${seat(i).ros.length ? rosterList(i) : '<li class="mut">No players yet</li>'}</ul></div>`).join('')}</div><p class="foot">Each legend is at his best fantasy season (PPR) from Pro-Football-Reference. Points are per game ×17, so 14- and 16-game seasons count the same as today's.</p><button type="button" class="close" data-act="closeros">Back to the draft</button></div></div>` : ''}
      <p class="foot outside">A legend only goes by when everyone with room for him skips. Once all but one have skipped, the last one can take him for $1. ${r.fifty ? 'When every other team is full, the last player drafting picks anyone left on the board for $1 each.' : 'When every other team is full, the last player drafting gets one skip for the rest of the draft, then each legend is his for $1.'} "Sold now" ends the clock early once everyone who's been outbid taps it. Positions nobody has room for don't come up, and when only one team has room for a position, that team can take him for $1 or skip. You can't take an extra RB, WR or TE for FLEX if it would leave another team without one.</p></main>`;
  }

  function doneHtml() {
    const R = S.room.res; const c = R.champ; const mx = Math.max(...R.sc);
    const nm = (i) => esc(seat(i).nickname);
    const place = (i) => R.seeds.indexOf(i) + 1;
    const pts = (v) => Number(v).toLocaleString('en-US', { minimumFractionDigits: 1, maximumFractionDigits: 1 });
    const tie = R.seeds.length > 1 && Number(R.sc[R.seeds[0]]) === Number(R.sc[R.seeds[1]]);
    const card = (i) => { const lu = lineup(seat(i).ros); return `<div class="tc" style="border-top-color:${col(i)}"><h3><span class="who">${nm(i)}</span></h3>
        <div class="num">${pts(R.sc[i])}</div><div class="mut">points · ${['1st', '2nd', '3rd', '4th'][place(i) - 1]} place</div>
        <div class="rb"><i style="width:${(R.sc[i] / mx * 100).toFixed(0)}%;background:${col(i)}"></i></div>
        <ul>${lu.map((x, k) => (x ? `<li><span><small class="pp">${SLOT_NAMES[k]}</small> ${esc(L ? L[x.id][0] : '')}</span><b>${L ? Number(L[x.id][4]).toFixed(1) : ''}<small class="pr">$${x.price}</small></b></li>` : '')).join('')}</ul>
        <div class="mut" style="margin-top:6px">$${seat(i).money} left over</div></div>`; };
    const trophy = `<svg class="troph" viewBox="0 0 24 24" aria-hidden="true" shape-rendering="crispEdges"><path fill="#ffd400" d="M6 2h12v2h3v5h-1v1h-1v1h-2v1h-1v1h-2v3h2v2h2v2H6v-2h2v-2h2v-3H8v-1H7v-1H5v-1H4V9H3V4h3zm-1 2v4h1V4zm13 0v4h1V4z"/><path fill="#c99a00" d="M15 3h2v8h-1v1h-2v1h-1v3h-1v-3h1v-1h2v-1h1V3zm1 14h2v2H8v-1h8z"/><rect x="5" y="20" width="14" height="3" fill="#7a4a1a"/><rect x="5" y="22" width="14" height="1" fill="#4a2a0a"/></svg>`;
    return `${topbar(leaveBtn)}<main class="wrap"><section class="champ" style="--c:${col(c)}"><h2>CHAMPS!</h2>${trophy}
      <div class="win"><span class="face"></span><span class="who">${nm(c)}</span></div>
      <div class="rec">MOST POINTS · ${pts(R.sc[c])}</div><div class="sub2">${tie ? 'Tied on points: won the coin flip · ' : ''}${modeName()}</div></section>
      <section class="hs"><h3>FINAL STANDINGS</h3><div class="ln hd"><span></span><span></span><span>POINTS</span></div>
        ${R.seeds.map((i, k) => `<div class="ln" style="--c:${col(i)}"><span>${['1ST', '2ND', '3RD', '4TH'][k]}</span><span class="nmx">${nm(i)}</span><span>${pts(R.sc[i])}</span></div>`).join('')}</section>
      <div class="res">${R.seeds.map(card).join('')}</div>
      <p class="foot">Team score = every player's fantasy points (PPR) added up. Points are per game ×17, so 14- and 16-game seasons count the same as today's. Kickers: 3 per field goal under 40 yards, 4 from 40-49, 5 from 50+, 1 per extra point. Defenses: 1 per sack, 2 per interception or fumble recovery, 6 per defensive TD, 2 per safety, plus a bonus for points allowed.</p>
      ${S.room.closes_at ? `<p class="closing">${esc((S.players.find((p) => p.id === S.room.host_id) || {}).nickname || 'The host')} left · this game closes in <b data-closes>${Math.max(0, Math.ceil((S.room.closes_at - now()) / 1000))}</b>s unless someone taps Rematch</p>` : ''}
      <button class="again" type="button" data-act="start">Rematch</button>
      ${isHost() ? '<button class="again ghost" type="button" data-act="lobby">Back to lobby</button>' : ''}</main>`;
  }

  // ------------------------------------------------------------------ render
  let regions = {}; let lastScreen = '';
  let newScreen = false;
  function screen(name) { if (lastScreen !== name) { lastScreen = name; regions = {}; newScreen = true; window.scrollTo(0, 0); } }
  // Redrawing the screen keeps where you were scrolled: the page and the scrolling lists (the $1 pick list, the Board).
  function paint(html) {
    if (regions.main === html) return;
    const keep = newScreen ? [] : [...app.querySelectorAll('.pk, .bd, .ov > div')].map((el) => el.scrollTop);
    const y = newScreen ? 0 : window.scrollY; newScreen = false;
    regions.main = html; app.innerHTML = html;
    app.querySelectorAll('.pk, .bd, .ov > div').forEach((el, k) => { if (keep[k]) el.scrollTop = keep[k]; });
    if (window.scrollY !== y) window.scrollTo(0, y);
  }

  function drawClock() {
    const c = document.getElementById('clk'); if (!c || !S || S.room.phase !== 'auction' || S.room.lead < 0 || S.room.sold || !S.room.ends_at) return;
    const left = Math.max(0, S.room.ends_at - now()); const f = left / 6000;
    c.setAttribute('stroke-dashoffset', (213.6 * (1 - f)).toFixed(1));
    const t = document.getElementById('clkt'); if (t) t.textContent = left > 4000 ? 'Going…' : left > 2000 ? 'Going once…' : 'Going twice…';
  }
  setInterval(drawClock, 100);

  function render() {
    document.body.dataset.phase = S ? S.room.phase : 'menu';
    if (!S) {
      const first = lastScreen !== 'menu'; screen('menu'); paint(menuHtml() + `<!--${renaming}-->`);
      const f = $('#menu-form');
      if (f && !f.dataset.bound) { f.dataset.bound = '1'; f.addEventListener('submit', (ev) => { ev.preventDefault(); enter(false); }); }
      paintMenu(); if (first) checkLobby();
      return;
    }
    const ph = S.room.phase;
    loadLegends().catch(() => {});
    screen(ph);
    paint(ph === 'lobby' ? lobbyHtml() : ph === 'auction' ? auctionHtml() : doneHtml());
    notePrice();
    drawClock();
  }

  // ------------------------------------------------------------------ touch
  // The bid buttons show dollar amounts that change whenever someone bids. Remember what the button said when it was
  // pressed, and ignore a press that starts too soon after the price changed for anyone to have seen the new amounts.
  function notePrice() { const k = S && S.room.phase === 'auction' ? `${S.room.pick}:${S.room.bid}:${S.room.lead}` : null; if (k !== lastPrice) { lastPrice = k; priceAt = Date.now(); } }
  const onPress = (ev) => {
    const b = ev.target.closest && ev.target.closest('button[data-bid]'); if (!b) return;
    pressed = { bid: b.dataset.bid, at: Date.now(), tooSoon: Date.now() - priceAt < 250 };
  };
  app.addEventListener('pointerdown', onPress, true);
  app.addEventListener('touchstart', onPress, { capture: true, passive: true });
  app.addEventListener('click', (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled || (b.form && b.type === 'submit')) return;
    const ds = b.dataset;
    if (ds.era) { sfx.tap(); act('fb_set_era', { p_era: ds.era }, b); return; }
    if (ds.fifty) { sfx.tap(); act('fb_set_fifty', { p_on: ds.fifty === '1' }, b); return; }
    if (ds.pick) { sfx.tap(); openPick = null; act('fb_pick', { p_legend: Number(ds.pick) }, b); return; }
    if (ds.open) { sfx.tap(); openPick = openPick === Number(ds.open) ? null : Number(ds.open); regions = {}; render(); return; }
    if (ds.bid) {
      // Bid what was on the button when the finger went down, even if a new bid redrew the buttons under it.
      const p = pressed && Date.now() - pressed.at < 1500 ? pressed : null; pressed = null;
      if (p && p.tooSoon) { toast('Price changed. Tap again.'); return; }
      sfx.tap(); act('fb_bid', { p_amount: Number(p ? p.bid : ds.bid) }, b); return;
    }
    switch (ds.act) {
      case 'start': sfx.tap(); act('fb_start_game', {}, b); break;
      case 'lobby': sfx.tap(); act('fb_back_to_lobby', {}, b); break;
      case 'skip': sfx.tap(); act('fb_skip', {}, b); break;
      case 'sellnow': sfx.tap(); act('fb_sell_now', {}, b); break;
      case 'ros': showRos = true; regions = {}; render(); break;
      case 'closeros': showRos = false; regions = {}; render(); break;
      case 'board': showBoard = true; regions = {}; render(); break;
      case 'closeboard': showBoard = false; regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'leave':
        if (ds.sure) { rpc('fb_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
        else { ds.sure = '1'; b.textContent = 'Leave?'; b.classList.add('danger'); setTimeout(() => { if (b.isConnected) { delete ds.sure; b.textContent = 'Leave'; b.classList.remove('danger'); } }, 2500); }
        break;
      default:
    }
  });

  // ------------------------------------------------------------------ boot
  render();
  if (code) checkLobby().then((lobby) => { if (lobby && lobby.code !== code) { code = null; store.set('code', null); return; } refresh(); });
})();
