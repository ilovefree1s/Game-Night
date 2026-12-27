/* Game Night: put the shelf in your own order. Hold a box until it lifts, drag it where you want it, let go.
   A quick tap still opens the game. The order is saved on this phone only. JOIN A LOBBY moves like any other box.
   Games added to the shelf later show up after the ones already arranged. */
(() => {
  'use strict';
  const shelf = document.querySelector('.shelf'); if (!shelf) return;
  const who = new URLSearchParams(location.search).get('p') || ''; const KEY = 'gn_shelf' + who; const TIP = 'gn_tip_shelf' + who;
  const get = (k) => { try { return localStorage.getItem(k); } catch { return null; } };
  const put = (k, v) => { try { if (v === null) localStorage.removeItem(k); else localStorage.setItem(k, v); } catch { /* private mode: it just won't be remembered */ } };
  const base = document.currentScript.src.replace(/arrange\.js.*$/, '');

  const css = document.createElement('style');
  css.textContent = `
    .cubby { position: absolute; border-radius: 6px; background: linear-gradient(#170a04, #331a0c); box-shadow: inset 0 5px 10px #000; }
    .shelf .pn { -webkit-touch-callout: none; -webkit-user-select: none; user-select: none; }
    .shelf.moving .pn { transition: left 0.2s ease, top 0.2s ease, transform 0.12s, filter 0.12s; }
    .shelf.moving .pn:not(.lifted):active, .shelf.moving .pn:not(.lifted):focus-visible { transform: none; filter: none; box-shadow: none; }
    .shelf .pn.lifted { z-index: 5; transition: none; filter: brightness(1.1); box-shadow: 0 0 0 2.5px #ffd76a, 0 14px 26px rgba(0, 0, 0, 0.85); cursor: grabbing; }
    .shelf .pn.landing { z-index: 4; } .shelf.moving .halo { display: none !important; } #join-lobby.open.lifted { z-index: 5; }
    #tip-shelf { z-index: 12; } #tip-shelf .panel { border-color: #ffc53d; background: linear-gradient(#4a2814, #26120a); box-shadow: 0 0 26px rgba(255, 183, 40, 0.55); } #tip-shelf h2 { font: 400 28px/1.1 'Bree Serif', 'Outfit', serif; color: #ffd76a; text-shadow: none; } #tip-shelf p { color: #ffe9c4; font-size: 17px; line-height: 1.35; }
    #tip-shelf .ok { padding: 13px; border-radius: 14px; border: 2px solid #8a4e0a; background: linear-gradient(#ffe48c, #eba020); color: #3a1804; font: 400 22px/1.2 'Bree Serif', 'Outfit', serif; box-shadow: 0 4px 0 #7a4208; cursor: pointer; }
    #tip-shelf .demo { position: relative; height: 122px; border-radius: 12px; border: 3px solid #8a5426; background: linear-gradient(#170a04, #331a0c); overflow: hidden; } #tip-shelf .demo img { position: absolute; width: 47%; border-radius: 4px; } #tip-shelf .demo s { position: absolute; left: 0; right: 0; height: 7px; background: #a8672c; } 
    #tip-shelf .d1 { left: 2%; top: 8px; animation: tip1 4s ease-in-out infinite; } #tip-shelf .d2 { left: 51%; top: 8px; animation: tip2 4s ease-in-out infinite; } #tip-shelf .d3 { left: 2%; top: 68px; animation: tip3 4s ease-in-out infinite; } #tip-shelf .d4 { left: 51%; top: 68px; z-index: 2; animation: tip4 4s ease-in-out infinite; } #tip-shelf .hand { position: absolute; z-index: 3; left: 70%; top: 90px; font-size: 34px; line-height: 1; animation: tiph 4s ease-in-out infinite; }
    @keyframes tip4 { 0%, 12% { transform: none; box-shadow: none; } 24% { transform: scale(1.1); box-shadow: 0 0 0 2px #ffd76a, 0 8px 14px #000; } 52% { transform: translate(-104%, -60px) scale(1.1); box-shadow: 0 0 0 2px #ffd76a, 0 8px 14px #000; } 62%, 92% { transform: translate(-104%, -60px); box-shadow: none; } 100% { transform: none; } }
    @keyframes tiph { 0%, 6% { transform: translateY(16px); opacity: 0; } 14%, 24% { transform: none; opacity: 1; } 52%, 62% { transform: translate(-138px, -60px); opacity: 1; } 70%, 100% { transform: translate(-138px, -40px); opacity: 0; } }
    @keyframes tip1 { 0%, 38% { transform: none; } 52%, 92% { transform: translateX(104%); } 100% { transform: none; } } @keyframes tip2 { 0%, 38% { transform: none; } 52%, 92% { transform: translate(-104%, 60px); } 100% { transform: none; } } @keyframes tip3 { 0%, 38% { transform: none; } 52%, 92% { transform: translateX(104%); } 100% { transform: none; } }
    @media (prefers-reduced-motion: reduce) { .shelf.moving .pn { transition: none; } #tip-shelf .demo * { animation: none; } }`;
  document.head.appendChild(css);

  const first = [...shelf.querySelectorAll('.pn')]; const join = document.getElementById('join-lobby'); const halo = shelf.querySelector('.halo'); const key = (a) => a.dataset.db || 'join';
  const slots = first.map((a) => ({ left: a.style.left, top: a.style.top }));
  first.forEach((a) => {                                    // the boxes are painted into the shelf picture too: an empty cubby hides that copy
    const c = document.createElement('i'); c.className = 'cubby'; c.setAttribute('aria-hidden', 'true'); Object.assign(c.style, { left: a.style.left, top: a.style.top, width: a.style.width, height: a.style.height });
    first[0].before(c); a.draggable = false;
  });
  const standard = first.map(key); let order = first.slice();
  const place = () => {
    order.forEach((a, i) => { a.style.left = slots[i].left; a.style.top = slots[i].top; });
    if (halo) Object.assign(halo.style, { left: join.style.left, top: join.style.top, right: 'auto', bottom: 'auto', width: join.style.width, height: join.style.height });      // its gold glow goes with it
  };
  const settle = () => { place(); order.forEach((a) => { if (a === join && halo) shelf.append(halo); shelf.append(a); }); };                    // same order for screen readers and the keyboard
  const custom = () => order.some((a, i) => a !== first[i]);
  (() => {
    let saved; try { saved = JSON.parse(get(KEY)); } catch { saved = null; }
    if (!Array.isArray(saved)) return;
    const known = saved.filter((d, i) => standard.includes(d) && saved.indexOf(d) === i); if (!known.length) return;
    order = [...known, ...standard.filter((d) => !known.includes(d))].map((d) => first[standard.indexOf(d)]); settle();
  })();

  // ------------------------------------------------------------------ hold, drag, drop
  let press = null; let drag = null; let quietUntil = 0;
  const HOLD = 420;
  const letGo = () => { if (press) { clearTimeout(press.timer); press = null; } };
  function lift() {
    const p = press; press = null; const box = p.a.getBoundingClientRect();
    drag = { a: p.a, id: p.id, x: p.x, y: p.y, dx: p.x - box.left - box.width / 2, dy: p.y - box.top - box.height / 2, w: box.width, h: box.height, from: order.indexOf(p.a) };
    shelf.classList.add('moving'); p.a.classList.add('lifted'); p.a.blur(); follow();
    try { p.a.setPointerCapture(p.id); } catch { /* not supported */ }
    try { if (navigator.vibrate) navigator.vibrate(18); } catch { /* no buzz */ }
  }
  function follow() {                                       // keep the box under the finger, wherever its cubby has moved to
    if (!drag) return; const s = shelf.getBoundingClientRect(); const i = order.indexOf(drag.a);
    const cx = s.left + (parseFloat(slots[i].left) / 100) * s.width + drag.w / 2; const cy = s.top + (parseFloat(slots[i].top) / 100) * s.height + drag.h / 2;
    drag.a.style.transform = `translate(${drag.x - drag.dx - cx}px, ${drag.y - drag.dy - cy}px) scale(1.07)`;
  }
  function aim() {
    const s = shelf.getBoundingClientRect(); const x = drag.x - drag.dx; const y = drag.y - drag.dy; let best = -1; let near = Infinity;
    slots.forEach((t, i) => { const d = Math.hypot(s.left + (parseFloat(t.left) / 100) * s.width + drag.w / 2 - x, (s.top + (parseFloat(t.top) / 100) * s.height + drag.h / 2 - y) * 1.6); if (d < near) { near = d; best = i; } });
    const at = order.indexOf(drag.a); if (best === at) return;
    order.splice(at, 1); order.splice(best, 0, drag.a); place(); follow();
  }
  function drop() {
    const { a, from } = drag; drag = null; quietUntil = Date.now() + 500;
    a.classList.remove('lifted'); a.classList.add('landing'); void a.offsetWidth; a.style.transform = '';
    setTimeout(() => { a.classList.remove('landing'); if (!drag) { shelf.classList.remove('moving'); settle(); } }, 230);
    if (order.indexOf(a) !== from) { put(KEY, custom() ? JSON.stringify(order.map(key)) : null); put(TIP, '1'); paintReset(); }
  }
  shelf.addEventListener('pointerdown', (ev) => {
    const a = ev.target.closest('.pn'); if (!a || drag || (ev.pointerType === 'mouse' && ev.button)) return;
    letGo(); press = { a, id: ev.pointerId, x: ev.clientX, y: ev.clientY, sx: ev.clientX, sy: ev.clientY, timer: setTimeout(lift, HOLD) };
  });
  addEventListener('pointermove', (ev) => {
    if (press && ev.pointerId === press.id) { press.x = ev.clientX; press.y = ev.clientY; if (Math.hypot(press.x - press.sx, press.y - press.sy) > 10) letGo(); }
    if (drag && ev.pointerId === drag.id) { drag.x = ev.clientX; drag.y = ev.clientY; follow(); aim(); }
  });
  for (const t of ['pointerup', 'pointercancel']) addEventListener(t, (ev) => { if (press && ev.pointerId === press.id) letGo(); if (drag && ev.pointerId === drag.id) drop(); });
  addEventListener('blur', () => { letGo(); if (drag) drop(); });
  shelf.addEventListener('touchmove', (ev) => { if (drag) ev.preventDefault(); }, { passive: false });                // the page doesn't scroll away while a box is up
  shelf.addEventListener('contextmenu', (ev) => { if (ev.target.closest('.pn') && (drag || press || Date.now() < quietUntil)) ev.preventDefault(); });      // no "open in new tab" menu on a long press
  shelf.addEventListener('dragstart', (ev) => ev.preventDefault());
  shelf.addEventListener('click', (ev) => { if ((drag || Date.now() < quietUntil) && ev.target.closest('.pn')) { ev.preventDefault(); ev.stopPropagation(); } }, true);
  setInterval(() => {                                       // near the top or bottom of the screen: scroll along
    if (!drag) return; const by = drag.y < 70 ? -7 : drag.y > innerHeight - 60 ? 7 : 0; if (!by) return;
    const was = scrollY; scrollBy(0, by); if (scrollY !== was) { follow(); aim(); }
  }, 16);

  // ------------------------------------------------------------------ Settings: put it back
  const settings = document.getElementById('settings'); const reset = document.createElement('button');
  reset.type = 'button'; reset.className = 'ghost-btn'; reset.id = 'reset-shelf'; reset.textContent = 'Put my games back in order';
  const close = document.getElementById('close-settings'); if (close) close.before(reset);
  const paintReset = () => { reset.hidden = !custom(); };
  reset.addEventListener('click', () => { order = first.slice(); put(KEY, null); settle(); paintReset(); settings.hidden = true; }); paintReset();

  // ------------------------------------------------------------------ the tip, once per phone
  if (get(TIP)) return;
  const tip = document.createElement('div'); tip.className = 'modal'; tip.id = 'tip-shelf'; tip.hidden = true; tip.setAttribute('role', 'dialog'); tip.setAttribute('aria-modal', 'true'); tip.setAttribute('aria-labelledby', 'tip-shelf-h');
  const pic = (c, g) => `<img class="${c}" src="${base}boxes/${g}.webp" alt="">`;
  tip.innerHTML = `<div class="panel"><h2 id="tip-shelf-h">Move your games around</h2><div class="demo" aria-hidden="true">${pic('d1', 'over-or-under')}${pic('d2', 'full-moon')}${pic('d3', 'fake-it')}${pic('d4', 'snap-answer')}<s style="top:55px"></s><s style="bottom:0"></s><span class="hand">👆</span></div>
    <p><b>Hold down a game</b> until it lifts up, then drag it where you want it.</p><p style="font-size:15px;color:#ecd3ab">Only your phone changes.</p><button class="ok" type="button">Got it</button></div>`;
  document.body.append(tip);
  const lobbies = document.getElementById('lobbies');
  const timer = setInterval(() => {                         // wait until they've picked a picture and nothing else is open
    if (get(TIP)) { clearInterval(timer); return; }
    const named = (get('gn_name' + who) || '').trim(); const trophies = document.getElementById('trophies');
    if (!named || document.hidden || press || drag || (settings && !settings.hidden) || (lobbies && !lobbies.hidden) || (trophies && !trophies.hidden)) return;
    clearInterval(timer); tip.hidden = false; tip.querySelector('.ok').focus({ preventScroll: true });
  }, 700);
  const done = () => { tip.hidden = true; put(TIP, '1'); };
  tip.addEventListener('click', (ev) => { if (ev.target === tip || ev.target.closest('.ok')) done(); });
  addEventListener('keydown', (ev) => { if (ev.key === 'Escape' && !tip.hidden) done(); });
})();
