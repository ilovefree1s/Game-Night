/* Game Night: chat between games, emotes during them.
   Every game calls GNSay(schema, state, token) whenever it hears from the server; everything else happens here.
   - In a lobby or on an end screen: a chat box under the page, and a speech-bubble button at the top that jumps to it.
   - In a lobby or after a game: "Justin has left the table" when somebody goes.
   - After a game: a Ready button for everyone. Once everybody's ready, the host's phone starts the next one by itself.
   - Between games the host can pick a new game for everyone (the home page half is shared/party.js). When he opens a
     lobby there, everybody else's phone counts down and follows him in, unless they tap Stay here.
   - During a game: a smiley at the top. Pick a face and it floats up on everyone's phone with your picture and name,
     wherever on the screen it covers the least.
   - One Mind is played in silence, so there are no emotes while its cards are out.
   Server side: supabase/chat/install.sql */
(() => {
  'use strict';
  const FACES = { happy: '😀', laugh: '😂', sad: '😢', angry: '😡', shock: '😱', clap: '👏', yawn: '🥱', sick: '🤮' };
  const BETWEEN = ['lobby', 'over', 'done', 'won', 'lost', 'final', 'finished'];
  const ALSO = { fakeit: ['result'], wrongq: ['result'], inkc: ['reveal'] };            // games whose round-is-over screen is their only end screen
  const SILENT = { insync: ['ready', 'countdown', 'play'] };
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
    #gn-tray button { width: min(45px, calc((100vw - 38px) / 8)); }
    #gn-tray button:active, #gn-say .gs-em button:active { transform: scale(1.2); }
    .gn-pop { position: fixed; z-index: 60; width: 116px; height: 104px; pointer-events: none; animation: gn-pop 3.2s ease-out both; }
    .gn-pop .gn-av { position: absolute; left: 14px; top: 6px; width: 72px; height: 72px; border: 3px solid #ffc53d; font-size: 32px; box-shadow: 0 5px 16px rgba(0, 0, 0, 0.65); }
    .gn-pop em { position: absolute; left: 62px; top: 24px; font-style: normal; font-size: 50px; line-height: 1; filter: drop-shadow(0 3px 5px rgba(0, 0, 0, 0.7)); }
    .gn-pop b { position: absolute; left: 50px; top: 80px; transform: translateX(-50%); max-width: 112px; padding: 2px 10px; border-radius: 11px; background: #2a1409; border: 1.5px solid #ffc53d; color: #fff3dc; font: 700 14px/1.3 'Outfit', system-ui, sans-serif; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    @keyframes gn-pop { 0% { transform: scale(0.2); opacity: 0; } 9% { transform: scale(1.15); opacity: 1; } 16% { transform: scale(1); } 87% { transform: none; opacity: 1; } 100% { transform: translateY(-34px) scale(0.9); opacity: 0; } }
    .gn-av { flex: none; width: 30px; height: 30px; border-radius: 50%; border: 1.5px solid #fff3dc; background: #6b4a9a center / cover no-repeat; color: #fff; display: grid; place-items: center; font: 800 14px/1 'Outfit', system-ui, sans-serif; }
    body.gn-between #app { min-height: 0; padding-bottom: 6px; }
    #gn-say { box-sizing: border-box; width: calc(100% - 32px); max-width: 488px; margin: 10px auto calc(24px + env(safe-area-inset-bottom)); padding: 10px 12px 12px; border-radius: 18px; border: 2px solid #d99a3f; background: rgba(24, 10, 3, 0.72); color: #fff3dc; font: 500 16px/1.3 'Outfit', system-ui, sans-serif; text-align: left; }
    #gn-say[hidden] { display: none; } #gn-say * { box-sizing: border-box; }
    #gn-say h4 { margin: 0; font: 400 20px/1.2 'Bree Serif', 'Outfit', serif; color: #ffd76a; }
    #gn-say .gs-hd { display: flex; align-items: center; justify-content: space-between; } #gn-say .gs-em { display: flex; margin-right: -4px; } #gn-say .gs-em button { width: 38px; height: 42px; font-size: 26px; } #gn-say .gs-em.wait { opacity: 0.45; }
    #gn-say .gs-ls { max-height: 250px; overflow-y: auto; display: flex; flex-direction: column; gap: 7px; padding: 6px 0 10px; }
    #gn-say .gs-no { color: #d9bd92; font-size: 15px; text-align: center; padding: 6px 0; margin: 0; }
    #gn-say .gs-by { margin: 2px 0; color: #d9bd92; font-size: 14px; text-align: center; }
    #gn-bye { position: fixed; z-index: 61; top: 64px; left: 0; right: 0; display: grid; justify-items: center; gap: 8px; padding: 0 16px; pointer-events: none; } #gn-bye p { display: flex; align-items: center; gap: 10px; max-width: 100%; margin: 0; padding: 7px 18px 7px 8px; border-radius: 26px; background: #2a1409; border: 2px solid #ffc53d; color: #fff3dc; font: 600 16px/1.25 'Outfit', system-ui, sans-serif; text-shadow: none; box-shadow: 0 6px 18px rgba(0, 0, 0, 0.6); animation: gn-bye 5s ease-out both; } #gn-bye .gn-av { flex: none; width: 36px; height: 36px; }
    @keyframes gn-bye { 0% { transform: translateY(-20px); opacity: 0; } 6%, 92% { transform: none; opacity: 1; } 100% { opacity: 0; } }
    #gn-say .gs-ln { display: flex; align-items: flex-end; gap: 7px; margin: 0; max-width: 100%; } #gn-say .gs-ln.gs-mine { flex-direction: row-reverse; }
    #gn-say .gs-bb { min-width: 0; max-width: 82%; overflow-wrap: anywhere; background: linear-gradient(#fff8e6, #f2dfb6); color: #3a2110; border-radius: 14px 14px 14px 4px; padding: 6px 12px; } #gn-say .gs-mine .gs-bb { background: linear-gradient(#ffe48c, #f5b52d); border-radius: 14px 14px 4px 14px; }
    #gn-say .gs-bb i { display: block; font: 700 12px/1.3 'Outfit', system-ui, sans-serif; color: #8a5a1c; }
    #gn-say form { display: flex; flex-direction: row; gap: 8px; margin: 0; padding: 0; background: none; border: 0; box-shadow: none; }
    #gn-say.gs-typing { margin-bottom: 55vh !important; }
    #gn-say input { flex: 1; min-width: 0; width: auto; height: 48px; margin: 0; padding: 0 14px; border-radius: 13px; border: 2px solid #b98f55; background: #fdf3dc; color: #3a2110; font: 500 17px/1 'Outfit', system-ui, sans-serif; text-align: left; box-shadow: none; text-shadow: none; } #gn-say input::placeholder { color: #9a7a50; opacity: 1; font-weight: 500; }
    #gn-say form button { flex: none; width: auto; text-shadow: none; text-transform: none; letter-spacing: 0; box-shadow: none; height: 48px; padding: 0 17px; border-radius: 13px; border: 2px solid #8a4e0a; background: linear-gradient(#ffe48c, #eba020); color: #3a1804; font: 400 19px/1 'Bree Serif', 'Outfit', serif; cursor: pointer; }
    #gn-ready { box-sizing: border-box; width: calc(100% - 32px); max-width: 488px; margin: 6px auto 0; padding: 11px 12px 12px; border-radius: 18px; border: 2px solid #58b858; background: rgba(24, 10, 3, 0.78); color: #fff3dc; font: 600 16px/1.3 'Outfit', system-ui, sans-serif; text-align: center; text-shadow: none; } #gn-ready[hidden] { display: none; } #gn-ready * { box-sizing: border-box; }
    #gn-ready .gr-p { display: flex; flex-wrap: wrap; gap: 6px; justify-content: center; margin: 0 0 10px; } #gn-ready .gr-p span.gr { display: flex; align-items: center; gap: 6px; padding: 3px 10px 3px 3px; border-radius: 18px; background: rgba(255, 255, 255, 0.09); border: 1.5px solid transparent; opacity: 0.6; font-size: 14px; } #gn-ready .gr-p span.gr.on { opacity: 1; border-color: #58b858; background: rgba(88, 184, 88, 0.26); }
    #gn-ready button { width: 100%; min-height: 50px; margin: 0; padding: 11px; border-radius: 14px; border: 2px solid #14542a; background: linear-gradient(#58b858, #23783a); color: #fff; font: 400 20px/1.2 'Bree Serif', 'Outfit', serif; text-shadow: none; text-transform: none; letter-spacing: 0; box-shadow: 0 4px 0 #14542a; cursor: pointer; touch-action: manipulation; } #gn-ready button.on { background: rgba(24, 10, 3, 0.7); border-color: #58b858; color: #a6e58e; box-shadow: none; } #gn-ready p { margin: 0 0 9px; }
    #gn-move { box-sizing: border-box; width: calc(100% - 32px); max-width: 488px; margin: 10px auto 0; color: #fff3dc; font: 600 16px/1.3 'Outfit', system-ui, sans-serif; text-align: center; text-shadow: none; } #gn-move[hidden] { display: none; } #gn-move p { margin: 0; padding: 14px; border-radius: 18px; border: 2px solid #ffc53d; background: rgba(24, 10, 3, 0.85); }
    #gn-move button, #gn-follow button { box-sizing: border-box; width: 100%; min-height: 50px; margin: 0; padding: 11px; border-radius: 14px; border: 2px solid #ffc53d; background: rgba(24, 10, 3, 0.78); color: #ffc53d; font: 400 19px/1.2 'Bree Serif', 'Outfit', serif; text-shadow: none; text-transform: none; letter-spacing: 0; box-shadow: none; cursor: pointer; touch-action: manipulation; }
    #gn-move p + button { margin-top: 8px; } #gn-move button.main, #gn-follow button.main { border-color: #8a4e0a; background: linear-gradient(#ffe48c, #eba020); color: #3a1804; }
    #gn-follow { position: fixed; inset: 0; z-index: 90; display: grid; place-items: center; padding: 20px; background: rgba(10, 4, 0, 0.82); } #gn-follow > div { box-sizing: border-box; width: 100%; max-width: 340px; display: grid; justify-items: center; gap: 12px; padding: 24px 18px 18px; border-radius: 24px; border: 3px solid #ffc53d; background: #2a1409; color: #fff3dc; font: 600 17px/1.35 'Outfit', system-ui, sans-serif; text-align: center; text-shadow: none; }
    #gn-follow .gn-av { width: 84px; height: 84px; border: 3px solid #ffc53d; font-size: 36px; } #gn-follow h2 { margin: 0; color: #fff3dc; font: 400 28px/1.15 'Bree Serif', 'Outfit', serif; text-shadow: none; text-transform: none; letter-spacing: 0; } #gn-follow b { font-size: 60px; line-height: 1; color: #ffc53d; } #gn-follow p { margin: 0; }
    #gn-say .gs-er { margin: 6px 0 0; color: #ffb3a6; font-size: 14px; } #gn-say .gs-er:empty { display: none; }
    @media (prefers-reduced-motion: reduce) { .gn-pop { animation-name: gn-still !important; animation-duration: 3.2s !important; } @keyframes gn-still { 0%, 90% { opacity: 1; } 100% { opacity: 0; } } }`;
  document.head.appendChild(css);

  const faceRow = (only) => Object.entries(FACES).filter(([k]) => !only || !['yawn', 'sick'].includes(k)).map(([k, f]) => `<button type="button" data-e="${k}" aria-label="${k}">${f}</button>`).join('');
  const make = (tag, id, html) => { const el = document.createElement(tag); el.id = id; el.innerHTML = html; return el; };
  const tray = make('div', 'gn-tray', faceRow()); tray.hidden = true;
  const box = make('section', 'gn-say', `<div class="gs-hd"><h4>Chat</h4><div class="gs-em">${faceRow(true)}</div></div><div class="gs-ls" aria-live="polite"></div>
    <form autocomplete="off"><input maxlength="160" placeholder="Say something…" aria-label="Chat message" enterkeyhint="send" autocomplete="off"><button type="submit">Send</button></form><p class="gs-er"></p>`);
  box.hidden = true;
  (document.querySelector('#app') || document.body.lastElementChild).after(box); document.body.append(tray);
  const $ = (s) => box.querySelector(s);
  const strip = make('section', 'gn-ready', ''); strip.hidden = true; strip.setAttribute('aria-live', 'polite'); box.before(strip);
  const mv = make('section', 'gn-move', ''); mv.hidden = true; mv.setAttribute('aria-live', 'polite'); box.before(mv);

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
      if (l.kind === 'x') { lines.push(l); chat = true; if (!first && l.who !== G.me && between()) farewell(l.name); }
      else if (l.kind === 'c') { lines.push(l); chat = true; if (!first && l.who !== G.me) unread++; }
      else if (!first && l.who !== G.me) show(l.name, l.body);
    }
    if (r.left) left = r.left; if ('move' in r) { move = r.move; mv.dataset.ok = '1'; }
    if (r.ready) { ready = r.ready; strip.dataset.ok = '1'; }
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

  // Word Link's co-op ends on its result screen, which in its other modes is only the end of a round.
  const phaseOf = (game, r) => (game === 'link' && r.mode === 'coop' && r.phase === 'result' ? 'over' : r.phase);
  const checkSoon = () => setTimeout(check, 300);
  window.GNSay = (game, state, token) => {
    const r = state.room; const fresh = !G || G.room !== r.id;
    if (fresh) { last = -1; lines = []; unread = 0; ready = []; left = []; move = null; unfollow(); draw(); } else if (G.phase !== phaseOf(game, r)) { ready = []; checkSoon(); }
    G = { game, room: r.id, code: r.code, token, me: state.me, phase: phaseOf(game, r), host: r.host_id, people: (state.players || []).filter((p) => !p.gone && !p.has_left && !p.is_bot && !p.left && p.connected !== false), names: Object.fromEntries((state.players || []).map((p) => [p.id, p.nickname])) };
    if (fresh) { listen(); check(); }
    arrived(); paint();
    if (window.GNSeat) window.GNSeat.seen({ game, code: G.code, token, lobby: G.phase === 'lobby', over: G.phase !== 'lobby' && (BETWEEN.includes(G.phase) || inPhase(ALSO)), others: (state.players || []).filter((p) => p.id !== G.me && !p.gone && !p.has_left && !p.left && !p.is_bot && !p.bot).length });
  };

  // ------------------------------------------------------------------ what shows
  const inPhase = (map) => !!G && (map[G.game] || []).includes(G.phase);
  const between = () => !!G && !off && document.body.dataset.phase !== 'menu' && (BETWEEN.includes(G.phase) || inPhase(ALSO));
  // ------------------------------------------------------------------ ready for another?
  let ready = []; let left = []; let goAt = 0; let goUntil = 0; let mine = null;
  const here = () => G.people.filter((p) => !left.includes(p.id));
  const ended = () => between() && G.phase !== 'lobby' && !!strip.dataset.ok && here().length > 1;
  const isReady = (id) => (id === G.me && mine !== null ? mine : ready.includes(id));
  function paintReady() {
    const on = ended() && !move; if (!on) { if (!strip.hidden) { strip.hidden = true; mine = null; } return; }
    const list = here(); const n = list.filter((p) => isReady(p.id)).length; const all = n === list.length; const me = isReady(G.me); const host = G.names[G.host];
    const html = `<p>${all ? 'Everybody’s ready. Here we go!' : n ? `<b>${n} of ${list.length}</b> ready for another` : 'Up for another one?'}</p><div class="gr-p">${list.map((p) => `<span class="gr ${isReady(p.id) ? 'on' : ''}">${photo(p.nickname)}${esc(p.id === G.me ? 'You' : p.nickname)}${isReady(p.id) ? ' ✓' : ''}</span>`).join('')}</div>${all ? '' : `<button type="button" class="${me ? 'on' : ''}">${me ? '✓ You’re ready (tap to undo)' : 'I’m ready!'}</button>`}`;
    if (strip.dataset.h !== html) { strip.dataset.h = html; strip.innerHTML = html; } strip.hidden = false;
    if (all && G.me === G.host && !goAt) { goAt = Date.now() + 1500; goUntil = goAt + 14000; } else if (!all) goAt = 0;
  }
  strip.addEventListener('click', async (ev) => {
    ev.stopPropagation(); if (!ev.target.closest('button') || !G) return; const want = !isReady(G.me); mine = want; paintReady();
    try { const { p_after, ...who } = base(); const r = await rpc('gnsay_ready', { ...who, p_on: want }); ready = r.ready; if (r.left) left = r.left; } catch { /* the next check puts it right */ } mine = null; paintReady();
  });
  // Everyone's in: the host's phone taps its own Play again, and then Start.
  setInterval(() => {
    if (!goAt || Date.now() < goAt || !G) return; const lobby = G.phase === 'lobby';
    if (Date.now() > goUntil || G.me !== G.host || (!lobby && !ended())) { goAt = 0; return; }
    const b = (lobby ? ['start'] : ['again', 'start', 'lobby']).map((a) => document.querySelector(`#app [data-act="${a}"]`)).find(Boolean); if (!b || b.disabled) return;
    if (lobby || b.dataset.act === 'start') goAt = 0; else goAt = Date.now() + 1200; b.click();
  }, 300);

  // ------------------------------------------------------------------ the host brings everybody to the next game
  // gn_party on the host's phone remembers which lobby he's bringing people from.
  const P = { get() { try { return JSON.parse(localStorage.getItem('gn_party')); } catch { return null; } }, set(v) { try { v ? localStorage.setItem('gn_party', JSON.stringify(v)) : localStorage.removeItem('gn_party'); } catch { /* private mode */ } } };
  const slug = (location.pathname.match(/games\/([^/]+)/) || [])[1]; const dev = LOCAL ? '?dev' : '';
  const dropCode = (game) => { try { localStorage.removeItem(game + '_code'); } catch { /* private mode */ } };
  let move = null; let stay = null; let following = null; let telling = false; let retryAt = 0;
  // The host just got into a lobby in another game: tell the old one. Back in the old lobby: call it off.
  async function arrived() {
    const p = P.get(); if (!p || !p.code || telling || Date.now() < retryAt || !G) return;
    if (p.game === G.game && p.code === G.code) { if (!p.leaveAt) rpc('gnsay_move', { p_game: p.game, p_code: p.code, p_token: p.token, p_step: 'stay' }).then(check).catch(() => {}); P.set(null); return; }
    if (p.leaveAt || G.phase !== 'lobby') return; if (Date.now() - p.at > 300000) { P.set(null); return; }
    telling = true; const to = { p_to: G.game, p_to_code: G.code, p_to_token: G.token, p_slug: slug, p_name: p.picked === G.game && p.name ? p.name : document.title.split(' · ')[0] };
    try { await rpc('gnsay_move', { p_game: p.game, p_code: p.code, p_token: p.token, p_step: 'go', ...to }); dropCode(p.game); P.set({ ...p, leaveAt: Date.now() + (['auc', 'fb'].includes(p.game) ? 90000 : 25000) }); }      // he stays on the old list a moment: some games close when the host goes
    catch (e) { if (e.code || LOCAL) P.set(null); else retryAt = Date.now() + 3000; } finally { telling = false; }
  }
  const leaveOld = (p) => rpc(p.game + '_leave_room', { p_code: p.code, p_token: p.token }).catch(() => {});
  setInterval(() => { const p = P.get(); if (p && p.leaveAt && Date.now() > p.leaveAt) { P.set(null); leaveOld(p); } else if (p && !p.leaveAt) arrived(); }, 1000);

  function paintMove() {
    const host = G && G.me === G.host; const on = !!mv.dataset.ok && between(); let html = '';
    if (on && move && move.who !== G.me) html = !move.slug ? `<p>${esc(move.name)} is picking the next game…</p>` : `<p>${esc(move.name)} is in ${esc(move.game)}.</p><button type="button" class="main" data-m="go">Join them</button>`;
    else if (on && host && here().length > 1) html = '<button type="button" data-m="pick">Pick a new game for everyone</button>';
    if (mv.dataset.h !== html) { mv.dataset.h = html; mv.innerHTML = html; } mv.hidden = !html;
    if (on && move && move.slug && move.who !== G.me && stay !== move.id && !following) follow(); else if (following && (!on || !move || !move.slug)) unfollow();
  }
  mv.addEventListener('click', async (ev) => {
    ev.stopPropagation(); const b = ev.target.closest('button'); if (!b || !G) return; if (b.dataset.m === 'go') { jump(); return; }
    b.disabled = true; const old = P.get(); if (old && old.leaveAt) leaveOld(old);
    try { await rpc('gnsay_move', { p_game: G.game, p_code: G.code, p_token: G.token, p_step: 'pick' }); P.set({ game: G.game, code: G.code, token: G.token, slug, n: here().length, at: Date.now() }); telling = true; if (window.GNBack) window.GNBack.home(); else location.href = '../../' + dev; }
    catch (e) { b.disabled = false; $('.gs-er').textContent = e.message; }
  });
  function unfollow() { if (following) { clearInterval(following.t); following.el.remove(); following = null; } }
  function follow() {
    let n = 3; const el = make('div', 'gn-follow', `<div role="alertdialog" aria-label="Next game">${photo(move.name)}<h2>${esc(move.name)} is taking everyone to ${esc(move.game)}</h2><b>3</b><button type="button" class="main">Go now</button><button type="button">Stay here</button></div>`);
    const id = move.id; const [go, no] = el.querySelectorAll('button'); go.onclick = jump; no.onclick = () => { stay = id; unfollow(); };
    for (const t of ['pointerdown', 'pointerup', 'click', 'touchstart', 'touchend', 'touchmove', 'keydown']) el.addEventListener(t, (ev) => ev.stopPropagation());
    document.body.append(el); following = { el, t: setInterval(() => { if (document.hidden) return; n -= 1; if (n <= 0) jump(); else el.querySelector('b').textContent = n; }, 1000) };
  }
  let jumping = false; addEventListener('pageshow', (ev) => { if (ev.persisted) { telling = false; jumping = false; unfollow(); check(); } });      // came back with the back button
  async function jump() {
    if (jumping || !move || !move.slug) return; jumping = true; const to = move.slug; if (following) clearInterval(following.t);
    const old = { game: G.game, code: G.code, token: G.token }; await Promise.race([leaveOld(old), new Promise((ok) => setTimeout(ok, 1500))]); dropCode(old.game); const on = `../${to}/${dev}#follow`; if (window.GNBack) window.GNBack.swap(on); else location.replace(on);
  }

  const playing = () => !!G && !off && document.body.dataset.phase !== 'menu' && !between() && !inPhase(SILENT) && G.phase !== 'closed';
  const seen = () => { if (box.hidden) return false; const b = $('form').getBoundingClientRect(); return b.top < innerHeight - 20 && b.bottom > 0; };
  function paint() {
    paintReady(); paintMove(); const chat = between(); const play = playing();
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
    ls.innerHTML = lines.length ? lines.map((l) => { if (l.kind === 'x') return `<p class="gs-by">${esc(l.name)} has left the table</p>`; const mine = G && l.who === G.me; return `<p class="gs-ln ${mine ? 'gs-mine' : ''}">${photo(l.name)}<span class="gs-bb">${mine ? '' : `<i>${esc(l.name)}</i>`}${esc(l.body)}</span></p>`; }).join('') : '<p class="gs-no">Nobody has said anything yet.</p>';
    if (low) ls.scrollTop = ls.scrollHeight;
  }

  // An emote floats up with that person's picture. It goes where it covers the least: never on another emote, and off the buttons if it can.
  const W = 116; const H = 104;
  function place() {
    const v = window.visualViewport; const wide = Math.min(innerWidth, 620); const x0 = (innerWidth - wide) / 2 + 6; const y0 = 62; const xs = wide - W - 12; const ys = Math.max(0, (v ? v.height : innerHeight) - H - 14 - y0);
    const up = [...document.querySelectorAll('.gn-pop')].map((el) => [parseFloat(el.style.left), parseFloat(el.style.top)]); let best = null; let least = Infinity;
    for (let i = 0; i < 60; i++) {
      const x = x0 + Math.random() * xs; const y = y0 + Math.random() * ys; let cost = Math.random();
      for (const [a, b] of up) if (Math.abs(a - x) < W && Math.abs(b - y) < H) cost += 100;
      for (const dx of [10, 42, 76, 106]) for (const dy of [10, 38, 66, 94]) {
        const at = document.elementFromPoint(x + dx, y + dy); if (!at) continue;
        if (at.closest('button, input, textarea, a, [role="button"], [data-act], canvas')) cost += 4;
        else if ([...at.childNodes].some((n) => n.nodeType === 3 && n.nodeValue.trim())) cost += 6;      // words someone may be reading
        else if (at.offsetHeight < innerHeight * 0.6) cost += 1;                                        // a card or a board: empty table is better
      }
      if (cost < least) { least = cost; best = [x, y]; }
    }
    return best;
  }
  function farewell(name) {
    let o = document.getElementById('gn-bye'); if (!o) { o = document.createElement('div'); o.id = 'gn-bye'; o.setAttribute('role', 'status'); document.body.append(o); }
    const p = document.createElement('p'); p.innerHTML = `${photo(name)}<span>${esc(name)} has left the table</span>`; o.append(p); setTimeout(() => p.remove(), 5000);
  }
  function show(name, key) {
    const face = FACES[key]; if (!face || !G || inPhase(SILENT)) return;
    const [x, y] = place(); const el = document.createElement('div'); el.className = 'gn-pop'; el.style.left = x + 'px'; el.style.top = y + 'px';
    el.innerHTML = `${photo(name)}<em>${face}</em><b>${esc(name)}</b>`; document.body.append(el); setTimeout(() => el.remove(), 3200);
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
  for (const el of [box, tray, strip, mv]) for (const t of ['pointerdown', 'pointerup', 'keydown', 'keyup', 'keypress', 'input', 'touchstart']) el.addEventListener(t, (ev) => ev.stopPropagation(), { passive: true });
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
