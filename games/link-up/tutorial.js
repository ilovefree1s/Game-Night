/* Word Link: hands-on "how to play" demo.
   Runs entirely on this phone (no server). It tells the player what to type, they type it, and
   pretend players (Craig, Brad) make the other moves. Basics first, then a tab for each mode.
   Opens by itself the first time this phone opens Word Link; after that from the How to play button. */
(() => {
  'use strict';

  const SEEN = 'gn_tut_link';
  const $ = (sel, el = document) => el.querySelector(sel);
  const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const norm = (s) => String(s || '').toLowerCase().replace(/[^a-z]/g, '');
  const COLORS = { You: '#ff595e', Craig: '#1982c4', Brad: '#8ac926', Jeff: '#ffca3a' };
  const face = (n) => `<span class="face" style="--c:${COLORS[n] || '#888'}">${n.charAt(0)}</span>`;

  // tiny sounds, following the game's mute + volume settings
  let actx = null;
  function tone(f, start = 0, dur = 0.12) {
    if (localStorage.getItem('link_muted') === '1') return;
    let vol = 0.08 * (window.GNAudio ? window.GNAudio.sfx() : 1); if (vol < 0.0002) return;
    try {
      actx = actx || new (window.AudioContext || window.webkitAudioContext)();
      if (actx.state === 'suspended') actx.resume();
      const t = actx.currentTime + start; const o = actx.createOscillator(); const g = actx.createGain();
      o.type = 'triangle'; o.frequency.setValueAtTime(f, t);
      g.gain.setValueAtTime(0.0001, t); g.gain.exponentialRampToValueAtTime(vol, t + 0.02); g.gain.exponentialRampToValueAtTime(0.0001, t + dur);
      o.connect(g).connect(actx.destination); o.start(t); o.stop(t + dur + 0.05);
    } catch { /* optional */ }
  }
  const ding = () => { tone(660); tone(880, 0.08, 0.15); };
  const buzz = () => { tone(200, 0, 0.25); };

  // ------------------------------------------------------------------ scripts
  // Each step: say (caption), set(st) on entering, then wait for one of:
  //   word: the word they must type · tap: a button they must tap (+ onTap) · btn: a Next button · auto: ms, then run(st)
  const say = (html) => html;
  const SCRIPTS = {
    basics: [
      { set: (s) => Object.assign(s, { mode: 'basics', start: 'Merry', chain: [] }),
        say: say('Every round starts with one word. Each new word has to come <b>after</b> the last one and make a real phrase or compound.'), btn: 'Show me' },
      { say: say('Merry… <b>Christmas</b>! Type <b>Christmas</b>.'), word: 'Christmas' },
      { say: say('Christmas <b>break</b>. Type <b>Break</b>.'), word: 'Break' },
      { say: say('Compound words count too: break + out = <b>breakout</b>. Type <b>Out</b>.'), word: 'Out' },
      { say: say('Out + law = <b>outlaw</b>. Type <b>Law</b>.'), word: 'Law' },
      { say: say('That\'s the whole idea! No repeating a word, and if someone sneaks in a fake link, anyone can <b>challenge</b> it. Now try a mode.'), btn: 'Pick a mode' },
    ],
    solo: [
      { set: (s) => Object.assign(s, { mode: 'solo', start: 'Apple', chain: [], turn: 'You', timer: 15,
          players: [{ n: 'You', lives: 3, score: 0 }, { n: 'Craig', lives: 3, score: 0 }, { n: 'Brad', lives: 3, score: 0 }] }),
        say: say('<b>Free-for-all · Lives:</b> turns go around the room and you get 15 seconds. Apple… type <b>Pie</b>.'), word: 'Pie' },
      { set: (s) => { s.players[0].score = 1; s.turn = 'Craig'; },
        say: say('Every new word pops up on all the phones for 5 seconds so anyone can challenge it. Nobody did: <b>+1</b> for you! Now it\'s Craig\'s turn…'),
        auto: 2200, run: (s) => { s.chain.push({ txt: 'Chart', who: 'Craig' }); s.players[1].score = 1; } },
      { set: (s) => { s.turn = 'Brad'; s.pending = { prev: 'Chart', txt: 'Pizza', who: 'Brad' }; },
        say: say('Brad says Chart <b>Pizza</b>?? That\'s not a thing. Tap <b>Challenge!</b>'), tap: 'challenge',
        onTap: (s) => { s.vote = s.pending; s.pending = null; buzz(); } },
      { say: say('Everyone votes (ties go to the link). Tap <b>✗ Fake</b>.'), tap: 'fake',
        onTap: (s) => { s.chain.push({ txt: 'Pizza', who: 'Brad', bad: true }); s.vote = null; s.players[2].lives = 2; buzz(); } },
      { say: say('Busted! Brad loses a ♥. Running out of time costs a ♥ too, and at 0 you\'re out. Last one standing gets <b>+3</b>, and the link with the most ⭐ gets <b>+2</b>.'), btn: 'Done' },
    ],
    duel: [
      { set: (s) => Object.assign(s, { mode: 'duel', start: 'Snow', chain: [], clocks: [{ n: 'You', ms: 10000, run: true }, { n: 'Craig', ms: 10000, run: false }] }),
        say: say('<b>1v1 · Clock:</b> you take turns, and each of you gets a chess clock for the whole game (10, 20 or 30 seconds). Yours is running! Type <b>Man</b> (snowman).'), word: 'Man' },
      { set: (s) => { s.clocks[0].run = false; s.clocks[1].run = true; },
        say: say('Your clock stops and Craig\'s starts…'),
        auto: 2200, run: (s) => { s.chain.push({ txt: 'Hole', who: 'Craig' }); s.clocks[1].run = false; } },
      { set: (s) => { s.clocks[0].run = true; },
        say: say('Craig played Man <b>Hole</b>. Back to you, so hurry! Type <b>Punch</b> (hole punch).'), word: 'Punch' },
      { set: (s) => { s.clocks[0].run = false; },
        say: say('Clocks pause while a word can be challenged. A busted word costs you <b>5 seconds</b>, and you try again. Whoever runs out of time first loses!'), btn: 'Done' },
    ],
    bridge: [
      { set: (s) => Object.assign(s, { mode: 'bridge', start: 'Snow', finish: 'Ball', chain: [], timer: 90 }),
        say: say('<b>1v1 · Bridge:</b> race from the start word to the finish word on your own phone. Get from <b>Snow</b> to <b>Ball</b>! Type <b>Board</b> (snowboard).'), word: 'Board' },
      { say: say('Boardroom? Type <b>Room</b>.'), word: 'Room' },
      { say: say('Hmm… Room → Ball doesn\'t work (ballroom is backwards). Dead end! Tap <b>Undo</b>.'), tap: 'undo',
        onTap: (s) => { s.chain.pop(); tone(440); } },
      { say: say('Board <b>game</b>! Type <b>Game</b>.'), word: 'Game' },
      { say: say('Game <b>ball</b>. Type <b>Ball</b> to finish!'), word: 'Ball' },
      { set: (s) => { s.finished = true; },
        say: say('Bridged it! Now the other player checks your chain. A busted link gets cut (with everything after it) and the race goes on. Both stuck? Both tap <b>Skip pair</b>.'), btn: 'Done' },
    ],
    team: [
      { set: (s) => Object.assign(s, { mode: 'team', start: 'Back', chain: [], turn: 'You', timer: 60 }),
        say: say('<b>Teams · Race:</b> your team passes one chain around for 60 seconds. You\'re on <b>Red</b> with Brad. Type <b>Pack</b> (backpack).'), word: 'Pack' },
      { set: (s) => { s.turn = 'Brad'; },
        say: say('Now it\'s Brad\'s turn…'), auto: 2000, run: (s) => { s.chain.push({ txt: 'Animal', who: 'Brad' }); s.turn = 'You'; } },
      { set: (s) => { s.showPass = true; },
        say: say('Pack animal, nice. Your turn again… stuck on Animal? Tap <b>Pass</b> to hand it to a teammate.'), tap: 'pass',
        onTap: (s) => { s.showPass = false; s.turn = 'Brad'; tone(440); } },
      { say: say('Brad takes it…'), auto: 1800, run: (s) => { s.chain.push({ txt: 'Farm', who: 'Brad' }); } },
      { set: (s) => { s.review = [{ prev: 'Back', txt: 'Bone' }, { prev: 'Bone', txt: 'Dry' }, { prev: 'Dry', txt: 'Pizza' }]; },
        say: say('Time\'s up! Now you check the <b>Blue</b> team\'s chain. Dry <b>Pizza</b>? Tap <b>Challenge</b> on it.'), tap: 'challenge',
        onTap: (s) => { s.review[2].hot = true; buzz(); } },
      { say: say('Everyone votes. Tap <b>✗ Fake</b>.'), tap: 'fake', onTap: (s) => { s.review[2].bad = true; s.review[2].hot = false; buzz(); } },
      { say: say('Busted links don\'t count. Red has 3 good links and Blue has 2, so <b>Red wins the round!</b>'), btn: 'Done' },
    ],
  };
  const MODES = [['duel', '1v1 · Clock', 'Take turns, chess clocks'], ['bridge', '1v1 · Bridge', 'Race to a finish word'], ['solo', 'Free-for-all · Lives', 'Turns around the room'], ['team', 'Teams · Race', '60-second team race']];

  // ------------------------------------------------------------------ state
  let root = null; let script = null; let idx = 0; let st = {}; let timer = 0; let clockTick = 0;
  const done = new Set();

  function open() {
    if (root) return;
    root = document.createElement('div'); root.className = 'tut'; root.setAttribute('role', 'dialog'); root.setAttribute('aria-label', 'How to play Word Link');
    document.body.appendChild(root); document.body.classList.add('tut-open');
    root.addEventListener('click', onClick); root.addEventListener('submit', onSubmit);
    play('basics');
    clockTick = setInterval(() => {
      if (!st.clocks) return;
      let changed = false;
      st.clocks.forEach((c) => { if (c.run && c.ms > 2500) { c.ms -= 100; changed = true; } });
      if (changed) root.querySelectorAll('[data-clock]').forEach((el, i) => { el.textContent = (st.clocks[i].ms / 1000).toFixed(1); });
    }, 100);
  }
  function close() {
    clearTimeout(timer); clearInterval(clockTick);
    try { localStorage.setItem(SEEN, '1'); } catch { /* private mode */ }
    if (root) root.remove(); root = null; document.body.classList.remove('tut-open');
  }
  function play(name) { script = name; idx = 0; st = {}; lastLen = 0; enter(); }
  function enter() {
    clearTimeout(timer);
    const step = SCRIPTS[script][idx];
    if (!step) { if (script !== 'basics') done.add(script); picker(); return; }
    if (step.set) step.set(st);
    render(step);
    if (step.auto) timer = setTimeout(() => { if (step.run) step.run(st); ding(); next(); }, step.auto);
    const inp = $('#tut-in', root); if (inp) setTimeout(() => inp.focus({ preventScroll: true }), 50);
  }
  const next = () => { idx += 1; enter(); };

  // ------------------------------------------------------------------ drawing
  function picker() {
    st = {};
    root.innerHTML = `<div class="tut-top"><span class="eyebrow">How to play</span><button class="tut-x" data-tut="close">Close ✕</button></div>
      <h1 class="tut-h">Pick a mode to try</h1>
      <div class="tut-modes">${MODES.map(([k, l, d]) => `<button class="tut-mode ${done.has(k) ? 'done' : ''}" data-mode="${k}"><b>${l}${done.has(k) ? ' ✓' : ''}</b><small>${d}</small></button>`).join('')}</div>
      <button class="btn primary" data-tut="close">I'm ready, let's play</button>
      <button class="link" data-mode="basics">Replay the basics</button>`;
  }
  function tail() { const ok = st.chain.filter((l) => !l.bad); return ok.length ? ok[ok.length - 1].txt : st.start; }
  function chainHtml() {
    return `<div class="chain"><span class="pill start">${esc(st.start)}</span>${st.chain.map((l) => `<span class="arrow">→</span><span class="pill ${l.bad ? 'bad' : ''} ${st.finish && l.txt === st.finish ? 'finish' : ''}">${esc(l.txt)}</span>`).join('')}${st.mode === 'bridge' && !st.finished ? `<span class="arrow">→ …</span><span class="pill finish ghost">${esc(st.finish)}</span>` : ''}</div>`;
  }
  let lastLen = 0;
  function stackHtml(goal) {
    const words = [{ txt: st.start, start: true }, ...st.chain.filter((l) => !l.bad)];
    const lift = words.length > lastLen && lastLen > 0; lastLen = words.length;
    const shown = words.slice(-5); const hidden = words.length - shown.length;
    return `<div class="stack ${lift ? 'lift' : ''}">${hidden ? `<div class="sw more">+${hidden} earlier</div>` : ''}
      ${shown.map((w, i) => { const age = shown.length - 1 - i; return `<div class="sw a${age} ${w.start ? 'first' : ''}"><span>${esc(w.txt)}</span>${!w.start && age < 3 && st.mode !== 'bridge' && st.mode !== 'basics' ? `<small>${w.who}</small>` : ''}</div>`; }).join('')}
      ${goal ? `<div class="sw goal">↓ get to <b>${esc(goal)}</b></div>` : ''}</div>`;
  }
  const fakeTimer = (secs) => `<div class="timer" style="--p:0.8"><i></i><b>${Math.round(secs * 0.8)}</b></div>`;
  function inputHtml(step) {
    if (!step.word) return '';
    return `<form id="tut-form" class="clueform" autocomplete="off">
      <input id="tut-in" maxlength="20" placeholder="${esc(tail())} ____" aria-label="Type ${esc(step.word)}" autocapitalize="off" autocorrect="off" spellcheck="false" enterkeyhint="send">
      <button class="btn primary" type="submit">Link it</button></form>`;
  }
  const hl = (step, what) => (step.tap === what ? 'tut-glow' : '');
  function stage(step) {
    const m = st.mode;
    if (m === 'solo') {
      if (st.pending || st.vote) {
        const p = st.pending || st.vote;
        return `${fakeTimer(st.vote ? 12 : 5)}<p class="eyebrow">${p.who} says</p><div class="phrase"><span>${esc(p.prev)}</span> <b>${esc(p.txt)}</b></div>
          ${st.pending ? `<button class="btn danger big ${hl(step, 'challenge')}" data-tut="challenge">Challenge!</button>`
            : `<div class="votes"><button class="btn" data-tut="real">✓ Real</button><button class="btn ${hl(step, 'fake')}" data-tut="fake">✗ Fake</button></div>`}`;
      }
      return `${fakeTimer(15)}<p class="eyebrow">${st.turn === 'You' ? 'Your turn' : `${st.turn}'s turn`}</p>
        ${stackHtml()}${inputHtml(step)}
        <ul class="roster">${st.players.map((p) => `<li class="row ${p.n === st.turn ? 'turn' : ''}">${face(p.n)}<span class="who">${p.n}</span><span class="hearts">${'♥'.repeat(p.lives)}<s>${'♥'.repeat(3 - p.lives)}</s></span><span class="count">${p.score}</span></li>`).join('')}</ul>`;
    }
    if (m === 'duel') {
      return `<div class="clocks">${st.clocks.map((c) => `<div class="clock ${c.run ? 'run' : ''}">${face(c.n)}<b>${c.n}</b><span data-clock>${(c.ms / 1000).toFixed(1)}</span>${c.run ? '' : '<small>waiting</small>'}</div>`).join('')}</div>
        ${stackHtml()}${inputHtml(step)}`;
    }
    if (m === 'bridge') {
      return `${fakeTimer(90)}<div class="ends"><span class="pill start">${esc(st.start)}</span><i>→ … →</i><span class="pill finish">${esc(st.finish)}</span></div>
        ${st.finished ? '<div class="verdict caught"><p class="eyebrow">Finished!</p><h1>You bridged it!</h1></div>'
          : `${stackHtml(st.finish)}${inputHtml(step)}
          <div class="row2"><button class="btn ${hl(step, 'undo')}" data-tut="undo">↩ Undo</button><button class="btn" data-tut="skip">Skip pair</button></div>`}
        ${st.finished ? `<h3>Your chain</h3>${chainHtml()}` : ''}`;
    }
    if (m === 'team') {
      if (st.review) {
        return `<h3 class="th" style="--t:#ff4d6d">Red <span>3</span></h3>${chainHtml()}
          <h3 class="th" style="--t:#3aa8ff">Blue <span>3</span></h3>
          <ul class="pairs">${st.review.map((l, i) => `<li class="${l.hot ? 'hot' : ''}"><div class="pr ${l.bad ? 'busted' : ''}"><span>${esc(l.prev)}</span> <b>${esc(l.txt)}</b></div>
            ${l.bad ? '<p class="dim">✗ Busted</p>' : l.hot ? `<div class="votes"><button class="btn" data-tut="real">✓ Real</button><button class="btn ${hl(step, 'fake')}" data-tut="fake">✗ Fake</button></div>`
              : i === 2 ? `<button class="chal ${hl(step, 'challenge')}" data-tut="challenge">Challenge</button>` : '<button class="chal" data-tut="nope">Challenge</button>'}</li>`).join('')}</ul>`;
      }
      return `${fakeTimer(60)}<p class="eyebrow"><span class="tchip" style="--t:#ff4d6d">Red</span> ${st.turn === 'You' ? 'Your turn!' : `${st.turn}'s turn`}</p>
        ${stackHtml()}${inputHtml(step)}
        ${st.showPass ? `<button class="link ${hl(step, 'pass')}" data-tut="pass">Stuck? Pass to a teammate</button>` : ''}
`;
    }
    return `${stackHtml()}${inputHtml(step)}`;
  }
  function render(step) {
    const total = SCRIPTS[script].length;
    root.innerHTML = `<div class="tut-top"><span class="eyebrow">How to play · ${script === 'basics' ? 'Basics' : MODES.find((m) => m[0] === script)[1]} · ${idx + 1}/${total}</span>
        <button class="tut-x" data-tut="${script === 'basics' ? 'close' : 'modes'}">${script === 'basics' ? 'Skip ✕' : 'Back'}</button></div>
      <div class="tut-say" aria-live="polite"><p>${step.say}</p>${step.btn ? `<button class="btn primary" data-tut="next">${step.btn}</button>` : ''}${step.auto ? '<span class="tut-dots"><i></i><i></i><i></i></span>' : ''}</div>
      <div class="tut-stage">${stage(step)}</div>`;
  }

  // ------------------------------------------------------------------ input
  function nudge(msg) {
    const box = $('.tut-say', root); if (!box) return;
    box.classList.remove('shake'); void box.offsetWidth; box.classList.add('shake');
    let n = $('.tut-nudge', box); if (!n) { n = document.createElement('small'); n.className = 'tut-nudge'; box.appendChild(n); }
    n.innerHTML = msg;
  }
  function onSubmit(ev) {
    ev.preventDefault();
    const step = SCRIPTS[script][idx]; if (!step || !step.word) return;
    const inp = $('#tut-in', root); const v = inp.value.trim();
    if (norm(v) !== norm(step.word)) { buzz(); nudge(`For the demo, type <b>${esc(step.word)}</b>`); inp.select(); return; }
    st.chain.push({ txt: step.word, who: 'You' }); ding(); next();
  }
  function onClick(ev) {
    const b = ev.target.closest('button'); if (!b) return;
    if (b.dataset.mode) { tone(520); play(b.dataset.mode); return; }
    const t = b.dataset.tut; if (!t || (b.type === 'submit' && b.form)) return;
    if (t === 'close') { close(); return; }
    if (t === 'modes') { clearTimeout(timer); picker(); return; }
    const step = SCRIPTS[script] && SCRIPTS[script][idx]; if (!step) return;
    if (t === 'next' && step.btn) { tone(520); next(); return; }
    if (step.tap && t === step.tap) { if (step.onTap) step.onTap(st); next(); return; }
    if (step.tap) nudge('Tap the glowing button');
    else if (step.word) nudge(`Type <b>${esc(step.word)}</b> first`);
  }

  window.WordLinkTutorial = { open };
  // first visit: show it before anything else (not when coming back into a game in progress)
  let seen = true; let inGame = false;
  try { seen = localStorage.getItem(SEEN) === '1'; inGame = !!localStorage.getItem('link_code'); } catch { /* private mode */ }
  if (!seen && !inGame) {
    if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', open); else open();
  }
})();
