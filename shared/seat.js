/* Game Night: YOUR SEAT.
   - Back out of a game (✕ or the phone's Back) and it asks: save my seat, leave the game, or keep playing. By yourself in a
     lobby, or on the last screen by yourself, there's nothing to save, so it just leaves.
   - A saved seat puts a "Get back in" bar on the menu. It's good for 12 hours. A game you just closed is good for 2.
   - Starting or joining another game gives up the old seat, and so does running out of time, so old lobbies don't come back.
   The host moving everybody to a new game (gn_party, shared/say.js) keeps its own old lobby and isn't touched here.
   Every game tells us where it stands through GNSay in shared/say.js. */
(() => {
  'use strict';
  const LOCAL = ['localhost', '127.0.0.1'].includes(location.hostname); const cfg = window.GAME_HUB || {}; const P = LOCAL ? new URLSearchParams(location.search).get('p') || '' : '';
  const KEY = 'gn_seat' + P; const HOUR = 3600000; const slug = (location.pathname.match(/games\/([^/]+)/) || [])[1] || ''; const GAMES = ['ou', 'insync', 'walls', 'wolf', 'fakeit', 'bomb', 'wrongq', 'dpath', 'inkc', 'szero', 'auc', 'fb', 'crew', 'link', 'snap', 'dial', 'said', 'tale', 'draw', 'race', 'screw', 'scram', 'ball', 'stick', 'fill', 'skey', 'dead', 'euch', 'cube'];
  const get = (k) => { try { return localStorage.getItem(k); } catch { return null; } }; const put = (k, v) => { try { v === null ? localStorage.removeItem(k) : localStorage.setItem(k, v); } catch { /* private mode */ } };
  const read = (k) => { try { return JSON.parse(get(k)); } catch { return null; } }; const seat = () => { const s = read(KEY); return s && s.game && s.code ? s : null; }; const save = (s) => put(KEY, s && JSON.stringify(s));
  const fresh = (s) => Date.now() - s.at < (s.saved ? 12 : 2) * HOUR; const moving = (game, code) => { const p = read('gn_party'); return !!p && p.game === game && p.code === code; };
  const bye = (game, code, token) => fetch((LOCAL ? '/rpc/' : cfg.supabaseUrl + '/rest/v1/rpc/') + game + '_leave_room', { method: 'POST', body: JSON.stringify({ p_code: code, p_token: token }), keepalive: true, headers: { 'content-type': 'application/json', ...(LOCAL ? {} : { apikey: cfg.supabaseKey, authorization: 'Bearer ' + cfg.supabaseKey }) } }).catch(() => {});
  const codeKey = (game) => game + P + '_code';
  function giveUp(s) { bye(s.game, s.code, s.token); if (get(codeKey(s.game)) === s.code) put(codeKey(s.game), null); const now = seat(); if (now && now.game === s.game && now.code === s.code) save(null); }

  // Old seats go before the game gets a chance to put you back in one.
  function sweep() {
    const s = seat(); if (s && !fresh(s) && !moving(s.game, s.code)) giveUp(s); const mine = seat();
    if (slug && !get('gn_seats')) return;                       // the first time with this version, somebody may be in the middle of a game
    for (const g of GAMES) { const c = get(codeKey(g)); if (!c || (mine && mine.game === g && mine.code === c) || moving(g, c)) continue; const t = get(g + P + '_token'); put(codeKey(g), null); if (t) bye(g, c, t); }
    put('gn_seats', '1');
  }
  sweep();

  const css = document.createElement('style');
  css.textContent = `
    #gn-ask { position: fixed; inset: 0; z-index: 90; display: grid; place-items: center; padding: 20px; background: rgba(8, 3, 1, 0.82); } #gn-ask > div { box-sizing: border-box; width: 100%; max-width: 370px; display: grid; gap: 12px; padding: 22px 18px 18px; border-radius: 22px; border: 2.5px solid #ffc53d; background: linear-gradient(#4a2712, #240f05); box-shadow: 0 12px 36px #000; text-align: center; color: #fff3dc; }
    #gn-ask h2 { margin: 0 0 4px; font: 400 28px/1.15 'Bree Serif', Georgia, serif; color: #ffd76a; text-shadow: none; } #gn-ask button { width: 100%; min-height: 58px; margin: 0; padding: 9px 14px; border-radius: 15px; border: 2px solid #d99a3f; background: rgba(24, 10, 3, 0.7); color: #fff3dc; font: 400 21px/1.15 'Bree Serif', Georgia, serif; box-shadow: none; text-shadow: none; cursor: pointer; touch-action: manipulation; } #gn-ask button.main { border-color: #8a4e0a; background: linear-gradient(#ffe27a, #f7b52a 55%, #d98b12); color: #3a1804; } #gn-ask button.go { border-color: #e06a55; color: #ffb4a6; } #gn-ask small { display: block; margin-top: 3px; font: 600 14px/1.25 'Outfit', system-ui, sans-serif; opacity: 0.85; }
    #gn-seat { position: fixed; z-index: 39; left: 12px; right: 12px; bottom: calc(12px + env(safe-area-inset-bottom)); max-width: 460px; margin: 0 auto; display: flex; align-items: center; gap: 9px; box-sizing: border-box; padding: 9px 9px 9px 16px; border-radius: 20px; border: 2px solid #ffc53d; background: #2a1409; color: #fff3dc; font: 600 16px/1.25 'Outfit', system-ui, sans-serif; box-shadow: 0 8px 26px rgba(0, 0, 0, 0.75); } #gn-seat[hidden] { display: none; } #gn-seat span { flex: 1; min-width: 0; } #gn-seat b { display: block; font: 400 19px/1.15 'Bree Serif', Georgia, serif; color: #ffd76a; } #gn-seat button { flex: none; min-height: 46px; padding: 0 13px; border-radius: 13px; border: 2px solid rgba(255, 197, 61, 0.55); background: none; color: #ecd3ab; font: inherit; cursor: pointer; } #gn-seat .main { border-color: #8a4e0a; background: linear-gradient(#ffe27a, #f7b52a 55%, #d98b12); color: #3a1804; font-weight: 700; }`;
  document.head.append(css);

  if (!slug) {                                                  // the menu: a way back to your seat
    const bar = document.createElement('div'); bar.id = 'gn-seat'; bar.hidden = true; bar.setAttribute('role', 'status'); bar.innerHTML = '<span>Your seat is saved in<b></b></span><button type="button" class="out">Leave</button><button type="button" class="main">Get back in</button>';
    const paint = () => { const s = seat(); if (s && !fresh(s) && !moving(s.game, s.code)) { giveUp(s); bar.hidden = true; return; } const on = !!s && !read('gn_party'); if (on) bar.querySelector('b').textContent = s.name; bar.hidden = !on; };
    bar.querySelector('.main').addEventListener('click', () => { const s = seat(); if (s) location.href = `games/${s.slug}/${LOCAL ? '?dev' + (P ? '&p=' + P : '') : ''}`; }); bar.querySelector('.out').addEventListener('click', () => { const s = seat(); if (s) giveUp(s); paint(); });
    document.addEventListener('DOMContentLoaded', () => { document.body.append(bar); paint(); setInterval(paint, 1000); }); addEventListener('pageshow', paint); return;
  }

  // ---- in a game
  let now = null; let gone = false; let ask = null; let sure = false; let lastPut = 0;
  const inRoom = () => !!now && !gone && document.body.dataset.phase !== 'menu' && !!get(codeKey(now.game));
  const closeAsk = () => { if (ask) { ask.remove(); ask = null; } };
  const back = () => { gone = true; closeAsk(); if (window.GNBack) window.GNBack.home(); else location.href = '../../'; };
  function leave(by) {                                          // ✕ lands on this game's first screen, Back lands on the menu
    closeAsk(); const s = now; if (!s) { back(); return; }
    if (by === 'x') { const b = document.querySelector('#app [data-act="leave"]'); if (b) { sure = true; b.dataset.sure = '1'; b.click(); sure = false; if (seat() && seat().game === s.game) save(null); now = null; return; } }
    gone = true; giveUp(s); back();
  }
  function open(by) {
    if (!inRoom()) { back(); return; } if (now.quiet) { leave(by); return; } if (ask) return;
    ask = document.createElement('div'); ask.id = 'gn-ask'; ask.innerHTML = `<div role="alertdialog" aria-label="Leaving ${now.name}"><h2>Leaving ${now.name}?</h2><button type="button" class="main" data-k="save">Save my seat<small>Get back in from the main menu</small></button><button type="button" class="go" data-k="go">Leave the game<small>${now.others ? 'They play on without you' : 'Ends this game'}</small></button><button type="button" data-k="no">Keep playing</button></div>`;
    for (const t of ['pointerdown', 'pointerup', 'touchstart', 'touchmove', 'touchend', 'keydown', 'keyup', 'click']) ask.addEventListener(t, (ev) => ev.stopPropagation());
    ask.addEventListener('click', (ev) => { const b = ev.target.closest('button'); const k = b ? b.dataset.k : ev.target === ask ? 'no' : ''; if (k === 'no') { closeAsk(); arm(); } else if (k === 'go') leave(by); else if (k === 'save') { save({ ...seat(), ...now, at: Date.now(), saved: true }); back(); } });
    document.body.append(ask);
  }
  // Back only comes to us if there's a step to take back, so put one down with the first tap in a room.
  const st = () => history.state || {}; function arm() { if (inRoom() && !st().gnSeat) history.pushState({ ...st(), gnSeat: 1 }, ''); }
  addEventListener('click', (ev) => {
    const b = ev.target.closest && ev.target.closest('#app [data-act="leave"]'); if (b && !sure && inRoom()) { ev.preventDefault(); ev.stopImmediatePropagation(); if (now.quiet) leave('x'); else { arm(); open('x'); } return; }
    if (!ask) arm();
  }, true);
  addEventListener('popstate', () => { if (gone || st().gnSeat || st().gnUnder || (window.GNBack && window.GNBack.busy())) return; if (ask) { save({ ...seat(), ...now, at: Date.now(), saved: true }); back(); } else open('back'); });
  addEventListener('pageshow', (ev) => { if (ev.persisted) { gone = false; closeAsk(); } });
  // Left open overnight: the page wakes up right where it was, so check the clock before anything else.
  document.addEventListener('visibilitychange', () => { if (document.hidden) return; const s = seat(); if (s && now && s.game === now.game && !fresh(s) && !moving(s.game, s.code)) { gone = true; giveUp(s); location.reload(); } });

  window.GNSeat = { seen(g) {                                  // { game, code, token, over, lobby, others }
    if (gone || !get(codeKey(g.game))) return; const old = seat(); if (old && (old.game !== g.game || old.code !== g.code) && !moving(old.game, old.code)) giveUp(old);
    const first = !now || now.code !== g.code; now = { game: g.game, code: g.code, token: g.token, slug, name: document.title.split(' · ')[0], others: g.others, quiet: !g.others && (g.lobby || g.over) };
    if (!first && (document.hidden || Date.now() - lastPut < 5000)) return; lastPut = Date.now(); save({ game: g.game, code: g.code, token: g.token, slug, name: now.name, at: Date.now(), saved: false }); if (first) setTimeout(arm, 400);
  } };
  new MutationObserver(() => { if (now && !gone && document.body.dataset.phase === 'menu') { const s = seat(); if (s && s.game === now.game && s.code === now.code) save(null); now = null; closeAsk(); } }).observe(document.body || document.documentElement, { attributes: true, attributeFilter: ['data-phase'] });
})();
