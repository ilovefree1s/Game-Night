/* Game Night: JOIN A LOBBY.
   The home screen's JOIN A LOBBY button opens a game with #join on the end of its address. This presses that game's own
   Join button as soon as it finds the open lobby, so nobody has to tap twice. If the lobby has gone by the time the page
   opens, nothing is pressed (it never creates a lobby) and the game's first screen is there as usual. */
(() => {
  'use strict';
  const follow = location.hash === '#follow';      // following the host over from another game (shared/say.js)
  if (location.hash !== '#join' && !follow) return;
  history.replaceState(null, '', location.pathname + location.search);      // a refresh later on must not join again
  const until = Date.now() + (follow ? 20000 : 8000);
  const timer = setInterval(() => {
    const btn = document.querySelector('#main-btn'); const name = document.querySelector('#nick-in');
    if (Date.now() > until) { clearInterval(timer); return; }
    if (!btn || btn.disabled || !/^Join/.test(btn.textContent) || !name || !name.value.trim()) return;
    clearInterval(timer); btn.click();
  }, 80);
})();
