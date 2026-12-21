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
  let openLobby = null; let showRos = false; let showBoard = false;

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

  function react(prev, next) {
    if (!prev) return;
    const a = prev.room; const b = next.room;
    if (b.phase === 'auction' && b.bid !== a.bid && b.lead >= 0) sfx.bid();
    if (b.sold && !a.sold) { if (b.sold.who < 0) sfx.tap(); else if (b.sold.who === mySeat()) sfx.mine(); else sfx.theirs(); }
    if (a.phase !== b.phase) {
      if (b.phase === 'auction') sfx.deal();
      if (b.phase === 'done' && b.res) setTimeout(b.res.champ === mySeat() ? sfx.win : sfx.lose, 400);
    }
  }

  // ------------------------------------------------------------------ pictures
  const court = `<svg viewBox="0 0 400 190" role="img" aria-label="Basketball and court"><defs><linearGradient id="fl" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#e0a865"/><stop offset="1" stop-color="#b9763c"/></linearGradient><radialGradient id="bl" cx=".35" cy=".3" r=".75"><stop offset="0" stop-color="#ff9a4d"/><stop offset="1" stop-color="#d9480f"/></radialGradient></defs>
<rect width="400" height="190" fill="url(#fl)"/>${Array.from({ length: 20 }, (_, k) => `<line x1="${k * 20}" y1="0" x2="${k * 20}" y2="190" stroke="#0000001a"/>`).join('')}
<g fill="none" stroke="#fff" stroke-width="3" opacity=".9"><line x1="200" y1="0" x2="200" y2="190"/><circle cx="200" cy="95" r="38"/><rect x="0" y="55" width="70" height="80"/><path d="M0 12 H40 A95 95 0 0 1 40 178 H0"/><rect x="330" y="55" width="70" height="80"/><path d="M400 12 H360 A95 95 0 0 0 360 178 H400"/></g>
<rect x="0" y="55" width="70" height="80" fill="#e5383b" opacity=".55"/><rect x="330" y="55" width="70" height="80" fill="#1f6fe0" opacity=".55"/>
<ellipse cx="206" cy="160" rx="40" ry="8" fill="#0000004d"/><circle cx="200" cy="100" r="46" fill="url(#bl)"/>
<g fill="none" stroke="#3b1a06" stroke-width="3"><line x1="200" y1="54" x2="200" y2="146"/><line x1="154" y1="100" x2="246" y2="100"/><path d="M168 66 Q190 100 168 134"/><path d="M232 66 Q210 100 232 134"/></g>
<text x="200" y="40" text-anchor="middle" font-family="Oswald,Impact,sans-serif" font-weight="700" font-size="22" fill="#fff">2–4 TEAMS · 5 EACH · ONE CHAMP</text></svg>`;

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
  const modeName = () => eraName() + (S && S.room.five ? ' · Starting Five' : '') + (S && S.room.fifty ? ' · Board of 50' : '');
  const fiftyPick = () => `<h3 class="sub">Pool</h3><div class="eras">${[[false, 'Every legend', 'Anyone in the mode can come up'], [true, 'Board of 50', '50 random legends · last one drafting picks for $1']].map(([on, t, sub]) => `<button type="button" data-fifty="${on ? 1 : 0}" class="${!!S.room.fifty === on ? 'on' : ''}" ${isHost() ? '' : 'disabled'}>${t}<small>${sub}</small></button>`).join('')}</div>`;
  const fivePick = () => `<h3 class="sub">Variant</h3><div class="eras">${[[false, 'Any five', 'Draft anyone'], [true, 'Starting Five', 'One PG, SG, SF, PF and C']].map(([on, t, sub]) => `<button type="button" data-five="${on ? 1 : 0}" class="${!!S.room.five === on ? 'on' : ''}" ${isHost() ? '' : 'disabled'}>${t}<small>${sub}</small></button>`).join('')}</div>`;
  const eraPick = () => `<h3 class="sub">Mode</h3><div class="eras">${ERAS.map(([id, t, sub]) => `<button type="button" data-era="${id}" class="${(S.room.era || 'all') === id ? 'on' : ''}" ${isHost() ? '' : 'disabled'}>${t}<small>${sub}${eraCount(id) ? ' · ' + eraCount(id) + ' legends' : ''}</small></button>`).join('')}</div>`;

  const topbar = (right) => `<div class="top"><h1 class="logo">82<b>–</b>0 AUCTION</h1>${right}</div>`;

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `${topbar('<a class="hub" href="../../">← All games</a>')}<main class="wrap"><section class="hero">${court}<div class="hin"><h2>Auction draft for 2–4</h2>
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
    const slot = (i) => { const p = ps[i]; return `<div class="nm" style="background:${col(i)}"><label>${TEAM[i]} team</label>
      <div class="seatname">${p ? `<span class="who">${esc(p.nickname)}</span>${p.id === S.me ? ' <em>(you)</em>' : ''}${p.connected ? '' : ' <em>(away)</em>'}` : '<span class="waiting">Open</span>'}</div></div>`; };
    const ready = ps.length >= 2 && ps.every((p) => p.connected);
    return `${topbar(leaveBtn)}<main class="wrap"><section class="hero">${court}<div class="hin"><h2>${ps.length >= 2 ? `Ready to draft · ${n} teams` : 'Waiting for players'}</h2>
      <div class="names">${[0, 1, 2, 3].map(slot).join('')}</div>
      <p class="mut center money">${ps.length >= 2 ? `${n} players · $${10 * n} each` : '$10 a team for every player · up to 4'}</p>
      ${eraPick()}
      ${fivePick()}
      ${fiftyPick()}
      ${isHost() ? `<button class="go" type="button" data-act="start" ${ready ? '' : 'disabled'}>Start the draft</button>
        ${ps.length < 4 ? '<p class="mut center">Everyone else opens Game Night, picks 82-0 Auction and taps Join.</p>' : ''}`
        : `<p class="mut center">Waiting for ${esc((S.players.find((p) => p.id === S.room.host_id) || {}).nickname || 'the host')} to start the draft…</p>`}
      ${howHtml()}</div></section></main>`;
  }

  // Each block is a tenth of the best ever; the bar fills to the exact number, partial blocks included.
  const stat = (k, v, m, c, est) => { const f = v == null ? 0 : Math.min(10, v / m * 10); return `<div class="sr${v == null ? ' na' : ''}" style="--c:${c}"><span>${k}</span><div class="blk">${Array.from({ length: 10 }, (_, j) => { const x = Math.max(0, Math.min(1, f - j)); return x >= 1 ? '<i class="on"></i>' : x > 0 ? `<i class="pt" style="--f:${(x * 100).toFixed(0)}%"></i>` : '<i></i>'; }).join('')}</div><span class="v">${v == null ? 'N/A' : (est ? '~' : '') + Number(v).toFixed(1)}</span></div>`; };

  const skips = () => (S.room.skips || []);
  const posOf = (id) => (L && L[id] ? L[id][7] : null);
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
    return `<section class="pc"><div class="hd"><h2>${esc(p[0])}</h2><span class="yr">${p[7] ? `<b class="pos">${esc(p[7])}</b>` : ''}${esc(p[1].replace('-', '–'))}</span></div>
      <div class="sts">${stat('SCORE', p[2], MAXS[0], '#ff3b3b')}${stat('BOARDS', p[3], MAXS[1], '#38b6ff')}${stat('PASS', p[4], MAXS[2], '#ffd400')}${stat('STEAL', p[5], MAXS[3], '#3cff72', p[8])}${stat('BLOCK', p[6], MAXS[4], '#ff7ad9', p[8])}</div>${p[8] ? '<p class="estn">~ Steals and blocks weren\'t tracked yet: estimated</p>' : ''}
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
    return `<div class="tp ${mine ? 'mine' : ''}${small ? ' small' : ''}" style="border-top-color:${col(i)}"><div class="th"><h3><span class="who">${esc(t.nickname)}</span></h3><span class="num">$${t.money}</span></div>
      <div class="pips lab">${pipsHtml(i)}</div>
      <div class="cap">${mine ? 'You · ' : ''}${cap}</div>${pad}</div>`;
  }

  // Board of 50: once every other team is full, the last one drafting picks from what's left for $1.
  const picking = () => !!S.room.fifty && !!S.room.board && stillDrafting().length === 1;
  const takenBy = () => { const m = {}; S.players.forEach((p) => p.seat != null && p.ros.forEach((x) => { m[x.id] = { seat: p.seat, price: x.price }; })); return m; };
  const statLine = (id) => { const p = L[id]; return `${p[2].toFixed(1)} pts · ${p[3].toFixed(1)} reb · ${p[4].toFixed(1)} ast`; };
  function pickHtml() {
    const who = stillDrafting()[0]; const mine = who === mySeat(); const tk = takenBy();
    const left = S.room.board.filter((id) => !tk[id]).sort((a, b) => POSS.indexOf(posOf(a)) - POSS.indexOf(posOf(b)) || L[b][2] - L[a][2]);
    if (!mine) return `<section class="pc picking"><h2>BOARD</h2><p class="pk-note">Everyone else is full. <span class="who">${esc(seat(who).nickname)}</span> is picking from the board for $1 each.</p></section>`;
    return `<section class="pc picking"><h2>PICK FROM THE BOARD</h2><p class="pk-note">Everyone else is full. Take anyone left for $1 each · ${seat(who).open} to go</p>
      <ul class="pk">${left.map((id) => { const no = S.room.five && hasPos(who, posOf(id)); return `<li class="${no ? 'no' : ''}"><b class="pos">${esc(posOf(id) || '')}</b><span><strong>${esc(L[id][0])}</strong><small>${esc(L[id][1].replace('-', '–'))} · ${statLine(id)}</small></span>
        <button type="button" data-pick="${id}" ${no || S.room.sold ? 'disabled' : ''}>${no ? 'Have a ' + esc(posOf(id)) : '$1'}</button></li>`; }).join('')}</ul></section>`;
  }
  function boardHtml() {
    const tk = takenBy();
    const ids = [...S.room.board].sort((a, b) => (tk[a] ? 1 : 0) - (tk[b] ? 1 : 0) || POSS.indexOf(posOf(a)) - POSS.indexOf(posOf(b)) || L[b][2] - L[a][2]);
    const left = ids.filter((id) => !tk[id]).length;
    return `<div class="ov"><div style="border-top-color:var(--ball)"><h2>BOARD</h2><p class="mut">${left} of 50 still on the board</p>
      <ul class="bd">${ids.map((id) => `<li class="${tk[id] ? 'gone' : ''}"><b class="pos">${esc(posOf(id) || '')}</b><span>${esc(L[id][0])}<small>${esc(L[id][1].replace('-', '–'))} · ${statLine(id)}</small></span>${tk[id] ? `<em style="background:${col(tk[id].seat)}"><span class="who">${esc(seat(tk[id].seat).nickname)}</span> $${tk[id].price}</em>` : ''}</li>`).join('')}</ul>
      <button type="button" class="close" data-act="closeboard">Back to the draft</button></div></div>`;
  }

  function auctionHtml() {
    const r = S.room; const ms = mySeat(); const L0 = r.lead;
    const n = nSeats();
    const rest = seats().filter((i) => i !== ms);
    const tapped = (r.sellnow || []).includes(ms);
    const sellOk = L0 >= 0 && !r.sold && ms >= 0 && ms !== L0 && !tapped;
    const teams = n === 2 ? `<div class="teams">${(ms === 1 ? [1, 0] : [0, 1]).map((i) => teamHtml(i)).join('')}</div>`
      : `<div class="teams many">${ms >= 0 ? teamHtml(ms) : ''}<div class="rivals" style="--n:${rest.length}">${rest.map((i) => teamHtml(i, true)).join('')}</div></div>`;
    const pk = picking() && L;
    return `${topbar(leaveBtn)}<main class="wrap">${pk ? pickHtml() : cardHtml()}
      ${teams}
      <div class="acts${r.fifty ? ' four' : ''}"><button type="button" data-act="skip" ${pk || r.bid > 0 || r.sold || ms < 0 || iSkipped() || soloLeft() === 0 || (ms >= 0 && !canTake(ms)) ? 'disabled' : ''}>${soloLeft() >= 0 ? `Skip (${soloLeft()} left)` : iSkipped() ? 'Skipped' : othersSkipped() ? 'Skip too' : 'Skip'}</button><button type="button" data-act="ros">Rosters</button>${r.fifty ? '<button type="button" data-act="board">Board</button>' : ''}<button type="button" data-act="sellnow" ${sellOk ? '' : 'disabled'}>${tapped ? 'Sold now ✓' : 'Sold now'}</button></div>
      ${r.sold && L ? `<div class="ov"><div style="border-top-color:${col(r.sold.who)}"><h2>${r.sold.who < 0 ? 'SKIP' : 'SOLD!'}</h2><p>${esc(L[r.sold.id][0])}${r.sold.who < 0 ? '' : ' to ' + esc(seat(r.sold.who).nickname) + ' for $' + r.sold.price}</p></div></div>` : ''}
      ${showBoard && L && r.board ? boardHtml() : ''}
      ${showRos && L ? `<div class="ov"><div style="border-top-color:var(--ball)"><h2>ROSTERS</h2><div class="rl">${seats().map((i) => `<div><h4 style="color:${col(i)}">${esc(seat(i).nickname)}</h4><ul>${seat(i).ros.length ? seat(i).ros.map((x) => `<li><span>${esc(L[x.id][0])} <small class="pp">${esc(posOf(x.id) || '')}</small></span><b>$${x.price}</b></li>`).join('') : '<li class="mut">No players yet</li>'}</ul></div>`).join('')}</div><p class="foot">Stats are each player's standout season and are approximate. Steals and blocks weren't tracked before 1973-74. For those nine legends they're estimates (marked ~): real counts where researchers found them, otherwise the closest tracked legend at the same position.</p><button type="button" class="close" data-act="closeros">Back to the draft</button></div></div>` : ''}
      <p class="foot outside">A legend only goes by when everyone still drafting skips him. Once all but one have skipped, the last one can take him for $1. ${r.fifty ? 'When every other team has 5, the last player drafting picks anyone left on the board for $1 each.' : 'When every other team has 5, the last player drafting gets one skip for the rest of the draft, then each legend is his for $1.'} "Sold now" ends the clock early once everyone who's been outbid taps it.${r.five ? ' Starting Five: you can\'t bid on a position you already have, positions nobody needs don\'t come up, and when only one team still needs a position, that team can take him for $1 or skip.' : ''}</p></main>`;
  }

  function doneHtml() {
    const R = S.room.res; const c = R.champ; const mx = Math.max(...R.sc);
    const nm = (i) => esc(seat(i).nickname);
    const place = (i) => R.seeds.indexOf(i) + 1;
    const tie = R.seeds.length > 1 && R.rec[R.seeds[0]] === R.rec[R.seeds[1]];
    const card = (i) => `<div class="tc" style="border-top-color:${col(i)}"><h3><span class="who">${nm(i)}</span></h3>
        <div class="num">${R.rec[i]}-${82 - R.rec[i]}</div><div class="mut">${['1st', '2nd', '3rd', '4th'][place(i) - 1]} place</div>
        <div class="mut" style="margin-top:8px">Team rating ${Number(R.sc[i]).toFixed(0)}</div><div class="rb"><i style="width:${(R.sc[i] / mx * 100).toFixed(0)}%;background:${col(i)}"></i></div>
        <ul>${seat(i).ros.map((x) => `<li><span>${esc(L ? L[x.id][0] : '')} <small class="pp">${esc(posOf(x.id) || '')}</small></span><b>$${x.price}</b></li>`).join('')}</ul>
        <div class="mut" style="margin-top:6px">$${seat(i).money} left over</div></div>`;
    return `${topbar(leaveBtn)}<main class="wrap"><section class="champ" style="background:${col(c)}"><h2>${nm(c)} win it all</h2>
      <div style="font-weight:800;font-size:18px;margin-top:6px">Best record · ${R.rec[c]}-${82 - R.rec[c]}${tie ? ' · won the tiebreak on team rating' : ''} · ${modeName()}</div></section>
      <div class="res">${R.seeds.map(card).join('')}</div>
      <p class="foot">Team rating = points + rebounds ×1.2 + assists ×1.5 + steals and blocks ×3, added up for all five. The higher the rating, the more games a team wins. If records tie, the higher team rating wins.</p>
      ${S.room.closes_at ? `<p class="closing">${esc((S.players.find((p) => p.id === S.room.host_id) || {}).nickname || 'The host')} left · this game closes in <b data-closes>${Math.max(0, Math.ceil((S.room.closes_at - now()) / 1000))}</b>s unless someone taps Rematch</p>` : ''}
      <button class="again" type="button" data-act="start">Rematch</button>
      ${isHost() ? '<button class="again ghost" type="button" data-act="lobby">Back to lobby</button>' : ''}</main>`;
  }

  // ------------------------------------------------------------------ render
  let regions = {}; let lastScreen = '';
  function screen(name) { if (lastScreen !== name) { lastScreen = name; regions = {}; window.scrollTo(0, 0); } }
  function paint(html) { if (regions.main === html) return; regions.main = html; app.innerHTML = html; }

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
    drawClock();
  }

  // ------------------------------------------------------------------ touch
  app.addEventListener('click', (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled || (b.form && b.type === 'submit')) return;
    const ds = b.dataset;
    if (ds.era) { sfx.tap(); act('auc_set_era', { p_era: ds.era }, b); return; }
    if (ds.five) { sfx.tap(); act('auc_set_five', { p_on: ds.five === '1' }, b); return; }
    if (ds.fifty) { sfx.tap(); act('auc_set_fifty', { p_on: ds.fifty === '1' }, b); return; }
    if (ds.pick) { sfx.tap(); act('auc_pick', { p_legend: Number(ds.pick) }, b); return; }
    if (ds.bid) { sfx.tap(); act('auc_bid', { p_amount: Number(ds.bid) }, b); return; }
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
