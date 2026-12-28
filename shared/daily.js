/* Game Night: today's high scores, the red sign on the home screen above the shelves. Tap a game to play it (games/daily/).
   Stays out of sight until the scoreboard answers (supabase/daily/install.sql). */
(() => {
  'use strict';
  const el = document.getElementById('daily'); if (!el) return;
  const cfg = window.GAME_HUB || {}; const LOCAL = ['localhost', '127.0.0.1'].includes(location.hostname); const qs = new URLSearchParams(location.search); const p = qs.get('p') || '';
  const GAMES = { pile: 'Pile Up', tray: 'Today’s Tray', use: 'Use Em Up', racks: 'Five Racks' };
  const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const css = document.createElement('style');
  css.textContent = `
    #daily { margin: 9px 10px; padding: 8px 9px 9px; border-radius: 14px; border: 2.5px solid #e0a63a; background: linear-gradient(#7d1f17, #54110c); box-shadow: 0 4px 9px rgba(0, 0, 0, 0.6); } #daily[hidden] { display: none; }
    #daily h2 { display: flex; justify-content: space-between; align-items: baseline; margin: 0 3px 6px; font: 400 20px/1.1 'Bree Serif', 'Outfit', serif; color: #ffd76a; } #daily h2 small { font: 700 12px 'Outfit', sans-serif; color: #f3c9a5; }
    #daily div { display: grid; grid-template-columns: 1fr 1fr; gap: 6px; } #daily a { display: flex; align-items: center; gap: 7px; min-width: 0; min-height: 46px; padding: 4px 8px 4px 6px; border-radius: 10px; background: rgba(0, 0, 0, 0.34); -webkit-tap-highlight-color: transparent; } #daily a:active, #daily a:focus-visible { background: rgba(255, 197, 61, 0.28); outline: none; }
    #daily i { flex: none; width: 32px; height: 32px; display: grid; place-items: center; border-radius: 50%; border: 2px solid #fff; background: #6b4a9a center / cover; font: 800 15px 'Outfit', sans-serif; color: #fff; } #daily i.no { border: 2px dashed rgba(255, 233, 196, 0.5); background: none; color: #ffd76a; }
    #daily span { min-width: 0; font: 700 14px/1.15 'Outfit', sans-serif; } #daily em { display: block; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; font: 500 12.5px/1.2 'Outfit', sans-serif; color: #f0d2b4; } #daily .new em { color: #a7ec86; font-weight: 700; } #daily b { margin-left: auto; font: 400 21px 'Bree Serif', 'Outfit', serif; color: #ffe28a; text-align: right; line-height: 1; } #daily b small { display: block; margin-top: 2px; font: 600 11.5px/1 'Outfit', sans-serif; color: #f0d2b4; white-space: nowrap; }`;
  document.head.appendChild(css);
  const name = () => { try { return (localStorage.getItem('gn_name' + p) || '').trim(); } catch { return ''; } };
  let have = null;
  function draw() {
    if (!have) return;
    el.innerHTML = `<h2>Today’s High Scores<small>new letters at midnight</small></h2><div>${Object.keys(GAMES).map((k) => {
      const g = have.games[k]; const t = g.top; const f = t && window.GNFaces && window.GNFaces.find(t.name); const mine = t && t.name.toLowerCase() === name().toLowerCase();
      return `<a class="${g.mine === null ? 'new' : ''}" href="games/daily/?g=${k}${qs.has('dev') ? '&dev' : ''}${p ? '&p=' + p : ''}"><i class="${t ? '' : 'no'}"${f && f.src ? ` style="background-image:url('${esc(f.src)}')"` : ''}>${t ? (f && f.src ? '' : esc(t.name[0].toUpperCase())) : '?'}</i><span>${GAMES[k]}<em>${t ? (mine ? 'You' : esc(t.name)) + (g.mine === null ? ' · your turn' : '') : 'Be the first'}</em></span>${t ? `<b>${t.score}${g.mine !== null && !mine ? `<small>you ${g.mine}</small>` : ''}</b>` : ''}</a>`; }).join('')}</div>`;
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
