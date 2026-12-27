/* Game Night: chat between games, emotes during them.
   Every game calls GNSay(schema, state, token) whenever it hears from the server; everything else happens here.
   - In a lobby or on an end screen: a chat box under the page, and a speech-bubble button at the top that jumps to it.
   - During a game: a smiley at the top. Pick a face and it pops up on your picture on everyone's phone. If a phone
     isn't showing your picture just then, it gets a small tag at the top with your picture, name and the face.
   - One Mind is played in silence, so there are no emotes while its cards are out.
   Server side: supabase/chat/install.sql */
(() => {
  'use strict';
  const FACES = { happy: '😀', laugh: '😂', sad: '😢', angry: '😡', shock: '😱', clap: '👏' };
  const BETWEEN = ['lobby', 'over', 'done', 'won', 'lost', 'final', 'finished'];
  const ALSO = { fakeit: ['result'], wrongq: ['result'], inkc: ['reveal'] };            // games whose round-is-over screen is their only end screen
  const SILENT = { insync: ['ready', 'countdown', 'play'] };
  const SPOTS = '.who, .name, .pl span:last-child, .face[data-n]';
  const cfg = window.GAME_HUB || {}; const LOCAL = ['localhost', '127.0.0.1'].includes(location.hostname);
  const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

  // Borrow the game's own live connection instead of opening a second one.
  let sb = null;
  if (window.supabase && window.supabase.createClient) {
    const lib = window.supabase; const make = lib.createClient;
    try { window.supabase = { ...lib, createClient: (...a) => (sb = make(...a)) }; } catch { /* checks in by itself instead */ }
  }

  const css = document.createElement('style');
  css.textContent = `
    .gn-duo { display: flex; align-items: center; gap: 6px; flex: none; }
    #app .gn-say-btn { position: relative; flex: none; width: 40px; min-width: 0; height: 40px; min-height: 0; padding: 0; box-shadow: none; text-shadow: none; border-radius: 50%; border: 1.5px solid #d99a3f; background: rgba(24, 10, 3, 0.75); font-size: 21px; line-height: 1; display: grid; place-items: center; cursor: pointer; touch-action: manipulation; -webkit-tap-highlight-color: transparent; }
    #app .gn-say-btn.wait { opacity: 0.45; }
    .gn-say-btn i { position: absolute; top: -5px; right: -5px; min-width: 19px; height: 19px; padding: 0 5px; border-radius: 10px; background: #d92d20; color: #fff; font: 800 12px/19px 'Outfit', system-ui, sans-serif; }
    #app .top .gn-say-btn { margin-left: auto; margin-right: 8px; } #app .top .gn-say-btn.last { margin-right: 0; }
    #gn-tray { position: fixed; z-index: 70; top: calc(8px + env(safe-area-inset-top)); right: 10px; display: flex; background: #2a1409; border: 2px solid #ffc53d; border-radius: 27px; padding: 0 6px; box-shadow: 0 6px 18px rgba(0, 0, 0, 0.7); }
    #gn-tray[hidden] { display: none; }
    #gn-tray button, #gn-say .gs-em button { border: 0; background: none; padding: 0; width: 45px; height: 48px; min-width: 0; min-height: 0; box-shadow: none; text-shadow: none; font-size: 32px; line-height: 1; cursor: pointer; touch-action: manipulation; -webkit-tap-highlight-color: transparent; }
    #gn-tray button:active, #gn-say .gs-em button:active { transform: scale(1.2); }
    .gn-pop { position: fixed; z-index: 60; font-size: 48px; line-height: 1; width: 48px; height: 48px; margin: -24px 0 0 -24px; display: grid; place-items: center; pointer-events: none; filter: drop-shadow(0 3px 5px rgba(0, 0, 0, 0.7)); animation: gn-pop 3s ease-out both; }
    @keyframes gn-pop { 0% { transform: scale(0.2); opacity: 0; } 9% { transform: scale(1.35); opacity: 1; } 16% { transform: scale(1); } 85% { transform: scale(1); opacity: 1; } 100% { transform: translateY(-26px) scale(0.9); opacity: 0; } }
    #gn-tags { position: fixed; z-index: 60; top: calc(8px + env(safe-area-inset-top)); left: 58px; right: 108px; display: flex; justify-content: center; gap: 5px; pointer-events: none; }
    #gn-tags:has(.gn-tag + .gn-tag) { left: 6px; right: 6px; }
    .gn-tag { display: flex; align-items: center; gap: 6px; min-width: 0; padding: 3px 9px 3px 4px; border-radius: 22px; background: #2a1409; border: 1.5px solid #ffc53d; color: #fff3dc; font: 700 14px/1 'Outfit', system-ui, sans-serif; box-shadow: 0 4px 12px rgba(0, 0, 0, 0.6); animation: gn-tag 3s ease-out both; }
    .gn-tag b { font-weight: 700; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; line-height: 1.3; } .gn-tag em { font-style: normal; font-size: 27px; line-height: 1.1; flex: none; }
    @keyframes gn-tag { 0% { transform: translateY(-50px); } 9% { transform: none; } 88% { transform: none; opacity: 1; } 100% { transform: translateY(-20px); opacity: 0; } }
    .gn-av { flex: none; width: 30px; height: 30px; border-radius: 50%; border: 1.5px solid #fff3dc; background: #6b4a9a center / cover no-repeat; color: #fff; display: grid; place-items: center; font: 800 14px/1 'Outfit', system-ui, sans-serif; }
    body.gn-between #app { min-height: 0; padding-bottom: 6px; }
    #gn-say { box-sizing: border-box; width: calc(100% - 32px); max-width: 488px; margin: 10px auto calc(24px + env(safe-area-inset-bottom)); padding: 10px 12px 12px; border-radius: 18px; border: 2px solid #d99a3f; background: rgba(24, 10, 3, 0.72); color: #fff3dc; font: 500 16px/1.3 'Outfit', system-ui, sans-serif; text-align: left; }
    #gn-say[hidden] { display: none; } #gn-say * { box-sizing: border-box; }
    #gn-say h4 { margin: 0; font: 400 20px/1.2 'Bree Serif', 'Outfit', serif; color: #ffd76a; }
    #gn-say .gs-hd { display: flex; align-items: center; justify-content: space-between; } #gn-say .gs-em { display: flex; margin-right: -4px; } #gn-say .gs-em button { width: 38px; height: 42px; font-size: 26px; } #gn-say .gs-em.wait { opacity: 0.45; }
    #gn-say .gs-ls { max-height: 250px; overflow-y: auto; overscroll-behavior: contain; display: flex; flex-direction: column; gap: 7px; padding: 6px 0 10px; }
    #gn-say .gs-no { color: #d9bd92; font-size: 15px; text-align: center; padding: 6px 0; margin: 0; }
    #gn-say .gs-ln { display: flex; align-items: flex-end; gap: 7px; margin: 0; max-width: 100%; } #gn-say .gs-ln.gs-mine { flex-direction: row-reverse; }
    #gn-say .gs-bb { min-width: 0; max-width: 82%; overflow-wrap: anywhere; background: linear-gradient(#fff8e6, #f2dfb6); color: #3a2110; border-radius: 14px 14px 14px 4px; padding: 6px 12px; } #gn-say .gs-mine .gs-bb { background: linear-gradient(#ffe48c, #f5b52d); border-radius: 14px 14px 4px 14px; }
    #gn-say .gs-bb i { display: block; font: 700 12px/1.3 'Outfit', system-ui, sans-serif; color: #8a5a1c; }
    #gn-say form { display: flex; flex-direction: row; gap: 8px; margin: 0; padding: 0; background: none; border: 0; box-shadow: none; }
    #gn-say.gs-typing { margin-bottom: 55vh !important; }
    #gn-say input { flex: 1; min-width: 0; width: auto; height: 48px; margin: 0; padding: 0 14px; border-radius: 13px; border: 2px solid #b98f55; background: #fdf3dc; color: #3a2110; font: 500 17px/1 'Outfit', system-ui, sans-serif; text-align: left; box-shadow: none; text-shadow: none; } #gn-say input::placeholder { color: #9a7a50; opacity: 1; font-weight: 500; }
    #gn-say form button { flex: none; width: auto; text-shadow: none; text-transform: none; letter-spacing: 0; box-shadow: none; height: 48px; padding: 0 17px; border-radius: 13px; border: 2px solid #8a4e0a; background: linear-gradient(#ffe48c, #eba020); color: #3a1804; font: 400 19px/1 'Bree Serif', 'Outfit', serif; cursor: pointer; }
    #gn-say .gs-er { margin: 6px 0 0; color: #ffb3a6; font-size: 14px; } #gn-say .gs-er:empty { display: none; }
    @media (prefers-reduced-motion: reduce) { .gn-pop, .gn-tag { animation-name: gn-still !important; animation-duration: 3s !important; } @keyframes gn-still { 0%, 90% { opacity: 1; } 100% { opacity: 0; } } }`;
  document.head.appendChild(css);

  const faceRow = Object.entries(FACES).map(([k, f]) => `<button type="button" data-e="${k}" aria-label="${k}">${f}</button>`).join('');
  const make = (tag, id, html) => { const el = document.createElement(tag); el.id = id; el.innerHTML = html; return el; };
  const tray = make('div', 'gn-tray', faceRow); tray.hidden = true;
  const tags = make('div', 'gn-tags', '');
  const box = make('section', 'gn-say', `<div class="gs-hd"><h4>Chat</h4><div class="gs-em">${faceRow}</div></div><div class="gs-ls" aria-live="polite"></div>
    <form autocomplete="off"><input maxlength="160" placeholder="Say something…" aria-label="Chat message" enterkeyhint="send" autocomplete="off"><button type="submit">Send</button></form><p class="gs-er"></p>`);
  box.hidden = true;
  (document.querySelector('#app') || document.body.lastElementChild).after(box); document.body.append(tags, tray);
  const $ = (s) => box.querySelector(s);

  // ------------------------------------------------------------------ talking to the server
  let G = null; let last = -1; let lines = []; let unread = 0; let waitUntil = 0; let live = false; let channel = null; let busy = false; let again = false;
  async function rpc(fn, args) {
    const url = LOCAL ? '/rpc/' + fn : cfg.supabaseUrl + '/rest/v1/rpc/' + fn;
    const res = await fetch(url, { method: 'POST', body: JSON.stringify(args), headers: { 'content-type': 'application/json', ...(LOCAL ? {} : { apikey: cfg.supabaseKey, authorization: 'Bearer ' + cfg.supabaseKey }) } });
    const body = await res.json().catch(() => null);
    if (LOCAL) { if (body.error) throw new Error(body.error); return body.data; }
    if (!res.ok) { const e = new Error((body && body.message) || 'That didn’t send. Try again.'); e.code = body && body.code; throw e; }
    return body;
  }
  const base = () => ({ p_game: G.game, p_code: G.code, p_token: G.token, p_after: last });
  let off = false;                                                    // the server doesn't have chat yet: stay out of the way
  async function check() {
    if (!G || off || document.hidden) return;
    if (busy) { again = true; return; }
    busy = true; const room = G.room;
    try { const r = await rpc('gnsay_get', base()); if (G && G.room === room) take(r); }
    catch (e) { if (e.code === 'PGRST202' || e.code === '42883') { off = true; paint(); } }
    finally { busy = false; if (again) { again = false; check(); } }
  }
  function take(r) {
    const first = last < 0; let chat = false;
    for (const l of r.lines) {
      if (l.id <= last) continue;
      if (l.kind === 'c') { lines.push(l); chat = true; if (!first && l.who !== G.me) unread++; }
      else if (!first && l.who !== G.me) show(l.name, l.body);
    }
    last = Math.max(last, r.last); if (lines.length > 80) lines = lines.slice(-80);
    if (chat) draw(); if (seen()) unread = 0; paint();
  }
  function listen() {
    if (!sb || (channel && channel.room === G.room)) return;
    if (channel) sb.removeChannel(channel); live = false; const room = G.room;
    const ch = sb.channel('gnsay-' + room).on('postgres_changes', { event: '*', schema: 'public', table: 'gnsay_pings', filter: `room_id=eq.${room}` }, check);
    ch.room = room; channel = ch; ch.subscribe((s) => { if (channel !== ch) return; live = s === 'SUBSCRIBED'; if (live) check(); });
  }
  let beat = 0;
  setInterval(() => { beat++; if (G && (LOCAL || beat % (live ? 20 : 4) === 0)) check(); }, 1000);      // a safety net in case a ping gets lost
  document.addEventListener('visibilitychange', () => { if (!document.hidden) check(); });

  window.GNSay = (game, state, token) => {
    const r = state.room; const fresh = !G || G.room !== r.id;
    if (fresh) { last = -1; lines = []; unread = 0; draw(); }
    G = { game, room: r.id, code: r.code, token, me: state.me, phase: r.phase, names: Object.fromEntries((state.players || []).map((p) => [p.id, p.nickname])) };
    if (fresh) { listen(); check(); }
    paint();
  };

  // ------------------------------------------------------------------ what shows
  const inPhase = (map) => !!G && (map[G.game] || []).includes(G.phase);
  const between = () => !!G && !off && document.body.dataset.phase !== 'menu' && (BETWEEN.includes(G.phase) || inPhase(ALSO));
  const playing = () => !!G && !off && document.body.dataset.phase !== 'menu' && !between() && !inPhase(SILENT) && G.phase !== 'closed';
  const seen = () => { if (box.hidden) return false; const b = $('form').getBoundingClientRect(); return b.top < innerHeight - 20 && b.bottom > 0; };
  function paint() {
    const chat = between(); const play = playing();
    if (box.hidden === chat) { box.hidden = !chat; document.body.classList.toggle('gn-between', chat); if (chat) { const ls = $('.gs-ls'); ls.scrollTop = ls.scrollHeight; } else if (box.contains(document.activeElement)) document.activeElement.blur(); }
    if (!play) tray.hidden = true;
    let btn = document.querySelector('#app .gn-say-btn');
    if (!chat && !play) { if (btn) btn.remove(); return; }
    if (!btn) {
      btn = document.createElement('button'); btn.type = 'button'; btn.className = 'gn-say-btn';
      const mute = document.querySelector('#app .topbar [data-act="mute"]'); const top = document.querySelector('#app .top');
      if (mute) { const duo = document.createElement('span'); duo.className = 'gn-duo'; mute.before(duo); duo.append(btn, mute); }
      else if (top) { const leave = top.querySelector('#leaveBtn'); if (leave && leave.previousElementSibling) leave.before(btn); else { btn.classList.add('last'); top.append(btn); } }
      else return;
    }
    const html = chat ? `💬${unread ? `<i>${unread > 9 ? '9+' : unread}</i>` : ''}` : FACES.happy;
    if (btn.dataset.h !== html) { btn.dataset.h = html; btn.innerHTML = html; btn.setAttribute('aria-label', chat ? 'Go to chat' : 'Send an emote'); }
    const w = Date.now() < waitUntil; btn.classList.toggle('wait', !chat && w); $('.gs-em').classList.toggle('wait', w);
  }
  const photo = (name) => { const p = window.GNFaces && window.GNFaces.find(name); return p && p.src ? `<span class="gn-av" style="background-image:url('${esc(p.src)}')"></span>` : `<span class="gn-av">${esc(String(name || '?').trim()[0] || '?').toUpperCase()}</span>`; };
  function draw() {
    const ls = $('.gs-ls'); const low = ls.scrollHeight - ls.scrollTop - ls.clientHeight < 60;
    ls.innerHTML = lines.length ? lines.map((l) => { const mine = G && l.who === G.me; return `<p class="gs-ln ${mine ? 'gs-mine' : ''}">${photo(l.name)}<span class="gs-bb">${mine ? '' : `<i>${esc(l.name)}</i>`}${esc(l.body)}</span></p>`; }).join('') : '<p class="gs-no">Nobody has said anything yet.</p>';
    if (low) ls.scrollTop = ls.scrollHeight;
  }

  // An emote lands on that person's picture if this phone is showing it; if not, it's a tag at the top.
  const plain = (s) => String(s || '').replace(/^🤖\s*/, '').replace(/\s*\(you\)\s*$/i, '').trim().toLowerCase();
  function spot(name) {
    const want = plain(name); let best = null; let size = 0;
    for (const el of document.querySelectorAll('#app :is(' + SPOTS + ')')) {
      let said = el.dataset.n; let pic = el;
      if (said === undefined) {
        const t = [...el.childNodes].find((n) => n.nodeType === 3 && n.nodeValue.trim()); said = t ? t.nodeValue : '';
        const side = el.previousElementSibling; pic = side && /(^|\s)(face|avatar)(\s|$)/.test(side.className) ? side : el.querySelector('.gn-face') || el;
      }
      if (plain(said) !== want) continue;
      const b = pic.getBoundingClientRect(); const x = pic === el && said !== el.dataset.n ? b.left + 14 : b.left + b.width / 2; const y = b.top + b.height / 2;
      if (!b.width || !b.height || x < 8 || x > innerWidth - 8 || y < 24 || y > innerHeight - 16) continue;
      const at = document.elementFromPoint(x, y); if (!at || !(pic.contains(at) || at.contains(pic) || (el.parentElement && el.parentElement.contains(at)))) continue;      // hidden behind something
      if (b.height > size) { size = b.height; best = { x, y }; }
    }
    return best;
  }
  function show(name, key) {
    const face = FACES[key]; if (!face || !G || inPhase(SILENT)) return;
    const at = spot(name); const el = document.createElement('div');
    if (at) { el.className = 'gn-pop'; el.textContent = face; el.style.left = at.x + 'px'; el.style.top = at.y + 'px'; document.body.append(el); }
    else { el.className = 'gn-tag'; el.innerHTML = `${photo(name)}<b>${esc(name)}</b><em>${face}</em>`; while (tags.children.length > 1) tags.firstElementChild.remove(); tags.append(el); }
    setTimeout(() => el.remove(), 3000);
  }

  // ------------------------------------------------------------------ taps
  async function emote(key) {
    if (!G || Date.now() < waitUntil) return;
    waitUntil = Date.now() + 2600; setTimeout(paint, 2650); tray.hidden = true; paint();
    show(G.names[G.me], key);
    try { take(await rpc('gnsay_send', { ...base(), p_kind: 'e', p_body: key })); } catch { /* an emote that didn't get through isn't worth a message */ }
  }
  let sending = false;
  $('form').addEventListener('submit', async (ev) => {
    ev.preventDefault(); const input = $('input'); const text = input.value.trim(); if (!text || sending || !G) return;
    sending = true; $('.gs-er').textContent = ''; input.value = '';
    try { take(await rpc('gnsay_send', { ...base(), p_kind: 'c', p_body: text })); const ls = $('.gs-ls'); ls.scrollTop = ls.scrollHeight; }
    catch (e) { if (!input.value) input.value = text; $('.gs-er').textContent = e.message; }
    sending = false;
  });
  // Taps and typing here are never the game's business.
  // Typing: keep the box well above the keyboard, and above the bar of icons Chrome slides in on top of it a moment later.
  const field = $('input'); let settle = []; const touch = matchMedia('(pointer: coarse)');
  const clear = () => {
    if (document.activeElement !== field || !touch.matches) return; const v = window.visualViewport; const bottom = v ? v.offsetTop + v.height : innerHeight;
    const over = $('form').getBoundingClientRect().bottom - (bottom - 84); if (over > 3) scrollBy({ top: over, behavior: 'instant' });
  };
  field.addEventListener('focus', () => { if (touch.matches) box.classList.add('gs-typing'); settle.forEach(clearTimeout); settle = [80, 300, 600, 1000, 1600].map((t) => setTimeout(clear, t)); });
  field.addEventListener('blur', () => { settle.forEach(clearTimeout); settle = [setTimeout(() => { if (document.activeElement !== field) box.classList.remove('gs-typing'); }, 350)]; });
  field.addEventListener('input', clear); if (window.visualViewport) window.visualViewport.addEventListener('resize', () => { clear(); setTimeout(clear, 120); });
  for (const el of [box, tray]) for (const t of ['pointerdown', 'pointerup', 'keydown', 'keyup', 'keypress', 'input', 'touchstart']) el.addEventListener(t, (ev) => ev.stopPropagation(), { passive: true });
  for (const el of [box, tray]) el.addEventListener('click', (ev) => { ev.stopPropagation(); const b = ev.target.closest('[data-e]'); if (b) emote(b.dataset.e); });
  document.addEventListener('pointerdown', (ev) => {
    if (ev.target.closest('.gn-say-btn')) { ev.stopPropagation(); return; }
    if (!tray.hidden && !tray.contains(ev.target)) tray.hidden = true;
  }, true);
  document.addEventListener('click', (ev) => {
    if (!ev.target.closest('.gn-say-btn')) return;
    ev.stopPropagation(); ev.preventDefault();
    if (between()) { box.scrollIntoView({ behavior: 'smooth', block: 'end' }); unread = 0; setTimeout(paint, 600); } else if (Date.now() >= waitUntil) { tray.hidden = !tray.hidden; }
  }, true);
  addEventListener('scroll', () => { if (unread && seen()) { unread = 0; paint(); } }, { passive: true });
  if (window.GNFaces) window.GNFaces.onChange(() => { if (lines.length) draw(); });

  // Games redraw their top bar whenever they like: put the button back each time, before the screen is painted.
  let queued = false;
  new MutationObserver(() => { if (!queued) { queued = true; queueMicrotask(() => { queued = false; paint(); }); } }).observe(document.querySelector('#app') || document.body, { childList: true, subtree: true });
  new MutationObserver(() => {
    if (G && document.body.dataset.phase === 'menu') { G = null; if (channel && sb) { sb.removeChannel(channel); channel = null; live = false; } }      // left the room
    paint();
  }).observe(document.body, { attributes: true, attributeFilter: ['data-phase'] });
})();
