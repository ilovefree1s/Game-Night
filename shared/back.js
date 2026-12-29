/* Game Night: GOING BACK REALLY GOES BACK.
   A "← BACK" link used to open a new copy of the menu on top of the game, so the phone's own Back button landed in
   that old game lobby next. Now it returns to the menu you came from, and Back from there leaves the site. */
(() => {
  'use strict';
  const base = (document.currentScript && document.currentScript.src || '').replace(/shared\/back\.js.*$/, ''); const root = new URL(base).pathname;
  const isHome = (u) => u.pathname === root || u.pathname === root + 'index.html'; const isShelf = (u) => u.pathname === root + 'games/daily/' && !u.searchParams.has('g');
  // Find that page in where we've been (home: the first visit, the daily shelf: the last one) and go there. Never been? Then swap this page for it.
  function to(url) {
    const u = new URL(url, location.href); const same = isHome(u) ? isHome : isShelf(u) ? isShelf : null; const nav = window.navigation;
    if (same && nav && nav.entries && nav.currentEntry) {
      const been = nav.entries().slice(0, nav.currentEntry.index).filter((e) => e.url && same(new URL(e.url)) && !/[?&]settings=/.test(e.url)); const e = same === isHome ? been[0] : been[been.length - 1];
      if (e) { try { nav.traverseTo(e.key).finished.catch(() => {}); return; } catch { /* the plain way, below */ } }
    }
    location.replace(u.href);
  }
  window.GNBack = { to, home: () => to(base + (/[?&]dev\b/.test(location.search) ? '?dev' : '')) };
  if (isHome(location)) return;
  document.addEventListener('click', (ev) => {
    if (ev.defaultPrevented || ev.button || ev.ctrlKey || ev.metaKey || ev.shiftKey || ev.altKey) return;
    const a = ev.target.closest && ev.target.closest('a[href]'); if (!a || a.target || a.hasAttribute('download')) return; const u = new URL(a.href); if (u.origin !== location.origin) return;
    if (isHome(u) || isShelf(u)) { ev.preventDefault(); to(a.href); }
  });
})();
