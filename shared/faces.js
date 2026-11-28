/* Hamilton Game Night: profile pictures.
   You pick your picture in Settings on the home screen. Picking one also sets your name, and every game
   shows the picture next to that name, on everyone's phone. No database changes: the picture goes with the name.

   To add someone: drop a square photo in shared/faces/ and add a line below. */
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
  const list = PEOPLE.map((p) => ({ name: p.name, src: p.file ? base + 'faces/' + p.file : '' }));
  const byName = {};
  for (const p of list) byName[p.name.toLowerCase()] = p;
  const find = (name) => byName[String(name || '').replace(/^🤖\s*/, '').replace(/\s*\(you\)\s*$/i, '').trim().toLowerCase()] || null;

  const css = document.createElement('style');
  css.textContent = `.gn-face { display: inline-block; width: 1.75em; height: 1.75em; border-radius: 50%; object-fit: cover; vertical-align: middle;
    margin: -0.3em 0.45em -0.2em 0; border: 2px solid #fff; box-shadow: 0 0 8px rgba(255, 255, 255, 0.55); flex: none; }`;
  document.head.appendChild(css);

  // Wherever a game prints a player's name, put their picture in front of it.
  const SPOTS = '.who, .name, .playing-as b, .pl span:last-child, .hello b';
  function decorate(root) {
    if (!root.querySelectorAll) return;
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
      location.href = home + '?settings=1' + (who ? '&p=' + who : '');
    }, true);
  }

  window.GNFaces = { list, find };
})();
