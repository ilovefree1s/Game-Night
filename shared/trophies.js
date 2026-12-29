/* Game Night: the Trophy Room, opened from Settings on the home screen.
   Games played, games won, win %, favorite game, who you beat the most, who beats you the most, and everyone's record. Tap anyone in the list
   to see their shelf. The database keeps the score by itself (supabase/zz-stats/install.sql); this page only reads it. */
(() => {
  'use strict';
  const btn = document.getElementById('open-trophies'); if (!btn) return;
  const base = document.currentScript.src.replace(/trophies\.js.*$/, '');
  const GAMES = { ou: ['Over or Under', 'over-or-under'], insync: ['One Mind', 'in-sync'], walls: ['Walled In', 'walled-in'], wolf: ['Full Moon', 'full-moon'], fakeit: ['Fake It', 'fake-it'], bomb: ['Short Fuse', 'short-fuse'], wrongq: ['Wrong Question', 'wrong-question'],
    dpath: ['Dragon’s Path', 'dragons-path'], szero: ['Station Zero', 'station-zero'], auc: ['82-0 Auction', 'auction'], fb: ['17-0 Auction', 'football'], crew: ['Clue Crew', 'clue-crew'], link: ['Word Link', 'link-up'], snap: ['Snap Answer', 'snap-answer'], dial: ['Dial It In', 'dial-it-in'], said: ['Who Said It', 'who-said-it'], tale: ['Tall Tale', 'tall-tale'], draw: ['Draw N Guess', 'draw-n-guess'], race: ['Photo Finish', 'photo-finish'], screw: ['Loose Screw', 'loose-screw'], scram: ['Scrambled', 'scrambled'], ball: ['Ballgle', 'ballgle'], stick: ['Sticky Fingers', 'sticky-fingers'], dead: ['Dead Weight', 'dead-weight'], euch: ['Euchre', 'euchre'], cube: ['Blockheads', 'blockheads'] };
  const cfg = window.GAME_HUB || {}; const LOCAL = ['localhost', '127.0.0.1'].includes(location.hostname);
  const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const css = document.createElement('style');
  css.textContent = `
    .trophy-btn { display: block; width: 100%; padding: 13px; border-radius: 14px; border: 2px solid #8a4e0a; background: linear-gradient(#ffe48c, #eba020); color: #3a1804; font: 400 22px/1.2 'Bree Serif', 'Outfit', serif; box-shadow: 0 4px 0 #7a4208; margin-bottom: 4px; cursor: pointer; }
    .trophy-btn[hidden] { display: none; } .trophy-btn:active { transform: translateY(2px); box-shadow: 0 2px 0 #7a4208; }
    #trophies { position: fixed; inset: 0; z-index: 30; overflow-y: auto; overscroll-behavior: contain; background: #3a1d0d url("${base}boxes/wood.webp") top center / min(100%, 520px) auto; color: #fff3dc; font: 600 15px/1.25 'Outfit', system-ui, sans-serif; text-align: left; }
    #trophies[hidden] { display: none; } #trophies * { box-sizing: border-box; } #trophies .in { max-width: 520px; margin: 0 auto; padding: calc(12px + env(safe-area-inset-top)) 0 calc(28px + env(safe-area-inset-bottom)); }
    #trophies .back { margin-left: 14px; min-height: 42px; padding: 0 17px; border-radius: 22px; border: 1.5px solid #d99a3f; background: rgba(24, 10, 3, 0.75); color: #fff3dc; font: 700 16px 'Outfit', system-ui, sans-serif; cursor: pointer; }
    #trophies h1 { margin: 10px 0 0; text-align: center; font: 400 34px/1.05 'Bree Serif', 'Outfit', serif; color: #ffd76a; text-shadow: 0 2px 3px #000; }
    #trophies .whose { display: flex; align-items: center; justify-content: center; gap: 10px; margin: 9px 0 13px; font: 400 23px 'Bree Serif', 'Outfit', serif; }
    #trophies .pic { flex: none; width: var(--s, 46px); height: var(--s, 46px); border-radius: 50%; border: 2.5px solid #ffc53d; background: #6b4a9a center / cover no-repeat; color: #fff; display: grid; place-items: center; font: 800 calc(var(--s, 46px) * 0.45)/1 'Outfit', system-ui, sans-serif; }
    #trophies .tr-shelf { position: relative; height: 172px; padding: 0 12px; display: flex; align-items: flex-end; justify-content: space-around; border-bottom: 15px solid #a8672c; box-shadow: 0 12px 14px -6px rgba(0, 0, 0, 0.75); background: linear-gradient(rgba(0, 0, 0, 0.6), rgba(0, 0, 0, 0.15) 60%, rgba(255, 190, 90, 0.12)); }
    #trophies .tr-shelf::after { content: ''; position: absolute; left: 0; right: 0; bottom: -15px; height: 3px; background: #e0a052; }
    #trophies .cup { width: 31%; max-width: 118px; text-align: center; } #trophies .cup svg { display: block; margin: 0 auto -1px; filter: drop-shadow(0 5px 5px rgba(0, 0, 0, 0.7)); } #trophies .none .cup svg { opacity: 0.4; }
    #trophies .plate { padding: 3px 4px 4px; border-radius: 5px; border: 1.5px solid #7a4208; background: linear-gradient(#ffe9a6, #d99a2e); color: #3a1804; box-shadow: 0 2px 4px #000; } #trophies .plate b { display: block; font: 400 24px/1.05 'Bree Serif', 'Outfit', serif; } #trophies .plate i { font: 800 11.5px/1.2 'Outfit', system-ui, sans-serif; letter-spacing: 0.03em; }
    #trophies .card { display: flex; align-items: center; gap: 13px; min-height: 84px; margin: 15px 16px 0; padding: 10px 13px; border-radius: 15px; border: 4px solid #8a4e0a; outline: 2px solid #ffc53d; background: linear-gradient(#fff8e6, #f2dfb6); color: #3a2110; } #trophies .card.red { border-color: #b3261e; } #trophies .card.red .pic { border-color: #b3261e; } #trophies .card.red small { color: #b3261e; } #trophies .card.green { border-color: #24713a; } #trophies .card.green .pic { border-color: #24713a; } #trophies .card.green small { color: #24713a; }
    #trophies .duo { display: grid; grid-template-columns: 1fr 1fr; gap: 13px; margin: 15px 16px 0; } #trophies .duo .card { flex-direction: column; gap: 6px; margin: 0; padding: 9px 6px 10px; text-align: center; min-width: 0; } #trophies .duo .card > div { width: 100%; } #trophies .duo .card b { line-height: 1.32; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; } #trophies .duo small { text-transform: uppercase; letter-spacing: 0.05em; }
    #trophies .card > div:last-child { min-width: 0; } #trophies .card small { display: block; font: 800 12px/1.3 'Outfit', system-ui, sans-serif; letter-spacing: 0.09em; color: #8a5a1c; } #trophies .card b { display: block; font: 400 22px/1.15 'Bree Serif', 'Outfit', serif; } #trophies .card span { color: #76532f; } #trophies .card img { width: 36%; border-radius: 5px; box-shadow: 0 3px 6px rgba(0, 0, 0, 0.5); }
    #trophies .daily > u { flex: none; width: 62px; height: 62px; display: grid; place-items: center; border-radius: 14px; text-decoration: none; background: linear-gradient(#ffe9a8, #eeb548); border: 3px solid #8a4e0a; color: #3a1804; font: 400 32px 'Bree Serif', serif; }
    #trophies h2 { margin: 20px 16px 7px; font: 400 22px 'Bree Serif', 'Outfit', serif; color: #ffd76a; }
    #trophies .row { display: flex; align-items: center; gap: 10px; width: calc(100% - 28px); margin: 0 14px 7px; padding: 7px 12px 7px 10px; border-radius: 13px; border: 1.5px solid rgba(217, 154, 63, 0.6); background: rgba(24, 10, 3, 0.7); color: #fff3dc; font: 600 14px/1.2 'Outfit', system-ui, sans-serif; text-align: left; cursor: pointer; } #trophies .row.on { border-color: #ffc53d; background: rgba(110, 62, 10, 0.85); }
    #trophies .row u { flex: none; width: 21px; text-align: center; text-decoration: none; font: 400 19px 'Bree Serif', 'Outfit', serif; color: #ffd76a; } #trophies .row b { flex: 1; min-width: 0; font-size: 17px; font-weight: 700; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; } #trophies .row em { display: block; font-style: normal; font-size: 13.5px; font-weight: 600; color: #ecd3ab; } #trophies .row strong { flex: none; width: 48px; text-align: right; font: 400 19px 'Bree Serif', 'Outfit', serif; color: #ffd76a; }
    #trophies .msg { margin: 26px 22px; text-align: center; font-size: 17px; color: #ecd3ab; }`;
  document.head.appendChild(css);
  const room = document.createElement('div'); room.id = 'trophies'; room.hidden = true; room.setAttribute('role', 'dialog'); room.setAttribute('aria-label', 'Trophy Room'); document.body.append(room);

  async function load(name) { const [d, daily] = await Promise.all([call('gnstat_room', name), call('day_wins', name).catch(() => null)]); d.daily = daily; return d; }
  async function call(fn, name) {
    const url = LOCAL ? '/rpc/' + fn : cfg.supabaseUrl + '/rest/v1/rpc/' + fn;
    const res = await fetch(url, { method: 'POST', body: JSON.stringify({ p_name: name }), headers: { 'content-type': 'application/json', ...(LOCAL ? {} : { apikey: cfg.supabaseKey, authorization: 'Bearer ' + cfg.supabaseKey }) } });
    const body = await res.json(); if (!res.ok || (LOCAL && body.error)) throw new Error('no'); return LOCAL ? body.data : body;
  }
  const face = (name) => window.GNFaces && window.GNFaces.find(name);
  const nice = (name) => (face(name) || {}).name || name;                       // "craig" is still Craig
  const pic = (name, size) => { const p = face(name); return `<span class="pic" style="--s:${size}px${p && p.src ? `;background-image:url('${esc(p.src)}')` : ''}">${p && p.src ? '' : esc((String(name).trim()[0] || '?').toUpperCase())}</span>`; };
  const pct = (won, played) => (played ? Math.round((won / played) * 100) + '%' : '–');
  const times = (n) => `${n} time${n === 1 ? '' : 's'}`;
  const cup = (id, light, dark, size, n, label) => `<div class="cup"><svg width="${size}" height="${size}" viewBox="0 0 100 102" aria-hidden="true"><defs><linearGradient id="cup-${id}"><stop offset="0" stop-color="${dark}"/><stop offset=".35" stop-color="${light}"/><stop offset=".55" stop-color="#fffbe6"/><stop offset="1" stop-color="${dark}"/></linearGradient></defs>
    <path d="M26 16C4 12 6 46 34 50M74 16c22-4 20 30-8 34" fill="none" stroke="${dark}" stroke-width="7"/><path d="M22 6h56c0 34-8 52-23 56v14h-10V62C30 58 22 40 22 6z" fill="url(#cup-${id})"/><ellipse cx="50" cy="7" rx="28" ry="4.5" fill="${dark}"/><path d="M34 76h32l5 12H29z" fill="url(#cup-${id})"/><rect x="22" y="88" width="56" height="14" rx="2" fill="#3a1d0d"/></svg><div class="plate"><b>${n}</b><i>${label}</i></div></div>`;

  let me = ''; let ask = 0;
  function draw(name, d) {
    const own = name.toLowerCase() === me.toLowerCase(); const g = d && d.favorite && GAMES[d.favorite.game];
    const head = `<button class="back" type="button">← BACK</button><h1>Trophy Room</h1><div class="whose">${pic(name, 46)}<span>${esc(nice(name))}</span></div>`;
    const top = room.scrollTop;
    room.innerHTML = `<div class="in">${head}${!d ? '<p class="msg">Polishing the trophies…</p>' : d === 'no' ? '<p class="msg">The Trophy Room couldn’t open. Check your connection and try again.</p>' : `
      <div class="tr-shelf ${d.played ? '' : 'none'}">${cup('p', '#e9edf2', '#8d99a8', 78, d.played, 'PLAYED')}${cup('w', '#ffd75a', '#b87708', 100, d.won, 'WON')}${cup('r', '#f0a468', '#8f4a1c', 78, pct(d.won, d.played), 'WIN RATE')}</div>
      ${d.played ? '' : `<p class="msg">${own ? 'Finish a game with someone and your trophies start here.' : 'No finished games yet.'}</p>`}
      ${g ? `<div class="card"><img src="${base}boxes/${g[1]}.webp" alt=""><div><small>FAVORITE GAME</small><b>${g[0]}</b><span>played ${times(d.favorite.n)}</span></div></div>` : ''}
      ${d.daily ? `<div class="card daily"><u>${d.daily.mine}</u><div><small>DAILY HIGH SCORES</small><b>${d.daily.mine ? `On top at midnight ${times(d.daily.mine)}` : 'None yet'}</b><span>${d.daily.best ? (d.daily.best.name.toLowerCase() === name.toLowerCase() ? 'The most of anybody' : `${esc(nice(d.daily.best.name))} has the most: ${d.daily.best.n}`) : 'Finish a daily game on top and it counts here'}</span></div></div>` : ''}
      ${d.victim || d.nemesis ? `<div class="duo">${[[d.victim, 'green', own ? 'You beat most' : 'Beats most'], [d.nemesis, 'red', own ? 'Beats you most' : 'Loses to most']].map(([x, c, t]) => `<div class="card ${c}">${x ? pic(x.name, 54) : '<span class="pic" style="--s:54px">?</span>'}<div><small>${t}</small><b>${x ? esc(nice(x.name)) : 'Nobody'}</b><span>${x ? times(x.n) : 'so far'}</span></div></div>`).join('')}</div>` : ''}
      ${d.everyone.length ? `<h2>Everyone</h2>${d.everyone.map((p, i) => `<button class="row ${p.name.toLowerCase() === name.toLowerCase() ? 'on' : ''}" type="button" data-who="${esc(p.name)}"><u>${i + 1}</u>${pic(p.name, 36)}<b>${esc(nice(p.name))}<em>${p.played} played · ${p.won} won</em></b><strong>${pct(p.won, p.played)}</strong></button>`).join('')}` : ''}`}</div>`;
    room.scrollTop = top;
  }
  let have = null;
  async function visit(name) {
    const n = ++ask; draw(name, null);
    try { const d = await load(name); if (n === ask) { have = [name, d]; draw(name, d); room.scrollTop = 0; } } catch { if (n === ask) { have = null; draw(name, 'no'); } }
  }
  const shut = () => { room.hidden = true; ask++; have = null; document.body.style.overflow = ''; };
  btn.addEventListener('click', () => {
    try { me = (localStorage.getItem('gn_name' + (new URLSearchParams(location.search).get('p') || '')) || '').trim(); } catch { me = ''; }
    if (!me) return;
    room.hidden = false; document.body.style.overflow = 'hidden'; history.pushState({ trophies: 1 }, ''); visit(me);      // the phone's own Back button closes it too
  });
  addEventListener('popstate', () => { if (!room.hidden) shut(); });
  addEventListener('keydown', (ev) => { if (ev.key === 'Escape' && !room.hidden) history.back(); });
  room.addEventListener('click', (ev) => { if (ev.target.closest('.back')) { history.back(); return; } const r = ev.target.closest('[data-who]'); if (r) visit(r.dataset.who); });
  if (window.GNFaces) window.GNFaces.onChange(() => { if (have && !room.hidden) draw(...have); });
})();
