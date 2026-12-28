/* Game Night: the button on the home screen that opens the daily word games' own shelf (games/daily/). It shows who's on top today
   and how many you haven't played yet. Stays out of sight until the scoreboard answers (supabase/daily/install.sql). */
(() => {
  'use strict';
  const el = document.getElementById('daily'); if (!el) return;
  const cfg = window.GAME_HUB || {}; const LOCAL = ['localhost', '127.0.0.1'].includes(location.hostname); const qs = new URLSearchParams(location.search); const p = qs.get('p') || '';
  const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const css = document.createElement('style');
  css.textContent = `
    #daily { padding: 6px 8px; background: linear-gradient(#2a1409, #1d0d05); border-bottom: 2px solid #160a04; } #daily[hidden] { display: none; }
    #daily a { display: flex; align-items: center; gap: 9px; height: 44px; padding: 0 12px 0 13px; border-radius: 12px; border: 2px solid #e0a63a; background: linear-gradient(#8f2419, #5a130d); box-shadow: inset 0 1.5px 0 rgba(255, 255, 255, 0.2), 0 3px 6px rgba(0, 0, 0, 0.5); -webkit-tap-highlight-color: transparent; } #daily a:active, #daily a:focus-visible { filter: brightness(1.2); outline: none; }
    #daily b { font: 400 20px/1 'Bree Serif', 'Outfit', serif; color: #ffd76a; white-space: nowrap; } #daily .who { display: flex; margin-left: 2px; } #daily i { width: 28px; height: 28px; margin-left: -7px; display: grid; place-items: center; border-radius: 50%; border: 2px solid #fff; background: #6b4a9a center / cover; font: 800 13px 'Outfit', sans-serif; color: #fff; } #daily i:first-child { margin-left: 0; }
    #daily span { margin-left: auto; padding: 4px 10px; border-radius: 999px; background: #ffd76a; color: #4a1009; font: 800 13.5px/1.1 'Outfit', sans-serif; white-space: nowrap; } #daily .all { background: none; color: #f3c9a5; padding: 0; } #daily u { text-decoration: none; font: 800 22px/1 'Outfit', sans-serif; color: #ffd76a; }`;
  document.head.appendChild(css);
  const name = () => { try { return (localStorage.getItem('gn_name' + p) || '').trim(); } catch { return ''; } };
  let have = null;
  function draw() {
    if (!have) return;
    const g = Object.values(have.games); const left = g.filter((x) => x.mine === null).length; const tops = [...new Set(g.filter((x) => x.top).map((x) => x.top.name))];
    el.innerHTML = `<a href="games/daily/${qs.has('dev') ? '?dev' : ''}${p ? '&p=' + p : ''}"><b>Daily Games</b><div class="who">${tops.map((n) => { const f = window.GNFaces && window.GNFaces.find(n); return `<i title="${esc(n)}"${f && f.src ? ` style="background-image:url('${esc(f.src)}')"` : ''}>${f && f.src ? '' : esc(n[0].toUpperCase())}</i>`; }).join('')}</div><span class="${left ? '' : 'all'}">${left === 4 ? 'New today' : left ? `${left} left to play` : 'All played'}</span><u aria-hidden="true">›</u></a>`;
    el.hidden = false;
  }
  async function look() {
    try {
      const res = await fetch(LOCAL ? '/rpc/day_home' : cfg.supabaseUrl + '/rest/v1/rpc/day_home', { method: 'POST', body: JSON.stringify({ p_name: name() }), headers: { 'content-type': 'application/json', ...(LOCAL ? {} : { apikey: cfg.supabaseKey, authorization: 'Bearer ' + cfg.supabaseKey }) } });
      const body = await res.json(); if (!res.ok || (LOCAL && body.error)) return; have = LOCAL ? body.data : body; draw();
    } catch { /* leave the last one up */ }
  }
  look(); setInterval(() => { if (!document.hidden) look(); }, 60000); addEventListener('pageshow', (ev) => { if (ev.persisted) look(); }); document.addEventListener('visibilitychange', () => { if (!document.hidden) look(); });
  if (window.GNFaces) window.GNFaces.onChange(draw);
})();
