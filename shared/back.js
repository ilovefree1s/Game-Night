/* Game Night: GOING BACK REALLY GOES BACK.
   A "← BACK" link used to open a new copy of the menu on top of the game, so the phone's own Back button landed in
   that old game lobby next. Now it returns to the menu you came from, and Back from there leaves the site. */
(() => {
  'use strict';
  const base = (document.currentScript && document.currentScript.src || '').replace(/shared\/back\.js.*$/, ''); const root = new URL(base).pathname;
  const isHome = (u) => u.pathname === root || u.pathname === root + 'index.html'; const isShelf = (u) => u.pathname === root + 'games/daily/' && !u.searchParams.has('g');
  // Find that page in where we've been (home: the first visit, the daily shelf: the last one) and go there. Never been? Then swap this page for it.
  let guard = false; let dest = ''; let next = '';
  function to(url) {
    if (guard) { dest = url; history.go(history.state && history.state.gnSeat ? -2 : -1); return; }
    const u = new URL(url, location.href); const same = isHome(u) ? isHome : isShelf(u) ? isShelf : null; const nav = window.navigation;
    if (same && nav && nav.entries && nav.currentEntry) {
      const been = nav.entries().slice(0, nav.currentEntry.index).filter((e) => e.url && same(new URL(e.url)) && !/[?&]settings=/.test(e.url)); const e = same === isHome ? been[0] : been[been.length - 1];
      if (e) { try { nav.traverseTo(e.key).finished.catch(() => {}); return; } catch { /* the plain way, below */ } }
    }
    location.replace(u.href);
  }
  // Trade this page for another one, taking the seat step (shared/seat.js) with it.
  function swap(url) { if (!(history.state && history.state.gnSeat)) { location.replace(url); return; } next = url; history.back(); setTimeout(() => location.replace(url), 700); }
  window.GNBack = { to, swap, busy: () => !!(next || dest), home: () => to(base + (/[?&]dev\b/.test(location.search) ? '?dev' : '')) };
  if (isHome(location)) {
    // On the menu: Settings and Join a Lobby sit on top of it, so Back closes them first. (The Trophy Room does its own.)
    const st = () => history.state || {}; const el = (id) => document.getElementById(id); const boxes = ['settings', 'lobbies'];
    if (st().modal || st().trophies) history.back();                                   // the page was reloaded with one open: it's closed now
    addEventListener('popstate', () => { const m = st().modal; for (const id of boxes) if (id !== m && el(id) && !el(id).hidden && !(id === 'settings' && el('close-settings').hidden)) (id === 'lobbies' ? el('close-lobbies').click() : el(id).hidden = true); if (m && el(m) && el(m).hidden) history.back(); });
    addEventListener('DOMContentLoaded', () => { for (const id of boxes) { const b = el(id); if (!b) continue; new MutationObserver(() => {
      if (!b.hidden && st().modal !== id && !(id === 'settings' && el('close-settings').hidden)) history.pushState({ modal: id }, ''); else if (b.hidden && st().modal === id) history.back(); }).observe(b, { attributes: true, attributeFilter: ['hidden'] }); } });
    return;
  }
  // In a game with no menu behind it (somebody sent the link, or it was left open): put one there, so Back goes to the menu and not out of the site.
  const up = () => base + (/\/games\/daily\//.test(location.pathname) && /[?&]g=/.test(location.search) ? 'games/daily/' : '') + (/[?&]dev\b/.test(location.search) ? '?dev' : '');
  if (history.state && history.state.gnUnder) { location.replace(up()); return; }
  guard = !!(history.state && history.state.gnOver);
  addEventListener('popstate', () => { if (next) { location.replace(next); return; } if (history.state && history.state.gnUnder) location.replace(dest || up()); });
  addEventListener('click', () => {
    const nav = window.navigation; if (guard || !nav || !nav.entries || !nav.currentEntry || nav.entries().slice(0, nav.currentEntry.index).some((e) => e.url && (isHome(new URL(e.url)) || isShelf(new URL(e.url))))) return;
    guard = true; history.replaceState({ gnUnder: 1 }, ''); history.pushState({ gnOver: 1 }, '');
  }, true);
  document.addEventListener('click', (ev) => {
    if (ev.defaultPrevented || ev.button || ev.ctrlKey || ev.metaKey || ev.shiftKey || ev.altKey) return;
    const a = ev.target.closest && ev.target.closest('a[href]'); if (!a || a.target || a.hasAttribute('download')) return; const u = new URL(a.href); if (u.origin !== location.origin) return;
    if (isHome(u) || isShelf(u)) { ev.preventDefault(); to(a.href); }
  });
})();
