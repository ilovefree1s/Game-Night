/* Game Night: the home screen's shelves.
   Swipe between shelves, tap a sign to name it, put up as many as eight. Hold a box until it lifts, drag it to any cubby on
   any shelf (hold it at the edge of the screen to flip to the next shelf) and it stays exactly there, gaps and all. Drop it on
   another box and the two trade places. Everything is saved on this phone only, and a quick tap still opens the game.
   Swipe / Scroll at the top: Scroll stacks the shelves on top of each other instead, for anyone who'd rather scroll down than swipe.
   A box added to the page later goes in the first empty cubby. */
(() => {
  'use strict';
  const nav = document.querySelector('.shelf'); if (!nav) return;
  const who = new URLSearchParams(location.search).get('p') || ''; const KEY = 'gn_shelves' + who; const OLD = 'gn_shelf' + who; const TIP = 'gn_tip_shelves' + who; const AT = 'gn_shelf_at' + who;
  const get = (k) => { try { return localStorage.getItem(k); } catch { return null; } };
  const put = (k, v) => { try { if (v === null) localStorage.removeItem(k); else localStorage.setItem(k, v); } catch { /* private mode: it just won't be remembered */ } };
  const base = document.currentScript.src.replace(/arrange\.js.*$/, ''); const MAX = 8; const NAME = 'GAME NIGHT';
  const make = (tag, cls, html = '') => { const el = document.createElement(tag); el.className = cls; el.innerHTML = html; return el; };

  const css = document.createElement('style');
  css.textContent = `
    .shelf { background: none; overflow: hidden; overflow: clip; }
    .track { height: 100%; display: flex; will-change: transform; touch-action: pan-y pinch-zoom; }
    .page { position: relative; flex: 0 0 100%; height: 100%; background: url(images/home-shelf.webp) 0 0 / 100% 100% no-repeat; }
    .long .shelf { aspect-ratio: auto; } .long .track { display: block; height: auto; will-change: auto; touch-action: auto; } .long .page { height: auto; aspect-ratio: 941 / 1672; } .long .edge { display: none; }
    .cubby { position: absolute; border-radius: 6px; background: linear-gradient(#170a04, #331a0c); box-shadow: inset 0 5px 10px #000; } .cubby.aim { box-shadow: inset 0 5px 10px #000, 0 0 0 2.5px #ffd76a; z-index: 1; }
    .sign { position: absolute; left: 4.5%; top: 0.35%; width: 91%; height: 5.5%; padding: 0 28px; border: 2px solid transparent; border-radius: 12px; background: none; cursor: pointer; color: transparent; font: 400 27px/1 'Bree Serif', 'Outfit', serif; text-transform: uppercase; white-space: nowrap; overflow: hidden; -webkit-tap-highlight-color: transparent; }
    .sign.own { border-color: #1b0b04; background: repeating-linear-gradient(1deg, rgba(0, 0, 0, 0.13) 0 2px, transparent 2px 7px), linear-gradient(#6e3a1a, #3d1c0b); box-shadow: inset 0 2px 0 #96562a, inset 0 -3px 5px #1b0b04; color: #ffc94f; text-shadow: 0 -1px 0 #fff0b0, 0 2px 0 #7a4208, 0 4px 5px #000; }
    .sign.own::before, .sign.own::after { content: ''; position: absolute; top: calc(50% - 4.5px); width: 9px; height: 9px; border-radius: 50%; background: radial-gradient(circle at 35% 30%, #fff0b0, #b87708); } .sign::before { left: 10px; } .sign::after { right: 10px; } .sign:active, .sign:focus-visible { filter: brightness(1.2); outline: none; }
    .shelf .pn { -webkit-touch-callout: none; -webkit-user-select: none; user-select: none; }
    .shelf.moving .pn { transition: left 0.2s ease, top 0.2s ease, transform 0.2s ease; } .shelf.moving .pn:active, .shelf.moving .pn:focus-visible { transform: none; filter: none; box-shadow: none; } .shelf .pn.away { opacity: 0; } .shelf.moving .halo { display: none !important; }
    .pn.lifted { position: fixed; z-index: 40; margin: 0; pointer-events: none; transition: none; filter: brightness(1.1); box-shadow: 0 0 0 2.5px #ffd76a, 0 14px 26px rgba(0, 0, 0, 0.85); } .pn.lifted.land { transition: left 0.18s ease, top 0.18s ease, transform 0.18s ease; }
    .edge { position: absolute; z-index: 6; top: 0; bottom: 0; width: 30px; pointer-events: none; opacity: 0; transition: opacity 0.2s; } .edge.l { left: 0; background: linear-gradient(270deg, transparent, rgba(255, 197, 61, 0.85)); } .edge.r { right: 0; background: linear-gradient(90deg, transparent, rgba(255, 197, 61, 0.85)); } .shelf.moving .edge.can { opacity: 0.3; } .shelf.moving .edge.near { opacity: 1; }
    .more { position: absolute; left: 0; right: 0; top: 41%; padding: 0 24px; text-align: center; color: #ffe9c4; font: 600 18px/1.35 'Outfit', sans-serif; text-shadow: 0 2px 4px #000; } .more p { margin-top: 15px; }
    .gold { padding: 13px 24px; border-radius: 14px; border: 2px solid #8a4e0a; background: linear-gradient(#ffe48c, #eba020); color: #3a1804; font: 400 22px/1.2 'Bree Serif', 'Outfit', serif; box-shadow: 0 4px 0 #7a4208; cursor: pointer; } .gold:active { transform: translateY(2px); box-shadow: 0 2px 0 #7a4208; }
    .top .version { flex: none; } .dots { flex: 1; min-width: 0; display: flex; justify-content: center; align-items: center; } .dots button { flex: 0 1 19px; min-width: 0; height: 40px; padding: 0; border: 0; background: none; display: grid; place-items: center; cursor: pointer; -webkit-tap-highlight-color: transparent; }
    .dots i { width: 9px; height: 9px; border-radius: 50%; background: rgba(255, 233, 196, 0.34); } .dots .on i { background: #ffd76a; box-shadow: 0 0 7px #ffb728; } .dots .plus i { width: auto; height: auto; background: none; box-shadow: none; font: 800 18px/1 'Outfit', sans-serif; color: rgba(255, 233, 196, 0.6); } .dots .plus.on i { color: #ffd76a; }
    .dots .lit i { background: #ffd76a; animation: lit 0.8s ease-in-out infinite alternate; } @keyframes lit { from { box-shadow: 0 0 2px #ffb728; transform: scale(1); } to { box-shadow: 0 0 0 3px rgba(255, 197, 61, 0.45), 0 0 14px 3px #ffb728; transform: scale(1.35); } }
    .shelf-box { z-index: 12; } .shelf-box .panel { border-color: #ffc53d; background: linear-gradient(#4a2814, #26120a); box-shadow: 0 0 26px rgba(255, 183, 40, 0.55); } .shelf-box h2 { font: 400 28px/1.1 'Bree Serif', 'Outfit', serif; color: #ffd76a; text-shadow: none; } .shelf-box p { color: #ffe9c4; font-size: 17px; line-height: 1.35; } .shelf-box input, .shelf-box input:focus { background: #fdf3dc; color: #3a2110; border: 2px solid #b98f55; box-shadow: none; text-transform: uppercase; } .shelf-box input::placeholder { color: #a58a61; } .shelf-box .ghost-btn { color: #ecd3ab; font-size: 16px; }
    .demo { position: relative; height: 122px; border-radius: 12px; border: 3px solid #8a5426; background: linear-gradient(#170a04, #331a0c); overflow: hidden; } .demo img { position: absolute; width: 47%; border-radius: 4px; } .demo s { position: absolute; left: 0; right: 0; height: 7px; background: #a8672c; }
    .d1 { left: 2%; top: 8px; } .d3 { left: 2%; top: 68px; z-index: 2; animation: tip3 4s ease-in-out infinite; } .demo .hand { position: absolute; z-index: 3; left: 20%; top: 88px; font-size: 34px; line-height: 1; animation: tiph 4s ease-in-out infinite; }
    @keyframes tip3 { 0%, 12% { transform: none; box-shadow: none; } 24% { transform: scale(1.1); box-shadow: 0 0 0 2px #ffd76a, 0 8px 14px #000; } 52% { transform: translate(104%, -60px) scale(1.1); box-shadow: 0 0 0 2px #ffd76a, 0 8px 14px #000; } 62%, 92% { transform: translate(104%, -60px); box-shadow: none; } 100% { transform: none; } }
    @keyframes tiph { 0%, 6% { transform: translateY(16px); opacity: 0; } 14%, 24% { transform: none; opacity: 1; } 52%, 62% { transform: translate(138px, -60px); opacity: 1; } 70%, 100% { transform: translate(138px, -40px); opacity: 0; } }
    @media (prefers-reduced-motion: reduce) { .shelf.moving .pn, .pn.lifted.land { transition: none; } .demo *, .dots .lit i { animation: none; } }`;
  document.head.appendChild(css);

  // ------------------------------------------------------------------ the boxes, and where each one goes
  const boxes = [...nav.querySelectorAll('.pn')]; const join = document.getElementById('join-lobby'); const halo = nav.querySelector('.halo');
  const keyOf = (a) => a.dataset.db || 'join'; const keys = boxes.map(keyOf); const el = Object.fromEntries(boxes.map((a) => [keyOf(a), a]));
  const slots = boxes.slice(0, 18).map((a) => ({ left: a.style.left, top: a.style.top, width: a.style.width, height: a.style.height })); const N = slots.length;
  boxes.forEach((a) => { a.draggable = false; });
  const blank = () => Array(N).fill(null);
  const stow = (st, k) => {                                 // into the first empty cubby anywhere
    for (const s of st) { const i = s.g.indexOf(null); if (i >= 0) { s.g[i] = k; return; } }
    st.push({ n: 'More games', g: blank() }); st[st.length - 1].g[0] = k;
  };
  // Out of the box: everything on the first shelf in page order, except the two auctions, which have a shelf of their own.
  // Draw N Guess and Photo Finish have the auctions' old cubbies.
  const SPORTS = ['auc', 'fb'];
  const standard = () => {
    const st = [{ n: NAME, g: blank() }]; const sports = { n: 'Sports games', g: blank() }; const rest = [];
    keys.forEach((k, i) => { if (SPORTS.includes(k)) sports.g[SPORTS.indexOf(k)] = k; else if (i < N) st[0].g[i] = k; else rest.push(k); });
    rest.forEach((k) => stow(st, k)); st.push(sports); return st;                     // more than fits on the first shelf goes on "More games"; sports stay last
  };
  const copy = (st) => st.map((s) => ({ n: s.n, g: s.g.slice() }));
  const load = () => {
    const seen = new Set(); const take = (k) => (keys.includes(k) && !seen.has(k) ? (seen.add(k), k) : null);
    let st = null;
    try { const j = JSON.parse(get(KEY)); if (Array.isArray(j) && j.length) st = j.slice(0, MAX + 4).map((s) => ({ n: String((s && s.n) || 'Shelf').slice(0, 24), g: blank().map((_, i) => take(s && s.g && s.g[i])) })); } catch { st = null; }
    if (!st) {                                              // the order they'd made before there were shelves
      let old; try { old = JSON.parse(get(OLD)); } catch { old = null; }
      if (!Array.isArray(old) || !old.some((k) => keys.includes(k))) return standard();
      st = [{ n: NAME, g: blank() }]; old.map(take).filter(Boolean).slice(0, N).forEach((k, i) => { st[0].g[i] = k; });
    }
    keys.forEach((k) => { if (!seen.has(k)) stow(st, k); }); return st;
  };
  let state = load();
  const custom = () => JSON.stringify(state) !== JSON.stringify(standard());
  const save = () => { put(OLD, null); put(KEY, custom() ? JSON.stringify(state) : null); reset.hidden = !custom(); };
  const find = (st, k) => { for (let s = 0; s < st.length; s++) { const i = st[s].g.indexOf(k); if (i >= 0) return [s, i]; } return [0, 0]; };
  // Put box k in cubby i of shelf s. Whatever was there trades places, or on a different shelf steps into the nearest empty cubby.
  const moved = (from, k, s, i) => {
    const st = copy(from); if (s === st.length) st.push({ n: 'New shelf', g: blank() });
    const [fs, fi] = find(st, k); const there = st[s].g[i]; if (there === k) return st;
    st[fs].g[fi] = null; st[s].g[i] = k;
    if (there) {
      let to = fs === s ? fi : -1;
      if (to < 0) { let near = Infinity; st[s].g.forEach((x, j) => { const d = Math.abs((j >> 1) - (i >> 1)) * 1.1 + Math.abs((j & 1) - (i & 1)); if (!x && d < near) { near = d; to = j; } }); }
      if (to >= 0) st[s].g[to] = there; else st[fs].g[fi] = there;
    }
    return st;
  };

  // ------------------------------------------------------------------ drawing it
  const track = make('div', 'track'); nav.append(track); const edges = ['l', 'r'].map((c) => { const e = make('i', 'edge ' + c); nav.append(e); return e; });
  const dots = make('div', 'dots'); document.querySelector('.top .version').after(dots);
  // Scrolling instead of swiping: a shelf that isn't full stops one empty row after its last game, so there's no long gap to scroll past.
  const LONG = 'gn_scroll' + who; const POS = 'gn_scroll_at' + who; let long = get(LONG) === '1'; const root = document.documentElement; root.classList.toggle('long', long);
  const rowsOf = (sh) => { if (!long) return N / 2; if (!sh) return 5; let last = -1; sh.g.forEach((k, i) => { if (k) last = i >> 1; }); return Math.min(N / 2, last + 2); };
  const trim = (p, sh) => { const n = rowsOf(sh); p.rows = n; const cut = n < N / 2 ? 100 - parseFloat(slots[n * 2].top) + 0.25 : 0; p.style.clipPath = cut ? `inset(0 0 ${cut}% 0)` : ''; p.style.marginBottom = cut ? `${-cut * 1672 / 941}%` : ''; };
  const bottomOf = (p) => { const b = p.getBoundingClientRect(); return b.bottom + parseFloat(getComputedStyle(p).marginBottom); };
  let pages = []; let current = 0; const count = () => pages.length;
  const pageEl = () => { const p = make('div', 'page'); p.setAttribute('role', 'group'); slots.forEach((s) => { const c = make('i', 'cubby'); c.setAttribute('aria-hidden', 'true'); Object.assign(c.style, s); p.append(c); }); const sign = make('button', 'sign'); sign.type = 'button'; p.append(sign); return p; };
  function render(st = state) {
    const want = Math.min(MAX, st.length + 1) > st.length ? st.length + 1 : st.length;        // one more page at the end, for putting up a new shelf
    while (pages.length < want) { const p = pageEl(); pages.push(p); track.append(p); }
    while (pages.length > want) pages.pop().remove();
    pages.forEach((p, s) => {
      const sh = st[s]; trim(p, sh); const sign = p.querySelector('.sign'); const more = p.querySelector('.more'); const own = !!sh && sh.n !== NAME; const text = sh ? sh.n : 'New shelf';
      sign.textContent = text; sign.classList.toggle('own', own || !sh); sign.style.fontSize = Math.min(27, 27 * 15 / Math.max(15, [...text].length * 1.12)) + 'px'; sign.setAttribute('aria-label', sh ? `${sh.n}. Tap to rename this shelf` : 'New shelf'); p.setAttribute('aria-label', text);
      if (sh && more) more.remove();
      if (!sh && !more) p.append(make('div', 'more', '<button class="gold" type="button">+ Put up a new shelf</button><p>Then drag any games you want onto it.</p>'));
      if (sh) sh.g.forEach((k, i) => {
        if (!k) return; const a = el[k]; if (a.parentNode !== p) { if (k === 'join' && halo) p.append(halo); p.append(a); }
        a.style.left = slots[i].left; a.style.top = slots[i].top;
        if (k === 'join' && halo) Object.assign(halo.style, { left: slots[i].left, top: slots[i].top, right: 'auto', bottom: 'auto', width: a.style.width, height: a.style.height });      // its gold glow goes with it
      });
    });
    drawDots();
  }
  const tidy = () => state.forEach((s, n) => s.g.forEach((k) => { if (!k) return; if (k === 'join' && halo) pages[n].append(halo); pages[n].append(el[k]); }));      // same order for screen readers and the keyboard
  function drawDots() {
    const html = pages.map((_, i) => `<button type="button" data-to="${i}" class="${i === current ? 'on' : ''} ${i >= state.length ? 'plus' : ''}" aria-label="${i >= state.length ? 'New shelf' : 'Shelf ' + (i + 1)}"><i>${i >= state.length ? '+' : ''}</i></button>`).join('');
    if (dots.dataset.h !== html) { dots.dataset.h = html; dots.innerHTML = html; }
    const [s] = find(state, 'join'); const lit = join.classList.contains('open') && s !== current; [...dots.children].forEach((b, i) => b.classList.toggle('lit', lit && i === s));      // a lobby is open and the button is on another shelf
  }
  // Sliding: the shelves stay under the finger, then glide the rest of the way and stop. No browser scrolling, so nothing bounces.
  let gliding = 0; let swipe = null; const still = matchMedia('(prefers-reduced-motion: reduce)');
  const width = () => nav.clientWidth || 1; const where = () => new DOMMatrixReadOnly(getComputedStyle(track).transform).m41;
  const settled = () => !gliding && !(swipe && swipe.on);
  function go(i, smooth = true, speed = 0) {
    if (long) { const p = pages[Math.max(0, Math.min(count() - 1, i))]; track.style.transition = track.style.transform = 'none'; scrollTo({ top: i > 0 ? p.getBoundingClientRect().top + scrollY : 0, behavior: smooth && !still.matches ? 'smooth' : 'instant' }); return; }
    const to = Math.max(0, Math.min(count() - 1, i)); const left = Math.abs(where() + to * width()); clearTimeout(gliding); gliding = 0;
    const ms = smooth && !still.matches && left > 1 ? Math.round(Math.max(140, Math.min(300, speed > 0.3 ? (left / speed) * 1.8 : 300))) : 0;      // a quick flick arrives quickly
    track.style.transition = ms ? `transform ${ms}ms cubic-bezier(0.25, 0.7, 0.3, 1)` : 'none'; track.style.transform = `translate3d(${-100 * to}%, 0, 0)`;
    if (ms) gliding = setTimeout(() => { gliding = 0; track.style.transition = 'none'; }, ms + 20);
    if (to !== current) { current = to; drawDots(); try { sessionStorage.setItem(AT, String(to)); } catch { /* fine */ } }
  }
  function endSwipe(keep) {
    const w = swipe; swipe = null; if (!w || !w.on) return; const now = performance.now(); const old = w.trail.find((t) => now - t.t < 110) || w.trail[w.trail.length - 1];
    const v = keep ? (w.x - old.x) / Math.max(16, now - old.t) : 0; const went = w.x - w.x0; const far = Math.abs(went) > width() * 0.4;
    const step = v < -0.25 ? 1 : v > 0.25 ? -1 : keep && far ? (went < 0 ? 1 : -1) : 0; go(w.from + step, true, Math.abs(v)); if (w.mouse) quietUntil = Date.now() + 60;
  }
  nav.addEventListener('pointerdown', (ev) => { if (long || !ev.isPrimary || ev.button || drag) return; swipe = { id: ev.pointerId, mouse: ev.pointerType === 'mouse', x0: ev.clientX, y0: ev.clientY, x: ev.clientX, trail: [], on: false }; });
  addEventListener('pointermove', (ev) => {
    const w = swipe; if (!w || ev.pointerId !== w.id) return; if (drag) { swipe = null; return; }
    const dx = ev.clientX - w.x0; const dy = ev.clientY - w.y0;
    if (!w.on) {
      if (Math.abs(dy) > 12 && Math.abs(dy) > Math.abs(dx)) { swipe = null; return; }
      if (Math.abs(dx) < 7) return;
      w.on = true; w.at = where(); w.from = current; w.x0 = ev.clientX; clearTimeout(gliding); gliding = 0; track.style.transition = 'none'; letGo(); try { track.setPointerCapture(w.id); } catch { /* fine */ }
    }
    w.x = ev.clientX; w.trail.push({ x: w.x, t: performance.now() }); if (w.trail.length > 12) w.trail.shift();
    track.style.transform = `translate3d(${Math.max(-(count() - 1) * width(), Math.min(0, w.at + w.x - w.x0))}px, 0, 0)`;
  });
  addEventListener('pointerup', (ev) => { if (swipe && ev.pointerId === swipe.id) endSwipe(true); });
  addEventListener('pointercancel', (ev) => { if (swipe && ev.pointerId === swipe.id) endSwipe(false); });
  let wheelAt = 0; nav.addEventListener('wheel', (ev) => { if (long || Math.abs(ev.deltaX) <= Math.abs(ev.deltaY) || drag) return; ev.preventDefault(); const quiet = Date.now() - wheelAt > 180; wheelAt = Date.now(); if (quiet) go(current + Math.sign(ev.deltaX)); }, { passive: false });      // a laptop's touchpad
  track.addEventListener('focusin', (ev) => { if (long) return; const i = pages.indexOf(ev.target.closest('.page')); nav.scrollLeft = 0; if (i >= 0 && i !== current && !drag && !swipe) go(i, false); });      // moving along with the Tab key
  dots.addEventListener('click', (ev) => { const b = ev.target.closest('[data-to]'); if (b) go(+b.dataset.to); });
  new MutationObserver(drawDots).observe(join, { attributes: true, attributeFilter: ['class'] });

  // ------------------------------------------------------------------ naming a shelf, putting one up, taking one down
  const box = make('div', 'modal shelf-box'); box.hidden = true; box.setAttribute('role', 'dialog'); box.setAttribute('aria-modal', 'true'); box.setAttribute('aria-label', 'Name this shelf');
  box.innerHTML = '<form class="panel" autocomplete="off"><h2>Name this shelf</h2><input maxlength="24" autocomplete="off" enterkeyhint="done" placeholder="Anything you want" aria-label="Shelf name"><button class="gold" type="submit">Save</button><button class="ghost-btn" type="button" data-down>Take this shelf down</button><button class="ghost-btn" type="button" data-no>Cancel</button></form>';
  document.body.append(box); const input = box.querySelector('input'); const down = box.querySelector('[data-down]'); let naming = -1; let fresh = false;
  const nameIt = (i, isNew) => { naming = i; fresh = !!isNew; input.value = isNew ? '' : state[i].n; down.hidden = isNew || state.length < 2; down.dataset.sure = ''; down.textContent = 'Take this shelf down'; box.hidden = false; input.focus({ preventScroll: true }); input.select(); };
  const shut = () => { box.hidden = true; naming = -1; input.blur(); };
  const takeDown = (i) => { const [gone] = state.splice(i, 1); gone.g.forEach((k) => { if (k) stow(state, k); }); save(); render(); tidy(); go(Math.max(0, i - 1), false); };
  box.addEventListener('submit', (ev) => { ev.preventDefault(); const n = input.value.replace(/\s+/g, ' ').trim(); state[naming].n = n || (fresh ? 'Shelf ' + (naming + 1) : state[naming].n); if (state[naming].n.toUpperCase() === NAME) state[naming].n = NAME; save(); render(); shut(); });
  box.addEventListener('click', (ev) => {
    if (ev.target === box || ev.target.closest('[data-no]')) { const i = naming; const drop = fresh && !state[i].g.some(Boolean); shut(); if (drop) takeDown(i); return; }
    if (ev.target.closest('[data-down]')) { if (!down.dataset.sure) { down.dataset.sure = '1'; down.textContent = state[naming].g.some(Boolean) ? 'Tap again. Its games go to your other shelves' : 'Tap again to take it down'; return; } const i = naming; shut(); takeDown(i); }
  });
  track.addEventListener('click', (ev) => {
    if (drag || Date.now() < quietUntil) return;
    if (ev.target.closest('.more .gold')) { state.push({ n: 'New shelf', g: blank() }); save(); render(); nameIt(state.length - 1, true); return; }
    const sign = ev.target.closest('.sign'); if (sign) { const i = pages.indexOf(sign.parentNode); if (state[i]) nameIt(i); }
  });

  // ------------------------------------------------------------------ hold, drag, drop
  let press = null; let drag = null; let quietUntil = 0; const HOLD = 420;
  const letGo = () => { if (press) { clearTimeout(press.timer); press = null; } };
  function lift() {
    const p = press; press = null; const b = p.a.getBoundingClientRect(); const ghost = p.a.cloneNode(true); ghost.removeAttribute('id'); ghost.removeAttribute('href'); ghost.classList.remove('open'); ghost.classList.add('lifted'); ghost.setAttribute('aria-hidden', 'true');
    drag = { a: p.a, k: keyOf(p.a), id: p.id, x: p.x, y: p.y, dx: p.x - b.left, dy: p.y - b.top, w: b.width, h: b.height, was: copy(state), now: copy(state), ghost, edge: 0, since: 0 };
    ghost.style.width = b.width + 'px'; ghost.style.height = b.height + 'px'; document.body.append(ghost); nav.classList.add('moving'); p.a.classList.add('away'); p.a.blur(); follow(); aim();
    try { p.a.setPointerCapture(p.id); } catch { /* not supported */ } try { if (navigator.vibrate) navigator.vibrate(18); } catch { /* no buzz */ }
  }
  const follow = () => { drag.ghost.style.left = drag.x - drag.dx + 'px'; drag.ghost.style.top = drag.y - drag.dy + 'px'; drag.ghost.style.transform = 'scale(1.07)'; };
  function aim() {
    if (!settled()) return; if (long) { const mid = drag.y - drag.dy + drag.h / 2; const at = pages.findIndex((p) => mid < bottomOf(p)); current = at < 0 ? count() - 1 : at; } const r = pages[current].getBoundingClientRect(); const x = drag.x - drag.dx + drag.w / 2; const y = drag.y - drag.dy + drag.h / 2; let best = 0; let near = Infinity;
    slots.forEach((t, i) => { if (i >= pages[current].rows * 2) return; const d = Math.hypot(r.left + (parseFloat(t.left) / 100) * r.width + drag.w / 2 - x, (r.top + (parseFloat(t.top) / 100) * r.height + drag.h / 2 - y) * 1.6); if (d < near) { near = d; best = i; } });
    if (drag.s === current && drag.i === best) return; drag.s = current; drag.i = best;
    nav.querySelectorAll('.cubby.aim').forEach((c) => c.classList.remove('aim')); pages[current].querySelectorAll('.cubby')[best].classList.add('aim');
    drag.now = moved(drag.was, drag.k, current, best);
    drag.now.forEach((sh, s) => sh.g.forEach((k, i) => {                                    // the others show where they'd go; the lifted one waits where it was
      if (!k || k === drag.k) return; const a = el[k]; if (a.parentNode !== pages[s]) pages[s].append(a); a.style.left = slots[i].left; a.style.top = slots[i].top; }));
  }
  function drop(keep) {
    const d = drag; drag = null; quietUntil = Date.now() + 500; edges.forEach((e) => e.classList.remove('near', 'can')); nav.querySelectorAll('.cubby.aim').forEach((c) => c.classList.remove('aim'));
    const grew = keep && d.now.length > d.was.length; state = keep && d.s !== undefined ? d.now : d.was; const changed = JSON.stringify(state) !== JSON.stringify(d.was);
    d.a.style.transition = 'none'; render(); const r = d.a.getBoundingClientRect();      // straight to its new spot, so the lifted copy settles there and not back where it came from
    const seen = r.left > -20 && r.right < innerWidth + 20; d.ghost.classList.add('land'); d.ghost.style.transform = 'none'; if (seen) { d.ghost.style.left = r.left + 'px'; d.ghost.style.top = r.top + 'px'; }
    setTimeout(() => { d.a.classList.remove('away'); requestAnimationFrame(() => { d.a.style.transition = ''; }); d.ghost.remove(); if (!drag) { nav.classList.remove('moving'); tidy(); } if (grew && box.hidden) nameIt(state.length - 1, true); }, 190);
    if (changed) { save(); put(TIP, '1'); }
  }
  nav.addEventListener('pointerdown', (ev) => {
    const a = ev.target.closest('.pn'); if (!a || drag || (ev.pointerType === 'mouse' && ev.button)) return;
    letGo(); press = { a, id: ev.pointerId, x: ev.clientX, y: ev.clientY, sx: ev.clientX, sy: ev.clientY, timer: setTimeout(lift, HOLD) };
  });
  addEventListener('pointermove', (ev) => {
    if (press && ev.pointerId === press.id) { press.x = ev.clientX; press.y = ev.clientY; if (Math.hypot(press.x - press.sx, press.y - press.sy) > 10) letGo(); }
    if (drag && ev.pointerId === drag.id) { drag.x = ev.clientX; drag.y = ev.clientY; follow(); aim(); }
  });
  addEventListener('pointerup', (ev) => { if (press && ev.pointerId === press.id) letGo(); if (drag && ev.pointerId === drag.id) { aim(); drop(true); } });
  addEventListener('pointercancel', (ev) => { if (press && ev.pointerId === press.id) letGo(); if (drag && ev.pointerId === drag.id) drop(false); });
  addEventListener('blur', () => { letGo(); if (drag) drop(false); });
  nav.addEventListener('touchmove', (ev) => { if ((drag || (swipe && swipe.on)) && ev.cancelable) ev.preventDefault(); }, { passive: false });      // nothing scrolls away while a box is up, and after a swipe the browser doesn't think a fling is still going (it would eat the next tap)
  nav.addEventListener('contextmenu', (ev) => { if (ev.target.closest('.pn') && (drag || press || Date.now() < quietUntil)) ev.preventDefault(); });      // no "open in new tab" menu on a long press
  nav.addEventListener('dragstart', (ev) => ev.preventDefault());
  nav.addEventListener('click', (ev) => { if ((drag || Date.now() < quietUntil) && ev.target.closest('.pn')) { ev.preventDefault(); ev.stopPropagation(); } }, true);
  setInterval(() => {                                       // held at the side: flip to the next shelf. Near the top or bottom: scroll along
    if (!drag) return; const r = nav.getBoundingClientRect(); const side = long ? 0 : drag.x < r.left + 30 ? -1 : drag.x > r.right - 30 ? 1 : 0; const can = [current > 0, current < count() - 1];
    edges.forEach((e, i) => { e.classList.toggle('can', can[i]); e.classList.toggle('near', can[i] && side === (i ? 1 : -1)); });
    if (side !== drag.edge) { drag.edge = side; drag.since = Date.now(); }
    if (side && can[side > 0 ? 1 : 0] && settled() && Date.now() - drag.since > 550) { drag.since = Date.now() + 500; go(current + side); }
    const by = drag.y < 70 ? -7 : drag.y > innerHeight - 60 ? 7 : 0; if (by) { const was = scrollY; scrollBy(0, by); if (scrollY === was) { aim(); return; } }
    aim();
  }, 16);

  // ------------------------------------------------------------------ Settings: put it back
  const settings = document.getElementById('settings'); const reset = document.createElement('button');
  reset.type = 'button'; reset.className = 'ghost-btn'; reset.id = 'reset-shelf'; reset.textContent = 'Put my shelves back to normal'; const close = document.getElementById('close-settings'); if (close) close.before(reset);
  reset.addEventListener('click', () => { if (!reset.dataset.sure) { reset.dataset.sure = '1'; reset.textContent = 'Tap again. This clears all your shelves'; setTimeout(() => { delete reset.dataset.sure; reset.textContent = 'Put my shelves back to normal'; }, 4000); return; } state = standard(); save(); render(); tidy(); go(0, false); settings.hidden = true; });
  reset.hidden = !custom();
  render(); tidy();
  const sws = [...document.querySelectorAll('[data-long]')]; const paintSw = () => sws.forEach((b) => b.setAttribute('aria-pressed', String((b.dataset.long === '1') === long))); paintSw();
  for (const b of sws) b.addEventListener('click', () => { if ((b.dataset.long === '1') === long) return; const at = current; long = !long; put(LONG, long ? '1' : null); root.classList.toggle('long', long); paintSw(); render(); current = at; if (long) { track.style.transform = 'none'; if (at) go(at, false); } else { scrollTo({ top: 0, behavior: 'instant' }); current = -1; go(at, false); } drawDots(); });
  // Settings: once it's how they like it, the Swipe / Scroll choice can come off the main menu.
  const HIDE = 'gn_hide_how' + who; const hideBtn = document.createElement('button'); hideBtn.type = 'button'; hideBtn.className = 'ghost-btn'; hideBtn.id = 'hide-how'; if (close) reset.before(hideBtn);
  const paintHide = () => { const off = get(HIDE) === '1'; root.classList.toggle('no-how', off); hideBtn.textContent = off ? 'Show the Swipe / Scroll button again' : 'Hide the Swipe / Scroll button'; }; paintHide();
  hideBtn.addEventListener('click', () => { put(HIDE, get(HIDE) === '1' ? null : '1'); paintHide(); });
  let posAt = 0; addEventListener('scroll', () => {          // the dot for the shelf you're looking at, and where to come back to after a game
    if (!long || drag) return; const line = innerHeight * 0.4; const at = pages.findIndex((p) => line < bottomOf(p)); const now = at < 0 ? count() - 1 : at; if (now !== current) { current = now; drawDots(); }
    clearTimeout(posAt); posAt = setTimeout(() => { try { sessionStorage.setItem(POS, String(Math.round(scrollY))); sessionStorage.setItem(AT, String(current)); } catch { /* fine */ } }, 150);
  }, { passive: true });
  if (long) { try { const y = +sessionStorage.getItem(POS); if (y > 0) scrollTo({ top: y, behavior: 'instant' }); } catch { /* start at the top */ } }
  else try { const at = +sessionStorage.getItem(AT); if (at > 0 && at < state.length) { current = at; go(at, false); drawDots(); } } catch { /* start at the first one */ }      // back from a game: the shelf you left

  // ------------------------------------------------------------------ the tip, once per phone
  if (get(TIP)) return;
  const tip = make('div', 'modal shelf-box'); tip.id = 'tip-shelf'; tip.hidden = true; tip.setAttribute('role', 'dialog'); tip.setAttribute('aria-modal', 'true'); tip.setAttribute('aria-labelledby', 'tip-shelf-h');
  tip.innerHTML = `<div class="panel"><h2 id="tip-shelf-h">Make your own shelves</h2><div class="demo" aria-hidden="true"><img class="d1" src="${base}boxes/over-or-under.webp" alt=""><img class="d3" src="${base}boxes/snap-answer.webp" alt=""><s style="top:55px"></s><s style="bottom:0"></s><span class="hand">👆</span></div>
    <p><b>Hold down a game</b>, then drag it to any spot you want.</p><p><b>Swipe left</b> to put up a new shelf. Tap its sign to name it.</p><p style="font-size:15px;color:#ecd3ab">Only your phone changes.</p><button class="gold ok" type="button">Got it</button></div>`;
  document.body.append(tip); const lobbies = document.getElementById('lobbies');
  const timer = setInterval(() => {                         // wait until they've picked a picture and nothing else is open
    if (get(TIP)) { clearInterval(timer); return; }
    const named = (get('gn_name' + who) || '').trim(); const trophies = document.getElementById('trophies');
    if (!named || document.hidden || press || drag || !box.hidden || (settings && !settings.hidden) || (lobbies && !lobbies.hidden) || (trophies && !trophies.hidden)) return;
    clearInterval(timer); tip.hidden = false; tip.querySelector('.ok').focus({ preventScroll: true });
  }, 700);
  const done = () => { tip.hidden = true; put(TIP, '1'); };
  tip.addEventListener('click', (ev) => { if (ev.target === tip || ev.target.closest('.ok')) done(); });
  addEventListener('keydown', (ev) => { if (ev.key === 'Escape' && !tip.hidden) done(); });
})();
