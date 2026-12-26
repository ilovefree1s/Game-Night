/* Station Zero: game client.
   The rules live in the database (supabase/station-zero/schema.sql): it knows where the virus and every
   item is hidden and never tells the phones. This file draws the station, the keypad, and does the talking. */
(() => {
  'use strict';

  // ------------------------------------------------------------------ setup
  const params = new URLSearchParams(location.search);
  const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname);
  const NS = params.get('p') ? `szero${params.get('p')}_` : 'szero_';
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


  sfx.key = () => tone(880, 0, 0.06, 'square', 0.05);
  sfx.good = () => { tone(660, 0, 0.1); tone(990, 0.1, 0.18); };
  sfx.bad = () => { tone(180, 0, 0.25, 'sawtooth', 0.07); };

  // ------------------------------------------------------------------ the station
  const HUE = { red: '#ff4d6d', yellow: '#ffd447', green: '#3dff8b', blue: '#3d9bff' };
  const NAMES = ['red', 'yellow', 'green', 'blue'];
  const CMD = { commando: ['100', '101', '102', '110'], probe: ['111', '112', '120', '121'] };   // codes you key in to attack a piece
  const BTN = ['0', '1', '2', 'R'];
  const cap = (s) => s.charAt(0).toUpperCase() + s.slice(1);
  let MAP = null; let NODE = {}; let ADJ = {};
  async function loadMap() {
    if (MAP) return;
    const m = await rpc('szero_map', {});
    NODE = Object.fromEntries(m.nodes.map((n) => [n.id, n])); ADJ = {};
    for (const [a, b] of m.edges) { (ADJ[a] = ADJ[a] || []).push(b); (ADJ[b] = ADJ[b] || []).push(a); }
    MAP = m; regions = {}; render();
  }

  // Where a piece could go this turn. The server checks it too; this is only to light up the board.
  const shut = (n) => n.sector && S.room.closed.includes(n.sector);
  function reach(pl, from, probe) {
    if (!MAP || !from) return [];
    const seen = new Set([from]); let frontier = [from]; const dest = [from];
    for (let i = 0; probe ? frontier.length : i < 3; i++) {
      const next = [];
      for (const a of frontier) for (const b of ADJ[a] || []) {
        const n = NODE[b]; if (seen.has(b)) continue;
        if (probe) {
          seen.add(b); if (shut(n)) continue;
          if (n.kind === 'pad') next.push(b); else if (n.kind !== 'room' || pl.cards.includes(n.color)) dest.push(b);
        } else {
          if (shut(n) || (n.kind === 'room' && !pl.cards.includes(n.color))) continue;
          seen.add(b); next.push(b); dest.push(b);
        }
      }
      frontier = next;
    }
    return dest;
  }

  // ------------------------------------------------------------------ the voices
  // Everything the station and the virus say. All phones show the words; the phone of whoever's turn it is says them aloud.
  const ITEM = (it) => (it && it.startsWith('card:') ? `${it.slice(5)} access card` : it === 'probe' ? 'probe' : it || 'equipment');
  const LINES = {
    start: (d) => `Station Zero has been taken over. Commandos, find the virus and destroy it before time runs out. ${cap(d.color)} goes first.`,
    turn: (d) => `${cap(d.color)} commando.`,
    denied: () => 'Access denied.',
    wrong_code: () => 'Wrong.',
    nothing: () => 'Nothing here.',
    found_card: (d) => `${cap(d.card)} access card acquired.`,
    found_avd: (d) => `${cap(d.avd)} acquired.`,
    found_probe: () => 'Probe activated.',
    code: (d) => `Code ${d.code.split('').join(' ')}.`,
    taunt_knows: (d) => `${cap(d.color)} commando knows too much!`,
    teleport_trap: (d) => `Wrong room, human. Enjoy the ride to ${d.bay} docking bay.`,
    teleported: (d) => `Teleported to ${d.bay} docking bay.`,
    gave: (d) => `${cap(d.from)} hands the ${ITEM(d.item)} to ${d.to}.`,
    trapped: (d) => `The doors are sealed, human. You are going nowhere.`,
    still_trapped: (d) => `${cap(d.color)} commando is sealed in. Send help.`,
    rescued: (d) => `${cap(d.color)} commando is free. Rescued by the ${d.by} ${d.piece}.`,
    escaped: (d) => `${cap(d.color)} commando breaks out.`,
    breach: (d) => `Security breach! Energize ${d.n} shield${d.n === 1 ? '' : 's'}. Now!`,
    breach_blocked: () => 'Your shields held. This time.',
    breach_hit: (d) => (d.lost === 'teleport' ? `Too slow. Off you go, to ${d.bay} docking bay.` : `Too slow. Your ${ITEM(d.lost)} is gone.`),
    attack: (d) => `${cap(d.attacker)} attacks the ${d.color} ${d.piece}! ${cap(d.color)}, energize ${d.n} shield${d.n === 1 ? '' : 's'}.`,
    attack_miss: () => 'Attack blocked.',
    attack_hit: (d) => (d.result === 'probe' ? `Direct hit. ${cap(d.color)} probe destroyed.`
      : d.result === 'teleport' ? `Direct hit. ${cap(d.color)} commando thrown to ${d.bay} docking bay.`
        : d.result === 'steal' ? `Direct hit. ${cap(ITEM(d.item))} stolen from ${d.color}.`
          : `Direct hit. ${cap(d.color)} loses the ${ITEM(d.item)}.`),
    time: (d) => `${d.minutes} minute${d.minutes === 1 ? '' : 's'} left, humans. Then this station is mine.`,
    shutdown: (d) => `I am shutting down ${d.sector} sector. Get out.`,
    probe_destroyed: (d) => `${cap(d.color)} probe. Destroyed.`,
    battle: () => 'So. You found me. Pick your button, human. Choose wrong and I am still here.',
    battle_miss: () => 'Wrong button! You cannot stop me.',
    win: (d) => `No! This cannot be! ${cap(d.color)} commando has destroyed the virus. Station Zero is safe.`,
    lose: () => 'Time is up. Station Zero belongs to me now. Goodbye, humans.',
  };
  // Other ways the virus says the same thing. The game picks one each time.
  const ALTS = {
    breach_blocked: ['Lucky. That will not happen twice.', 'Hmm. Faster than you look.', 'Enjoy that. It was the last time.'],
    battle_miss: ['Wrong! Did you really think it would be that easy?', 'Ha! Wrong button, human.', 'Wrong. Again, wrong. Always wrong.'],
    trapped: ['Locked in. Get comfortable, human.', 'Click. That was the door, human. It is not opening.'],
    battle: ['Ah. A visitor. One button ends me. The others amuse me. Choose.'],
    lose: ['No more time. No more humans.'],
  };
  // Something nasty he sometimes adds after these.
  const TAGS = {
    time: ['Can you feel it slipping away?', 'You should have found me by now.', 'I am getting stronger.', 'Not long now.'],
    breach_hit: ['You humans are so slow.', 'That was almost sad.', 'Did you even try?', 'And you wonder why I am winning.'],
  };
  // Between turns: the virus heckles, and the station begs for help.
  const HECKLES = ['You are wasting my time, humans.', 'I can hear you breathing.', 'Keep looking. You are nowhere near me.',
    'Is that the best you humans can do?', 'I see everything. I am in every wall.', 'Run, little humans. Run.', 'You will never find me.',
    'Pathetic. Simply pathetic.', 'This is my station now.', 'Tick tock, humans. Tick tock.', 'Even your own computer is afraid of me.',
    'I have met smarter toasters.', 'Go ahead. Open another door. I dare you.', 'You smell like fear.', 'Your species makes terrible decisions.',
    'Give up. It will hurt less.', 'Oh, was that your plan? Adorable.', 'I could shut off your air right now. But this is more fun.',
    'Nobody is coming to save you.', 'Your mothers would be so disappointed.', 'Quiet, computer. They cannot help you.', 'You call yourselves commandos?'];
  const PLEAS = ['Please, hurry. I can feel him in my systems.', 'Help me. I can\'t hold him off much longer.', 'I\'m still here, commandos. Please don\'t stop.',
    'He\'s in my memory now. Find him. Please.', 'My defenses are failing. I need you.', 'He wants me to give up. Don\'t let me.'];
  const PLEA_TO = (color) => `${cap(color)} commando, help me. I can't hold on much longer.`;
  const lineOf = (e) => pickLine(e);

  // The talking itself (the virus's delivery and its laugh) lives in voice.js.
  const V = window.SZVoice;
  const synth = V && V.can ? { cancel: V.cancel } : null;
  // After these, the virus laughs.
  const LAUGHS = (e) => ['teleport_trap', 'trapped', 'breach_hit', 'shutdown', 'battle_miss', 'lose', 'probe_destroyed'].includes(e.kind)
    || (e.kind === 'time' && e.data && e.data.minutes <= 3);
  // Every phone makes the same picks, because they come from the room and the line's number. Only lines with a
  // recording are picked, so new ones join in when their recordings are added.
  const recorded = (who) => (t) => !!(V && V.hasClip && V.hasClip(who, t));
  function dice(e, salt) { if (!S || e.seq === undefined) return 0; let h = 5381; for (const c of `${S.room.id}:${e.seq}:${salt}`) h = ((h * 33) ^ c.charCodeAt(0)) >>> 0; h ^= h >>> 15; h = Math.imul(h, 2246822519) >>> 0; return (h ^ (h >>> 13)) >>> 0; }
  function pickLine(e) {
    if (!LINES[e.kind]) return '';
    const all = [LINES[e.kind](e.data || {}), ...(ALTS[e.kind] || []).filter(recorded(e.voice))];
    return all[dice(e, 'line') % all.length];
  }
  // What gets added after a line, if anything: { voice, text }
  function extraOf(e) {
    if (e.seq === undefined) return null;
    const from = (voice, list) => { const l = list.filter(recorded(voice)); return l.length ? { voice, text: l[dice(e, 'which') % l.length] } : null; };
    if (TAGS[e.kind]) return dice(e, 'tag') % 2 ? from('virus', TAGS[e.kind]) : null;
    if (e.kind !== 'turn') return null;
    const r = dice(e, 'talk') % 12;                       // about 2 turns in 5 get some chatter
    return r < 3 ? from('virus', HECKLES) : r < 5 ? from('station', [...PLEAS, PLEA_TO((e.data || {}).color)]) : null;
  }
  let lastSaid = null;
  function say(e) {
    lastSaid = e;
    if (!V || muted) return;
    const vol = window.GNAudio ? Math.min(1, window.GNAudio.sfx()) : 1; if (vol <= 0) return;
    const more = extraOf(e); const laughs = e.voice === 'virus' && LAUGHS(e); const tag = more && e.voice === 'virus';
    try {
      V.speak(lineOf(e), e.voice, { volume: vol, laugh: laughs && !tag });
      if (more) V.speak(more.text, more.voice, { volume: vol, laugh: laughs && tag, skippable: !tag });
    } catch { /* speech is optional */ }
  }

  // ------------------------------------------------------------------ state + sync
  let S = null; let code = store.get('code'); let offset = 0;
  let busy = false; let again = false; let offline = false; let channel = null;
  let openLobby = null;
  let seenSeq = -1;                   // last line this phone has shown
  let keys = '';                      // what I've typed on the keypad this turn
  let teleporting = false;            // I pressed 0 on a docking bay and may pick another bay
  let shields = [];                   // buttons I've pressed to answer an alarm
  let showSecret = false;
  let secretDraft = null;             // what I'm part-way through typing as my secret code
  let secretBad = false;

  const player = (id) => (S && S.players.find((p) => p.id === id)) || { nickname: 'Someone', slot: 0, color: 'red', cards: [], avds: [] };
  const me = () => player(S.me);
  const isHost = () => S && S.room.host_id === S.me;
  const myTurn = () => S && S.room.phase === 'play' && S.room.turn_id === S.me && !S.room.pending;
  const myAlarm = () => S && S.room.phase === 'play' && S.room.pending && S.room.pending.pid === S.me;
  const crew = () => S.players.filter((p) => p.playing);
  const iWon = () => { const r = S.room; if (r.outcome !== 'commando') return false; const w = player(r.winner_id); return r.winner_id === S.me || allies(me(), w); };
  const hue = (p) => HUE[p.color];
  const dot = (p) => `<span class="dot" style="--c:${hue(p)}"></span>`;
  const turnPos = () => (S.room.turn_piece === 'probe' ? me().probe_pos : me().pos);
  // Who is on whose side. Free-for-all: nobody. Teams: red and green against yellow and blue. Co-op: everybody.
  const mode = () => S.room.mode || 'ffa';
  const allies = (a, b) => a.id !== b.id && (mode() === 'coop' || (mode() === 'teams' && a.slot % 2 === b.slot % 2));
  const teamName = (p) => (p.slot % 2 === 0 ? 'Team 1' : 'Team 2');
  const MODES = [['ffa', 'Every commando for themselves', 'One winner, like the original.'],
    ['teams', '2 v 2', 'Red and green against yellow and blue.'],
    ['coop', 'Everyone against the virus', 'Win or lose together. No attacks.']];

  function accept(state) {
    if (S && state.room.id === S.room.id && state.room.version < S.room.version) return;
    const prev = S;
    S = state; offset = state.now - Date.now();
    code = state.room.code; store.set('code', code);
    subscribe(state.room.id);
    if (window.GNAway) window.GNAway('szero', state, (id) => rpc('gnaway_skip', { p_game: 'szero', p_code: code, p_token: token, p_player: id }).catch((e) => toast(e.message)).then(refresh));
    if (!myTurn()) { keys = ''; teleporting = false; }
    if (!myAlarm()) shields = [];
    if (prev && (prev.room.turn_id !== S.room.turn_id || prev.room.turn_piece !== S.room.turn_piece)) { keys = ''; teleporting = false; }
    render();
    react(prev, state);
    armAlarm();
  }

  // When someone's time to answer an alarm runs out, check in so the server can settle it.
  let alarmTimer = 0;
  function armAlarm() {
    clearTimeout(alarmTimer);
    const p = S && S.room.pending; if (!p) return;
    alarmTimer = setTimeout(refresh, Math.max(300, p.expires - (Date.now() + offset) + 250));
  }

  async function refresh() {
    if (!code) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      accept(await rpc('szero_get_state', { p_code: code, p_token: token }));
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
    channel = sb.channel('szero-' + roomId)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'szero_pings', filter: `room_id=eq.${roomId}` }, refresh)
      .subscribe();
    channel.roomId = roomId;
  }

  function leaveLocal() {
    if (channel && sb) { sb.removeChannel(channel); channel = null; }
    if (synth) synth.cancel();
    S = null; code = null; store.set('code', null); regions = {}; lastScreen = ''; seenSeq = -1; keys = ''; render();
  }

  setInterval(refresh, 2500);
  document.addEventListener('visibilitychange', () => { if (!document.hidden) refresh(); });
  window.addEventListener('online', refresh);

  async function act(fn, args = {}, btn) {
    if (btn) btn.disabled = true;
    try { accept(await rpc(fn, { p_code: code, p_token: token, ...args })); return true; }
    catch (e) {
      toast(e.message); sfx.bad(); refresh();
      if (/^Access denied/.test(e.message)) say({ voice: 'station', kind: 'denied' });
      else if (/^Wrong/.test(e.message)) say({ voice: 'station', kind: 'wrong_code' });
      return false;
    }
    finally { if (btn && btn.isConnected) btn.disabled = false; }
  }

  function react(prev, next) {
    const evs = next.room.events || [];
    if (seenSeq < 0) seenSeq = prev ? next.room.event_seq : Math.max(0, next.room.event_seq - (next.room.phase === 'play' && next.room.event_seq <= 2 ? 2 : 0));
    const fresh = evs.filter((e) => e.seq > seenSeq);
    seenSeq = Math.max(seenSeq, next.room.event_seq);
    for (const e of fresh) {
      // the phone of whoever's turn it was does the talking; if they've dropped off, the host's phone covers
      const sp = next.players.find((p) => p.id === e.speaker);
      const mine = e.speaker === next.me || ((!sp || !sp.connected) && next.room.host_id === next.me);
      if (mine) say(e); else lastSaid = e;
      if (e.kind === 'breach' || e.kind === 'attack' || e.kind === 'shutdown' || e.kind === 'trapped') { sfx.alarm(); if (navigator.vibrate && next.room.pending && next.room.pending.pid === next.me) navigator.vibrate([200, 80, 200]); }
      if (/^found_/.test(e.kind)) sfx.good();
    }
    const a = prev && prev.room; const b = next.room;
    if (a && a.phase === b.phase) {
      if (b.turn_id === next.me && a.turn_id !== next.me && navigator.vibrate) navigator.vibrate(80);
      return;
    }
    if (b.phase === 'play' && a) sfx.deal();
    if (b.phase === 'over' && a) setTimeout(iWon() ? sfx.win : sfx.lose, 600);
  }

  // ------------------------------------------------------------------ menu (one shared lobby, no codes)
  function menuHtml() {
    return `<section class="menu">
      <a class="hub-link" href="../../" aria-label="Back to all games">← BACK</a>
      <svg class="logo-art" viewBox="0 0 120 120" aria-hidden="true">
        <circle cx="60" cy="60" r="50" fill="none" stroke="#3d9bff" stroke-width="3"/><circle cx="60" cy="60" r="30" fill="none" stroke="#ff4d6d" stroke-width="3"/>
        <path d="M60 10v20M60 90v20M10 60h20M90 60h20" stroke="#fff" stroke-width="3" stroke-linecap="round"/>
        <path d="M60 46l12 14-12 14-12-14z" fill="#ff4d6d"/><circle cx="60" cy="60" r="4" fill="#0b0d14"/>
      </svg>
      <h1 class="logo"><span>STATION</span><span>ZERO</span></h1>
      <p class="tagline">A virus has the station.<br>Find it. Arm up. Destroy it.</p>
      <form id="menu-form" autocomplete="off">
        ${nameField()}
        <button class="btn primary" id="main-btn" type="submit">Create lobby</button>
      </form>
      <p class="lobby-info" id="lobby-info">&nbsp;</p>
      <button class="link" id="fresh-btn" data-act="fresh" hidden>Start a new lobby instead</button>
      <details class="how"><summary>How to play</summary>${howHtml()}</details>
      <button class="link" data-act="mute">${muted ? 'Sound is off' : 'Sound is on'}</button>
    </section>`;
  }
  const howHtml = () => `<ol>
    <li>The virus hides in one room. Beat it before the hidden clock runs out, or <b>everyone loses</b>.</li>
    <li>On your turn, <b>move up to 3 spaces</b>, then tap <b>Search room</b> (or type the room's number) to see what's inside, or tap <b>Pass</b>.</li>
    <li>Rooms hide <b>access cards</b> (to open red, blue and yellow rooms), your <b>probe</b> (a second piece that searches for you) and three <b>devices</b>: the Negatron in a red room, the Disruptor in a blue room, the Decoder in a yellow room.</li>
    <li>After every search the station reads out a code. If it's <b>your secret code</b>, the virus is in that room.</li>
    <li>Share a space with another player? Key in their <b>command code</b>, then a secret button, to attack. They energize shields to block.</li>
    <li>On a docking bay, press <b>0</b> to teleport to another bay.</li>
    <li>With all 3 devices, explore the virus's room and pick the right button out of 0, 1, 2 and R to destroy it.</li>
    <li>The host can also pick <b>2 v 2</b> or <b>everyone against the virus</b>. There you can't attack your own side, and you can hand a card or device to an ally on your space. When it's everyone against the virus, a room may also <b>seal you in</b> until someone's commando or probe (or your own probe) comes to that room.</li>
  </ol>`;
  function paintMenu() {
    const btn = $('#main-btn'); if (!btn) return;
    const info = $('#lobby-info'); const fresh = $('#fresh-btn');
    if (openLobby) {
      const n = openLobby.players.length;
      btn.textContent = openLobby.phase === 'play' ? 'Join (mission in progress)' : 'Join lobby';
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
    try { openLobby = await rpc('szero_current_lobby', {}); paintMenu(); } catch { /* keep the last answer */ }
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
        ? await rpc('szero_join_room', { p_code: lobby.code, p_nickname: nickname, p_token: token })
        : await rpc('szero_create_room', { p_nickname: nickname, p_token: token });
      sfx.tap(); S = null; seenSeq = -1; accept(state);
    } catch (e) { toast(e.message); if (btn.isConnected) btn.disabled = false; }
  }

  // ------------------------------------------------------------------ pieces of the screen
  const topbar = () => `<header class="topbar">
    <button class="chip" data-act="leave" aria-label="Leave game">✕</button>
    <div class="title">${S.room.phase === 'lobby' ? 'Lobby' : S.room.phase === 'over' ? 'Mission over' : 'Station Zero'}</div>
    <button class="chip" data-act="mute" aria-label="Toggle sound">${muted ? '🔇' : '🔊'}</button>
  </header>`;

  const SKILL = ['Level 0 · longest clock', 'Level 1 · shorter clock', 'Level 2 · shortest, no shutdowns'];
  function lobbyHtml() {
    const ps = S.players; const sec = S.my.secret;
    return `<div class="center"><p class="eyebrow">Commandos</p><h1>${ps.length} of 4 aboard</h1></div>
      <ul class="roster">${ps.map((p) => `<li class="row" style="--c:${hue(p)}">${dot(p)}<span class="who">${esc(p.nickname)}${p.id === S.me ? ' <em>(you)</em>' : ''}</span>
        <span class="tag col">${cap(p.color)}</span>${mode() === 'teams' ? `<span class="tag team t${p.slot % 2}">${teamName(p)}</span>` : ''}${p.id === S.room.host_id ? '<span class="tag host">Host</span>' : ''}${p.connected ? '' : '<span class="tag">away</span>'}</li>`).join('')}</ul>
      <h3><span>Your secret code</span></h3>
      <div class="secret-type">
        <input id="secret-in" inputmode="numeric" pattern="[0-2]{2}" maxlength="2" autocomplete="off" value="${esc(secretDraft === null ? sec : secretDraft)}" aria-label="Your secret code: two digits, each 0, 1 or 2">
      </div>
      <p class="secret-msg ${secretBad ? 'bad' : ''}" id="secret-msg">${secretBad ? 'Only the digits 0, 1 and 2, like the buttons on the keypad.' : 'Type two digits. Each one is 0, 1 or 2.'}</p>
      <p class="dim center">Every player picks their own, on their own phone. Keep it to yourself: when the station reads out <b>${sec[0]} ${sec[1]}</b> after you search a room, the virus is in there.</p>
      <h3><span>Who's against who</span></h3>
      <div class="seg skill modes">${MODES.map(([id, t, sub]) => `<button data-mode="${id}" class="${mode() === id ? 'on' : ''}" ${isHost() ? '' : 'disabled'}>${t}<small>${sub}</small></button>`).join('')}</div>
      ${mode() === 'teams' && ps.length !== 4 ? '<p class="dim center">2 v 2 is made for 4 players. With fewer, the sides are uneven.</p>' : ''}
      ${mode() === 'coop' ? '<p class="dim center">In this mode a room can seal you in. Someone has to come and get you, or you miss turns until you break out.</p>' : ''}
      <h3><span>Skill level</span></h3>
      <div class="seg skill">${SKILL.map((t, i) => `<button data-skill="${i}" class="${S.room.skill === i ? 'on' : ''}" ${isHost() ? '' : 'disabled'}>${t}</button>`).join('')}</div>
      ${isHost() ? `<button class="btn primary" data-act="start">Start mission</button>` : `<p class="dim center">Waiting for ${esc(player(S.room.host_id).nickname)} to start…</p>`}
      <p class="dim center">1 to 4 players. Turn your volume up: the phone of whoever's turn it is does the talking.</p>
      <details class="how"><summary>How to play</summary>${howHtml()}</details>`;
  }

  // The station: four sectors, each with a docking bay, pads and six rooms.
  const RW = 98; const RH = 66;
  function boardHtml() {
    if (!MAP) return '<div class="board-wrap"><p class="dim center">Loading the station…</p></div>';
    const r = S.room; const m = me(); const over = r.phase === 'over';
    const mineNow = myTurn() && m.playing;
    const can = mineNow ? reach(m, r.turn_from, r.turn_piece === 'probe') : [];
    const bays = teleporting ? MAP.nodes.filter((n) => n.kind === 'bay' && !shut(n) && n.id !== turnPos()).map((n) => n.id) : [];
    let out = '<rect class="hull" x="6" y="6" width="988" height="988" rx="60"/>';
    const Q = { red: [20, 20], yellow: [506, 20], green: [506, 506], blue: [20, 506] };
    for (const s of NAMES) out += `<rect class="sector ${r.closed.includes(s) ? 'closed' : ''}" style="--c:${HUE[s]}" x="${Q[s][0]}" y="${Q[s][1]}" width="474" height="474" rx="44"/>`;
    for (const [a, b] of MAP.edges) { const A = NODE[a]; const B = NODE[b]; out += `<path class="tube ${shut(A) || shut(B) ? 'closed' : ''}" d="M${A.x} ${A.y}L${B.x} ${B.y}"/>`; }
    out += '<circle class="core" cx="500" cy="500" r="46"/><text class="core-t" x="500" y="494">STATION</text><text class="core-t" x="500" y="514">ZERO</text>';
    for (const n of MAP.nodes) {
      const cls = `${shut(n) ? 'closed' : ''} ${can.includes(n.id) && !teleporting ? 'can' : ''} ${bays.includes(n.id) ? 'can' : ''}`;
      if (n.kind === 'room') {
        const mark = S.my.log[n.id]; const virus = over && r.virus_node === n.id;
        out += `<g class="room ${cls} ${virus ? 'virus' : ''}" data-node="${n.id}" style="--c:${HUE[n.color]}">
          <rect x="${n.x - RW / 2}" y="${n.y - RH / 2}" width="${RW}" height="${RH}" rx="12"/>
          <text class="rc" x="${n.x}" y="${n.y + 2}">${n.code}</text>
          ${virus ? `<text class="mark v" x="${n.x}" y="${n.y - RH / 2 - 8}">VIRUS</text>` : mark ? `<g class="mark m${mark === '+' ? 'p' : mark === '-' ? 'n' : mark === 'V' ? 'v' : 'z'}"><circle cx="${n.x + RW / 2 - 6}" cy="${n.y - RH / 2 + 6}" r="15"/><text x="${n.x + RW / 2 - 6}" y="${n.y - RH / 2 + 7}">${mark === '+' ? '+' : mark === '-' ? '−' : mark === 'V' ? 'V' : '·'}</text></g>` : ''}</g>`;
      } else if (n.kind === 'bay') {
        const h = [0, 1, 2, 3, 4, 5].map((i) => `${(n.x + 40 * Math.cos(Math.PI / 3 * i)).toFixed(1)},${(n.y + 40 * Math.sin(Math.PI / 3 * i)).toFixed(1)}`).join(' ');
        out += `<g class="bay ${cls}" data-node="${n.id}" style="--c:${HUE[n.color]}"><polygon points="${h}"/><text x="${n.x}" y="${n.y + 1}">BAY</text></g>`;
      } else {
        out += `<g class="pad ${cls}" data-node="${n.id}"><circle cx="${n.x}" cy="${n.y}" r="19"/></g>`;
      }
    }
    // pieces: commandos are discs, probes are diamonds
    const at = {};
    const put = (node, html) => { (at[node] = at[node] || []).push(html); };
    for (const p of crew()) {
      const turnC = r.phase === 'play' && r.turn_id === p.id;
      if (p.pos) put(p.pos, (x, y) => `<g class="man ${turnC && r.turn_piece === 'commando' ? 'turn' : ''} ${p.id === S.me ? 'me' : ''} ${p.trapped ? 'trapped' : ''}" style="--c:${hue(p)}" transform="translate(${x} ${y})">${p.trapped ? '<circle class="cage" r="27"/>' : ''}<circle r="19"/><text y="1">${esc((p.nickname || '?').trim().charAt(0).toUpperCase())}</text></g>`);
      if (p.has_probe && p.probe_pos) put(p.probe_pos, (x, y) => `<g class="probe ${turnC && r.turn_piece === 'probe' ? 'turn' : ''}" style="--c:${hue(p)}" transform="translate(${x} ${y})"><path d="M0 -19L17 0L0 19L-17 0Z"/><text y="1">P</text></g>`);
    }
    for (const [node, list] of Object.entries(at)) {
      const n = NODE[node]; if (!n) continue;
      const dy = n.kind === 'room' ? 42 : 0;      // under the room's code, so it stays readable
      list.forEach((fn, i) => { out += fn(n.x + (i - (list.length - 1) / 2) * 34, n.y + dy); });
    }
    return `<div class="board-wrap"><svg class="board" viewBox="0 0 1000 1000" role="img" aria-label="The station">${out}</svg></div>`;
  }

  function statusHtml() {
    const r = S.room; const t = player(r.turn_id); const pd = r.pending;
    if (pd) {
      const w = player(pd.pid);
      if (pd.pid === S.me) return `<p class="status alarm">${pd.type === 'battle' ? 'Pick a button to destroy the virus!' : (pd.n === 1 ? 'Energize 1 shield: press any button!' : `Energize ${pd.n} shields: press ${pd.n} different buttons!`)}</p>`;
      return `<p class="status" style="--c:${hue(w)}"><b>${esc(w.nickname)}</b> ${pd.type === 'battle' ? 'is facing the virus…' : 'is raising shields…'}</p>`;
    }
    const piece = r.turn_piece === 'probe' ? 'probe' : 'commando';
    if (r.turn_id === S.me) {
      if (teleporting) return `<p class="status" style="--c:${hue(t)}">Tap a docking bay to teleport, or press <b>0</b> to stay.</p>`;
      return `<p class="status" style="--c:${hue(t)}"><b>Your ${piece}.</b> Move, then press a button.</p>`;
    }
    if (me().trapped) return `<p class="status alarm">You're sealed in! Someone has to reach your room.</p>`;
    return `<p class="status" style="--c:${hue(t)}"><b>${esc(t.nickname)}</b>'s ${piece}</p>`;
  }

  // The last few things said, newest at the bottom.
  function consoleHtml() {
    const evs = (S.room.events || []).slice(-3);
    if (!evs.length) return '<div class="console"><p class="dim">…</p></div>';
    const said = evs.flatMap((e) => { const more = extraOf(e); return [{ voice: e.voice, text: lineOf(e) }, ...(more ? [more] : [])]; }).slice(-3);
    return `<div class="console">${said.map((l, i) => `<p class="${l.voice} ${i === said.length - 1 ? 'new' : ''}"><i>${l.voice === 'virus' ? 'VIRUS' : 'STATION'}</i> ${esc(l.text)}</p>`).join('')}</div>`;
  }

  function keypadHtml() {
    const alarm = myAlarm(); const mine = myTurn() && me().playing;
    const here = mine && MAP ? NODE[turnPos()] : null;
    let screenTxt = '&nbsp;'; let hint = '';
    if (alarm) {
      const pd = S.room.pending; const left = Math.max(0, Math.ceil((pd.expires - (Date.now() + offset)) / 1000));
      screenTxt = pd.type === 'battle' ? '?' : (shields.map((b) => BTN[b]).join(' ') || '_');
      hint = `${left}s`;
    } else if (mine) {
      screenTxt = keys ? `${keys.split('').join(' ')} _` : '_';
      if (teleporting) hint = 'Tap a bay, or 0 to stay';
      else if (!keys) hint = here && here.kind === 'room' ? 'Search, or pass' : here && here.kind === 'bay' ? '0 = pass or teleport' : '0 = pass';
      else if (keys[0] === '2' || keys[0] === '0') hint = 'Room number…';
      else if (keys[0] === '1' && keys.length < 3) hint = 'Command code…';
      else if (keys[0] === '1') hint = 'Now your secret attack button';
    }
    const off = !(alarm || mine);
    const quick = mine && !alarm && !keys && !teleporting && here ? `<div class="quick">${here.kind === 'room' ? `<button class="go" data-act="explore">Search room ${here.code}</button><button data-act="pass">Pass</button>`
      : here.kind === 'bay' ? '<button data-key="0">Pass or teleport</button>' : '<button data-act="pass">Pass</button>'}</div>` : '';
    return `<div class="keypad ${alarm ? 'alarm' : ''} ${off ? 'off' : ''}">${quick}
      <div class="lcd"><span class="typed">${screenTxt}</span><span class="hint">${hint}</span></div>
      <div class="keys">${BTN.map((b, i) => `<button data-key="${i}" class="${alarm && shields.includes(i) ? 'on' : ''}" ${off ? 'disabled' : ''}>${b}</button>`).join('')}
        <button class="clr" data-act="clear" ${mine && (keys || teleporting) ? '' : 'disabled'}>Clear</button></div>
    </div>`;
  }

  // Handing something to someone on your side who is standing on your space. It uses your turn.
  function giveHtml() {
    if (!myTurn() || S.room.turn_piece !== 'commando' || keys || teleporting) return '';
    const m = me(); const rows = [];
    for (const p of crew()) {
      if (!allies(m, p) || p.pos !== m.pos) continue;
      for (const c of m.cards) if (c !== 'green' && !p.cards.includes(c)) rows.push([`card:${c}`, `${cap(c)} card`, HUE[c], p]);
      for (const a of m.avds) if (!p.avds.includes(a)) rows.push([a, cap(a), '#fff', p]);
    }
    if (!rows.length) return '';
    return `<div class="give"><p>Give instead of pressing a button:</p>${rows.map(([item, label, k, p]) => `<button data-give="${item}" data-to="${p.id}" style="--k:${k}">${label} → ${esc(p.nickname)}</button>`).join('')}</div>`;
  }

  const CARD_ORDER = ['green', 'red', 'blue', 'yellow'];
  const AVDS = [['negatron', 'Negatron', 'red'], ['disruptor', 'Disruptor', 'blue'], ['decoder', 'Decoder', 'yellow']];
  function gearHtml() {
    return `<ul class="gear">${crew().map((p) => `<li class="${S.room.turn_id === p.id ? 'turn' : ''}" style="--c:${hue(p)}">
      <div class="g-top">${dot(p)}<span class="who">${esc(p.nickname)}${p.id === S.me ? ' <em>(you)</em>' : ''}</span>
        ${p.id === S.me ? '' : allies(me(), p) ? '<span class="cc ally">on your side</span>' : `<span class="cc" title="Command codes">⚔ ${CMD.commando[p.slot]}${p.has_probe ? ` · probe ${CMD.probe[p.slot]}` : ''}</span>`}
        ${p.trapped ? '<span class="tag sealed">sealed in</span>' : ''}
        ${p.id !== S.me ? '' : `<button class="cc mine" data-act="secret">${showSecret ? `My code ${S.my.secret[0]} ${S.my.secret[1]}` : 'My code • •'}</button>`}
        ${p.connected ? '' : '<span class="tag">away</span>'}</div>
      <div class="g-items">
        ${CARD_ORDER.map((c) => `<span class="card ${p.cards.includes(c) ? 'has' : ''}" style="--k:${HUE[c]}" title="${c} access card"></span>`).join('')}
        <span class="sep"></span>
        ${AVDS.map(([id, label, c]) => `<span class="avd ${p.avds.includes(id) ? 'has' : ''}" style="--k:${HUE[c]}">${label}</span>`).join('')}
        <span class="avd pr ${p.has_probe ? 'has' : ''}" style="--k:#fff">Probe</span>
      </div></li>`).join('')}</ul>
      <p class="legend"><span class="lg mp">+</span> found something <span class="lg mn">−</span> trap <span class="lg mz">·</span> empty <span class="lg mv">V</span> virus</p>`;
  }

  function overHtml() {
    const r = S.room; const w = player(r.winner_id);
    let banner;
    if (r.outcome !== 'commando') {
      banner = `<div class="banner" style="--c:#ff3d5a"><p class="eyebrow">Time ran out</p><h1>The virus wins</h1><p class="dim">Everybody loses. It was hiding in the marked room.</p></div>`;
    } else if (mode() === 'coop') {
      banner = `<div class="banner" style="--c:#3dff8b"><p class="eyebrow">Virus destroyed</p><h1>You all win!</h1><p class="dim">${esc(w.nickname)} struck the final blow. Station Zero is safe.</p></div>`;
    } else if (mode() === 'teams') {
      const side = crew().filter((p) => p.id === w.id || allies(w, p)).map((p) => esc(p.nickname)).join(' and ');
      banner = `<div class="banner" style="--c:${hue(w)}"><p class="eyebrow">Virus destroyed</p><h1>${iWon() ? 'Your side wins!' : `${teamName(w)} wins`}</h1><p class="dim">${side} saved Station Zero.</p></div>`;
    } else {
      banner = `<div class="banner" style="--c:${hue(w)}"><p class="eyebrow">Virus destroyed</p><h1>${r.winner_id === S.me ? 'You win!' : `${esc(w.nickname)} wins!`}</h1><p class="dim">Station Zero is safe.</p></div>`;
    }
    return `${banner}${consoleHtml()}${boardHtml()}
      ${isHost() ? `<button class="btn primary" data-act="start">New mission</button><button class="btn ghost" data-act="lobby">Back to lobby</button>` : `<p class="dim center">Waiting for ${esc(player(r.host_id).nickname)}…</p>`}`;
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
    if (ph !== 'lobby') loadMap().catch(() => {});
    if (ph === 'play') {
      screen('game:play', '<div id="r-top"></div><section><div id="r-status"></div><div id="r-console"></div><div id="r-board"></div><div id="r-keys"></div><div id="r-give"></div><div id="r-gear"></div></section>');
      patch('r-top', topbar()); patch('r-status', statusHtml()); patch('r-console', consoleHtml());
      patch('r-board', boardHtml()); patch('r-keys', keypadHtml()); patch('r-give', giveHtml()); patch('r-gear', gearHtml());
      return;
    }
    screen('game:' + ph, '<div id="r-top"></div><section><div id="r-main"></div></section>');
    patch('r-top', topbar());
    const typing = document.activeElement && document.activeElement.id === 'secret-in';
    patch('r-main', (ph === 'lobby' ? lobbyHtml : overHtml)());
    if (typing) { const el = $('#secret-in'); if (el && document.activeElement !== el) { el.focus(); el.setSelectionRange(el.value.length, el.value.length); } }
  }
  setInterval(() => { if (S && S.room.phase === 'play' && S.room.pending) patch('r-keys', keypadHtml()); }, 500);   // alarm countdown

  // ------------------------------------------------------------------ touch
  // The keypad works like the original's four buttons:
  //   0             pass (on a docking bay it first offers a teleport)
  //   2 + 3 digits  explore the room with that code
  //   3-digit command code (they all start with 1) + one more button: attack
  //   R             say the last message again
  async function pressKey(i) {
    sfx.key();
    if (myAlarm()) {
      const pd = S.room.pending;
      if (pd.type === 'battle') { await act('szero_press', { p_buttons: [i] }); return; }
      if (shields.includes(i)) return;
      shields.push(i); render();
      if (shields.length >= pd.n) { const b = shields.slice(); await act('szero_press', { p_buttons: b }); shields = []; render(); }
      return;
    }
    if (!myTurn()) return;
    const here = MAP ? NODE[turnPos()] : null;
    if (teleporting) { if (i === 0) { teleporting = false; await act('szero_pass', {}); } return; }
    if (!keys) {
      if (i === 3) { if (lastSaid) { if (synth) synth.cancel(); say(lastSaid); } return; }
      if (i === 0) {
        if (here && here.kind === 'bay' && MAP.nodes.some((n) => n.kind === 'bay' && n.id !== here.id && !shut(n))) { teleporting = true; render(); return; }
        // In a room, 0 can be the start of the room's number, so it never passes by itself. The Pass button does that.
        if (!here || here.kind !== 'room') { await act('szero_pass', {}); return; }
      }
      keys = BTN[i]; render(); return;
    }
    // Typing just the number of the room you're in searches it. (Some room numbers are also attack codes; if that
    // player is standing here, it's an attack.)
    if (i !== 3 && keys.length === 2 && here && here.kind === 'room' && keys + BTN[i] === here.code && !targetHere(here.code)) {
      keys = ''; await act('szero_explore', { p_room_code: here.code }); render(); return;
    }
    if (keys[0] === '0') {
      if (i === 3) return;
      keys += BTN[i]; render();
      if (keys.length === 3) { const rc = keys; keys = ''; await act('szero_explore', { p_room_code: rc }); render(); }
      return;
    }
    if (keys[0] === '2') {
      if (i === 3) return;
      keys += BTN[i]; render();
      if (keys.length === 4) { const rc = keys.slice(1); keys = ''; await act('szero_explore', { p_room_code: rc }); render(); }
      return;
    }
    // an attack: three digits, then the secret button
    if (keys.length < 3) { if (i === 3) return; keys += BTN[i]; render(); return; }
    const target = keys; keys = '';
    await act('szero_attack', { p_target: target, p_button: i }); render();
  }

  // Is the piece with this command code on my space?
  function targetHere(code) {
    const at = turnPos();
    return crew().some((p) => p.id !== S.me && !allies(me(), p) && ((CMD.commando[p.slot] === code && p.pos === at) || (p.has_probe && CMD.probe[p.slot] === code && p.probe_pos === at)));
  }

  app.addEventListener('click', async (ev) => {
    const nodeEl = ev.target.closest('[data-node]');
    if (nodeEl && S && S.room.phase === 'play') {
      if (!myTurn()) return;
      const id = nodeEl.dataset.node;
      if (teleporting) {
        if (NODE[id].kind === 'bay' && id !== turnPos()) { teleporting = false; sfx.tap(); await act('szero_pass', { p_bay: id }); }
        return;
      }
      if (keys) { toast('Finish or clear what you typed first.'); return; }
      if (id === turnPos()) return;
      sfx.tap(); await act('szero_move', { p_node: id });
      return;
    }
    const b = ev.target.closest('button'); if (!b || b.disabled || (b.form && b.type === 'submit')) return;
    const ds = b.dataset;
    if (ds.key !== undefined) { pressKey(Number(ds.key)); return; }
    if (ds.skill !== undefined) { sfx.tap(); act('szero_set_skill', { p_skill: Number(ds.skill) }, b); return; }
    if (ds.mode) { sfx.tap(); act('szero_set_mode', { p_mode: ds.mode }, b); return; }
    if (ds.give) { sfx.tap(); act('szero_give', { p_item: ds.give, p_to: ds.to }, b); return; }
    switch (ds.act) {
      case 'explore': { const h = MAP && NODE[turnPos()]; if (myTurn() && h) { sfx.tap(); await act('szero_explore', { p_room_code: h.code }, b); } break; }
      case 'pass': if (myTurn()) { sfx.tap(); await act('szero_pass', {}, b); } break;
      case 'clear': keys = ''; teleporting = false; sfx.tap(); render(); break;
      case 'secret': showSecret = !showSecret; render(); break;
      case 'start': sfx.tap(); keys = ''; act('szero_start_game', {}, b); break;
      case 'lobby': sfx.tap(); act('szero_back_to_lobby', {}, b); break;
      case 'mute': muted = !muted; store.set('muted', muted ? '1' : '0'); if (window.GNAudio) window.GNAudio.mute(muted); if (muted && synth) synth.cancel(); if (!muted) sfx.tap(); regions = {}; render(); break;
      case 'rename': renaming = true; regions = {}; render(); { const el = $('#nick-in'); if (el) { el.focus(); el.select(); } } break;
      case 'fresh': enter(true); break;
      case 'leave':
        if (ds.sure) { rpc('szero_leave_room', { p_code: code, p_token: token }).catch(() => {}); leaveLocal(); }
        else { ds.sure = '1'; b.textContent = 'Leave?'; b.classList.add('danger'); setTimeout(() => { if (b.isConnected) { delete ds.sure; b.textContent = '✕'; b.classList.remove('danger'); } }, 2500); }
        break;
      default:
    }
  });

  // Typing your own secret code in the lobby. It saves itself as soon as there are two good digits.
  app.addEventListener('input', (ev) => {
    if (ev.target.id !== 'secret-in') return;
    const raw = ev.target.value; const clean = raw.replace(/[^0-2]/g, '').slice(0, 2);
    secretBad = clean !== raw.slice(0, 2);
    ev.target.value = clean; secretDraft = clean;
    const msg = $('#secret-msg');
    if (msg) { msg.classList.toggle('bad', secretBad); msg.textContent = secretBad ? 'Only the digits 0, 1 and 2, like the buttons on the keypad.' : 'Type two digits. Each one is 0, 1 or 2.'; }
    if (clean.length === 2) { secretDraft = null; if (clean !== S.my.secret) { sfx.good(); act('szero_set_secret', { p_secret: clean }); } }
  });
  app.addEventListener('focusout', (ev) => { if (ev.target.id === 'secret-in') { secretDraft = null; secretBad = false; regions = {}; render(); } });

  // ------------------------------------------------------------------ boot
  render();
  if (code) {
    checkLobby().then((lobby) => {
      if (lobby && lobby.code !== code) { code = null; store.set('code', null); return; }
      refresh();
    });
  }
})();
