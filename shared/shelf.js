/* Game Night: the shelf look on each game's first screen and lobby.
   GNBox() is this game's own box, standing on a shelf (pictures in shared/boxes/, cut from the home screen's shelf).
   While a game is on its first screen or in its lobby, the page wears the "shelf" class and shared/shelf.css dresses it in wood
   and gold. Once a game starts the class comes off and the game's own look takes over,
   except in the games listed in TABLE: those get the "table" class, and shared/table.css lays them out as cards on the same wood. */
(() => {
  'use strict';
  const GAMES = { 'over-or-under': ['Over or Under', '3–20'], 'full-moon': ['Full Moon', '5–16'], 'fake-it': ['Fake It', '3–12'], 'short-fuse': ['Short Fuse', '2–12'], 'wrong-question': ['Wrong Question', '3–12'],
    'clue-crew': ['Clue Crew', '3–10'], 'link-up': ['Word Link', '1–16'], 'snap-answer': ['Snap Answer', '2–12'], 'in-sync': ['One Mind', '2–8'], 'dial-it-in': ['Dial It In', '3–12'], 'who-said-it': ['Who Said It', '3–12'],
    'tall-tale': ['Tall Tale', '3–12'], 'walled-in': ['Walled In', '2–4'], 'dragons-path': ['Dragon’s Path', '2–8'], 'station-zero': ['Station Zero', '1–4'], auction: ['82-0 Auction', '2–4'], football: ['17-0 Auction', '2–4'], 'draw-n-guess': ['Draw N Guess', '2–12'], 'photo-finish': ['Photo Finish', '2–12'], 'loose-screw': ['Loose Screw', '2–10'], scrambled: ['Scrambled', '1–12'], ballgle: ['Ballgle', '1–12'], 'sticky-fingers': ['Sticky Fingers', '2–8'], 'fill-it-in': ['Fill It In', '2–10'], 'split-keys': ['Split Keys', '2–8'], 'dead-weight': ['Dead Weight', '3–10'], euchre: ['Euchre', '1–4'], blockheads: ['Blockheads', '1–12'] };
  const TABLE = ['fake-it', 'wrong-question', 'who-said-it', 'tall-tale',
    'over-or-under', 'snap-answer', 'clue-crew', 'link-up', 'in-sync', 'draw-n-guess', 'photo-finish', 'loose-screw', 'scrambled', 'ballgle', 'sticky-fingers', 'fill-it-in', 'split-keys', 'dead-weight', 'euchre', 'walled-in', 'blockheads'];          // games whose playing screens wear the "cards on the table" look (shared/table.css)
  const slug = location.pathname.replace(/index\.html$/, '').split('/').filter(Boolean).pop(); const [name, players] = GAMES[slug] || ['', ''];
  const base = document.currentScript.src.replace(/shelf\.js.*$/, '');
  window.GNBox = () => `<div class="gn-box"><h1><img src="${base}boxes/${slug}.webp" alt="${name}" width="1100" height="371"><b aria-label="${players} players">${players}</b></h1></div>`;

  // The strip at the top of the phone matches whichever look is on.
  const meta = document.querySelector('meta[name="theme-color"]'); const own = meta && meta.content;
  const dress = () => {
    const phase = document.body.dataset.phase; if (!phase) return;
    const on = ['menu', 'lobby'].includes(phase); const table = !on && TABLE.includes(slug); const cl = document.body.classList;
    if (cl.contains('shelf') !== on) cl.toggle('shelf', on);
    if (cl.contains('table') !== table) cl.toggle('table', table);
    if (meta) meta.content = on || table ? '#2f170b' : own;
  };
  new MutationObserver(dress).observe(document.body, { attributes: true, attributeFilter: ['data-phase'] });
  dress();
})();
