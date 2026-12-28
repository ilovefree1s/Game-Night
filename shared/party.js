/* Game Night: PICKING THE NEXT GAME FOR EVERYONE (the home page half; the rest is in shared/say.js).
   The host tapped "Pick a new game for everyone" in a lobby and landed here. A bar says who's waiting, his spot in the old
   lobby is kept warm, and whichever game he opens a lobby in is where everybody goes. */
(() => {
  'use strict';
  const KEY = 'gn_party'; const cfg = window.GAME_HUB || {}; const LOCAL = ['localhost', '127.0.0.1'].includes(location.hostname);
  const get = () => { try { const p = JSON.parse(localStorage.getItem(KEY)); return p && p.code ? p : null; } catch { return null; } };
  const set = (v) => { try { v ? localStorage.setItem(KEY, JSON.stringify(v)) : localStorage.removeItem(KEY); } catch { /* private mode */ } };
  const rpc = (fn, args) => fetch((LOCAL ? '/rpc/' : cfg.supabaseUrl + '/rest/v1/rpc/') + fn, { method: 'POST', body: JSON.stringify(args), keepalive: true, headers: { 'content-type': 'application/json', ...(LOCAL ? {} : { apikey: cfg.supabaseKey, authorization: 'Bearer ' + cfg.supabaseKey }) } }).catch(() => {});
  const css = document.createElement('style');
  css.textContent = `#party-bar { position: fixed; z-index: 40; left: 12px; right: 12px; bottom: calc(12px + env(safe-area-inset-bottom)); max-width: 460px; margin: 0 auto; display: flex; align-items: center; gap: 12px; box-sizing: border-box; padding: 11px 12px 11px 18px; border-radius: 20px; border: 2px solid #ffc53d; background: #2a1409; color: #fff3dc; font: 600 16px/1.3 'Outfit', system-ui, sans-serif; box-shadow: 0 8px 26px rgba(0, 0, 0, 0.75); }
    #party-bar[hidden] { display: none; } #party-bar span { flex: 1; } #party-bar button { flex: none; min-height: 44px; padding: 0 16px; border-radius: 13px; border: 2px solid #ffc53d; background: none; color: #ffc53d; font: inherit; cursor: pointer; }`;
  document.head.append(css);
  const bar = document.createElement('div'); bar.id = 'party-bar'; bar.hidden = true; bar.setAttribute('role', 'status'); bar.innerHTML = '<span></span><button type="button">Go back</button>'; document.body.append(bar);
  const say = (t) => { bar.firstChild.textContent = t; }; let warned = '';
  const usual = (p) => say(`Pick a game and open a lobby. ${p.n - 1} other${p.n === 2 ? '' : 's'} will come with you.`);
  let beat = 0;
  function tick() {
    const p = get(); const on = !!p && !p.leaveAt && Date.now() - p.at < 300000;
    if (p && p.leaveAt && Date.now() > p.leaveAt) { set(null); rpc(p.game + '_leave_room', { p_code: p.code, p_token: p.token }); }
    if (on && bar.hidden) { warned = ''; usual(p); } bar.hidden = !on;
    if (on && !document.hidden && beat++ % 6 === 0) rpc(p.game + '_get_state', { p_code: p.code, p_token: p.token });      // still the host over there
  }
  bar.lastChild.addEventListener('click', () => { const p = get(); if (p) location.href = `games/${p.slug}/${LOCAL ? '?dev' : ''}`; });      // being back there calls it off
  addEventListener('click', (ev) => {
    const a = ev.target.closest && ev.target.closest('a[data-db]'); const p = get(); if (!a || !p || p.leaveAt || bar.hidden || ev.defaultPrevented) return;
    if (p.n > +a.dataset.max && warned !== a.dataset.db) { ev.preventDefault(); warned = a.dataset.db; say(`${a.dataset.game} only fits ${a.dataset.max}, and there are ${p.n} of you. Tap it again to pick it anyway.`); return; }
    set({ ...p, at: Date.now(), picked: a.dataset.db, name: a.dataset.game });
    if (a.dataset.db !== p.game) try { localStorage.removeItem(a.dataset.db + '_code'); } catch { /* private mode */ }      // start clean, not back in some old lobby
  });
  setInterval(tick, 1000); tick(); addEventListener('pageshow', tick);
})();
