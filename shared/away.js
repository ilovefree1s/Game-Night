/* Nobody gets skipped for minimizing the game. If someone's phone goes quiet, the host (and only the host) sees a small
   "Kevin is away" pill at the top, with a button to go on without them. It's undone by itself the moment they're back.
   Each game calls GNAway(schema, state, skip) whenever it hears from the server. */
(() => {
  'use strict';
  const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const DONE = ['over', 'done', 'won', 'lost', 'final', 'finished'];
  const css = document.createElement('style');
  css.textContent = `#gn-away { position: fixed; z-index: 45; top: calc(8px + env(safe-area-inset-top)); left: 50%; transform: translateX(-50%); width: max-content; max-width: calc(100vw - 124px);
      font: 600 14px/1.2 'Outfit', system-ui, sans-serif; color: #fff; background: rgba(10, 8, 14, 0.96); border: 1.5px solid #ffd447; border-radius: 22px; box-shadow: 0 0 14px rgba(255, 212, 71, 0.45); }
    #gn-away[hidden], body.short #gn-away { display: none; }
    #gn-away .aw { display: flex; align-items: center; gap: 8px; padding: 4px 5px 4px 13px; min-width: 0; }
    #gn-away .nm { flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    #gn-away button { flex: none; font: 700 14px/1 'Outfit', system-ui, sans-serif; min-height: 34px; padding: 0 12px; border: 0; border-radius: 17px; background: #ffd447; color: #1d1600; cursor: pointer; touch-action: manipulation; }
    #gn-away .plain { background: rgba(255, 255, 255, 0.14); color: #fff; }`;
  document.head.appendChild(css);
  const box = document.createElement('div'); box.id = 'gn-away'; box.hidden = true; box.setAttribute('role', 'status');
  const add = () => document.body.appendChild(box); if (document.body) add(); else document.addEventListener('DOMContentLoaded', add);

  let skip = null; let open = false; let last = 0; let html = ''; const since = {};
  function draw(list) {
    const row = (p) => `<div class="aw"><span class="nm">${esc(p.nickname)}${list.length > 1 ? '' : ' is away'}</span><button type="button" data-gone="${esc(p.id)}">Skip</button></div>`;
    if (list.length < 2) open = false;
    const next = !list.length ? '' : list.length === 1 ? row(list[0])
      : `<div class="aw"><span class="nm">${list.length} are away</span><button type="button" class="plain" data-show="1">${open ? 'Hide' : 'Show'}</button></div>${open ? list.map(row).join('') : ''}`;
    box.hidden = !next; if (next !== html) { html = next; box.innerHTML = next; }
  }
  let now = [];
  window.GNAway = (schema, state, onSkip) => {
    skip = onSkip; last = Date.now();
    const r = state.room; const lobby = r.phase === 'lobby';
    const quiet = r.host_id !== state.me || DONE.includes(r.phase) ? [] : state.players.filter((p) => p.id !== state.me && p.connected === false
      && p.gone === false && !p.skipped && !p.is_bot && p.alive !== false && (lobby || (p.in_game !== false && p.playing !== false)));
    for (const id of Object.keys(since)) if (!quiet.some((p) => p.id === id)) delete since[id];
    for (const p of quiet) since[p.id] = since[p.id] || Date.now();
    now = quiet; show();
  };
  const show = () => draw(Date.now() - last > 9000 ? [] : now.filter((p) => Date.now() - since[p.id] > 4000));   // a quick look at a text doesn't count
  setInterval(show, 1000);                                              // nothing heard for a while: they left the game
  box.addEventListener('click', (ev) => {
    const b = ev.target.closest('button'); if (!b) return;
    if (b.dataset.show) { open = !open; show(); return; }
    b.disabled = true; const id = b.dataset.gone; now = now.filter((p) => p.id !== id); const s = skip; show(); if (s) s(id);
  });
})();
