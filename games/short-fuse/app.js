/* Short Fuse: game client.
   When the bomb goes off is decided by the database (supabase/short-fuse/install.sql) and only
   told to people who are out or watching, so nobody still playing can find the fuse length by poking at the page. The quick challenges are
   only a speed bump on the holder's phone: the server alone decides who is holding the bomb. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `bomb${params.get('p')}_` : 'bomb_';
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
  function noise(dur, vol) {
    if (muted) return;
    vol *= window.GNAudio ? window.GNAudio.sfx() : 1; if (vol < 0.0002) return;
    try {
      const a = ctx(); const n = Math.floor(a.sampleRate * dur);
      const buf = a.createBuffer(1, n, a.sampleRate); const d = buf.getChannelData(0);
      for (let i = 0; i < n; i++) d[i] = (Math.random() * 2 - 1) * (1 - i / n) ** 2;
      const src = a.createBufferSource(); src.buffer = buf;
      const f = a.createBiquadFilter(); f.type = 'lowpass'; f.frequency.value = 900;
      const g = a.createGain(); g.gain.value = vol;
      src.connect(f).connect(g).connect(a.destination); src.start();
    } catch { /* audio is optional */ }
  }
  const sfx = {
    tap: () => tone(520, 0, 0.07),
    good: () => { tone(660, 0, 0.08); tone(990, 0.07, 0.12); },
    bad: () => tone(140, 0, 0.3, 'sawtooth', 0.09),
    tick: () => tone(1100, 0, 0.05, 'square', 0.06),
    beep: () => tone(700, 0, 0.14, 'square', 0.06),
    lit: () => tone(300, 0, 0.5, 'sawtooth', 0.05, 1200),
    caught: () => { tone(880, 0, 0.1, 'square', 0.08); tone(880, 0.14, 0.1, 'square', 0.08); },
    thrown: () => tone(900, 0, 0.25, 'triangle', 0.08, 250),
    boom: () => { noise(1.4, 0.9); tone(120, 0, 1.1, 'sawtooth', 0.25, 30); },
    win: () => { [523, 659, 784, 1047].forEach((f, i) => tone(f, i * 0.12, 0.4)); },
  };
  const buzz = (p) => { try { if (navigator.vibrate) navigator.vibrate(p); } catch { /* not supported */ } };
  let toastTimer = 0;
  function toast(msg) {
    const t = $('#toast'); t.textContent = msg; t.classList.add('show');
    clearTimeout(toastTimer); toastTimer = setTimeout(() => t.classList.remove('show'), 3200);
  }

  const BOMB = (cls = '') => `<svg class="bomb ${cls}" viewBox="0 0 48 48" aria-hidden="true" fill="none" stroke="currentColor" stroke-linecap="round" stroke-linejoin="round">
    <circle cx="20" cy="29" r="13.5" stroke-width="3"/><path d="M12.5 26a8 8 0 0 1 5-5.5" stroke-width="2.4"/>
    <path d="M28 17.5l4.5-4.5 4 4-4.5 4.5" stroke-width="3"/><path d="M34.5 15c1.5-3.5 3.5-5 6-7" stroke-width="2.6"/>
    <g class="sp" stroke-width="2.4"><path d="M41 2.5v3M45.5 7.5h-3M44.5 3.5l-2 2M44.5 11.5l-2-2M37.5 4l1.8 1.8"/></g></svg>`;

  // ------------------------------------------------------------------ state + sync
  let S = null; let code = store.get('code'); let offset = 0;
  let busy = false; let again = false; let offline = false; let channel = null;
  let openLobby = null;
  let litAt = 0;                      // when this phone saw the current bomb get lit (only drives the tick speed)
  let ch = null;                      // the challenge between me and getting rid of the bomb
  let stage = '';                     // 'challenge' | 'thrown' | 'blown'
  let lockUntil = 0; let lastKind = '';

  const player = (id) => (S && S.players.find((p) => p.id === id)) || { nickname: 'Someone', slot: 0 };
  const me = () => player(S.me);
  const isHost = () => S && S.room.host_id === S.me;
  const serverNow = () => Date.now() + offset;
  const inGame = () => S.players.filter((p) => p.in_game);
  const alive = () => S.players.filter((p) => p.in_game && p.alive);
  // The bomb a player is holding: which one it is, who gave it to them, and how many times it's been passed.
  const bombOf = (st, id) => {
    const r = st && st.room; if (!r || r.phase !== 'play') return null;
    if (r.holder_id === id) return { key: 1, prev: r.prev_holder_id, passes: r.passes };
    if (r.holder2_id && r.holder2_id === id) return { key: 2, prev: r.prev2_id, passes: r.passes2 };
    return null;
  };
  const holding = () => !!(S && bombOf(S, S.me));
  const face = (p, cls = '') => `<span class="face ${cls}" style="--c:${COLORS[p.slot % 12]}">${esc((p.nickname || '?').trim().charAt(0).toUpperCase())}</span>`;

  function accept(state) {
    if (S && state.room.id === S.room.id && state.room.version < S.room.version) return;
    const prev = S;
    S = state; offset = state.now - Date.now();
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    if (window.GNSay) window.GNSay('bomb', state, token);
    if (window.GNAway) window.GNAway('bomb', state, (id) => rpc('gnaway_skip', { p_game: 'bomb', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    react(prev, state);
    render();
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('bomb_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('bomb-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'bomb_pings', filter: `room_id=eq.${roomId}` }, refresh)
      .subscribe();
    channel.roomId = roomId;
  }

  function leaveLocal() {
    if (channel && sb) { sb.removeChannel(channel); channel = null; }
    S = null; code = null; store.set('code', null); regions = {}; lastScreen = ''; ch = null; stage = ''; render(); LIGHT.sync();
  }

  // Check in every second while a bomb is live (the fuse only burns down on the server when phones ask), slower otherwise.
  let beatNo = 0;
  setInterval(() => {
    beatNo++;
    const live = S && ['countdown', 'play', 'boom'].includes(S.room.phase);
    if (live || beatNo % 3 === 0) refresh();
  }, 900);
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
    const mine = bombOf(next, next.me); const wasMine = bombOf(prev, next.me);
    if (b.phase === 'play' && (!a || a.phase !== 'play' || a.round_no !== b.round_no)) { litAt = Date.now(); if (a) sfx.lit(); }
    if (mine && (!wasMine || a.round_no !== b.round_no || wasMine.key !== mine.key || wasMine.passes !== mine.passes)) { why = null; newChallenge(); sfx.caught(); buzz([120, 60, 120]); }
    if (!mine) {
      if (wasMine && b.phase === 'play') sfx.thrown();
      ch = null; stage = '';
    }
    // My time's up. If I haven't finished the challenge, it goes off here; if I have, my pass is already on its way.
    if (next.fuse_up && mine && stage === 'challenge') {
      const key = `${b.round_no}:${mine.key}:${mine.passes}`; const same = () => { const h = S && bombOf(S, S.me); return !!h && `${S.room.round_no}:${h.key}:${h.passes}` === key; };
      setTimeout(() => { if (same() && stage === 'challenge') { why = null; blowIt('bomb_blow'); } }, Math.max(0, 500 - (performance.now() - gotAt)));      // never less than half a second on this screen
    }
    if (!a) return;
    if (b.phase === 'boom' && a.phase !== 'boom') {
      sfx.boom(); buzz(b.loser_id === next.me ? [600, 120, 600, 120, 900] : [250]);
      const f = $('#flash'); f.classList.remove('go'); void f.offsetWidth; f.classList.add('go');
    }
    if (b.phase === 'over' && a.phase !== 'over' && b.winner_ids.includes(next.me)) sfx.win();
  }

  // ------------------------------------------------------------------ the challenges
  const rnd = (n) => Math.floor(Math.random() * n);
  const shuffle = (arr) => { const a = [...arr]; for (let i = a.length - 1; i > 0; i--) { const j = rnd(i + 1); [a[i], a[j]] = [a[j], a[i]]; } return a; };
  const WIRES = [['RED', '#ff3d3d'], ['BLUE', '#3d8bff'], ['GREEN', '#3ddc84'], ['YELLOW', '#ffd447']];
  const ODD = [['🙂', '🙃'], ['🐶', '🐱'], ['🍎', '🍏'], ['🔴', '🟠'], ['👍', '👎'], ['🌕', '🌑'], ['⬆️', '⬇️']];

  const WORDS = [['ONE', 1], ['TWO', 2], ['THREE', 3], ['FIVE', 5], ['SIX', 6], ['SEVEN', 7], ['EIGHT', 8], ['NINE', 9]];      // never FOUR: it really has 4 letters
  const DIRS = [['UP', '⬆'], ['DOWN', '⬇'], ['LEFT', '⬅'], ['RIGHT', '➡']];
  const COUNT = ['💣', '🔥', '⭐', '🍕', '👻', '🐸'];
  let swipeFrom = null;
  // Stop the needle: it slides back and forth, 0 to 100, once every 1.8 seconds.
  const needleAt = (c) => { const t = ((performance.now() - c.t0) % 1800) / 900; return (t < 1 ? t : 2 - t) * 100; };
  function needle() {
    if (!ch || ch.kind !== 'stop' || stage !== 'challenge') return;
    const el = $('#needle'); if (el) el.style.left = needleAt(ch) + '%';
    requestAnimationFrame(needle);
  }

  let gotAt = 0;                      // when this bomb showed up on this screen
  function newChallenge() {
    gotAt = performance.now();
    swipeFrom = null;
    const kinds = ['tap', 'wire', 'math', 'order', 'hold', 'odd', 'swipe', 'count', 'stop', 'sneaky', 'ink', 'back', 'big', 'notwire', 'letters'].filter((k) => k !== lastKind);
    const forced = params.get('ch');
    const kind = kinds.includes(forced) || forced === lastKind ? forced : kinds[rnd(kinds.length)];
    lastKind = kind; stage = 'challenge'; lockUntil = 0;
    if (kind === 'tap') ch = { kind, need: 6 + rnd(5), n: 0 };
    else if (kind === 'wire') { const w = shuffle(WIRES); ch = { kind, wires: w, want: w[rnd(4)][0] }; }
    else if (kind === 'math') {
      const x = 2 + rnd(8); const y = 2 + rnd(8); const plus = rnd(2) === 0; const big = Math.max(x, y); const small = Math.min(x, y);
      const ans = plus ? x + y : big - small;
      const opts = new Set([ans]); while (opts.size < 4) { const o = ans + rnd(7) - 3; if (o >= 0) opts.add(o); }
      ch = { kind, text: plus ? `${x} + ${y}` : `${big} − ${small}`, ans, opts: shuffle([...opts]) };
    } else if (kind === 'order') ch = { kind, cells: shuffle([1, 2, 3, 4]), next: 1 };
    else if (kind === 'hold') ch = { kind, ms: 1200, on: false, timer: 0 };
    else if (kind === 'swipe') { const want = [rnd(4)]; while (want.length < 3) { const d = rnd(4); if (d !== want[want.length - 1]) want.push(d); } ch = { kind, want, n: 0 }; }
    else if (kind === 'count') {
      const [icon, other] = shuffle(COUNT); const ans = 3 + rnd(5);
      const opts = new Set([ans]); while (opts.size < 4) { const o = ans + rnd(5) - 2; if (o > 0) opts.add(o); }
      ch = { kind, icon, ans, opts: [...opts].sort((a, b) => a - b), cells: shuffle([...Array(ans).fill(icon), ...Array(12 - ans).fill(other)]) };
    } else if (kind === 'stop') { ch = { kind, from: 8 + rnd(58), wide: 26, t0: performance.now() - rnd(900) }; requestAnimationFrame(needle); }
    // The tricky ones: what you see first is the wrong answer.
    else if (kind === 'sneaky') { const w = shuffle(WIRES); const [want, ink] = shuffle(WIRES); ch = { kind, wires: w, want: want[0], ink }; }        // the word RED, written in blue
    else if (kind === 'ink') { const [word, ink] = shuffle(WIRES); ch = { kind, word: word[0], ink, want: ink[0], opts: shuffle(WIRES).map((x) => x[0]) }; }
    else if (kind === 'back') { const see = [rnd(4)]; while (see.length < 3) { const d = rnd(4); if (d !== see[see.length - 1]) see.push(d); } ch = { kind, see, want: see.map((d) => d ^ 1), n: 0 }; }
    else if (kind === 'big') { const nums = shuffle([1, 2, 3, 4, 5, 6, 7, 8, 9]).slice(0, 4); const top = Math.max(...nums); const sizes = shuffle([98, 62, 42]); const opts = nums.map((n) => [n, n === top ? 25 : sizes.pop()]); ch = { kind, top, ans: opts.find((o) => o[1] === 98)[0], opts }; }        // the biggest number is always the tiniest
    else if (kind === 'notwire') { const w = shuffle(WIRES); ch = { kind, wires: w, not: w[rnd(4)][0] }; }
    else if (kind === 'letters') { const [word, says] = WORDS[rnd(WORDS.length)]; const ans = word.length; const opts = new Set([ans, says]); while (opts.size < 4) opts.add(2 + rnd(8)); ch = { kind, word, says, ans, opts: shuffle([...opts]) }; }
    else { const [x, y] = shuffle(ODD[rnd(ODD.length)]); ch = { kind, common: x, odd: y, at: rnd(9) }; }
  }

  // Why it blew up, in plain words, for everyone's BOOM screen. "did" follows the person's name: "Craig cut the BLUE wire."
  // It travels as plain text: *BLUE* is bold, and {RED|BLUE} is the word RED in blue letters.
  let why = null;                     // { did, want } or null when the time ran out
  const inkWord = (w, col) => `<b style="color:${col};text-shadow:0 0 12px ${col}">${w}</b>`;
  const whyText = (t) => esc(t).replace(/\{([A-Z]+)\|([A-Z]+)\}/g, (m, w, ink) => { const c = WIRES.find((x) => x[0] === ink); return c ? inkWord(w, c[1]) : w; }).replace(/\*([^*]+)\*/g, '<b>$1</b>');
  function mistake(c, v) {
    const dir = (i) => `*${DIRS[i][0]}*`;
    switch (c.kind) {
      case 'wire': return { did: `cut the *${v}* wire.`, want: `It said to cut the *${c.want}* one.` };
      case 'sneaky': return { did: `cut the *${v}* wire.`, want: `The word was {${c.want}|${c.ink[0]}}, so the *${c.want}* one was right.${v === c.ink[0] ? ' The color of the letters was the trick.' : ''}` };
      case 'ink': return { did: `tapped *${v}*.`, want: `The word {${c.word}|${c.ink[0]}} was written in *${c.want}*.` };
      case 'back': return { did: `swiped ${dir(v)}.`, want: `The arrow pointed ${dir(c.see[c.n])}, so the opposite was ${dir(c.want[c.n])}.` };
      case 'swipe': return { did: `swiped ${dir(v)}.`, want: `It said to swipe ${dir(c.want[c.n])}.` };
      case 'big': return { did: `tapped the *${v}*.`, want: `The *${c.ans}* was in the biggest font.${v == c.top ? ` ${v} was just the biggest number.` : ''}` };
      case 'notwire': return { did: `cut the *${v}* wire.`, want: `It said *DON'T* cut the *${c.not}* one.` };
      case 'letters': return { did: `said *${v}*.`, want: `The word *${c.word}* has *${c.ans}* letters.` };
      case 'math': return { did: `tapped *${v}*.`, want: `${c.text} = *${c.ans}*` };
      case 'order': return { did: `tapped *${v}*.`, want: `*${c.next}* was next.` };
      case 'count': return { did: `said *${v}*.`, want: `There were *${c.ans}* ${c.icon}` };
      case 'stop': return { did: 'stopped it outside the green.', want: '' };
      case 'hold': return { did: 'let go too early.', want: 'The button had to be held until it filled up.' };
      case 'odd': return { did: `tapped ${c.common}`, want: `The odd one out was ${c.odd}` };
      default: return { did: 'got it wrong.', want: '' };
    }
  }

  function challengeHtml() {
    const c = ch; let task = ''; let area = '';
    if (c.kind === 'tap') { task = `Tap the bomb <b>${c.need}</b> times!`; area = `<button class="tap-bomb" data-ch="tap">${BOMB('beat')}<b>${c.need - c.n}</b></button>`; }
    else if (c.kind === 'wire') { task = `Cut the <b>${c.want}</b> wire!`; area = `<div class="wires">${c.wires.map(([n, col]) => `<button class="wire" data-ch="${n}" aria-label="${n} wire" style="--w:${col}"><i></i></button>`).join('')}</div>`; }
    else if (c.kind === 'math') { task = `${c.text} = ?`; area = `<div class="grid2">${c.opts.map((o) => `<button class="cell" data-ch="${o}">${o}</button>`).join('')}</div>`; }
    else if (c.kind === 'order') { task = 'Tap 1, 2, 3, 4 in order!'; area = `<div class="grid2">${c.cells.map((n) => `<button class="cell ${n < c.next ? 'done' : ''}" data-ch="${n}">${n}</button>`).join('')}</div>`; }
    else if (c.kind === 'hold') { task = 'Hold the button down!'; area = `<button class="hold-btn" data-hold="1" style="--hold:${c.ms}ms"><i></i><span>HOLD</span></button>`; }
    else if (c.kind === 'swipe') { const [word, arrow] = DIRS[c.want[c.n]]; task = `Swipe <b>${word}</b>!`; area = `<div class="swipe" data-swipe="1"><span class="arrow">${arrow}</span><span class="dots">${c.want.map((_, i) => `<i class="${i < c.n ? 'on' : ''}"></i>`).join('')}</span></div>`; }
    else if (c.kind === 'count') { task = `How many ${c.icon}?`; area = `<div class="pile">${c.cells.map((x) => `<span>${x}</span>`).join('')}</div><div class="grid4">${c.opts.map((o) => `<button class="cell" data-ch="${o}">${o}</button>`).join('')}</div>`; }
    else if (c.kind === 'stop') { task = 'Stop it in the green!'; area = `<div class="gauge"><i class="zone" style="left:${c.from}%;width:${c.wide}%"></i><i class="needle" id="needle"></i></div><button class="stop-btn" data-ch="stop">STOP</button>`; }
    else if (c.kind === 'sneaky') { task = `Cut the ${inkWord(c.want, c.ink[1])} wire!`; area = `<div class="wires">${c.wires.map(([n, col]) => `<button class="wire" data-ch="${n}" aria-label="${n} wire" style="--w:${col}"><i></i></button>`).join('')}</div>`; }
    else if (c.kind === 'ink') { task = 'What <b>color</b> is this word?'; area = `<div class="ink">${inkWord(c.word, c.ink[1])}</div><div class="grid2 ink-opts">${c.opts.map((o) => `<button class="cell" data-ch="${o}">${o}</button>`).join('')}</div>`; }
    else if (c.kind === 'back') { task = 'Swipe the <b>OPPOSITE</b> way!'; area = `<div class="swipe" data-swipe="1"><span class="arrow">${DIRS[c.see[c.n]][1]}</span><span class="dots">${c.want.map((_, i) => `<i class="${i < c.n ? 'on' : ''}"></i>`).join('')}</span></div>`; }
    else if (c.kind === 'big') { task = 'Tap the number in the <b>BIGGEST FONT</b>!'; area = `<div class="grid2 nums">${c.opts.map(([n, px]) => `<button class="cell" data-ch="${n}" style="font-size:${px}px">${n}</button>`).join('')}</div>`; }
    else if (c.kind === 'notwire') { task = `<b>DON'T</b> cut the <b>${c.not}</b> wire!`; area = `<div class="wires">${c.wires.map(([n, col]) => `<button class="wire" data-ch="${n}" aria-label="${n} wire" style="--w:${col}"><i></i></button>`).join('')}</div>`; }
    else if (c.kind === 'letters') { task = 'How many <b>letters</b> are in this word?'; area = `<div class="ink">${c.word}</div><div class="grid2 ink-opts">${c.opts.map((o) => `<button class="cell" data-ch="${o}" style="font-size:40px">${o}</button>`).join('')}</div>`; }
    else { task = 'Tap the odd one out!'; area = `<div class="grid3">${Array.from({ length: 9 }, (_, i) => `<button class="cell" data-ch="${i}">${i === c.at ? c.odd : c.common}</button>`).join('')}</div>`; }
    return `<div class="hot"><p class="eyebrow">You have the bomb</p><p class="task">${task}</p><div class="play-area" id="play-area">${area}</div></div>`;
  }

  // Beat the challenge and it flies to a random player who's still in (the server picks who).
  const throwHtml = () => `<div class="hot"><p class="eyebrow">Got rid of it</p><p class="task">Who gets it?</p>
      <div class="play-area"><div class="flying">${BOMB('beat')}</div></div></div>`;

  function wrong(v) {
    lockUntil = Date.now() + 900; sfx.bad(); buzz(80);
    const el = $('#play-area'); if (el) { el.classList.remove('shake'); void el.offsetWidth; el.classList.add('shake'); }
    if (S.room.wrong_boom && stage === 'challenge') { why = mistake(ch, v); blowIt('bomb_wrong', S.room.why === undefined ? {} : { p_why: why }); }      // undefined: that database can't pass it on yet
  }
  // Host option: one wrong answer and it goes off in your hands.
  async function blowIt(fn, args) {
    stage = 'blown'; clearTimeout(ch && ch.timer);
    const ok = await act(fn, args);
    if (!ok && holding() && stage === 'blown') stage = 'challenge';
  }
  function solved() { sfx.good(); throwIt(); }
  async function throwIt() {
    stage = 'thrown'; render();
    const held = bombOf(S, S.me); if (!held) return;
    const others = alive().filter((p) => p.id !== S.me && !bombOf(S, p.id));      // never to someone who already has a bomb
    const pool = others.length > 1 ? others.filter((p) => p.id !== held.prev) : others;
    if (!pool.length) return;
    const same = () => { const h = bombOf(S, S.me); return !!h && h.key === held.key && h.passes === held.passes; };
    const ok = await act('bomb_pass', { p_target: pool[rnd(pool.length)].id });
    if (!ok && same()) setTimeout(() => { if (same() && stage === 'thrown') throwIt(); }, 500);
  }
  function challengeTap(v) {
    if (!ch || stage !== 'challenge' || Date.now() < lockUntil) return;
    const c = ch;
    if (c.kind === 'tap') { c.n++; sfx.tap(); if (c.n >= c.need) solved(); else render(); }
    else if (c.kind === 'wire') { if (v === c.want) solved(); else wrong(v); }
    else if (c.kind === 'math') { if (Number(v) === c.ans) solved(); else wrong(v); }
    else if (c.kind === 'order') { if (Number(v) === c.next) { c.next++; sfx.tap(); if (c.next > 4) solved(); else render(); } else if (Number(v) > c.next) wrong(v); }
    else if (c.kind === 'swipe') { if (Number(v) === c.want[c.n]) { c.n++; sfx.tap(); if (c.n >= c.want.length) solved(); else render(); } else wrong(v); }
    else if (c.kind === 'count') { if (Number(v) === c.ans) solved(); else wrong(v); }
    else if (c.kind === 'stop') { const at = needleAt(c); if (at >= c.from && at <= c.from + c.wide) solved(); else wrong(v); }
    else if (c.kind === 'odd') { if (Number(v) === c.at) solved(); else wrong(v); }
    else if (c.kind === 'sneaky' || c.kind === 'ink') { if (v === c.want) solved(); else wrong(v); }
    else if (c.kind === 'back') { if (Number(v) === c.want[c.n]) { c.n++; sfx.tap(); if (c.n >= c.want.length) solved(); else render(); } else wrong(v); }
    else if (c.kind === 'notwire') { if (v !== c.not) solved(); else wrong(v); }
    else if (c.kind === 'big' || c.kind === 'letters') { if (Number(v) === c.ans) solved(); else wrong(v); }
  }

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      ${window.GNBox()}
      <div class="gn-sign">
      <p class="tagline">Pass the bomb.<br>Don't be holding it when it blows.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      </div>
      <details class="how"><summary>How to play</summary>
        <ol>
          <li>A lit bomb lands on <b>one phone</b>. That phone turns red and starts ticking.</li>
          <li>To get rid of it, beat a <b>quick challenge</b>: tap it, cut the right wire, swipe the arrows, stop the needle… and it flies to a <b>random player</b>. Read carefully: some of them are <b>tricks</b>.</li>
          <li>It never goes straight back to whoever gave it to you, unless only two are left.</li>
          <li>Nobody knows how long the fuse is. Whoever is holding it when it <b>blows</b> is out. Once you're out, you can see the clock.</li>
          <li>If the host picks <b>Blows up</b> for wrong answers, one mistake sets it off in your hands, and everyone gets to see what you did.</li>
          <li>With <b>2 bombs</b>, two people play at once. Nobody can hold both, and the first one to blow ends the round. It drops to 1 bomb when 4 or fewer are left.</li>
          <li>Last one standing wins. (Or play a set number of rounds: fewest blow-ups wins. If it's a tie, the tied players keep going: blow up and you're out.)</li>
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
    try { openLobby = await rpc('bomb_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('bomb_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('bomb_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }

  // ------------------------------------------------------------------ pieces of the screen
  function titleText() {
    const r = S.room;
    if (r.phase === 'lobby') return 'Lobby';
    if (r.phase === 'over') return 'Game over';
    if (r.tiebreak) return 'Tiebreaker';
    return r.mode === 'rounds' ? `Round ${r.round_no} of ${r.rounds_total}` : `Round ${r.round_no}`;
  }
  const topbar = () => `<header class="topbar">
    <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
    <div class="title">${titleText()}</div>
    <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
  </header>`;

  function roster(list, opts = {}) {
    return `<ul class="roster">${list.map((p) => `<li class="row ${opts.cls ? opts.cls(p) : ''}">${face(p)}<span class="who">${esc(p.nickname)}${p.id === S.me ? ' <em>(you)</em>' : ''}</span>${opts.mark ? opts.mark(p) : ''}${p.connected ? '' : '<span class="tag">away</span>'}</li>`).join('')}</ul>`;
  }
  const strikes = (p) => (p.strikes ? `<span class="count">💥 ${p.strikes}</span>` : '');
  const knockout = () => S.room.mode === 'last' || !!S.room.tiebreak;      // blow up and you're out
  const scoreMark = (p) => (S.room.mode === 'last' ? '' : strikes(p)) + (knockout() && !p.alive ? '<span class="tag bad">Out</span>' : '');
  const scoreCls = (p) => (knockout() && !p.alive ? 'out' : '');
  const seg = (name, cur, opts) => `<div class="seg" role="group">${opts.map(([v, label]) => `<button class="${String(cur) === String(v) ? 'on' : ''}" data-opt="${name}" data-val="${v}" aria-pressed="${String(cur) === String(v)}">${label}</button>`).join('')}</div>`;
  const FUSE = { short: 'Short fuse', medium: 'Medium fuse', long: 'Long fuse' };

  // ------------------------------------------------------------------ screens
  function lobbyHtml() {
    const r = S.room; const host = isHost();
    const n = Math.min(S.players.filter((p) => p.connected).length, 12);
    return `${window.GNBox()}<p class="eyebrow">Lobby open</p>
      <h1>${host ? 'Get everyone in' : "You're in"}</h1>
      <p class="dim">Everyone else opens this page and taps <b>Join lobby</b>. 2 to 12 players, the more the better.</p>
      <button class="link" data-act="share">Share the link</button>
      <h3>Players <span>${S.players.length}</span></h3>
      ${roster(S.players, { mark: (p) => (p.id === r.host_id ? '<span class="tag host">Host</span>' : '') })}
      ${host ? `
        <div class="opt"><span>Game</span>${seg('mode', r.mode, [['last', 'Last one standing'], ['rounds', 'Set rounds']])}</div>
        ${r.mode === 'rounds' ? `<div class="opt"><span>Rounds · fewest blow-ups wins</span>${seg('rounds', r.rounds_total, [[3, '3'], [5, '5'], [7, '7'], [10, '10']])}</div>` : ''}
        <div class="opt"><span>Fuse</span>${seg('fuse', r.fuse, [['short', 'Short'], ['medium', 'Medium'], ['long', 'Long']])}</div>
        ${r.bombs ? `<div class="opt"><span>Bombs${r.bombs === 2 ? ' · drops to 1 when 4 or fewer are left' : ''}</span>${seg('bombs', r.bombs, [[1, '1 bomb'], [2, '2 bombs']])}</div>` : ''}
        ${r.wrong_boom !== undefined ? `<div class="opt"><span>Wrong answer</span>${seg('wrong', r.wrong_boom ? 1 : 0, [[0, 'Try again'], [1, 'Blows up']])}</div>` : ''}
        ${lightHtml()}
        <button class="btn primary" data-act="start" ${n < 2 ? 'disabled' : ''}>${n < 2 ? 'Need 1 more player' : 'Light the fuse'}</button>`
      : `<p class="dim center"><b>${r.mode === 'last' ? 'Last one standing' : `${r.rounds_total} rounds`}</b> · <b>${FUSE[r.fuse]}</b>${r.bombs === 2 ? ' · <b>2 bombs</b>' : ''}${r.wrong_boom ? ' · <b>wrong answer blows up</b>' : ''}</p>
         <p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to light the fuse…</p>
         ${lightHtml()}`}`;
  }

  function countdownHtml() {
    if (S.room.tiebreak) {
      const t = alive(); const names = t.map((p) => esc(p.nickname)); const inIt = t.some((p) => p.id === S.me);
      return `<div class="stage"><p class="eyebrow">Tiebreaker${inIt ? " · you're in it" : ''}</p>
        <div class="big-num" id="count">3</div>
        <h1>${names.slice(0, -1).join(', ')} & ${names[names.length - 1]}</h1>
        <p class="dim">Blow up and you're out. Last one standing wins.</p></div>`;
    }
    return `<div class="stage"><p class="eyebrow">${me().in_game && me().alive ? 'Get ready' : 'Watching'}</p>
      <div class="big-num" id="count">3</div>
      <p class="dim">${S.room.bombs === 2 && alive().filter((p) => p.connected).length >= 5 ? 'Two bombs are about to land…' : 'The bomb is about to land on someone…'}</p></div>`;
  }

  function playHtml() {
    const r = S.room;
    if (holding() && ch) return stage === 'thrown' ? throwHtml() : challengeHtml();
    const hs = [r.holder_id, r.holder2_id].filter(Boolean).map(player); const m = me(); const passes = r.passes + (r.holder2_id ? r.passes2 : 0);
    const gave = r.prev_holder_id === S.me || (r.holder2_id && r.prev2_id === S.me); const playing = m.in_game && m.alive;
    return `<div class="holder"><div class="bombs">${hs.map(() => BOMB('small beat')).join('')}</div>
        <p class="eyebrow">${playing ? (gave ? 'Phew. For now.' : 'Stay ready') : m.in_game ? "You're out" : 'Watching'}</p>
        <h1>${hs.length > 1 ? `${esc(hs[0].nickname)} & ${esc(hs[1].nickname)} have bombs` : `${esc(hs[0].nickname)} has the bomb`}</h1>
        ${r.blows_at ? `<div class="left">${[[hs[0], r.blows_at], [hs[1], r.blows2_at]].filter(([p, t]) => p && t).map(([p, t]) => `<div>${hs.length > 1 ? `<small>${esc(p.nickname)}</small>` : ''}<b data-blows="${t}">–</b></div>`).join('')}</div><p class="dim">until it blows. Don't tell them!</p>` : ''}
        <p class="dim passes">${passes} pass${passes === 1 ? '' : 'es'} so far</p></div>
      <h3>${knockout() ? 'Still standing' : 'Players'} <span>${knockout() ? alive().length : inGame().length}</span></h3>
      ${roster(inGame(), { cls: (p) => (bombOf(S, p.id) ? 'has-bomb' : scoreCls(p)), mark: (p) => (bombOf(S, p.id) ? '<span class="tag bad">Bomb</span>' : '') + scoreMark(p) })}`;
  }

  function boomHtml() {
    const r = S.room; const l = player(r.loser_id); const mine = r.loser_id === S.me;
    const w = r.why !== undefined ? r.why : mine ? why : undefined;
    const left = alive().length;
    const sub = knockout()
      ? (left <= 1 ? 'That settles it.' : `${mine ? "You're" : esc(l.nickname) + ' is'} out. ${left} left.`)
      : `Blow-up number ${l.strikes} for ${mine ? 'you' : esc(l.nickname)}.`;
    return `<div class="boom ${mine ? 'me' : ''}"><p class="word">BOOM!</p>
        ${face(l, 'big')}
        <h1>${mine ? 'It blew up on you' : `It blew up on ${esc(l.nickname)}`}</h1>
        ${w === undefined ? '' : `<div class="why"><p>${mine ? 'You' : esc(l.nickname)} ${w ? whyText(w.did) : 'ran out of time.'}</p>${w && w.want ? `<p>${whyText(w.want)}</p>` : ''}</div>`}
        <p class="dim">${sub} It lasted ${r.passes} pass${r.passes === 1 ? '' : 'es'}.</p></div>
      ${roster(inGame(), { cls: scoreCls, mark: scoreMark })}
      ${isHost() ? '<button class="btn primary" data-act="next">Keep going</button>' : '<p class="dim center">Next bomb coming up…</p>'}`;
  }

  function overHtml() {
    const r = S.room; const w = r.winner_ids.map(player); const iWon = r.winner_ids.includes(S.me);
    const names = w.map((p) => esc(p.nickname)).join(' & ') || 'Nobody';
    const order = [...inGame()].sort((a, b) => (r.winner_ids.includes(b.id) - r.winner_ids.includes(a.id)) || (a.strikes - b.strikes));
    return `<div class="boom"><p class="crown">👑</p>
        <p class="eyebrow">${r.mode === 'last' ? 'Last one standing' : r.tiebreak ? 'Won the tiebreaker' : `Fewest blow-ups after ${r.rounds_total} rounds`}</p>
        <h1>${iWon ? (w.length > 1 ? 'You share the win!' : 'You win!') : `${names} win${w.length === 1 ? 's' : ''}!`}</h1></div>
      ${roster(order, { cls: (p) => (r.winner_ids.includes(p.id) ? 'winner' : ''), mark: (p) => (r.winner_ids.includes(p.id) ? '<span class="tag host">Winner</span>' : '') + (r.mode === 'rounds' ? strikes(p) : '') })}
      ${isHost() ? '<button class="btn primary" data-act="again">Play again</button>' : `<p class="dim center">Waiting for <b>${esc(player(r.host_id).nickname)}</b> to start another game…</p>`}`;
  }

  // ------------------------------------------------------------------ render
  let regions = {}; let lastScreen = '';
  // The button that moves on stays gray for a second when its screen appears, so a tap meant for the last screen can't skip this one.
  let holdUntil = 0; const wait = (ms) => { holdUntil = Date.now() + ms; setTimeout(hold, ms + 20); };
  function hold() { const b = $('[data-act="next"], [data-act="again"]'); if (b) b.disabled = Date.now() < holdUntil; }
  function patch(id, html) {
    if (regions[id] === html) return;
    regions[id] = html;
    const el = document.getElementById(id); if (el) el.innerHTML = html;
  }
  function screen(name, skeleton) {
    if (lastScreen === name) return;
    lastScreen = name; regions = {};
    if (/^game:(boom|over):/.test(name)) wait(1000);
    app.innerHTML = skeleton; window.scrollTo(0, 0);
  }

  function render() {
    document.body.dataset.phase = S ? S.room.phase : 'menu';
    document.body.dataset.hot = holding() ? '1' : '0';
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
    patch('r-main', ({ lobby: lobbyHtml, countdown: countdownHtml, play: playHtml, boom: boomHtml, over: overHtml }[ph])());
    if (ph === 'boom' || ph === 'over') hold();
  }

  // The song plays only on the phone that has the bomb: from the top of the file (25 seconds into the song), loud, each time it lands, cut dead when it leaves or blows.
  const SONG = 'bomb-song.mp3'; let songFor = '';
  function bombSong() {
    const A = window.GNAudio && window.GNAudio.track; if (!A) return;
    const held = stage === 'thrown' ? null : S && bombOf(S, S.me);
    if (!held) { if (songFor) { songFor = ''; A.stop(); } return; }
    const key = `${S.room.round_no}:${held.key}:${held.passes}`;
    A.play(SONG, { vol: 4, restart: key !== songFor }); songFor = key;
  }
  const songHeard = () => !!(songFor && !muted && window.GNAudio.music() > 0 && window.GNAudio.track.ok(SONG));
  // Phones only let a page start a song after a tap, so load and unlock it on the first one.
  document.addEventListener('pointerdown', () => {
    const A = window.GNAudio && window.GNAudio.track; if (!A || songFor) return;
    A.play(SONG, { vol: 0 }); A.stop();
  }, { once: true });

  // Phone light: on while you have the bomb. A web page can only reach the light through the camera, so the first
  // time someone opens the game a pop-up asks if they want it. Their answer is remembered on this phone, and the lobby has a switch. The picture is never shown, saved or sent anywhere.
  const LIGHT = (() => {
    let state = 'off';                 // off | asking | on
    let track = null; let video = null; let lit = false; let working = false; let testing = 0; let run = 0;
    const can = !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia && navigator.maxTouchPoints > 0);
    const wait = (ms) => new Promise((ok) => setTimeout(ok, ms));
    const remember = (v) => store.set('light', v ? '1' : '0');          // '1' on, '0' off, nothing yet: never asked
    const wanted = () => {
      if (document.hidden || !track) return false;
      if (Date.now() < testing) return true;
      return stage !== 'thrown' && !!(S && bombOf(S, S.me));
    };
    // One change at a time, and always finish on what the game wants right now.
    async function sync() {
      if (working || !track) return;
      working = true;
      let fails = 0;
      try {
        while (track && track.readyState === 'live' && wanted() !== lit && fails < 3) {
          const to = wanted(); const t = track;
          try { await t.applyConstraints({ advanced: [{ torch: to }] }); if (t === track) lit = to; }
          catch { fails++; await wait(150); }
        }
      } finally { working = false; }
    }
    function drop() {
      if (track) { track.onended = null; track.stop(); }
      if (video) { video.srcObject = null; video.remove(); }
      track = null; video = null; lit = false;
    }
    // Some phones take a moment to say whether a camera has a light.
    async function hasLight(t) {
      for (let i = 0; i < 8; i++) {
        const c = t.getCapabilities ? t.getCapabilities() : {};
        if (c.torch === true || (Array.isArray(c.torch) && c.torch.includes(true))) return true;
        await wait(120);
      }
      return false;
    }
    const open = (which) => navigator.mediaDevices.getUserMedia({ audio: false, video: { width: { ideal: 640 }, height: { ideal: 480 }, ...which } });
    async function find(mine) {
      const first = await open({ facingMode: { ideal: 'environment' } });
      if (await hasLight(first.getVideoTracks()[0])) return first;
      const used = first.getVideoTracks()[0].getSettings().deviceId;
      first.getTracks().forEach((t) => t.stop());
      const cams = (await navigator.mediaDevices.enumerateDevices()).filter((d) => d.kind === 'videoinput' && d.deviceId && d.deviceId !== used && !/front|user/i.test(d.label));
      for (const cam of cams) {        // phones with several back cameras: only some of them control the light
        if (mine !== run) return null;
        try {
          const st = await open({ deviceId: { exact: cam.deviceId } });
          if (await hasLight(st.getVideoTracks()[0])) return st;
          st.getTracks().forEach((t) => t.stop());
        } catch { /* that camera is busy or gone */ }
      }
      return null;
    }
    async function on(quiet) {
      if (state !== 'off') return;
      const mine = ++run; state = 'asking'; render();
      let stream = null; let busy = false; let why = "This phone won't let a web page use its light.";
      try { stream = await find(mine); }
      catch (e) { if (e && e.name === 'NotAllowedError') why = 'Camera access is blocked, so the light stays off. You can allow it in your browser settings.'; else if (e && e.name === 'NotReadableError') { busy = true; why = 'Another app is using the camera. Close it and try again.'; } else if (e) { busy = true; why = "The light didn't come on. Try again in the lobby."; } }
      if (mine !== run) { if (stream) stream.getTracks().forEach((t) => t.stop()); return; }      // changed their mind, or left
      if (!stream) { state = 'off'; if (!busy) remember(false); if (!quiet || !busy) toast(why); render(); return; }      // busy camera: still try next time
      track = stream.getVideoTracks()[0]; lit = false;
      video = document.createElement('video'); video.muted = true; video.playsInline = true; video.setAttribute('aria-hidden', 'true');
      video.style.cssText = 'position:fixed;left:0;top:0;width:1px;height:1px;opacity:0;pointer-events:none';
      video.srcObject = stream; document.body.append(video); video.play().catch(() => {});       // some phones only run the light while the camera is playing
      const since = Date.now();
      track.onended = () => { drop(); state = 'off'; if (!document.hidden && Date.now() - since > 5000) on(true); else render(); };   // cut off right after opening: don't keep trying
      state = 'on'; remember(true); if (!quiet) testing = Date.now() + 500;                        // one blink, so you know it works
      render(); sync();
    }
    function off() { run++; state = 'off'; remember(false); drop(); if (S) render(); }
    const asked = () => store.get('light') !== null && store.get('light') !== undefined;
    document.addEventListener('visibilitychange', () => {
      if (!document.hidden && !track) resume();
      sync();
    });
    window.addEventListener('pagehide', () => { run++; state = 'off'; drop(); });
    // Coming back from another app: pick up where we left off, but only if that won't pop up a question mid-game.
    async function resume() {
      if (store.get('light') !== '1' || !can || state !== 'off') return;
      try { if ((await navigator.permissions.query({ name: 'camera' })).state === 'granted') on(true); } catch { /* can't tell, so don't ask */ }
    }
    const start = () => { if (can && store.get('light') === '1') on(true); };       // opening the game: some phones ask about the camera again
    return { can, on, off, sync, start, asked, no: () => remember(false), state: () => state };
  })();
  const lightHtml = () => (LIGHT.can ? `<div class="opt light"><span>Phone light · just your phone</span>
      <div class="seg" role="group"><button class="${LIGHT.state() === 'off' ? 'on' : ''}" data-light="0" aria-pressed="${LIGHT.state() === 'off'}">Off</button><button class="${LIGHT.state() !== 'off' ? 'on' : ''}" data-light="1" aria-pressed="${LIGHT.state() !== 'off'}">${LIGHT.state() === 'asking' ? 'Turning on…' : '🔦 On'}</button></div>
      <p class="dim">${LIGHT.state() === 'on' ? 'Your light comes on when you have the bomb.' : 'Lights up when you have the bomb. Your phone will ask to use the camera, because that\'s how a web page reaches the light. No picture is shown or saved.'}</p></div>` : '');

  // The one-time question. It waits for the menu or the lobby, so it never lands on top of a live bomb.
  function askLight() {
    const calm = !S || S.room.phase === 'lobby'; const el = $('#ask-light');
    if (!LIGHT.can || answered || LIGHT.asked() || !calm) { if (el) el.remove(); return; }
    if (el) return;
    const box = document.createElement('div'); box.id = 'ask-light'; box.setAttribute('role', 'dialog'); box.setAttribute('aria-modal', 'true'); box.setAttribute('aria-labelledby', 'ask-light-h');
    box.innerHTML = `<div><i aria-hidden="true">🔦</i><h2 id="ask-light-h">Light up the bomb?</h2>
      <p>Your phone's light can come on whenever <b>you</b> have the bomb.</p>
      <p>Your phone will ask to use the <b>camera</b>, because that's how we reach the light. No picture is shown or saved.</p>
      <p class="tip">If it gives you a choice, don't pick the one-time one, or it will ask again next time.</p>
      <button type="button" class="btn primary" data-yes>Turn it on</button><button type="button" class="link" data-no>No thanks</button></div>`;
    box.querySelector('[data-yes]').addEventListener('click', () => { answered = true; box.remove(); sfx.tap(); LIGHT.on(); });
    box.querySelector('[data-no]').addEventListener('click', () => { answered = true; LIGHT.no(); box.remove(); sfx.tap(); });
    document.body.append(box);
  }
  let askSoon = 0; let answered = false;        // answered: this visit, even if the phone can't save it

  // Clock work: the 3-2-1, and the tick. The tick speeds up with time since the bomb was lit, on a schedule
  // that is the same for every fuse, so it raises the pressure without giving away when it will blow.
  let lastCount = 0; let nextTick = 0;
  const FUSE_MAX = { short: 25, medium: 45, long: 70 };
  setInterval(() => {
    bombSong(); LIGHT.sync();
    if (LIGHT.state() === 'off' && Date.now() > askSoon) { askSoon = Date.now() + 300; askLight(); }
    if (!S) return;
    const r = S.room;
    if (r.phase === 'countdown' && r.phase_ends_at) {
      const left = r.phase_ends_at - serverNow(); const n = Math.max(1, Math.ceil(left / 1000));
      const el = $('#count'); if (el && el.textContent !== String(n)) el.textContent = n;
      if (n !== lastCount) { lastCount = n; sfx.beep(); }
      if (left <= 0) refresh();
    } else lastCount = 0;
    if (r.phase === 'boom' && r.phase_ends_at && r.phase_ends_at - serverNow() <= 0) refresh();
    if (r.phase === 'play') {
      for (const el of document.querySelectorAll('[data-blows]')) { const t = Math.max(0, el.dataset.blows - serverNow()) / 1000; const v = t.toFixed(1); if (el.textContent !== v) { el.textContent = v; el.classList.toggle('low', t < 5); } }
      const f = Math.min(1, (Date.now() - litAt) / (FUSE_MAX[r.fuse] * 1000));
      const gap = 850 - 620 * f;
      document.body.style.setProperty('--beat', Math.round(gap) + 'ms');
      if (holding() && Date.now() >= nextTick) { nextTick = Date.now() + gap; if (!songHeard()) sfx.tick(); }
    }
  }, 60);

  // ------------------------------------------------------------------ touch
  function holdStart(btn) {
    if (!ch || ch.kind !== 'hold' || stage !== 'challenge' || ch.on) return;
    ch.on = true; btn.classList.add('on'); sfx.tap();
    ch.timer = setTimeout(() => { if (ch && ch.kind === 'hold' && ch.on) solved(); }, ch.ms);
  }
  function holdEnd(ev) {
    if (!ch || ch.kind !== 'hold' || !ch.on || stage !== 'challenge') return;
    ch.on = false; clearTimeout(ch.timer);
    const b = $('.hold-btn'); if (b) b.classList.remove('on');
    if (S.room.wrong_boom && ev && ev.type === 'pointerup') wrong();      // letting go early is a wrong answer
  }
  // Challenge buttons answer on touch-down, not on release: every tenth of a second counts.
  document.addEventListener('pointerdown', (ev) => {
    const hb = ev.target.closest('[data-hold]'); if (hb) { ev.preventDefault(); holdStart(hb); return; }
    const cb = ev.target.closest('[data-ch]'); if (cb) { ev.preventDefault(); challengeTap(cb.dataset.ch); return; }
  });
  // Swipes count as soon as the finger has clearly moved one way, without waiting for it to lift.
  document.addEventListener('pointerdown', (ev) => { swipeFrom = ch && ['swipe', 'back'].includes(ch.kind) && ev.target.closest('[data-swipe]') ? [ev.clientX, ev.clientY] : null; });
  document.addEventListener('pointermove', (ev) => {
    if (!swipeFrom) return;
    const dx = ev.clientX - swipeFrom[0]; const dy = ev.clientY - swipeFrom[1];
    if (Math.max(Math.abs(dx), Math.abs(dy)) < 45) return;
    swipeFrom = null;
    challengeTap(Math.abs(dx) > Math.abs(dy) ? (dx < 0 ? 2 : 3) : (dy < 0 ? 0 : 1));
  });
  ['pointerup', 'pointercancel'].forEach((t) => document.addEventListener(t, () => { swipeFrom = null; }));
  ['pointerup', 'pointercancel'].forEach((t) => document.addEventListener(t, holdEnd));
  window.addEventListener('blur', holdEnd);
  document.addEventListener('contextmenu', (ev) => { if (ev.target.closest('.hot')) ev.preventDefault(); });

  app.addEventListener('click', async (ev) => {
    const b = ev.target.closest('button'); if (!b || b.disabled) return;
    const d = b.dataset;
    if (d.light) { sfx.tap(); if (d.light === '1') LIGHT.on(); else LIGHT.off(); return; }
    if (d.opt) {
      sfx.tap();
      const v = d.val;
      if (d.opt === 'wrong') { act('bomb_set_wrong', { p_on: v === '1' }); return; }
      if (d.opt === 'bombs') { act('bomb_set_bombs', { p_bombs: Number(v) }); return; }
      act('bomb_set_options', d.opt === 'mode' ? { p_mode: v } : d.opt === 'fuse' ? { p_fuse: v } : { p_rounds: Number(v) });
      return;
    }
    switch (d.act) {
      case 'start': sfx.tap(); act('bomb_start_game', {}, b); break;
      case 'next': sfx.tap(); act('bomb_next', {}, b); break;
      case 'again': sfx.tap(); act('bomb_play_again', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'share': {
        const url = `${location.origin}${location.pathname}`;
        try {
          if (navigator.share) await navigator.share({ title: 'Short Fuse', text: 'Join my Short Fuse lobby!', url });
          else { await navigator.clipboard.writeText(url); toast('Link copied'); }
        } catch { /* share sheet dismissed */ }
        break;
      }
      case 'leave':
        if (d.sure) { rpc('bomb_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
        else { d.sure = '1'; b.textContent = 'Leave?'; b.classList.add('danger'); setTimeout(() => { if (b.isConnected) { delete d.sure; b.textContent = '✕'; b.classList.remove('danger'); } }, 2500); }
        break;
      default:
    }
  });

  // ------------------------------------------------------------------ boot
  render();
  if (document.readyState === 'complete') LIGHT.start(); else window.addEventListener('load', () => LIGHT.start(), { once: true });      // opening the camera sooner can hold up the page
  if (code) {
    checkLobby().then((lobby) => {
      if (lobby && lobby.code !== code) { code = null; store.set('code', null); return; }
      refresh();
    });
  }
})();
