/* Game Night: profile pictures.
   You pick your picture in Settings on the home screen. Picking one also sets your name, and every game
   shows the picture next to that name, on everyone's phone.

   The family below is built in (photos in shared/faces/). Anyone else can add themselves from the picker:
   those are kept in the database (supabase/faces/install.sql) so every phone sees them. A family picture can
   be swapped for a new photo (kept in the database too), and the admin phone can take any profile down. */
(() => {
  'use strict';
  const base = (document.currentScript && document.currentScript.src || '').replace(/faces\.js.*$/, '');
  const PEOPLE = [
    { name: 'Justin', file: 'justin.jpg' },
    { name: 'Craig', file: 'craig.jpg' },
    { name: 'Brad', file: 'brad.jpg' },
    { name: 'Jeff', file: 'jeff.jpg' },
    { name: 'Ally', file: 'ally.jpg' },
    { name: 'Derek', file: 'derek.jpg' },
    { name: 'Monica', file: 'monica.jpg' },
    { name: 'Sandy', file: 'sandy.jpg' },
    { name: 'Kevin', file: 'kevin.jpg' },
    { name: 'Tracy', file: 'tracy.jpg' },
    { name: 'Som', file: 'som.jpg' },
    { name: 'Bun', file: 'bun.jpg' },
    { name: 'Chelsea', file: 'chelsea.jpg' },
    { name: 'Richard', file: 'richard.jpg' },
  ];
  const builtIn = PEOPLE.map((p) => ({ name: p.name, src: p.file ? base + 'faces/' + p.file : '', builtIn: true }));
  let list = builtIn.slice();
  let hiddenNames = [];
  let byName = {};
  const index = () => { byName = {}; for (const p of list) byName[p.name.toLowerCase()] = p; };
  index();
  const find = (name) => byName[String(name || '').replace(/^🤖\s*/, '').replace(/\s*\(you\)\s*$/i, '').trim().toLowerCase()] || null;

  // ---- faces people added themselves: kept in the database so every phone sees them
  const cfg = window.GAME_HUB || {};
  const LOCAL = ['localhost', '127.0.0.1'].includes(location.hostname);
  let token = '';
  try {
    token = localStorage.getItem('gn_face_token') || '';
    if (!token) {
      token = crypto.randomUUID ? crypto.randomUUID()
        : '10000000-1000-4000-8000-100000000000'.replace(/[018]/g, (c) => (c ^ (crypto.getRandomValues(new Uint8Array(1))[0] & (15 >> (c / 4)))).toString(16));
      localStorage.setItem('gn_face_token', token);
    }
  } catch { /* private mode: can look, can't add */ }
  async function call(fn, args, last) {          // last: the page is going away, so let it finish on its own
    if (LOCAL) {
      const res = await fetch('/rpc/' + fn, { method: 'POST', keepalive: !!last, headers: { 'content-type': 'application/json' }, body: JSON.stringify(args) });
      const body = await res.json(); if (body.error) throw new Error(body.error); return body.data;
    }
    if (!cfg.supabaseUrl) throw new Error('The game server is not set up yet.');
    const res = await fetch(cfg.supabaseUrl + '/rest/v1/rpc/' + fn, {
      method: 'POST', body: JSON.stringify(args), keepalive: !!last,
      headers: { 'content-type': 'application/json', apikey: cfg.supabaseKey, authorization: 'Bearer ' + cfg.supabaseKey },
    });
    const body = await res.json().catch(() => null);
    if (!res.ok) throw new Error((body && body.message) || 'Something went wrong.');
    return body;
  }
  const listeners = [];
  let lastJson = '';
  function take(rows, save) {
    if (!Array.isArray(rows)) return;
    const json = JSON.stringify(rows); if (json === lastJson) return;
    lastJson = json;
    const good = (r) => r && r.name && /^data:image\/jpeg;base64,[A-Za-z0-9+/=]+$/.test(r.image || '');
    const hidden = new Set(rows.filter((r) => r && r.hidden).map((r) => String(r.name).toLowerCase()));
    const swaps = {}; for (const r of rows) if (good(r)) swaps[r.name.toLowerCase()] = r;
    const family = new Set(builtIn.map((p) => p.name.toLowerCase()));
    hiddenNames = builtIn.filter((p) => hidden.has(p.name.toLowerCase())).map((p) => p.name);
    list = builtIn.filter((p) => !hidden.has(p.name.toLowerCase())).map((p) => {
      const sw = swaps[p.name.toLowerCase()];
      return sw ? { ...p, src: sw.image, swapped: true, mine: !!sw.mine } : p;          // a swapped family picture
    }).concat(rows.filter((r) => good(r) && !family.has(r.name.toLowerCase())).map((r) => ({ name: r.name, src: r.image, mine: !!r.mine })));
    index();
    if (save) { try { localStorage.setItem('gn_faces_cache', json); } catch { /* full or private */ } }
    if (document.body) decorate(document.body);
    for (const fn of listeners) fn(list);
  }
  try { take(JSON.parse(localStorage.getItem('gn_faces_cache') || '[]'), false); } catch { /* no cache yet */ }
  const refresh = () => call('gnface_list', { p_token: token || null }).then((r) => take(r, true)).catch(() => {});
  refresh();
  setInterval(() => { if (!document.hidden) refresh(); }, 15000);
  document.addEventListener('visibilitychange', () => { if (!document.hidden) refresh(); });

  const css = document.createElement('style');
  css.textContent = `.gn-face { display: inline-block; width: 1.75em; height: 1.75em; border-radius: 50%; object-fit: cover; vertical-align: middle;
    margin: -0.3em 0.45em -0.2em 0; border: 2px solid #fff; box-shadow: 0 0 8px rgba(255, 255, 255, 0.55); flex: none; }`;
  document.head.appendChild(css);

  // Wherever a game prints a player's name, put their picture in front of it.
  const SPOTS = '.who, .name, .playing-as b, .pl span:last-child, .hello b';
  function decorate(root) {
    if (!root.querySelectorAll) return;
    // A badge that says whose it is (data-n) gets that person's photo, whatever sits beside it.
    for (const el of root.querySelectorAll('.face[data-n]:not([data-gn-face])')) {
      const p = find(el.dataset.n); if (!p || !p.src) continue;
      el.textContent = ''; el.style.background = `center / cover no-repeat url("${p.src}")`; el.dataset.gnFace = '1';
    }
    for (const el of root.querySelectorAll(SPOTS)) {
      const first = el.firstChild;
      if (el.dataset.gnFace || !first || first.nodeType !== 3) continue;   // already has a picture, or doesn't start with a name
      const p = find(first.nodeValue);
      if (!p || !p.src) continue;
      // Games that already draw a round badge beside the name (an initial or an animal) get the photo in that badge.
      const badge = el.previousElementSibling;
      if (badge && /(^|\s)(face|avatar)(\s|$)/.test(badge.className)) {
        badge.textContent = '';
        badge.style.background = `center / cover no-repeat url("${p.src}")`;
        el.dataset.gnFace = '1';
        continue;
      }
      const img = document.createElement('img');
      img.className = 'gn-face'; img.alt = ''; img.src = p.src;
      el.insertBefore(img, first);
    }
  }
  let queued = false;
  const run = () => { queued = false; decorate(document.body); };
  const start = () => {
    decorate(document.body);
    new MutationObserver(() => { if (!queued) { queued = true; requestAnimationFrame(run); } })
      .observe(document.body, { childList: true, subtree: true, characterData: true });
  };
  if (document.body) start(); else document.addEventListener('DOMContentLoaded', start);

  // Names aren't typed any more: everyone picks their picture on the home screen. So a game opened by someone
  // who hasn't picked yet sends them there first, and a game's "Change" link goes there too.
  const params = new URLSearchParams(location.search);
  const home = base + '../';
  const inGame = /\/games\//.test(location.pathname);
  const who = params.get('p') || '';
  let saved = '';
  try { saved = (localStorage.getItem('gn_name' + who) || '').trim(); } catch { /* private mode */ }
  if (inGame && !saved) location.replace(home + (who ? '?p=' + who : ''));
  if (inGame) {
    document.addEventListener('click', (ev) => {
      const b = ev.target.closest && ev.target.closest('[data-act="rename"]');
      if (!b) return;
      ev.preventDefault(); ev.stopPropagation();
      const url = home + (who ? '?p=' + who : ''); if (window.GNBack) { try { sessionStorage.setItem('gn_settings', '1'); } catch { /* private mode */ } window.GNBack.to(url); } else location.href = home + '?settings=1' + (who ? '&p=' + who : '');
    }, true);
  }

  // ---- who's online: this phone checks in while the site is on its screen. Only the admin phone gets a list back.
  const WHO = LOCAL ? new URLSearchParams(location.search).get('p') || '' : ''; let online = null;
  const spot = () => (document.title === 'Game Night' ? 'Home page' : document.title);
  function checkIn(open = true) {
    if (!token) return Promise.resolve(); let name = ''; try { name = localStorage.getItem('gn_name' + WHO) || ''; } catch { /* private mode */ }
    return call('gnface_here', { p_token: token, p_name: name, p_spot: spot(), p_open: open }, !open).then((r) => { if (open) { online = Array.isArray(r) ? r : null; for (const fn of onlineFns) fn(online); } }).catch(() => {});
  }
  const onlineFns = []; setTimeout(() => { if (!document.hidden) checkIn(); }, 700); setInterval(() => { if (!document.hidden) checkIn(); }, 30000);
  document.addEventListener('visibilitychange', () => checkIn(!document.hidden)); addEventListener('pageshow', (ev) => { if (ev.persisted) checkIn(); });

  window.GNFaces = {
    checkIn, onOnline(fn) { onlineFns.push(fn); if (online) fn(online); },
    get list() { return list; },
    find,
    onChange(fn) { listeners.push(fn); },
    refresh,
    async add(name, image) { take(await call('gnface_add', { p_name: name, p_image: image, p_token: token }), true); },
    async remove(name) { take(await call('gnface_remove', { p_name: name, p_token: token }), true); },
    // can this phone put a new picture on this face? Its own faces, and family pictures nobody else has swapped
    canChange(p) { return !!p && (p.mine || (p.builtIn && !p.swapped)); },
    get hidden() { return hiddenNames; },
    adminStatus() { return call('gnface_admin_status', { p_token: token }); },
    claimAdmin() { return call('gnface_claim_admin', { p_token: token }); },
    async adminDelete(name) { take(await call('gnface_admin_delete', { p_name: name, p_token: token }), true); },
    async adminReset(name) { take(await call('gnface_admin_reset', { p_name: name, p_token: token }), true); },
    async adminRestore() { take(await call('gnface_admin_restore', { p_token: token }), true); },
  };
})();
