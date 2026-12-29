/* Game Night: the button on the home screen that opens the daily word games' own shelf (games/daily/). It says
   how many you haven't played yet today, and four little pictures show who's on top in each game. Stays out of sight until the scoreboard answers (supabase/daily/install.sql). */
(() => {
  'use strict';
  const el = document.getElementById('daily'); if (!el) return;
  const base = document.currentScript.src.replace(/daily\.js.*$/, '');
  const cfg = window.GAME_HUB || {}; const LOCAL = ['localhost', '127.0.0.1'].includes(location.hostname); const qs = new URLSearchParams(location.search); const p = qs.get('p') || '';
  const css = document.createElement('style');
  css.textContent = `
    #daily { padding: 5px 5px 4px; background: linear-gradient(#170a04, #331a0c); border-bottom: 2px solid #160a04; } #daily[hidden] { display: none; }
    #daily a { position: relative; display: block; aspect-ratio: 5.731; border-radius: 6px; background: url(${base}boxes/daily-button.webp) center / 100% 100% no-repeat; box-shadow: 0 3px 7px rgba(0, 0, 0, 0.8); -webkit-tap-highlight-color: transparent; touch-action: manipulation; transition: transform 0.1s, filter 0.1s; } #daily a:active, #daily a:focus-visible { transform: scale(1.02); filter: brightness(1.12); outline: none; }
    #daily span { position: absolute; left: 87.8%; top: 52.8%; transform: translate(-50%, -50%); font: 800 calc(min(100vw, 470px) * 0.0322)/1 'Outfit', sans-serif; color: #2a1409; white-space: nowrap; }
    #daily { position: relative; z-index: 3; padding-bottom: 8px; } #daily .tops { position: absolute; left: 28.5%; bottom: -8px; transform: translateX(-50%); display: flex; gap: 3px; } #daily i { width: 25px; height: 25px; display: grid; place-items: center; border-radius: 50%; border: 2.5px solid var(--c); background: #6b4a9a center / cover; box-shadow: 0 0 0 1.5px #1d0d05, 0 3px 5px rgba(0, 0, 0, 0.8); font: 800 12px/1 'Outfit', sans-serif; color: #fff; } #daily i.no { background: #2a1409; color: #ffd76a; }`;
  document.head.appendChild(css);
  const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const name = () => { try { return (localStorage.getItem('gn_name' + p) || '').trim(); } catch { return ''; } };
  let have = null;
  function draw() {
    if (!have) return;
    const left = Object.values(have.games).filter((x) => x.mine === null).length; const say = left === 4 ? 'New today!' : left ? `${left} left to play` : 'All played ✓';
    // who's on top in each game right now, ringed in that game's color
    const tops = [['pile', 'Pile Up', '#3f8cff'], ['tray', 'Daily Ballgle', '#2fc46b'], ['use', 'Use Em Up', '#ff7a2e'], ['racks', 'Five Racks', '#b45cff']].map(([k, n, c]) => { const t = (have.games[k] || {}).top; const f = t && window.GNFaces && window.GNFaces.find(t.name);
      return `<i class="${t ? '' : 'no'}" title="${n}: ${t ? esc(t.name) : 'nobody yet'}" style="--c:${c}${f && f.src ? `;background-image:url('${esc(f.src)}')` : ''}">${t ? (f && f.src ? '' : esc(t.name[0].toUpperCase())) : '?'}</i>`; }).join('');
    el.innerHTML = `<a href="games/daily/${qs.has('dev') ? '?dev' : ''}${p ? '&p=' + p : ''}" aria-label="Daily Games. ${say}"><span>${say}</span><div class="tops">${tops}</div></a>`;
    el.hidden = false;
  }
  async function look() {
    try {
      const res = await fetch(LOCAL ? '/rpc/day_home' : cfg.supabaseUrl + '/rest/v1/rpc/day_home', { method: 'POST', body: JSON.stringify({ p_name: name() }), headers: { 'content-type': 'application/json', ...(LOCAL ? {} : { apikey: cfg.supabaseKey, authorization: 'Bearer ' + cfg.supabaseKey }) } });
      const body = await res.json(); if (!res.ok || (LOCAL && body.error)) return; have = LOCAL ? body.data : body; draw();
    } catch { /* leave the last one up */ }
  }
  if (window.GNFaces) window.GNFaces.onChange(draw);
  look(); setInterval(() => { if (!document.hidden) look(); }, 60000); addEventListener('pageshow', (ev) => { if (ev.persisted) look(); }); document.addEventListener('visibilitychange', () => { if (!document.hidden) look(); });
})();
