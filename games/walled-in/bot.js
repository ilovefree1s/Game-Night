/* Walled In: computer players.
   A bot's move is worked out here, on a player's phone, then sent to the server, which checks it
   like any other move. Uses the shared rules in rules.js.

   choose(game, botId, level) -> { kind: 'move', r, c }  or  { kind: 'wall', r, c, o }
     game  = { h: [...], v: [...], pawns: [{ id, r, c, goal, walls, order }] }   (only pawns still playing)
     level = 'easy' | 'medium' | 'hard' */
(function (root) {
  'use strict';
  const R = root.WalledRules;
  const rand = (n) => Math.floor(Math.random() * n);
  const pick = (list) => list[rand(list.length)];
  const EASY_WALL = 0.3;   // how often the easy bot wastes a turn on a wall

  const dist = (g, p) => R.distance(g.h, g.v, p.r, p.c, p.goal);
  const others = (g, id) => g.pawns.filter((p) => p.id !== id);
  const occupied = (g, id) => others(g, id).map((p) => p.r * 9 + p.c);
  const legalMoves = (g, p) => R.moves(g.h, g.v, p.r, p.c, occupied(g, p.id));

  // The position after an action, without touching the original.
  function apply(g, id, act) {
    const pawns = g.pawns.map((p) => (p.id !== id ? p
      : act.kind === 'move' ? { ...p, r: act.r, c: act.c } : { ...p, walls: p.walls - 1 }));
    if (act.kind === 'move') return { h: g.h, v: g.v, pawns };
    const k = act.r * 8 + act.c;
    return { h: act.o === 'h' ? g.h.concat(k) : g.h, v: act.o === 'v' ? g.v.concat(k) : g.v, pawns };
  }

  // Who plays after this pawn.
  function nextPawn(g, id) {
    const order = [...g.pawns].sort((a, b) => a.order - b.order);
    return order[(order.findIndex((p) => p.id === id) + 1) % order.length];
  }

  // How good the position is for one pawn: being closer to home than the nearest rival is good,
  // and spare walls are worth a little. Reaching the goal trumps everything.
  function score(g, id) {
    const me = g.pawns.find((p) => p.id === id);
    const mine = dist(g, me);
    if (mine === 0) return 1000;
    let best = Infinity;
    for (const o of others(g, id)) { const d = dist(g, o); if (d === 0) return -1000; if (d < best) best = d; }
    return (best - mine) + 0.12 * me.walls;
  }

  // Every wall this pawn could legally place that actually lengthens some rival's route.
  function usefulWalls(g, id) {
    const me = g.pawns.find((p) => p.id === id);
    if (me.walls <= 0) return [];
    const before = g.pawns.map((p) => dist(g, p));
    const out = [];
    for (let k = 0; k < 64; k++) {
      for (const o of ['h', 'v']) {
        if (!R.wallFits(g.h, g.v, k, o)) continue;
        const h2 = o === 'h' ? g.h.concat(k) : g.h; const v2 = o === 'v' ? g.v.concat(k) : g.v;
        let ok = true; let hurtsRival = 0; let hurtsMe = 0;
        for (let i = 0; i < g.pawns.length; i++) {
          const p = g.pawns[i]; const d = R.distance(h2, v2, p.r, p.c, p.goal);
          if (d < 0) { ok = false; break; }                       // would seal someone in: not allowed
          if (p.id === id) hurtsMe = d - before[i]; else hurtsRival = Math.max(hurtsRival, d - before[i]);
        }
        if (ok && hurtsRival > 0) out.push({ kind: 'wall', r: Math.floor(k / 8), c: k % 8, o, gain: hurtsRival - hurtsMe });
      }
    }
    return out;
  }

  // Last resort when a pawn is boxed in by other pawns: any wall that is allowed at all.
  function anyWall(g, id) {
    const me = g.pawns.find((p) => p.id === id);
    if (me.walls <= 0) return null;
    for (let k = 0; k < 64; k++) for (const o of ['h', 'v']) if (R.wallLegal(g.h, g.v, k, o, g.pawns)) return { kind: 'wall', r: Math.floor(k / 8), c: k % 8, o };
    return null;
  }

  const moveActs = (g, me) => legalMoves(g, me).map((m) => ({ kind: 'move', r: Math.floor(m / 9), c: m % 9 }));

  // Best single action by looking one step ahead. `wallCost` makes the bot reluctant to spend walls.
  function greedy(g, id, wallCost) {
    const me = g.pawns.find((p) => p.id === id);
    let best = null; let bestScore = -Infinity;
    const acts = moveActs(g, me).concat(usefulWalls(g, id));
    for (const a of acts) {
      const s = score(apply(g, id, a), id) - (a.kind === 'wall' ? wallCost : 0) + Math.random() * 0.01;
      if (s > bestScore) { bestScore = s; best = a; }
    }
    return best;
  }

  function choose(g, id, level) {
    const me = g.pawns.find((p) => p.id === id);
    const moves = moveActs(g, me);
    const strip = (a) => (a && a.kind === 'wall' ? { kind: 'wall', r: a.r, c: a.c, o: a.o } : a);

    // Always take a winning step.
    const win = moves.find((m) => R.atGoal(m.r, m.c, me.goal));
    if (win) return win;

    if (level === 'easy') {
      // Always heads for its goal by the shortest route. What makes it easy: every so often it spends a
      // turn dropping a wall more or less anywhere, which rarely helps it and costs it a step.
      if (me.walls > 0 && Math.random() < EASY_WALL) {
        for (let i = 0; i < 30; i++) {
          const k = rand(64); const o = rand(2) ? 'h' : 'v';
          if (R.wallLegal(g.h, g.v, k, o, g.pawns)) return { kind: 'wall', r: Math.floor(k / 8), c: k % 8, o };
        }
      }
      if (!moves.length) return anyWall(g, id);
      const steps = (m) => { const d = R.distance(g.h, g.v, m.r, m.c, me.goal); return d < 0 ? Infinity : d; };
      const best = Math.min(...moves.map(steps));
      return pick(moves.filter((m) => steps(m) === best));
    }

    if (level === 'medium') return strip(greedy(g, id, 0.6)) || anyWall(g, id);

    // Hard: try each promising action, assume the next player answers with their best move, and pick
    // whatever leaves this bot best off.
    const walls = usefulWalls(g, id).sort((a, b) => b.gain - a.gain).slice(0, 14);
    const acts = moves.concat(walls);
    let best = null; let bestScore = -Infinity;
    for (const a of acts) {
      const g1 = apply(g, id, a);
      let s;
      if (score(g1, id) >= 1000) s = 1000;
      else {
        const foe = nextPawn(g1, id);
        const reply = foe.id === id ? null : greedy(g1, foe.id, 0.3);
        s = score(reply ? apply(g1, foe.id, reply) : g1, id);
      }
      s += (a.kind === 'wall' ? -0.25 : 0) + Math.random() * 0.01;
      if (s > bestScore) { bestScore = s; best = a; }
    }
    return strip(best || greedy(g, id, 0.3)) || anyWall(g, id);
  }

  const api = { choose };
  if (typeof module !== 'undefined' && module.exports) module.exports = api; else root.WalledBot = api;
})(typeof window !== 'undefined' ? window : globalThis);
