/* 82-0 Auction: game client.
   Justin's auction draft for 2-4 players, each bidding from their own phone. The rules and the clock live
   in the database (supabase/auction/schema.sql) so both phones always agree; this file draws the card and the bids. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `auc${params.get('p')}_` : 'auc_';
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
    const { data, error } = await sb.rpc(fn, args);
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
  // [name, season, points, rebounds, assists, steals, blocks]. Kept on the server so both phones read the same list.
  let L = null;
  const MAXS = [50.4, 25.7, 14.5, 3.2, 4.5];
  const SLOTS = 5;
  async function loadLegends() { if (!L) { L = await rpc('auc_legends', {}); regions = {}; render(); } }

  // ------------------------------------------------------------------ state + sync
  let S = null; let code = store.get('code'); let offset = 0;
  let busy = false; let again = false; let offline = false; let channel = null;
  let openLobby = null; let showRos = false; let showBoard = false; let openPick = null;
  let pressed = null; let priceAt = 0; let lastPrice = null;

  const now = () => Date.now() + offset;
  const me = () => (S && S.players.find((p) => p.id === S.me)) || null;
  const TEAM = ['Red', 'Blue', 'Green', 'Yellow'];
  const seat = (i) => (S && S.players.find((p) => p.seat === i)) || { nickname: TEAM[i] || 'Team', money: 0, ros: [], open: 5, max: 0, seat: i };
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
    try { accept(await rpc('auc_get_state', { p_code: code, p_token: token })); setOffline(false); }
    catch (e) { if (/not in this lobby|no longer exists|game closed/i.test(e.message)) { leaveLocal(); toast(e.message); } else setOffline(true); }
    finally { busy = false; if (again) { again = false; refresh(); } }
  }
  function setOffline(v) { if (offline !== v) { offline = v; document.body.classList.toggle('offline', v); } }
  function subscribe(roomId) {
    if (!sb || (channel && channel.roomId === roomId)) return;
    if (channel) sb.removeChannel(channel);
    channel = sb.channel('auc-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'auc_pings', filter: `room_id=eq.${roomId}` }, refresh)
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
  const title = (sub) => `<div class="title"><div class="t1">82-0</div><div class="t2">AUCTION</div><div class="press">${sub}</div></div>`;

  const howHtml = () => `<ol class="how">
      <li><b>1</b><span>A legend comes up for auction. Anyone can open the bidding, from their own phone. Every team gets $10 for each player in the draft: $20 each with 2 players, $30 with 3, $40 with 4.</span></li>
      <li><b>2</b><span>Every bid restarts a 6-second clock. If nobody tops it before it runs out, the high bidder gets him.</span></li>
      <li><b>3</b><span>Jump bids are allowed. You must keep $1 for each empty spot, so your max bid shrinks as you spend.</span></li>
      <li><b>4</b><span>Once every team has 5, each plays an 82-game season. Best record is champ.</span></li>
    </ol>`;

  const ERAS = [['all', 'All-Time', 'Every decade'], ['new', 'New School', '2000-01 and later']];
  const eraCount = (id) => (L ? L.filter((l) => id === 'all' || l[1] >= '2000').length : 0);
  const eraName = () => (ERAS.find((e) => e[0] === (S && S.room.era)) || ERAS[0])[1];
  const POSS = ['PG', 'SG', 'SF', 'PF', 'C'];
  const modeName = () => eraName() + (S && S.room.five ? ' · Starting Five' : '') + (S && S.room.blind ? ' · Super Blind' : '') + (S && S.room.fifty ? ' · Board of ' + boardSize() : '');
  // The Board holds 15 legends per player: 30 with 2, 45 with 3, 60 with 4.
  const boardSize = () => (S && S.room.board ? S.room.board.length : 15 * Math.max(2, Math.min(4, S ? (S.room.phase === 'lobby' ? S.players.filter((p) => !p.has_left).length : nSeats()) : 2)));
  const fiftyPick = () => `<h3 class="sub">Pool</h3><div class="eras">${[[false, 'Every legend', 'Anyone in the mode can come up'], [true, 'Board of ' + boardSize(), '15 random legends per player · last one drafting picks for $1']].map(([on, t, sub]) => `<button type="button" data-fifty="${on ? 1 : 0}" class="${!!S.room.fifty === on ? 'on' : ''}" ${isHost() ? '' : 'disabled'}>${t}<small>${sub}</small></button>`).join('')}</div>`;
  const blindPick = () => `<h3 class="sub">Files</h3><div class="eras">${[[false, 'Open files', 'See every stat'], [true, 'Super Blind', 'One clue per legend · the rest is top secret']].map(([on, t, sub]) => `<button type="button" data-blind="${on ? 1 : 0}" class="${!!S.room.blind === on ? 'on' : ''}" ${isHost() ? '' : 'disabled'}>${t}<small>${sub}</small></button>`).join('')}</div>`;
  const fivePick = () => `<h3 class="sub">Variant</h3><div class="eras">${[[false, 'Any five', 'Draft anyone'], [true, 'Starting Five', 'One PG, SG, SF, PF and C']].map(([on, t, sub]) => `<button type="button" data-five="${on ? 1 : 0}" class="${!!S.room.five === on ? 'on' : ''}" ${isHost() ? '' : 'disabled'}>${t}<small>${sub}</small></button>`).join('')}</div>`;
  const eraPick = () => `<h3 class="sub">Mode</h3><div class="eras">${ERAS.map(([id, t, sub]) => `<button type="button" data-era="${id}" class="${(S.room.era || 'all') === id ? 'on' : ''}" ${isHost() ? '' : 'disabled'}>${t}<small>${sub}${eraCount(id) ? ' · ' + eraCount(id) + ' legends' : ''}</small></button>`).join('')}</div>`;

  const topbar = (right) => `<div class="top"><h1 class="logo">82<b>–</b>0 AUCTION</h1>${right}</div>`;

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `${topbar('<a class="hub" href="../../">← All games</a>')}<main class="wrap"><section class="hero">${title('LIVE DRAFT TONIGHT')}<div class="hin"><h2>Auction draft for 2–4</h2>
      <form id="menu-form" autocomplete="off">${nameField()}<button class="go" id="main-btn" type="submit">Create lobby</button></form>
      <p class="mut lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" type="button" hidden>Start a new lobby instead</button>
      ${howHtml()}</div></section></main>`;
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
    try { openLobby = await rpc('auc_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
      const state = lobby ? await rpc('auc_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('auc_create_room', { p_nickname: nickname, p_token: token });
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
    return `${topbar(leaveBtn)}<main class="wrap"><section class="hero">${title('STARTING LINEUPS')}<div class="hin"><h2>${ps.length >= 2 ? `Ready to draft · ${n} teams` : 'Waiting for players'}</h2>
      <div class="names">${[0, 1, 2, 3].map(slot).join('')}</div>
      <p class="mut center money">${ps.length >= 2 ? `${n} players · $${10 * n} each` : '$10 a team for every player · up to 4'}</p>
      ${eraPick()}
      ${fivePick()}
      ${blindPick()}
      ${fiftyPick()}
      ${isHost() ? `<button class="go" type="button" data-act="start" ${ready ? '' : 'disabled'}>Start the draft</button>
        ${ps.length < 4 ? '<p class="mut center">Everyone else opens Game Night, picks 82-0 Auction and taps Join.</p>' : ''}`
        : `<p class="mut center">Waiting for ${esc((S.players.find((p) => p.id === S.room.host_id) || {}).nickname || 'the host')} to start the draft…</p>`}
      ${howHtml()}</div></section></main>`;
  }

  // Each block is a tenth of the best ever; the bar fills to the exact number, partial blocks included.
  // Super Blind: each legend shows one clue (picked at random for the game, the same on every phone) until he's sold.
  const CLUES = [['SCORE', 2, '#ff3b3b'], ['BOARDS', 3, '#38b6ff'], ['PASS', 4, '#ffd400'], ['STEAL', 5, '#3cff72'], ['BLOCK', 6, '#ff7ad9'], ['HEIGHT', 9, '#ffffff']];
  const blind = () => !!(S && S.room.blind && S.room.clues);
  // Height always shows in Super Blind (small, next to the hidden name), so the one clue is always a stat.
  // Games started before this change could have height (5) as the clue: those use a stat picked from the player's id.
  const clueOf = (id) => { const k = S.room.clues[id] ?? 0; return k === 5 ? id % 5 : k; };
  const tinyHt = (id) => (ht(L[id]) ? `<small class="sht" aria-label="Height ${ht(L[id])}">${ht(L[id])}</small>` : '');
  const secret = (id) => blind() && !(takenBy()[id]);
  const inches = (h) => { const m = /^(\d+)-(\d+)$/.exec(h || ''); return m ? +m[1] * 12 + +m[2] : null; };
  const bars = (w) => `<span class="bar" style="width:${w}%"></span>`;
  const redact = (w) => `<span class="redact" aria-label="classified">${bars(w)}</span>`;
  function clueRow(id) {
    const p = L[id]; const k = clueOf(id); const [lab, ix, c] = CLUES[k];
    if (k === 5) { const i = inches(p[9]); const f = i == null ? 0 : Math.max(0, Math.min(10, (i - 66) / (91 - 66) * 10));
      return `<div class="sr" style="--c:${c}"><span>${lab}</span><div class="blk">${Array.from({ length: 10 }, (_, j) => { const x = Math.max(0, Math.min(1, f - j)); return x >= 1 ? '<i class="on"></i>' : x > 0 ? `<i class="pt" style="--f:${(x * 100).toFixed(0)}%"></i>` : '<i></i>'; }).join('')}</div><span class="v">${ht(p) || 'N/A'}</span></div>`; }
    return stat(lab, p[ix], MAXS[ix - 2], c, (k === 3 || k === 4) && p[8]);
  }
  // Super Blind lists can't be sorted by stats (that would give players away): by position (Starting Five only), then clue, then a shuffle.
  const secretOrder = (a, b) => (S.room.five ? POSS.indexOf(posOf(a)) - POSS.indexOf(posOf(b)) : 0) || (clueOf(a) - clueOf(b)) || ((a * 37) % 151) - ((b * 37) % 151);
  const clueText = (id) => { const p = L[id]; const k = clueOf(id); return k === 5 ? 'Height ' + (ht(p) || 'N/A') : `${(k >= 3 && p[8]) ? '~' : ''}${Number(p[CLUES[k][1]]).toFixed(1)} ${['pts', 'reb', 'ast', 'stl', 'blk'][k]}`; };
  // A classified card: every row blacked out except the clue.
  function secretSts(id) {
    const k = clueOf(id);
    return [0, 1, 2, 3, 4].map((j) => (j === k ? clueRow(id) : `<div class="sr x">${redact(100)}</div>`)).join('');
  }
  const stat = (k, v, m, c, est) => { const f = v == null ? 0 : Math.min(10, v / m * 10); return `<div class="sr${v == null ? ' na' : ''}" style="--c:${c}"><span>${k}</span><div class="blk">${Array.from({ length: 10 }, (_, j) => { const x = Math.max(0, Math.min(1, f - j)); return x >= 1 ? '<i class="on"></i>' : x > 0 ? `<i class="pt" style="--f:${(x * 100).toFixed(0)}%"></i>` : '<i></i>'; }).join('')}</div><span class="v">${v == null ? 'N/A' : (est ? '~' : '') + Number(v).toFixed(1)}</span></div>`; };

  const skips = () => (S.room.skips || []);
  const posOf = (id) => (L && L[id] ? L[id][7] : null);
  // Height as Basketball-Reference lists it ("6-6"), shown as 6'6".
  const ht = (p) => (p && p[9] ? p[9].replace('-', "'") + '"' : '');
  const upPos = () => (S.room.up != null ? posOf(S.room.up) : null);
  const hasPos = (i, pos) => !!pos && seat(i).ros.some((x) => posOf(x.id) === pos);
  // Who can take the legend up now: an empty spot, and in Starting Five nobody at his position yet.
  const canTake = (i) => seat(i).open > 0 && !(S.room.five && hasPos(i, upPos()));
  const stillDrafting = () => seats().filter((i) => seat(i).open > 0);
  const drafting = () => seats().filter(canTake);
  const othersDrafting = () => { const ms = mySeat(); return drafting().filter((i) => i !== ms); };
  const onlyMe = () => { const ms = mySeat(); return !!S.room.five && ms >= 0 && canTake(ms) && othersDrafting().length === 0 && stillDrafting().length > 1; };
  const othersSkipped = () => { const o = othersDrafting(); return (mySeat() >= 0 && o.length > 0 && o.every((i) => skips().includes(i))) || onlyMe(); };
  const iSkipped = () => { const ms = mySeat(); return ms >= 0 && skips().includes(ms); };
  const soloLeft = () => { const ms = mySeat(); return !S.room.fifty && ms >= 0 && seat(ms).open > 0 && stillDrafting().length === 1 ? Math.max(0, 1 - (S.room.solo_skips || 0)) : -1; };
  function skipLine() {
    const ms = mySeat(); const solo = soloLeft();
    const others = seats().filter((i) => i !== ms);
    if (solo >= 0) return `${others.length === 1 ? esc(seat(others[0]).nickname) + '\'s team is' : 'Every other team is'} full · ${solo ? '1 skip left' : 'no skips left'}`;
    if (picking()) return '';
    if (ms >= 0 && seat(ms).open > 0 && !canTake(ms)) return `You already have a ${upPos()}`;
    if (onlyMe()) return `Nobody else needs a ${upPos()} · take him for $1 or skip`;
    if (ms < 0 || !skips().length) return '';
    if (othersSkipped()) return `${othersDrafting().length === 1 ? names(othersDrafting()) : 'Everyone else'} skipped · take him for $1 or skip too`;
    const waiting = othersDrafting().filter((i) => !skips().includes(i));
    if (iSkipped()) return `You skipped · waiting on ${names(waiting)}`;
    return `${names(skips())} skipped`;
  }

  function cardHtml() {
    const r = S.room; const p = L ? L[r.up] : null; const lead = r.lead;
    if (!p) return '<section class="pc"><h2>Loading…</h2></section>';
    const picks = seats().reduce((t, i) => t + seat(i).ros.length, 0) + 1;
    const sec = blind();
    return `<section class="pc${sec ? ' secret' : ''}">${sec ? '<div class="stamp" aria-hidden="true">TOP SECRET</div>' : ''}<div class="hd">${sec ? `<h2 class="x" aria-label="Classified legend">${redact(78)}${tinyHt(r.up)}</h2><span class="yr">${S.room.five && p[7] ? `<b class="pos">${esc(p[7])}</b>` : ''}${redact(100)}</span>` : `<h2>${esc(p[0])}</h2><span class="yr">${p[7] ? `<b class="pos">${esc(p[7])}</b>` : ''}${ht(p) ? `<b class="ht">${ht(p)}</b>` : ''}${esc(p[1].replace('-', '–'))}</span>`}</div>
      ${sec ? `<div class="sts">${secretSts(r.up)}</div><p class="estn">One clue. The rest is classified until he's sold.</p>` : `<div class="sts">${stat('SCORE', p[2], MAXS[0], '#ff3b3b')}${stat('BOARDS', p[3], MAXS[1], '#38b6ff')}${stat('PASS', p[4], MAXS[2], '#ffd400')}${stat('STEAL', p[5], MAXS[3], '#3cff72', p[8])}${stat('BLOCK', p[6], MAXS[4], '#ff7ad9', p[8])}</div>${p[8] ? '<p class="estn">~ Steals and blocks weren\'t tracked yet: estimated</p>' : ''}`}
      <div class="block ${lead >= 0 ? 'l' + lead : ''}">
        <svg class="ring" viewBox="0 0 80 80" aria-hidden="true"><circle cx="40" cy="40" r="34" stroke="#ffffff33"/><circle id="clk" cx="40" cy="40" r="34" stroke="#fff" stroke-dasharray="213.6" stroke-dashoffset="${lead >= 0 ? 0 : 213.6}" transform="rotate(-90 40 40)"/></svg>
        <div class="bi"><div class="px">${lead >= 0 ? '$' + r.bid + ' ' + esc(seat(lead).nickname).toUpperCase() : 'NO BIDS'}</div><small id="clkt">${lead >= 0 ? 'Going…' : skipLine() || modeName() + ' · pick ' + picks + ' of ' + 5 * nSeats()}</small></div>
      </div></section>`;
  }

  // Your own panel has the bid buttons; your rival's shows what they have and can spend.
  // One bar per roster spot with the position on top. Starting Five: PG SG SF PF C, filled when you have one.
  function pipsHtml(i) {
    const t = seat(i);
    if (S.room.five) return POSS.map((p) => { const on = hasPos(i, p); return `<span class="${on ? 'on' : ''}"><b>${p}</b><i style="${on ? 'background:' + col(i) : ''}"></i></span>`; }).join('');
    return Array.from({ length: SLOTS }, (_, k) => { const x = t.ros[k]; return `<span class="${x ? 'on' : ''}"><b>${x ? esc(posOf(x.id) || '') : ''}</b><i style="${x ? 'background:' + col(i) : ''}"></i></span>`; }).join('');
  }

  function teamHtml(i, small) {
    const r = S.room; const t = seat(i); const mine = i === mySeat();
    const o = t.open; const m = t.max; const lead = r.lead === i; const blocked = o > 0 && !canTake(i) && !picking(); const canTop = o > 0 && m > r.bid && !blocked;
    const cap = o <= 0 ? 'Roster full' : picking() ? 'Picking from the board' : blocked ? `Has a ${upPos()}` : lead ? 'Leading' : !canTop ? 'Can\'t go higher' : `Max bid $${m}`;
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
      <div class="pips lab">${pipsHtml(i)}</div>
      <div class="cap">${mine ? 'You · ' : ''}${cap}</div>${pad}</div>`;
  }

  // Board: once every other team is full, the last one drafting picks from what's left for $1.
  const picking = () => !!S.room.fifty && !!S.room.board && stillDrafting().length === 1;
  const takenBy = () => { const m = {}; S.players.forEach((p) => p.seat != null && p.ros.forEach((x) => { m[x.id] = { seat: p.seat, price: x.price }; })); return m; };
  const statLine = (id) => { const p = L[id]; return `${p[2].toFixed(1)} pts · ${p[3].toFixed(1)} reb · ${p[4].toFixed(1)} ast`; };
  function pickHtml() {
    const who = stillDrafting()[0]; const mine = who === mySeat(); const tk = takenBy();
    const left = S.room.board.filter((id) => !tk[id]).sort(blind() ? secretOrder : (a, b) => POSS.indexOf(posOf(a)) - POSS.indexOf(posOf(b)) || L[b][2] - L[a][2]);
    if (!mine) return `<section class="pc picking"><h2>BOARD</h2><p class="pk-note">Everyone else is full. <span class="who">${esc(seat(who).nickname)}</span> is picking from the board for $1 each.</p></section>`;
    return `<section class="pc picking"><h2>PICK FROM THE BOARD</h2><p class="pk-note">Everyone else is full. Take anyone left for $1 each · ${seat(who).open} to go · tap a name for his stats</p>
      <ul class="pk">${left.map((id) => { const no = S.room.five && hasPos(who, posOf(id)); const p = L[id]; const open = openPick === id; return `<li class="${no ? 'no' : ''}${open ? ' open' : ''}">
        <button type="button" class="pkrow" data-open="${id}" aria-expanded="${open}">${secret(id) ? (S.room.five ? `<b class="pos">${esc(posOf(id) || '')}</b>` : `<b class="pos x">?</b>`) + `<span><strong class="xn">${redact(60 + (id * 13) % 35)}${tinyHt(id)}</strong><small>${clueText(id)}</small></span>` : `<b class="pos">${esc(posOf(id) || '')}</b><span><strong>${esc(p[0])}</strong><small>${esc(p[1].replace('-', '–'))}${ht(p) ? ' · ' + ht(p) : ''} · ${statLine(id)}</small></span>`}<i class="chev">${open ? '▾' : '▸'}</i></button>
        <button type="button" data-pick="${id}" ${no || S.room.sold ? 'disabled' : ''}>${no ? 'Have a ' + esc(posOf(id)) : '$1'}</button>
        ${open && secret(id) ? `<div class="pkx"><div class="sts">${secretSts(id)}</div></div>` : ''}${open && !secret(id) ? `<div class="pkx"><div class="sts">${stat('SCORE', p[2], MAXS[0], '#ff3b3b')}${stat('BOARDS', p[3], MAXS[1], '#38b6ff')}${stat('PASS', p[4], MAXS[2], '#ffd400')}${stat('STEAL', p[5], MAXS[3], '#3cff72', p[8])}${stat('BLOCK', p[6], MAXS[4], '#ff7ad9', p[8])}</div>${p[8] ? '<p class="estn">~ Steals and blocks weren\'t tracked yet: estimated</p>' : ''}</div>` : ''}</li>`; }).join('')}</ul></section>`;
  }
  function boardHtml() {
    const tk = takenBy();
    const ids = [...S.room.board].sort((a, b) => (tk[a] ? 1 : 0) - (tk[b] ? 1 : 0) || (blind() && !tk[a] ? secretOrder(a, b) : POSS.indexOf(posOf(a)) - POSS.indexOf(posOf(b)) || L[b][2] - L[a][2]));
    const left = ids.filter((id) => !tk[id]).length;
    return `<div class="ov"><div style="border-top-color:var(--ball)"><h2>BOARD</h2><p class="mut">${left} of ${S.room.board.length} still on the board</p>
      <ul class="bd">${ids.map((id) => secret(id) ? `<li>${S.room.five ? `<b class="pos">${esc(posOf(id) || '')}</b>` : '<b class="pos x">?</b>'}<span><span class="xn">${redact(55 + (id * 13) % 40)}${tinyHt(id)}</span><small>${clueText(id)}</small></span></li>` : `<li class="${tk[id] ? 'gone' : ''}"><b class="pos">${esc(posOf(id) || '')}</b><span>${esc(L[id][0])}<small>${esc(L[id][1].replace('-', '–'))}${ht(L[id]) ? ' · ' + ht(L[id]) : ''} · ${statLine(id)}</small></span>${tk[id] ? `<em style="background:${col(tk[id].seat)}"><span class="who">${esc(seat(tk[id].seat).nickname)}</span> $${tk[id].price}</em>` : ''}</li>`).join('')}</ul>
      <button type="button" class="close" data-act="closeboard">Back to the draft</button></div></div>`;
  }

  // The scoreboard: every team's money, roster spots and what they're up to.
  function scoreboardHtml() {
    const r = S.room; const picks = seats().reduce((t, i) => t + seat(i).ros.length, 0);
    const tile = (i) => {
      const t = seat(i);
      const st = t.connected === false ? 'AWAY' : t.open <= 0 ? 'FULL' : picking() ? 'PICKING' : r.lead === i && !r.sold ? 'LEADS' : !r.sold && r.bid === 0 && skips().includes(i) ? 'SKIPPED'
        : (r.sellnow || []).includes(i) ? 'SOLD NOW ✓' : !canTake(i) ? 'HAS A ' + upPos() : '';
      const dots = S.room.five ? POSS.map((p) => `<i class="${hasPos(i, p) ? 'on' : ''}"></i>`).join('') : Array.from({ length: SLOTS }, (_, k) => `<i class="${k < t.ros.length ? 'on' : ''}"></i>`).join('');
      return `<div class="tm${i === mySeat() ? ' me' : ''}${r.lead === i && !r.sold ? ' lead' : ''}" style="--c:${col(i)}"><span class="face"></span><b class="who">${esc(t.nickname)}</b><span class="m">$${t.money}</span><span class="dots">${dots}</span><span class="st">${st}</span></div>`;
    };
    return `<section class="sb"><div class="row" style="--n:${nSeats()}">${seats().map(tile).join('')}</div><div class="led">PICK ${Math.min(picks + 1, 5 * nSeats())} OF ${5 * nSeats()}${r.five ? ' · STARTING FIVE' : ''}${r.fifty ? ' · BOARD OF ' + boardSize() : ''}</div></section>`;
  }

  function auctionHtml() {
    const r = S.room; const ms = mySeat(); const L0 = r.lead;
    const n = nSeats();
    const tapped = (r.sellnow || []).includes(ms);
    const sellOk = L0 >= 0 && !r.sold && ms >= 0 && ms !== L0 && !tapped;
    const teams = ms >= 0 ? `<div class="teams">${teamHtml(ms)}</div>` : '';
    const pk = picking() && L;
    return `${topbar(leaveBtn)}<main class="wrap">${scoreboardHtml()}${pk ? pickHtml() : cardHtml()}
      ${teams}
      <div class="acts${r.fifty ? ' four' : ''}"><button type="button" data-act="skip" ${pk || r.bid > 0 || r.sold || ms < 0 || iSkipped() || soloLeft() === 0 || (ms >= 0 && !canTake(ms)) ? 'disabled' : ''}>${soloLeft() >= 0 ? `Skip (${soloLeft()} left)` : iSkipped() ? 'Skipped' : othersSkipped() ? 'Skip too' : 'Skip'}</button><button type="button" data-act="ros">Rosters</button>${r.fifty ? '<button type="button" data-act="board">Board</button>' : ''}<button type="button" data-act="sellnow" ${sellOk ? '' : 'disabled'}>${tapped ? 'Sold now ✓' : 'Sold now'}</button></div>
      ${r.sold && L ? `<div class="ov"><div style="border-top-color:${col(r.sold.who)}"><h2>${r.sold.who < 0 ? 'SKIP' : 'SOLD!'}</h2><p>${r.sold.who < 0 && blind() ? 'Still classified' : esc(L[r.sold.id][0])}${r.sold.who < 0 ? '' : ' to ' + esc(seat(r.sold.who).nickname) + ' for $' + r.sold.price}</p></div></div>` : ''}
      ${showBoard && L && r.board ? boardHtml() : ''}
      ${showRos && L ? `<div class="ov"><div style="border-top-color:var(--ball)"><h2>ROSTERS</h2><div class="rl">${seats().map((i) => `<div><h4 style="color:${col(i)}">${esc(seat(i).nickname)}</h4><ul>${seat(i).ros.length ? seat(i).ros.map((x) => `<li><span>${esc(L[x.id][0])} <small class="pp">${esc(posOf(x.id) || '')}</small></span><b>$${x.price}</b></li>`).join('') : '<li class="mut">No players yet</li>'}</ul></div>`).join('')}</div><p class="foot">Stats are each player's standout season and are approximate. Steals and blocks weren't tracked before 1973-74. For those nine legends they're estimates (marked ~): real counts where researchers found them, otherwise the closest tracked legend at the same position.</p><button type="button" class="close" data-act="closeros">Back to the draft</button></div></div>` : ''}
      <p class="foot outside">A legend only goes by when everyone still drafting skips him. Once all but one have skipped, the last one can take him for $1. ${r.fifty ? 'When every other team has 5, the last player drafting picks anyone left on the board for $1 each.' : 'When every other team has 5, the last player drafting gets one skip for the rest of the draft, then each legend is his for $1.'} "Sold now" ends the clock early once everyone who's been outbid taps it.${r.five ? ' Starting Five: you can\'t bid on a position you already have, positions nobody needs don\'t come up, and when only one team still needs a position, that team can take him for $1 or skip.' : ''}</p></main>`;
  }

  // Final rosters read like a lineup: PG, SG, SF, PF, C (draft order among the same position).
  const byPos = (ros) => ros.map((x, k) => [x, k]).sort((a, b) => (POSS.indexOf(posOf(a[0].id)) - POSS.indexOf(posOf(b[0].id))) || a[1] - b[1]).map((e) => e[0]);

  function doneHtml() {
    const R = S.room.res; const c = R.champ; const mx = Math.max(...R.sc);
    const nm = (i) => esc(seat(i).nickname);
    const place = (i) => R.seeds.indexOf(i) + 1;
    const tie = R.seeds.length > 1 && R.rec[R.seeds[0]] === R.rec[R.seeds[1]];
    const card = (i) => `<div class="tc" style="border-top-color:${col(i)}"><h3><span class="who">${nm(i)}</span></h3>
        <div class="num">${R.rec[i]}-${82 - R.rec[i]}</div><div class="mut">${['1st', '2nd', '3rd', '4th'][place(i) - 1]} place</div>
        <div class="mut" style="margin-top:8px">Team rating ${Number(R.sc[i]).toFixed(0)}</div><div class="rb"><i style="width:${(R.sc[i] / mx * 100).toFixed(0)}%;background:${col(i)}"></i></div>
        <ul>${byPos(seat(i).ros).map((x) => `<li><span><small class="pp">${esc(posOf(x.id) || '')}</small> ${esc(L ? L[x.id][0] : '')}</span><b>$${x.price}</b></li>`).join('')}</ul>
        <div class="mut" style="margin-top:6px">$${seat(i).money} left over</div></div>`;
    const trophy = `<svg class="troph" viewBox="0 0 24 24" aria-hidden="true" shape-rendering="crispEdges"><path fill="#ffd400" d="M6 2h12v2h3v5h-1v1h-1v1h-2v1h-1v1h-2v3h2v2h2v2H6v-2h2v-2h2v-3H8v-1H7v-1H5v-1H4V9H3V4h3zm-1 2v4h1V4zm13 0v4h1V4z"/><path fill="#c99a00" d="M15 3h2v8h-1v1h-2v1h-1v3h-1v-3h1v-1h2v-1h1V3zm1 14h2v2H8v-1h8z"/><rect x="5" y="20" width="14" height="3" fill="#7a4a1a"/><rect x="5" y="22" width="14" height="1" fill="#4a2a0a"/></svg>`;
    return `${topbar(leaveBtn)}<main class="wrap"><section class="champ" style="--c:${col(c)}"><h2>CHAMPS!</h2>${trophy}
      <div class="win"><span class="face"></span><span class="who">${nm(c)}</span></div>
      <div class="rec">BEST RECORD · ${R.rec[c]}-${82 - R.rec[c]}</div><div class="sub2">${tie ? 'Won the tiebreak on team rating · ' : ''}${modeName()}</div></section>
      <section class="hs"><h3>FINAL STANDINGS</h3><div class="ln hd"><span></span><span></span><span>RECORD</span><span>RATING</span></div>
        ${R.seeds.map((i, k) => `<div class="ln" style="--c:${col(i)}"><span>${['1ST', '2ND', '3RD', '4TH'][k]}</span><span class="nmx">${nm(i)}</span><span>${R.rec[i]}-${82 - R.rec[i]}</span><span>${Number(R.sc[i]).toFixed(0)}</span></div>`).join('')}</section>
      <div class="res">${R.seeds.map(card).join('')}</div>
      <p class="foot">Team rating = points + rebounds ×1.2 + assists ×1.5 + steals and blocks ×3, added up for all five. The higher the rating, the more games a team wins. If records tie, the higher team rating wins.</p>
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
    // The song plays full on the menu, lobby and final screen, and quieter under the bidding.
    if (window.GNAudio && window.GNAudio.duck) window.GNAudio.duck(S && S.room.phase === 'auction' ? 0.45 : 1);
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
    if (ds.era) { sfx.tap(); act('auc_set_era', { p_era: ds.era }, b); return; }
    if (ds.five) { sfx.tap(); act('auc_set_five', { p_on: ds.five === '1' }, b); return; }
    if (ds.blind) { sfx.tap(); act('auc_set_blind', { p_on: ds.blind === '1' }, b); return; }
    if (ds.fifty) { sfx.tap(); act('auc_set_fifty', { p_on: ds.fifty === '1' }, b); return; }
    if (ds.pick) { sfx.tap(); openPick = null; act('auc_pick', { p_legend: Number(ds.pick) }, b); return; }
    if (ds.open) { sfx.tap(); openPick = openPick === Number(ds.open) ? null : Number(ds.open); regions = {}; render(); return; }
    if (ds.bid) {
      // Bid what was on the button when the finger went down, even if a new bid redrew the buttons under it.
      const p = pressed && Date.now() - pressed.at < 1500 ? pressed : null; pressed = null;
      if (p && p.tooSoon) { toast('Price changed. Tap again.'); return; }
      sfx.tap(); act('auc_bid', { p_amount: Number(p ? p.bid : ds.bid) }, b); return;
    }
    switch (ds.act) {
      case 'start': sfx.tap(); act('auc_start_game', {}, b); break;
      case 'lobby': sfx.tap(); act('auc_back_to_lobby', {}, b); break;
      case 'skip': sfx.tap(); act('auc_skip', {}, b); break;
      case 'sellnow': sfx.tap(); act('auc_sell_now', {}, b); break;
      case 'ros': showRos = true; regions = {}; render(); break;
      case 'closeros': showRos = false; regions = {}; render(); break;
      case 'board': showBoard = true; regions = {}; render(); break;
      case 'closeboard': showBoard = false; regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'leave':
        if (ds.sure) { rpc('auc_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
        else { ds.sure = '1'; b.textContent = 'Leave?'; b.classList.add('danger'); setTimeout(() => { if (b.isConnected) { delete ds.sure; b.textContent = 'Leave'; b.classList.remove('danger'); } }, 2500); }
        break;
      default:
    }
  });

  // ------------------------------------------------------------------ boot
  render();
  if (code) checkLobby().then((lobby) => { if (lobby && lobby.code !== code) { code = null; store.set('code', null); return; } refresh(); });
})();
