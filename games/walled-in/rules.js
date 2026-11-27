/* Walled In: board rules, mirrored from the database so the phone can show legal moves and
   wall previews instantly. The server re-checks everything; this file is only for feedback.
   Cells are r * 9 + c (row 0 at the top). Wall corners are r * 8 + c on the 8x8 inner grid. */
(function (root) {
  'use strict';
  const DR = [-1, 1, 0, 0];
  const DC = [0, 0, -1, 1];

  // Can a pawn step between two neighbouring cells?
  function open(h, v, r1, c1, r2, c2) {
    if (r2 < 0 || r2 > 8 || c2 < 0 || c2 > 8) return false;
    if (c1 === c2 && Math.abs(r1 - r2) === 1) {
      const r = Math.min(r1, r2);
      return !((c1 <= 7 && h.includes(r * 8 + c1)) || (c1 >= 1 && h.includes(r * 8 + c1 - 1)));
    }
    if (r1 === r2 && Math.abs(c1 - c2) === 1) {
      const c = Math.min(c1, c2);
      return !((r1 <= 7 && v.includes(r1 * 8 + c)) || (r1 >= 1 && v.includes((r1 - 1) * 8 + c)));
    }
    return false;
  }

  const atGoal = (r, c, goal) => (goal === 'r0' && r === 0) || (goal === 'r8' && r === 8) || (goal === 'c0' && c === 0) || (goal === 'c8' && c === 8);

  // Shortest number of steps to the goal line, or -1 if it is walled off. Other pawns are ignored.
  function distance(h, v, r0, c0, goal) {
    const dist = new Array(81).fill(-1);
    const queue = [r0 * 9 + c0];
    dist[queue[0]] = 0;
    for (let i = 0; i < queue.length; i++) {
      const r = Math.floor(queue[i] / 9); const c = queue[i] % 9;
      if (atGoal(r, c, goal)) return dist[queue[i]];
      for (let d = 0; d < 4; d++) {
        const nr = r + DR[d]; const nc = c + DC[d];
        if (open(h, v, r, c, nr, nc) && dist[nr * 9 + nc] < 0) { dist[nr * 9 + nc] = dist[queue[i]] + 1; queue.push(nr * 9 + nc); }
      }
    }
    return -1;
  }
  const hasPath = (h, v, r, c, goal) => distance(h, v, r, c, goal) >= 0;

  // Every cell a pawn at (r, c) may move to; `occupied` lists the other pawns' cells.
  function moves(h, v, r, c, occupied) {
    const res = [];
    for (let d = 0; d < 4; d++) {
      const nr = r + DR[d]; const nc = c + DC[d];
      if (!open(h, v, r, c, nr, nc)) continue;
      if (!occupied.includes(nr * 9 + nc)) { res.push(nr * 9 + nc); continue; }
      const jr = nr + DR[d]; const jc = nc + DC[d];
      if (open(h, v, nr, nc, jr, jc) && !occupied.includes(jr * 9 + jc)) { res.push(jr * 9 + jc); continue; }
      for (let p = 0; p < 4; p++) {
        if ((DR[p] === 0) === (DR[d] === 0)) continue;
        const sr = nr + DR[p]; const sc = nc + DC[p];
        if (open(h, v, nr, nc, sr, sc) && !occupied.includes(sr * 9 + sc) && !res.includes(sr * 9 + sc)) res.push(sr * 9 + sc);
      }
    }
    return res;
  }

  // Does a wall physically fit (no overlap, no crossing)?
  function wallFits(h, v, k, o) {
    const r = Math.floor(k / 8); const c = k % 8;
    if (r < 0 || r > 7 || c < 0 || c > 7 || h.includes(k) || v.includes(k)) return false;
    if (o === 'h') return !((c > 0 && h.includes(k - 1)) || (c < 7 && h.includes(k + 1)));
    return !((r > 0 && v.includes(k - 8)) || (r < 7 && v.includes(k + 8)));
  }

  // Fits, and still leaves every pawn a route to its goal. pawns: [{ r, c, goal }]
  function wallLegal(h, v, k, o, pawns) {
    if (!wallFits(h, v, k, o)) return false;
    const h2 = o === 'h' ? h.concat(k) : h; const v2 = o === 'v' ? v.concat(k) : v;
    return pawns.every((p) => hasPath(h2, v2, p.r, p.c, p.goal));
  }

  const api = { open, distance, hasPath, moves, wallFits, wallLegal, atGoal };
  if (typeof module !== 'undefined' && module.exports) module.exports = api; else root.WalledRules = api;
})(typeof window !== 'undefined' ? window : globalThis);
