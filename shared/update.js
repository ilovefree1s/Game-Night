/* Game Night: "new version" banner.
   BUILD is the version this copy of the site was built as. Every page checks version.json (never cached)
   on load, every minute and whenever the phone comes back to the page. If the site has a newer version,
   a bar appears at the top with an Update button. Updating re-downloads the page's files and reloads;
   a game in progress picks up right where it was, since games are kept on the server.
   Every page asks for its scripts and styles with ?v=<version> on the end (scripts/bump-version.mjs does that), so a
   phone can never mix a new page with old saved files. The pages themselves can be saved too, so the home page pulls
   fresh copies of all of them the first time it opens on a new version. */
(function () {
  const BUILD = '3.33';
  const me = document.currentScript && document.currentScript.src;
  const base = me ? new URL('../', me) : new URL('./', location.href);
  let shown = null; let dismissed = null; let label = '';

  const newer = (a, b) => parseFloat(a) > parseFloat(b);

  async function check() {
    try {
      const res = await fetch(new URL('version.json?t=' + Date.now(), base), { cache: 'no-store' });
      if (!res.ok) return;
      const j = await res.json(); const v = String(j.version || ''); label = String(j.show || v);       // version: hidden, only goes up. show: the number people see
      if (!v || !newer(v, BUILD)) return;
      // A page marked data-auto-update has nothing to lose while it's on a menu: it gets the new version by itself, once.
      const b = document.body; let tried = true; try { tried = sessionStorage.getItem('gn_auto') === v; } catch (e) { /* then just show the bar */ }
      if (!tried && b && b.hasAttribute('data-auto-update') && b.dataset.phase === 'menu') { sessionStorage.setItem('gn_auto', v); await fetch(location.href, { cache: 'reload' }); if (b.dataset.phase === 'menu') { location.reload(); return; } }
      if (v !== dismissed && v !== shown) show(v);
    } catch (e) { /* offline: try again later */ }
  }

  function show(v) {
    shown = v;
    let bar = document.getElementById('gn-update');
    if (!bar) {
      const css = document.createElement('style');
      css.textContent = `#gn-update{all:initial;position:fixed;left:0;right:0;top:0;z-index:2147483000;display:flex;align-items:center;gap:10px;
        padding:calc(8px + env(safe-area-inset-top,0px)) 12px 8px;background:#111014;color:#fff;box-shadow:0 4px 18px #0008;border-bottom:2px solid #ff6b1a;
        font:600 15px/1.3 system-ui,-apple-system,'Segoe UI',sans-serif}
        #gn-update span{all:initial;flex:1 1 auto;min-width:0;color:#fff;font:600 15px/1.3 system-ui,-apple-system,'Segoe UI',sans-serif}
        #gn-update button{all:initial;flex:none;box-sizing:border-box;cursor:pointer;border-radius:10px;min-height:40px;display:inline-flex;align-items:center;justify-content:center;
          font:800 15px/1 system-ui,-apple-system,'Segoe UI',sans-serif;-webkit-tap-highlight-color:transparent}
        #gn-update button.go{background:#ff6b1a;color:#fff;padding:0 16px}
        #gn-update button.go:disabled{opacity:.7}
        #gn-update button.x{color:#bbb;padding:0 8px;font-size:22px;font-weight:400}`;
      document.head.appendChild(css);
      bar = document.createElement('div');
      bar.id = 'gn-update'; bar.setAttribute('role', 'status');
      bar.innerHTML = '<span></span><button type="button" class="go">Update</button><button type="button" class="x" aria-label="Not now">×</button>';
      bar.querySelector('.go').addEventListener('click', update);
      bar.querySelector('.x').addEventListener('click', () => { dismissed = shown; bar.remove(); });
      document.body.appendChild(bar);
    }
    bar.querySelector('span').textContent = `New version of Game Night (v${label || v})`;
  }

  async function update() {
    const bar = document.getElementById('gn-update');
    if (bar) { bar.querySelector('.go').textContent = 'Updating…'; bar.querySelector('.go').disabled = true; }
    // Pull fresh copies of this page and its scripts and styles past the phone's cache, then reload.
    const urls = [location.href, ...[...document.querySelectorAll('script[src], link[rel="stylesheet"][href]')].map((el) => el.src || el.href)]
      .filter((u) => { try { return new URL(u).origin === location.origin; } catch (e) { return false; } });
    await Promise.all([...urls, base.href, ...games()].map((u) => fetch(u, { cache: 'reload' }).catch(() => {})));
    location.reload();
  }

  // The game pages the home page links to (none anywhere else).
  // The daily games aren't boxes on the shelf, so they're added here: their shelf, and each game (a phone saves every ?g= separately).
  const DAILY = ['', '?', '?g=pile', '?g=tray', '?g=use', '?g=racks'].map((q) => new URL('games/daily/', base).href + q);
  const games = () => { const list = [...document.querySelectorAll('a[data-game][href]')].map((a) => a.href); return list.length ? [...list, ...DAILY] : list; };
  async function freshen() {
    const list = games(); if (!list.length) return;
    try { if (localStorage.getItem('gn_fresh') === BUILD) return; } catch (e) { return; }
    const got = await Promise.all(list.map((u) => fetch(u, { cache: 'reload' }).then((r) => r.ok, () => false)));
    if (got.every(Boolean)) try { localStorage.setItem('gn_fresh', BUILD); } catch (e) { /* private mode */ }
  }

  const go = () => { check(); freshen(); };
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', go); else go();
  setInterval(check, 60000);
  document.addEventListener('visibilitychange', () => { if (!document.hidden) check(); });
})();
