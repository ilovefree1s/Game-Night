/* The daily word games: Pile Up, Daily Ballgle, Use Em Up and Five Racks (?g=pile | tray | use | racks).
   With no ?g it's their shelf: the four boxes, with today's high score under each one.
   Everybody gets the same letters all day, made here from the date, and new ones come at midnight Eastern. No lobbies: play whenever.
   The server (supabase/daily/install.sql) says what day it is and keeps the scores. Pile Up can be played over and over and keeps
   your best; the others are one try a day, and what you've done so far is kept on this phone in case the page gets closed.
   Words are checked against Sticky Fingers' list; the everyday words the puzzles are built from come out of Ballgle's trays. */
(() => {
  'use strict';
  const params = new URLSearchParams(location.search); const DEV = params.has('dev') && ['localhost', '127.0.0.1'].includes(location.hostname); const who = params.get('p') || '';
  const G = ['pile', 'tray', 'use', 'racks'].includes(params.get('g')) ? params.get('g') : '';
  const INFO = {
    // facts: tries, clock, goal. pay: what each word length is worth. plus: anything on top of that. how: the moves.
    pile: { name: 'Pile Up', once: false, facts: [['Unlimited', 'Best score counts'], ['No clock', 'But it speeds up'], ['Don’t fill up', 'Red line = over']], pay: [['3', 9], ['4', 16], ['5', 25], ['6', 36], ['7', 49]], plus: [['+10', 'for every J, X or Z you use']], how: ['Letter blocks keep dropping. <b>Swipe across blocks that touch</b> to spell a word, or tap them and hit Send it.', 'If a block lands <b>above the red line</b>, you’re done.', 'Everybody gets the same letters, all day.'] },
    tray: { name: 'Daily Ballgle', once: true, facts: [['1 try', 'Per day'], ['2 minutes', 'Starts right away'], ['Find words', 'As many as you can']], pay: [['3', 1], ['4', 1], ['5', 2], ['6', 3], ['7', 5], ['8+', 11]], plus: [], how: ['<b>Swipe across balls that touch</b> to spell a word, then let go. Or tap them, and tap the last one twice.', 'Everybody gets the same tray.'] },
    use: { name: 'Use Em Up', once: true, facts: [['1 try', 'Per day'], ['No clock', 'Take your time'], ['20 letters', 'Use them all']], pay: [['3', 9], ['4', 16], ['5', 25], ['6', 36], ['7', 49]], plus: [['+50', 'if you use all 20 letters'], ['−5', 'for every letter left over']], how: ['Tap letters to make a word, then tap <b>Use it</b>. Those letters are gone.', '<b>One long word beats two short ones.</b>', 'You can take any word back until you tap <b>I’m done</b>.'] },
    racks: { name: 'Five Racks', once: true, facts: [['1 try', 'Per day'], ['2½ minutes', 'Starts right away'], ['5 racks', '1 word from each']], pay: null, plus: [['1', 'point for every letter you use'], ['Tie?', 'Whoever was faster wins']], how: ['Tap letters to spell the <b>longest word you can</b> from each rack. If it’s a word, it counts by itself.', 'Go back any time and beat it with a longer one.', 'Every rack has a <b>7-letter word</b> hiding in it.'] },
  };
  const NAME = G ? INFO[G].name : 'Daily Games'; const ONCE = !!G && INFO[G].once; const LIMIT = { tray: 120, racks: 150 }[G] || 0;
  const get = (k) => { try { return localStorage.getItem(k); } catch { return null; } }; const put = (k, v) => { try { v === null ? localStorage.removeItem(k) : localStorage.setItem(k, v); } catch { /* private mode */ } };
  const uuid = () => (crypto.randomUUID ? crypto.randomUUID() : '10000000-1000-4000-8000-100000000000'.replace(/[018]/g, (c) => (c ^ (crypto.getRandomValues(new Uint8Array(1))[0] & (15 >> (c / 4)))).toString(16)));
  let token = get('day_token' + who); if (!token) { token = uuid(); put('day_token' + who, token); }
  const myName = () => (get('gn_name' + who) || '').trim();
  const $ = (q, el = document) => el.querySelector(q); const app = $('#app'); const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const face = (n) => { const f = window.GNFaces && window.GNFaces.find(n); return `<span class="fc"${f && f.src ? ` style="background-image:url('${esc(f.src)}')"` : ''}>${f && f.src ? '' : esc((n || '?')[0].toUpperCase())}</span>`; };
  const cfg = window.GAME_HUB || {};
  async function rpc(fn, args) {
    const res = await fetch(DEV ? '/rpc/' + fn : cfg.supabaseUrl + '/rest/v1/rpc/' + fn, { method: 'POST', body: JSON.stringify(args), headers: { 'content-type': 'application/json', ...(DEV ? {} : { apikey: cfg.supabaseKey, authorization: 'Bearer ' + cfg.supabaseKey }) } });
    const body = await res.json().catch(() => null); if (DEV && body && body.error) throw new Error(body.error);
    if (!res.ok) { const e = new Error(body && /Could not find the function|schema cache/i.test(body.message || '') ? 'The daily games aren’t switched on yet. Tell Justin to run the new SQL.' : (body && body.message) || 'Can’t reach the scoreboard.'); e.said = !!(body && body.message); throw e; }
    return DEV ? body.data : body;
  }

  // ------------------------------------------------------------------ sound
  let muted = get('day_muted') === '1'; if (window.GNAudio) window.GNAudio.mute(muted); let actx = null;
  function tone(f, at, dur, type = 'triangle', vol = 0.1, to = 0) {
    if (muted) return; vol *= window.GNAudio ? window.GNAudio.sfx() : 1; if (vol < 0.0002) return;
    try { actx = actx || new (window.AudioContext || window.webkitAudioContext)(); if (actx.state === 'suspended') actx.resume(); const t = actx.currentTime + at; const o = actx.createOscillator(); const g = actx.createGain(); o.type = type; o.frequency.setValueAtTime(f, t); if (to) o.frequency.exponentialRampToValueAtTime(to, t + dur); g.gain.setValueAtTime(vol, t); g.gain.exponentialRampToValueAtTime(0.0001, t + dur); o.connect(g).connect(actx.destination); o.start(t); o.stop(t + dur + 0.02); } catch { /* no sound here */ }
  }
  const sfx = { pick: (n) => tone(330 + n * 45, 0, 0.09), good: (n) => { for (let i = 0; i < Math.min(5, n - 1); i++) tone(520 * 1.19 ** i, i * 0.06, 0.16); }, bad: () => tone(190, 0, 0.16, 'sawtooth', 0.05, 120), land: () => tone(120, 0, 0.07, 'sine', 0.09, 70), end: () => { tone(392, 0, 0.2); tone(294, 0.18, 0.2); tone(220, 0.36, 0.5); }, win: () => [523, 659, 784, 1047].forEach((f, i) => tone(f, i * 0.12, 0.3)), tick: () => tone(880, 0, 0.05, 'square', 0.03) };
  const buzz = (n) => { try { if (navigator.vibrate) navigator.vibrate(n); } catch { /* fine */ } };

  // ------------------------------------------------------------------ the day's letters: the same date gives every phone the same ones
  function dice(seed) { let h = 1779033703; for (const c of seed) h = Math.imul(h ^ c.charCodeAt(0), 3432918353), h = (h << 13) | (h >>> 19); return () => { h = (h + 0x6D2B79F5) | 0; let t = Math.imul(h ^ (h >>> 15), 1 | h); t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return ((t ^ (t >>> 14)) >>> 0) / 4294967296; }; }
  const shuffle = (a, r) => { for (let i = a.length - 1; i > 0; i--) { const j = Math.floor(r() * (i + 1)); [a[i], a[j]] = [a[j], a[i]]; } return a; };
  const VOW = 'EEEEEEEEEEEEAAAAAAAAAIIIIIIIIOOOOOOOOUUUU'; const CON = 'NNNNNNRRRRRRTTTTTTTLLLLLSSSSSDDDDGGGBBCCCMMMPPPFFHHHVWWYYKKJXZ';
  function pileOf(day) {                                       // the block that drops n-th: its letter and its column, for as long as anyone can last
    const r = dice('pile' + day); const out = []; let L = []; let C = []; let rare = 0;      // J, X and Z are few and far between, and never at the start
   
    return (n) => { while (out.length <= n) { if (!L.length) L = shuffle([...Array.from({ length: 5 }, () => VOW[Math.floor(r() * VOW.length)]), ...Array.from({ length: 7 }, () => CON[Math.floor(r() * CON.length)])], r); if (!C.length) C = shuffle([0, 1, 2, 3, 4, 5], r); let l = L.pop(); if (/[JXZ]/.test(l)) { if (out.length < 24 || out.length - rare < 26) l = 'NRTLS'[Math.floor(r() * 5)]; else rare = out.length; } out.push({ l, c: C.pop() }); } return out[n]; };
  }
  const NAMES = new Set('noah adam aaron erin eden dana dora ella emma eric erica evan gina ivan jane jean joan joel john josh judy karen kate keith kevin laura leah leon lisa lola luis maria marie mario martin mary megan mike nancy neil nina nora oliver oscar peter ralph rosa ruth sara sarah simon susan tina tracy vera anna anne henry david diana daniel albert robert paris texas china'.split(' '));      // allowed when you spell them if they're words, but never what a puzzle is built from
  let DICT = null; let TRAYS = null; let COMMON = null;
  const load = (async () => {
    const [a, b] = await Promise.all(['../sticky-fingers/words.txt', '../ballgle/boards.txt'].map((u) => fetch(u).then((r) => { if (!r.ok) throw new Error('no words'); return r.text(); })));
    DICT = new Set(a.trim().split(/\s+/)); TRAYS = b.trim().split('\n').map((l) => l.split(' ')); COMMON = {}; const seen = new Set();
    for (const t of TRAYS) for (const w of t[1].split(',')) if (!seen.has(w) && !w.includes('q') && DICT.has(w) && !NAMES.has(w)) { seen.add(w); (COMMON[w.length] = COMMON[w.length] || []).push(w); } for (const k in COMMON) COMMON[k].sort();
  })(); load.catch(() => {});
  function puzzle(day) {
    const r = dice(G + day); const one = (n, not = []) => { let w; do w = COMMON[n][Math.floor(r() * COMMON[n].length)]; while (not.includes(w)); return w; };
    if (G === 'tray') { const t = TRAYS[Math.floor(r() * TRAYS.length)]; return { letters: t[0], easy: t[1].split(','), all: new Set([...t[1].split(','), ...(t[2] || '').split(',')].filter(Boolean)) }; }
    if (G === 'use') { const len = [[7, 5, 4, 4], [6, 5, 5, 4], [7, 6, 4, 3], [6, 6, 4, 4]][Math.floor(r() * 4)]; const w = []; for (const n of len) w.push(one(n, w)); return { way: w, letters: shuffle([...w.join('')], r) }; }
    if (G === 'racks') { const w = []; while (w.length < 5) w.push(one(7, w)); return { way: w, racks: w.map((x) => { let s; do s = shuffle([...x], r).join(''); while (s === x); return s; }) }; }
    return { at: pileOf(day) };
  }

  // ------------------------------------------------------------------ the page around the games
  const link = (k) => { const q = [k && 'g=' + k, DEV && 'dev', who && 'p=' + who].filter(Boolean).join('&'); return './' + (q ? '?' + q : ''); }; const SHELF = link('');
  let D = null; let stop = () => {}; const SAVE = `day_${G}${who}`; const LATE = 'day_owed' + who;
  // The bar on top: the game's own picture, small. The start page has the big one right under it, so that one says the name.
  const top = (t, plain) => `<div class="top"><a class="x" href="${G ? SHELF : `../../${DEV ? '?dev' : ''}${who ? '&p=' + who : ''}`}" aria-label="${G ? 'Back to the daily games' : 'Back to Game Night'}">${G ? '✕' : '←'}</a>${G && !plain ? `<img class="tart" src="${ART(G)}" alt="${t}">` : `<b>${t}</b>`}<button class="x" data-act="mute" aria-label="Sound">${muted ? '🔇' : '🔊'}</button></div>`;
  const page = (html, phase = 'menu') => { stop(); stop = () => {}; document.body.dataset.phase = phase; app.innerHTML = html; scrollTo(0, 0); };
  const canSee = () => !!(D.mine && D.mine.score !== null && D.mine.score !== undefined);       // you've got a score of your own, so you can look at everybody else's words
  const board = () => (D.board.length ? `${canSee() && D.board.some((b) => !b.me) ? '<p class="peek">Tap a name to see their words</p>' : ''}<ol class="bd">${D.board.map((b, i) => `<li class="${b.me ? 'me' : canSee() ? 'tap' : ''}"${!b.me && canSee() ? ` data-who="${esc(b.name)}" role="button" tabindex="0" aria-expanded="false"` : ''}><em>${i + 1}</em>${face(b.name)}<div>${b.me ? 'You' : esc(b.name)}${ONCE ? '' : `<small>${b.tries} ${b.tries === 1 ? 'try' : 'tries'} today</small>`}</div><u>${b.score}</u></li>`).join('')}</ol>` : `<p class="sub">Nobody’s played yet today. Be the first.</p>`);
  const last = () => (D.yesterday ? `<p class="sub" style="margin-top:12px">Yesterday’s winner: <b>${esc(D.yesterday.name)}, ${D.yesterday.score}</b></p>` : '');
  const until = () => { const m = Math.max(1, Math.round(D.left_ms / 60000)); return m >= 90 ? `${Math.round(m / 60)} hours` : m > 59 ? 'about an hour' : `${m} minutes`; };
  async function others() {
    try { const h = await rpc('day_home', { p_name: myName() }); const el = $('#others'); if (!el) return; el.innerHTML = Object.keys(INFO).filter((k) => k !== G).map((k) => { const g = h.games[k]; const mine = g.mine; return `<a class="${mine === null ? 'new' : ''}" href="${link(k)}">${INFO[k].name}<small>${mine !== null ? `You got ${mine}` : g.top ? `${esc(g.top.name)} has ${g.top.score}` : 'Nobody’s played yet'}</small></a>`; }).join(''); $('#others-h').hidden = false; } catch { /* leave it out */ }
  }
  const OTHERS = '<h3 id="others-h" hidden>The other games today</h3><div class="others" id="others"></div>';

  // What a word is worth in each game
  const worthOf = { pile: (w) => w.length ** 2 + 10 * w.replace(/[^jxz]/gi, '').length, tray: (w) => (w.length < 5 ? 1 : w.length === 5 ? 2 : w.length === 6 ? 3 : w.length === 7 ? 5 : 11), use: (w) => w.length ** 2, racks: (w) => w.length };
  const chips = (ws) => `<div class="chips">${ws.slice(0, 60).map((w) => `<span>${esc(w).toUpperCase()}<i>${worthOf[G](w)}</i></span>`).join('')}</div>`;
  function sums(words, score) { const sum = words.reduce((a, w) => a + w.length ** 2, 0); const left = 20 - words.join('').length; return `<div class="sums"><p><span>Words</span><b>${sum}</b></p><p class="${left ? 'bad' : ''}"><span>${left ? `${left} ${left === 1 ? 'letter' : 'letters'} left over` : 'Used all 20 letters'}</span><b>${left ? '−' + left * 5 : '+50'}</b></p><p class="tot"><span>Score</span><b>${score}</b></p></div>`; }
  // Tap a name on the board: their words open up under it. Tap again and they fold away.
  async function peek(li) {
    const open = li.getAttribute('aria-expanded') === 'true'; document.querySelectorAll('.bd .ws').forEach((x) => x.remove()); document.querySelectorAll('.bd .tap').forEach((x) => x.setAttribute('aria-expanded', 'false')); if (open) return;
    li.setAttribute('aria-expanded', 'true'); sfx.pick(3); const el = document.createElement('li'); el.className = 'ws'; el.innerHTML = '<p>One second…</p>'; li.after(el);
    try { const r = await rpc('day_words', { p_game: G, p_day: D.day, p_name: myName(), p_who: li.dataset.who }); const t = `${Math.floor(r.secs / 60)}:${String(r.secs % 60).padStart(2, '0')}`;
      el.innerHTML = r.w.length ? `${G === 'pile' ? '<p>Best words</p>' : G === 'racks' && r.secs ? `<p>Finished in ${t}</p>` : ''}${chips(r.w)}${G === 'use' ? sums(r.w, r.score) : ''}` : '<p>No words this time.</p>'; } catch (e) { el.innerHTML = `<p>${esc(e.message)}</p>`; }
  }
  const rules = (short) => { const I = INFO[G]; return `<h3>How you score</h3><div class="score">${I.pay ? `<div class="pay">${I.pay.map(([n, p]) => `<div><small>${n} letters</small><b>${p}</b></div>`).join('')}</div>` : ''}${I.plus.map(([n, t]) => `<p><b class="${n[0] === '−' ? 'bad' : ''}">${n}</b><span>${t}</span></p>`).join('')}</div>${short ? '' : `<h3>How to play</h3><ul class="how">${I.how.map((x) => `<li>${x}</li>`).join('')}</ul>`}`; };
  const facts = () => `<div class="facts">${INFO[G].facts.map(([a, b]) => `<div><b>${a}</b><small>${b}</small></div>`).join('')}</div>`;

  const tag = (k, g) => { const got = g && g.mine !== null && g.mine !== undefined; return `<span class="trs ${!INFO[k].once ? 'un' : got ? 'dn' : ''}">${!INFO[k].once ? 'Unlimited' : got ? '✓ Played' : '1 try'}</span>`; };
  const ART = (k) => `../../shared/boxes/daily-${k}.webp`;
  // A box with its high score built in, spelled out in that game's own pieces: blocks, balls on a tray, tiles on the chef's table, tiles in a rack.
  function box(k, g) {
    const t = g && g.top; const me = t && t.name.toLowerCase() === myName().toLowerCase(); const got = g && g.mine !== null && g.mine !== undefined;
    const pieces = [...(t ? String(t.score) : '?')].map((c) => `<i>${c}</i>`).join('');
    return `<img src="${ART(k)}" alt="${INFO[k].name}"><div class="st">${g ? `${t ? face(t.name) : ''}<span class="nm"><b>${t ? (me ? 'You' : esc(t.name)) : 'Be the first'}</b><small>${!t ? 'No score yet today' : me ? 'Today’s high score' : got ? `You got ${g.mine}` : 'Your turn to beat it'}</small></span><span class="pcs" role="img" aria-label="${t ? t.score : 'No score yet'}">${pieces}</span>` : ''}</div>`;
  }
  function shelf(h) {
    page(`${top('')}<h1 class="sign">Daily Games</h1><p class="sub">Same letters for everybody. New ones at midnight.</p>${Object.keys(INFO).map((k) => `<div class="cub"><a class="gb g-${k}" href="${link(k)}">${box(k, h && h.games[k])}</a>${tag(k, h && h.games[k])}</div>`).join('')}`);
    document.body.classList.add('is-shelf');
  }
  async function openShelf() { if (!D) shelf(null); try { await payUp(); D = await rpc('day_home', { p_name: myName() }); shelf(D); } catch (e) { shelf(null); app.insertAdjacentHTML('beforeend', `<p class="err">${esc(e.message)}</p>`); } }

  async function open() {
    if (!G) { openShelf(); return; }
    if (!myName()) { page(`${top(NAME)}<h1 class="big">${NAME}</h1><p class="sub" style="margin:10px 0 18px">What’s your name?</p><form id="nf"><input id="nm" maxlength="16" placeholder="Your name" aria-label="Your name" required><button class="btn" style="width:100%">That’s me</button></form>`); return; }
    if (!D) page(`${top(NAME)}<h1 class="big">${NAME}</h1><p class="sub">One second…</p>`);
    try { await payUp(); D = await rpc('day_look', { p_game: G, p_name: myName() }); } catch (e) { page(`${top(NAME)}<h1 class="big">${NAME}</h1><p class="err">${esc(e.message)}</p><div class="foot"><button class="btn" data-act="again-open">Try again</button></div>`); return; }
    if (D.mine && D.mine.done) { results(null); return; }
    const going = ONCE && D.mine; const lead = D.board[0];
    page(`${top(NAME, true)}<div class="gb g-${G}">${box(G, { top: lead || null, mine: D.mine ? D.mine.score : null })}</div>
      ${facts()}<button class="btn" id="go" data-act="go">${going ? 'Keep going' : 'Start'}<small>${going ? 'Finish your 1 try' : ONCE ? 'You get 1 try today' : 'Play as many times as you want'}</small></button>${rules()}${D.board.length ? '<h3 style="margin-top:0">Today</h3>' + board() : ''}${last()}${OTHERS}`); others();
  }
  async function go() {
    const b = $('[data-act=go]') || $('[data-act=more]'); if (b) { b.disabled = true; b.textContent = 'Getting the letters…'; }
    try { await load; D = await rpc('day_start', { p_game: G, p_name: myName(), p_token: token }); } catch (e) { page(`${top(NAME)}<h1 class="big">${NAME}</h1><p class="err">${esc(DICT ? e.message : 'The word list didn’t load. Check your connection.')}</p><div class="foot"><button class="btn" data-act="reload">Try again</button></div>`); return; }
    if (D.mine.done) { results(null); return; }
    let kept = null; if (ONCE) { try { kept = JSON.parse(get(SAVE)); } catch { /* start clean */ } if (!kept || kept.day !== D.day || kept.name !== myName().toLowerCase()) kept = null; }
    const began = Date.now() - D.mine.age_ms; const P = puzzle(D.day); if (window.GNWords) { window.GNWords.fix(DICT, D.day); if (P.all) window.GNWords.tray(P.all, P.letters, D.day); } ({ pile, tray, use, racks })[G](P, (kept && kept.s) || null, began);
  }
  const keep = (s) => put(SAVE, JSON.stringify({ day: D.day, name: myName().toLowerCase(), s }));
  // A score that couldn't be sent waits on this phone and goes in the next time any daily game opens.
  async function payUp() { let o = null; try { o = JSON.parse(get(LATE)); } catch { /* none */ } if (!o) return; try { await rpc('day_finish', o); put(LATE, null); } catch (e) { if (e.said) put(LATE, null); } }
  async function finish(score, secs, detail) {
    stop(); stop = () => {}; const before = D.board[0]; const mineWas = D.mine ? D.mine.score : null; const args = { p_game: G, p_day: D.day, p_name: myName(), p_token: token, p_score: score, p_secs: Math.round(secs || 0), p_detail: detail };
    put(LATE, JSON.stringify(args)); let err = '';
    for (let i = 0; i < 3; i++) { try { D = await rpc('day_finish', args); put(LATE, null); put(SAVE, null); err = ''; break; } catch (e) { err = e.message; if (e.said) { put(LATE, null); break; } await new Promise((r) => setTimeout(r, 900)); } }
    results({ score, before, mineWas, err, detail });
  }
  function results(now) {
    const mine = D.mine || {}; const score = now ? now.score : mine.score; const det = (now && now.detail) || mine.detail || {}; const lead = D.board[0]; const first = lead && lead.me && score === lead.score; const at = D.board.findIndex((b) => b.me) + 1; let h = ''; let s = '';
    if (now && now.err) { h = 'Nice game'; } else if (first && now && (now.mineWas === null || score > now.mineWas)) { h = 'New high score!'; s = now.before && !now.before.me ? `You just knocked ${esc(now.before.name)} off the top` : now.before ? 'You beat your own high score' : 'You’re the one to beat today'; } else if (first) { h = 'You’re on top'; s = 'Nobody’s beaten you yet'; }
    else if (now && !ONCE && now.mineWas !== null && score <= now.mineWas) { h = 'Good run'; s = `Your best today is still ${now.mineWas}`; } else { h = now ? ['', '', 'So close', 'Not bad', 'Nice game'][Math.min(4, at)] || 'Nice game' : 'You’ve played today'; s = lead ? `${esc(lead.name)} is ${lead.score - score === 0 ? 'tied with you, but got there first' : `${lead.score - score} ahead of you`}` : ''; }
    const words = (det.w || []); let extra = '';
    if (words.length) extra += `<h3>Your ${G === 'pile' ? 'best ' : ''}words</h3>${chips(words)}`;
    if (G === 'use' && score !== null && score !== undefined) extra += sums(words, score);
    if (det.miss && det.miss.length) extra += `<h3>${{ tray: 'Big ones you missed', use: 'One way to use all 20', racks: 'What was hiding in them' }[G] || ''}</h3><div class="chips miss">${det.miss.map((w) => `<span>${esc(w).toUpperCase()}</span>`).join('')}</div>`;
    page(`${top(NAME)}<h1 class="big">${h}</h1><p class="huge">${score}</p><p class="sub">${s}</p>${now && now.err ? `<p class="err">${esc(now.err)}<br>Your score is saved on this phone and gets sent the next time you open a daily game.</p>` : ''}<h3>Today</h3>${board()}${last()}<div class="foot">${ONCE ? `<p class="sub">New letters in <b>${until()}</b></p>` : '<button class="btn" data-act="more">Play again</button>'}</div>${extra}${rules(true)}${OTHERS}`);
    if (now) { if (first) sfx.win(); else sfx.end(); } others();
  }

  // ------------------------------------------------------------------ swiping and tapping across letters that touch
  // o: el, at(x, y) the letter under a finger, near(a, b), letter(k), paint(path), send(word, path)
  function trace(o) {
    let path = []; let down = null; const word = () => path.map(o.letter).join('').toLowerCase(); const show = () => o.paint(path, word());
    const spot = (ev) => { const r = o.el.getBoundingClientRect(); return o.at((ev.clientX - r.left) / r.width, (ev.clientY - r.top) / r.height); };
    const send = () => { if (!path.length) return; const p = path; const w = word(); path = []; show(); o.send(w, p); };
    const add = (k) => { path.push(k); sfx.pick(path.length); buzz(8); show(); };
    const start = (ev) => { const k = spot(ev); ev.preventDefault(); if (k === null) return; const i = path.indexOf(k); down = { moved: false, last: i >= 0 && i === path.length - 1, id: ev.pointerId }; try { o.el.setPointerCapture(ev.pointerId); } catch { /* fine */ } if (i >= 0) { if (!down.last) { path.length = i + 1; show(); } } else { if (path.length && !o.near(path[path.length - 1], k)) path = []; add(k); } };
    const move = (ev) => { if (!down || down.id !== ev.pointerId) return; for (const e of ev.getCoalescedEvents ? [...ev.getCoalescedEvents(), ev] : [ev]) { const k = spot(e); if (k === null || k === path[path.length - 1] || !path.length) continue; if (k === path[path.length - 2]) { path.pop(); down.moved = true; show(); } else if (!path.includes(k) && o.near(path[path.length - 1], k)) { down.moved = true; add(k); } } };
    const up = (ev) => { if (!down || down.id !== ev.pointerId) return; const d = down; down = null; if (d.moved) { if (path.length > 1) send(); } else if (d.last) { if (o.twice && path.length > 2) send(); else { path.pop(); show(); } } };
    o.el.addEventListener('pointerdown', start); o.el.addEventListener('pointermove', move); o.el.addEventListener('pointerup', up); o.el.addEventListener('pointercancel', () => { down = null; path = []; show(); });
    // typing on a computer: finds a way to spell it
    const find = (w) => { const all = o.keys(); const step = (p, rest) => { if (!rest) return p; for (const k of all) { if (p.includes(k) || (p.length && !o.near(p[p.length - 1], k))) continue; const l = o.letter(k).toLowerCase(); if (rest.startsWith(l)) { const r = step([...p, k], rest.slice(l.length)); if (r) return r; } } return null; }; return step([], w); };
    const key = (ev) => { if (ev.ctrlKey || ev.metaKey || ev.altKey || $('.pause')) return; if (ev.key === 'Enter') { ev.preventDefault(); send(); } else if (ev.key === 'Backspace') { ev.preventDefault(); path.pop(); show(); } else if (/^[a-z]$/i.test(ev.key)) { const p = find(word() + ev.key.toLowerCase()) || (word().endsWith('q') ? find(word() + 'u' + ev.key.toLowerCase()) : null); if (p) { path = p; sfx.pick(p.length); show(); } } };
    addEventListener('keydown', key); return { send, clear: () => { path = []; show(); }, drop: (ks) => { if (path.some((k) => ks.includes(k))) { path = []; show(); } }, path: () => path, off: () => removeEventListener('keydown', key) };
  }
  function line(msg, cls = '', plus = '') { const w = $('.word'); if (!w) return; w.className = 'word'; void w.offsetWidth; w.className = `word ${cls}`; w.innerHTML = `${esc(msg)}${plus ? `<i>${plus}</i>` : ''}`; }

  // ------------------------------------------------------------------ 1. Pile Up
  function pile(P) {
    const COLS = 6; const FULL = 7; const cols = Array.from({ length: COLS }, () => []); const spot = new Map(); let n = 0; let score = 0; let words = []; let wait = 0; let paused = false; let over = false; let prev = performance.now(); let raf = 0; const best = D.board[0];
    page(`${top(NAME)}<div class="nums"><div><small>Your score</small><b id="sc">0</b></div><div class="rt">${best ? `<small>${best.me ? 'Beat your best' : 'Beat today’s best'}</small>${face(best.name)}<b>${best.score}</b>` : '<small>Today’s best</small><b>–</b>'}</div></div><div class="well" id="well"><div class="line"><span>DON’T LET IT GET HERE</span></div></div><p class="word msg">Swipe a word</p><div class="two"><button class="btn d" data-act="clear">Clear</button><button class="btn" data-act="send">Send it</button></div>`, 'play');
    const well = $('#well'); const worth = (w) => w.length ** 2 + (/[jxz]/.test(w) ? 10 * w.replace(/[^jxz]/g, '').length : 0);
    const place = (b) => { b.el.style.setProperty('--x', b.x); b.el.style.setProperty('--y', b.y); };
    function drop(quiet) {
      const d = P.at(n++); const col = cols[d.c]; const b = { id: n, l: d.l, x: d.c, y: 8, el: document.createElement('div'), ready: performance.now() + (quiet ? 0 : 200) }; b.el.className = `t${/[JXZ]/.test(b.l) ? ' gold' : ''}`; b.el.textContent = b.l; b.el.style.setProperty('--f', quiet ? '0s' : `${0.16 + (8 - col.length) * 0.035}s`); place(b); well.append(b.el); col.push(b); spot.set(b.id, b); void b.el.offsetWidth; b.y = col.length - 1; place(b);
      if (!quiet) setTimeout(() => { sfx.land(); b.el.style.removeProperty('--f'); }, 200); if (col.length > FULL) { over = true; b.el.style.background = 'linear-gradient(#ff8d7d, #c22a1b)'; buzz(300); }
      warn();
    }
    const warn = () => well.classList.toggle('danger', cols.some((c) => c.length >= FULL));
    const T = trace({ el: well, letter: (k) => spot.get(k).l, keys: () => [...spot.keys()], near: (a, b) => { const p = spot.get(a); const q = spot.get(b); return a !== b && Math.abs(p.x - q.x) < 2 && Math.abs(p.y - q.y) < 2; },
      at: (x, y) => { if (paused || over) return null; const cx = x * COLS; const cy = (1 - y) * 8; const c = Math.floor(cx); const r = Math.floor(cy); if (c < 0 || c >= COLS || r < 0 || Math.hypot(cx - c - 0.5, cy - r - 0.5) > 0.5) return null; const b = cols[c][r]; return b ? b.id : null; },
      paint: (path, w) => { for (const b of spot.values()) b.el.classList.toggle('on', path.includes(b.id)); if (path.length) line(w.toUpperCase(), '', w.length > 2 && DICT.has(w) ? '+' + worth(w) : ''); else line('Swipe a word', 'msg'); },
      send: (w, path) => {
        if (over) return; if (w.length < 3) { line('3 letters or more', 'no'); sfx.bad(); return; } if (!DICT.has(w)) { line(w.toUpperCase() + '?', 'no'); sfx.bad(); return; }
        const p = worth(w); score += p; words.push(w); $('#sc').textContent = score; line(w.toUpperCase(), 'yes', '+' + p); sfx.good(w.length); buzz(30);
        for (const k of path) { const b = spot.get(k); spot.delete(k); b.el.classList.add('pop'); setTimeout(() => b.el.remove(), 220); cols[b.x].splice(cols[b.x].indexOf(b), 1); } for (const c of cols) c.forEach((b, i) => { if (b.y !== i) { b.y = i; place(b); } });
        if (T.path().length) T.clear(); warn(); if (spot.size < 11) wait = Math.min(wait, 0.5); } });
    for (let i = 0; i < 18; i++) drop(true);
    const every = () => (spot.size < 10 ? 0.5 : 1) * Math.max(0.55, 3.4 * 0.984 ** (n - 18)); wait = every();
    const detail = () => ({ w: [...new Set(words)].sort((a, b) => worth(b) - worth(a)).slice(0, 12), n: words.length });
    const hold = () => { if (over || paused) return; paused = true; T.clear(); const b = document.createElement('div'); b.className = 'pause'; b.innerHTML = `<b>Paused</b><span>${score} so far</span><button type="button" class="kg">Keep going</button><button type="button" class="ro">Start over</button><small>${score ? `Start over and your ${score} still counts if it’s your best.` : 'No peeking. Your blocks are still there.'}</small>`; b.addEventListener('pointerdown', (ev) => ev.stopPropagation());
      b.querySelector('.kg').addEventListener('click', () => { b.remove(); paused = false; prev = performance.now(); });
      b.querySelector('.ro').addEventListener('click', async (ev) => {      // two taps, so a slip doesn't end a good run. What you had goes in first
        const r = ev.currentTarget; if (!r.dataset.sure) { r.dataset.sure = '1'; r.textContent = 'Tap again to start over'; return; } if (over) return; over = true; stop(); stop = () => {}; b.querySelectorAll('button').forEach((x) => { x.disabled = true; }); r.textContent = 'Starting over…';
        if (score && !(D.mine && D.mine.score >= score)) { put(LATE, JSON.stringify({ p_game: G, p_day: D.day, p_name: myName(), p_token: token, p_score: score, p_secs: 0, p_detail: detail() })); await payUp(); } go();
      });
      app.append(b); };
    $('.top [data-act=mute]').insertAdjacentHTML('beforebegin', '<button class="x pz" data-act="pause" aria-label="Pause"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M8 5v14M16 5v14" stroke="currentColor" stroke-width="4.5" stroke-linecap="round"/></svg></button>'); acts.pause = hold;
    const hid = () => { if (document.hidden) hold(); }; document.addEventListener('visibilitychange', hid);
    const tick = (t) => {
      const dt = Math.min(0.25, (t - prev) / 1000); prev = t; if (!paused && !over) { wait -= dt; if (wait <= 0) { drop(false); wait += every(); } }
      if (over) { cancelAnimationFrame(raf); T.clear(); line('That’s it!', 'no'); sfx.bad(); setTimeout(() => finish(score, 0, detail()), 1300); return; } raf = requestAnimationFrame(tick); };
    raf = requestAnimationFrame(tick); acts.clear = T.clear; acts.send = T.send; stop = () => { cancelAnimationFrame(raf); document.removeEventListener('visibilitychange', hid); T.off(); }; if (DEV) window.PILE = { cols, spot, words, state: () => ({ n, score, over, every: every() }) };
  }

  // a clock that runs from when you first started, even if the page was closed in between
  function clock(began, secs, done) { let was = 99; const f = () => { const left = Math.max(0, secs - (Date.now() - began) / 1000); const c = Math.ceil(left); const el = $('#clk'); if (el) { el.textContent = `${Math.floor(c / 60)}:${String(c % 60).padStart(2, '0')}`; el.classList.toggle('low', c <= 10); } if (c <= 5 && c < was && c > 0) sfx.tick(); was = c; if (left <= 0) { clearInterval(id); done(); } }; const id = setInterval(f, 100); f(); return () => clearInterval(id); }

  // ------------------------------------------------------------------ 2. Daily Ballgle
  function tray(P, kept, began) {
    const got = kept || []; const pts = (w) => (w.length < 5 ? 1 : w.length === 5 ? 2 : w.length === 6 ? 3 : w.length === 7 ? 5 : 11); const total = () => got.reduce((a, w) => a + pts(w), 0); const L = [...P.letters].map((c) => (c === 'q' ? 'Qu' : c.toUpperCase())); let ended = false;
    page(`${top(NAME)}<div class="nums"><div><small>Time left</small><b id="clk"></b></div><div class="rt"><small>Your score</small><b id="sc"></b></div></div><div class="tray" id="tray">${L.map((l) => `<b>${l}</b>`).join('')}<svg viewBox="0 0 4 4" aria-hidden="true"><polyline points=""/></svg></div><p class="word msg">Swipe a word</p><div class="chips scroll" id="got"></div><button class="early" data-act="early">I’m done early</button>`, 'play');
    const el = $('#tray'); const balls = [...el.querySelectorAll('b')]; const list = () => { $('#sc').textContent = total(); $('#got').innerHTML = [...got].reverse().map((w) => `<span>${w.toUpperCase()}<i>${pts(w)}</i></span>`).join(''); };
    const T = trace({ el, twice: true, letter: (k) => L[k], keys: () => L.map((_, k) => k), near: (a, b) => a !== b && Math.abs((a % 4) - (b % 4)) < 2 && Math.abs((a >> 2) - (b >> 2)) < 2, at: (x, y) => { if (ended) return null; const c = Math.floor(x * 4); const r = Math.floor(y * 4); return c < 0 || r < 0 || c > 3 || r > 3 || Math.hypot(x * 4 - c - 0.5, y * 4 - r - 0.5) > 0.44 ? null : r * 4 + c; },
      paint: (path, w) => { balls.forEach((b, k) => b.classList.toggle('on', path.includes(k))); $('polyline', el).setAttribute('points', path.map((k) => `${(k % 4) + 0.5},${(k >> 2) + 0.5}`).join(' ')); if (path.length) line(w.toUpperCase()); },
      send: (w) => { if (ended) return; if (w.length < 3) { line('3 letters or more', 'no'); sfx.bad(); } else if (got.includes(w)) { line('You have ' + w.toUpperCase(), 'no'); sfx.bad(); } else if (!P.all.has(w)) { line(w.toUpperCase() + '?', 'no'); sfx.bad(); } else { got.push(w); keep(got); line(w.toUpperCase(), 'yes', '+' + pts(w)); sfx.good(w.length); buzz(30); list(); } } });
    const end = () => { if (ended) return; const p = T.path(); if (p.length > 2) { const w = p.map((k) => L[k]).join('').toLowerCase(); if (P.all.has(w) && !got.includes(w)) got.push(w); } ended = true; T.clear(); line('Time’s up!', 'yes'); setTimeout(() => finish(total(), 0, { w: [...got].sort((a, b) => b.length - a.length).slice(0, 80), miss: P.easy.filter((w) => !got.includes(w)).slice(0, 10) }), 900); };
    list(); const off = clock(began, LIMIT, end); acts.early = sure('early', 'Really done? Tap again', end); stop = () => { off(); T.off(); };
  }
  // a button that asks once before it does something you can't take back
  function sure(act, ask, fn) { let t = 0; return () => { const b = $(`[data-act="${act}"]`); if (t) { clearTimeout(t); t = 0; fn(); return; } const was = b.textContent; b.textContent = typeof ask === 'function' ? ask() : ask; t = setTimeout(() => { t = 0; if (b.isConnected) b.textContent = was; }, 3000); }; }

  // ------------------------------------------------------------------ 3. Use Em Up
  function use(P, kept) {
    const got = kept || []; let path = []; const L = P.letters.map((c) => c.toUpperCase()); const spent = () => new Set(got.flatMap((g) => g.p)); const word = () => path.map((i) => L[i]).join('').toLowerCase(); const left = () => 20 - spent().size; const sum = () => got.reduce((a, g) => a + g.p.length ** 2, 0); const total = () => Math.max(0, sum() - left() * 5 + (left() ? 0 : 50));
    page(`${top(NAME)}<div class="nums"><div><small>Your score</small><b id="sc"></b></div><div class="rt"><small>Letters left</small><b id="lf"></b></div></div><div class="g5">${L.map((l, i) => `<button class="t" data-i="${i}">${l}</button>`).join('')}</div><p class="word msg"></p><div class="scroll"><div class="used" id="used"></div></div><p class="cost"></p><div class="two"><button class="btn d" data-act="done">I’m done</button><button class="btn" data-act="use">Use it</button></div>`, 'play');
    const paint = (say) => { const s = spent(); const w = word(); document.querySelectorAll('.g5 .t').forEach((b, i) => { b.className = `t${s.has(i) ? ' gone' : path.includes(i) ? ' on' : ''}`; b.disabled = s.has(i); }); const ok = w.length > 2 && DICT.has(w); $('[data-act=use]').disabled = w.length < 3; $('#sc').textContent = sum() + (left() ? 0 : 50); $('#lf').textContent = left(); const c = $('.cost'); c.className = `cost${left() ? '' : ' ok'}`; c.textContent = left() ? `${left()} left over would cost you ${left() * 5}` : 'All 20! That’s 50 extra.'; if (!say) line(w ? w.toUpperCase() : left() ? 'Tap the letters' : 'You used them all!', w ? '' : 'msg', ok ? '+' + w.length ** 2 : ''); $('#used').innerHTML = !got.length ? `<div class="score"><div class="pay">${INFO.use.pay.map(([n, p]) => `<div><small>${n} letters</small><b>${p}</b></div>`).join('')}</div><p><b>+50</b><span>if you use all 20</span></p></div>` : got.map((g, i) => `<button data-back="${i}"><span>${g.w.toUpperCase()}</span><small>tap to take it back</small><u>${g.p.length ** 2}</u></button>`).reverse().join(''); };
    const tap = (i) => { if (spent().has(i)) return; const at = path.indexOf(i); if (at >= 0) path.splice(at, 1); else path.push(i); sfx.pick(path.length); buzz(8); paint(); };
    const send = () => { const w = word(); if (w.length < 3) return; if (!DICT.has(w)) { line(w.toUpperCase() + '?', 'no'); sfx.bad(); return; } got.push({ w, p: path }); path = []; keep(got); paint(1); line(w.toUpperCase(), 'yes', '+' + w.length ** 2); sfx.good(w.length); buzz(30); };
    const click = (ev) => { const t = ev.target.closest('[data-i]'); if (t) { tap(+t.dataset.i); return; } const b = ev.target.closest('[data-back]'); if (b) { got.splice(+b.dataset.back, 1); keep(got); path = []; paint(); } }; app.addEventListener('click', click);
    const key = (ev) => { if (ev.key === 'Enter') { ev.preventDefault(); send(); } else if (ev.key === 'Backspace') { path.pop(); paint(); } else if (/^[a-z]$/i.test(ev.key) && !ev.ctrlKey && !ev.metaKey) { const s = spent(); const i = L.findIndex((l, k) => l === ev.key.toUpperCase() && !s.has(k) && !path.includes(k)); if (i >= 0) tap(i); } }; addEventListener('keydown', key);
    acts.use = send; acts.done = sure('done', () => (left() ? `Sure? −${left() * 5}` : 'Sure?'), () => finish(total(), 0, { w: got.map((g) => g.w), miss: left() ? P.way : [] })); stop = () => { app.removeEventListener('click', click); removeEventListener('keydown', key); }; paint();
  }

  // ------------------------------------------------------------------ 4. Five Racks
  function racks(P, kept, began) {
    const st = kept || P.racks.map(() => ({ w: '', p: [] })); let now = Math.max(0, st.findIndex((s) => !s.w)); let path = []; let bare = false; let ended = false; let secs = kept ? Math.max(0, ...kept.map((s) => s.t || 0)) : 0; const used = () => st.reduce((a, s) => a + s.w.length, 0); const best = D.board[0];
    page(`${top(NAME)}<div class="nums"><div><small>Letters used</small><b><span id="us" style="font-size:inherit;color:inherit"></span> <span>of 35</span></b></div><div class="rt"><small>Time left</small><b id="clk"></b></div></div>${P.racks.map((r, k) => `<div class="rk" data-k="${k}">${[...r].map((l, i) => `<button class="t" data-i="${i}">${l.toUpperCase()}</button>`).join('')}<em></em><button type="button" class="wipe" data-wipe hidden aria-label="Clear this row"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 6l12 12M18 6L6 18" stroke="currentColor" stroke-width="3.6" stroke-linecap="round"/></svg><i></i></button></div>`).join('')}<p class="word msg"></p><p class="sub">${best ? `Today’s best: <b>${esc(best.name)}, ${best.score}</b>` : 'You’re the first one today'}</p><div class="two"><button class="btn d" data-act="clear">Clear</button><button class="btn" data-act="done">All done</button></div>`, 'play');
    const word = () => path.map((i) => P.racks[now][i]).join('');
    const paint = () => { document.querySelectorAll('.rk').forEach((el, k) => { const mine = k === now && path.length > 0; const on = mine ? path : k === now && bare ? [] : st[k].p; const x = $('.wipe', el); x.hidden = !mine; $('i', x).textContent = st[k].w.length || ''; $('em', el).hidden = mine; el.classList.toggle('now', k === now); el.querySelectorAll('.t').forEach((b, i) => b.classList.toggle('on', on.includes(i))); const e = $('em', el); e.textContent = st[k].w.length || '–'; e.className = st[k].w ? '' : 'z'; }); $('#us').textContent = used(); };
    const say = (fresh) => { const w = word(); const s = st[now].w; if (!w) line(s ? s.toUpperCase() : 'Tap the letters', s ? '' : 'msg', s ? (bare ? `✓ still counts` : `${s.length} letters`) : ''); else line(w.toUpperCase(), fresh ? 'yes' : '', w === s ? '✓ counts' : w.length > 2 && DICT.has(w) ? `✓ but ${s.toUpperCase()} is ${s.length > w.length ? 'longer' : 'as long'}` : ''); };
    const wipe = () => { if (path.length) { sfx.pick(1); bare = true; } path = []; paint(); say(); };      // the letters come up, but the best word you had in that row still counts
    const tap = (k, i) => { if (ended) return; bare = false; if (k !== now) { now = k; path = []; } const at = path.indexOf(i); if (at >= 0) path.splice(at); else path.push(i); const w = word(); let fresh = false; if (w.length > 2 && w.length > st[now].w.length && DICT.has(w)) { secs = (Date.now() - began) / 1000; st[now] = { w, p: [...path], t: secs }; keep(st); fresh = true; sfx.good(w.length); buzz(25); } else { sfx.pick(path.length); buzz(8); } paint(); say(fresh); };
    const click = (ev) => { const r = ev.target.closest('.rk'); if (!r || ended) return; const t = ev.target.closest('[data-i]'); if (ev.target.closest('[data-wipe]')) wipe(); else if (t) tap(+r.dataset.k, +t.dataset.i); else { if (now !== +r.dataset.k) bare = false; now = +r.dataset.k; path = []; paint(); say(); } }; app.addEventListener('click', click);
    const key = (ev) => { if (ended || ev.ctrlKey || ev.metaKey) return; if (ev.key === 'Backspace') { path.pop(); paint(); say(); } else if (ev.key === 'Enter' || ev.key === 'ArrowDown') { ev.preventDefault(); now = (now + 1) % 5; bare = false; path = []; paint(); say(); } else if (ev.key === 'ArrowUp') { now = (now + 4) % 5; bare = false; path = []; paint(); say(); } else if (/^[a-z]$/i.test(ev.key)) { const i = [...P.racks[now]].findIndex((l, q) => l === ev.key.toLowerCase() && !path.includes(q)); if (i >= 0) tap(now, i); } }; addEventListener('keydown', key);
    const end = () => { if (ended) return; ended = true; line('Time!', 'yes'); setTimeout(() => finish(used(), secs, { w: st.map((s) => s.w).filter(Boolean), miss: P.way.filter((w, i) => st[i].w.length < 7) }), 800); };
    const off = clock(began, LIMIT, end); acts.clear = wipe; acts.done = sure('done', 'Sure? Tap again', end); stop = () => { off(); app.removeEventListener('click', click); removeEventListener('keydown', key); }; paint(); say();
  }

  // ------------------------------------------------------------------ buttons
  const acts = { go, more: go, 'again-open': open, reload: () => location.reload(), mute: () => { muted = !muted; put('day_muted', muted ? '1' : null); if (window.GNAudio) window.GNAudio.mute(muted); $('[data-act=mute]').textContent = muted ? '🔇' : '🔊'; } };
  document.addEventListener('click', (ev) => { const b = ev.target.closest('[data-act]'); if (b && acts[b.dataset.act]) acts[b.dataset.act](); });
  document.addEventListener('click', (ev) => { const li = ev.target.closest('.bd .tap'); if (li) peek(li); }); document.addEventListener('keydown', (ev) => { if ((ev.key === 'Enter' || ev.key === ' ') && ev.target.matches && ev.target.matches('.bd .tap')) { ev.preventDefault(); peek(ev.target); } });
  document.addEventListener('submit', (ev) => { ev.preventDefault(); const v = $('#nm').value.trim().replace(/\s+/g, ' ').slice(0, 16); if (v) { put('gn_name' + who, v); open(); } });
  document.addEventListener('visibilitychange', () => { if (!document.hidden && document.body.dataset.phase === 'menu' && D && !G) openShelf(); else if (!document.hidden && document.body.dataset.phase === 'menu' && D && myName()) rpc('day_look', { p_game: G, p_name: myName() }).then((d) => { if (d.day !== D.day && document.body.dataset.phase === 'menu') open(); }).catch(() => {}); });      // back after a while: maybe it's a whole new day
  if (window.GNFaces) window.GNFaces.onChange(() => { if (!G) { if (D) shelf(D); return; } if (document.body.dataset.phase === 'menu' && D) document.querySelectorAll('.bd li:not(.ws)').forEach((li, i) => { const b = D.board[i]; if (b) $('.fc', li).outerHTML = face(b.name); }); });
  document.title = NAME; open();
})();
