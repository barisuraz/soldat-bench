// The arena rating: how strong each community bot is among all the bots, from every match it has
// played, against the house bots and against the other community bots (tools/leaderboard.mjs).
//
// One Bradley–Terry fit (Elo's 400, a draw half a win) over the community bots together, with the
// top scale's house bots pinned where notes/limit.md measured them (flagrun-v2-max = 0,
// flagrun-v2-mid = -171, flagrun-v2 = -444), so a rating means the same as on the house view.
// Two choices keep it a ranking among the bots rather than "who beats flagrun-v2-max best":
//   - a bot's matches against one house bot count at most HOUSE_CAP matches' worth (weighted
//     down, every match alike), so a placement's ~100 matches against one house bot do not drown
//     its matches against the other bots;
//   - every pairing that has played gets one more draw (PRIOR_DRAWS), which keeps a sweep finite
//     and pulls a pairing with few matches towards even.
// The bottom scale's house bots are not in it (that scale is not joined to the top one).
// Matches between two bots of the same author do not count.
// Uncertainty: the inverse of the likelihood's curvature at the fit (Newton's method), which
// gives each bot's 95 % interval and, for two bots, whether their difference is clear of zero.
export const PINNED = { 'flagrun-v2-max': 0, 'flagrun-v2-mid': -171, 'flagrun-v2': -444 };
export const HOUSE_CAP = 32;
export const PRIOR_DRAWS = 1;
const C = Math.LN10 / 400;
const sig = (x) => 1 / (1 + Math.exp(-x));

// bots: [{id, login, house: {name: {w, d, l}}}]; h2h: [{a, b, w, d, l}] (a's results; ids)
// Returns {rating: {id: r}, cov: [[...]], index: {id: i}}
export function fit(bots, h2h) {
  const n = bots.length, index = Object.fromEntries(bots.map((b, i) => [b.id, i]));
  // the pairings: [i, j or null, pinned rating of j, s (i's score), m (matches), weight]
  const P = [];
  for (const b of bots) for (const [name, t] of Object.entries(b.house || {})) {
    if (!(name in PINNED)) continue;
    const m = t.w + t.d + t.l; if (!m) continue;
    const wgt = Math.min(1, HOUSE_CAP / m);
    P.push([index[b.id], null, PINNED[name], (t.w + t.d / 2) * wgt + PRIOR_DRAWS / 2, m * wgt + PRIOR_DRAWS]);
  }
  for (const h of h2h) {
    const i = index[h.a], j = index[h.b];
    if (i === undefined || j === undefined || i === j) continue;
    const m = h.w + h.d + h.l; if (!m) continue;
    P.push([i, j, 0, h.w + h.d / 2 + PRIOR_DRAWS / 2, m + PRIOR_DRAWS]);
  }
  const x = new Array(n).fill(0);   // ratings in natural units (r * C)
  let H = null;
  for (let it = 0; it < 100; it++) {
    const g = new Array(n).fill(0);
    H = Array.from({ length: n }, () => new Array(n).fill(0));   // minus the Hessian
    for (const [i, j, pin, s, m] of P) {
      const p = sig(x[i] - (j === null ? pin * C : x[j])), v = m * p * (1 - p);
      g[i] += s - m * p; H[i][i] += v;
      if (j !== null) { g[j] -= s - m * p; H[j][j] += v; H[i][j] -= v; H[j][i] -= v; }
    }
    const step = solve(H, g);
    let big = 0;
    for (let k = 0; k < n; k++) { const s = Math.max(-2, Math.min(2, step[k])); x[k] += s; big = Math.max(big, Math.abs(s)); }
    if (big < 1e-10) break;
  }
  const inv = invert(H);
  const rating = {}, cov = inv.map((row) => row.map((v) => v / C / C));
  for (const b of bots) rating[b.id] = x[index[b.id]] / C;
  return { rating, cov, index };
}

// The board's order and what it can tell apart: sorted by rating, each bot's 95 % interval, and
// for each pair of neighbours whether the difference is clear (|ri - rj| >= 1.96 SE). Bots in a
// run of neighbours not told apart share a rank range ("1–2").
export function board(bots, h2h) {
  if (!bots.length) return [];
  const { rating, cov, index } = fit(bots, h2h);
  const rows = bots.map((b) => {
    const i = index[b.id], se = Math.sqrt(Math.max(0, cov[i][i]));
    return { id: b.id, rating: Math.round(rating[b.id]), low: Math.round(rating[b.id] - 1.96 * se), high: Math.round(rating[b.id] + 1.96 * se), r: rating[b.id], i };
  }).sort((p, q) => q.r - p.r);
  rows.forEach((row, k) => {
    row.rank = k + 1;
    const nx = rows[k + 1];
    if (nx) {
      const se = Math.sqrt(Math.max(0, cov[row.i][row.i] + cov[nx.i][nx.i] - 2 * cov[row.i][nx.i]));
      row.clear_of_next = Math.abs(row.r - nx.r) >= 1.96 * se;
    }
  });
  for (let k = 0; k < rows.length;) {
    let e = k; while (e + 1 < rows.length && !rows[e].clear_of_next) e++;
    for (let q = k; q <= e; q++) rows[q].ranks = k === e ? `${k + 1}` : `${k + 1}–${e + 1}`;
    k = e + 1;
  }
  return rows.map(({ r, i, ...row }) => row);
}

function solve(A, b) {
  const n = b.length, M = A.map((row, i) => [...row, b[i]]);
  for (let c = 0; c < n; c++) {
    let p = c; for (let r = c + 1; r < n; r++) if (Math.abs(M[r][c]) > Math.abs(M[p][c])) p = r;
    [M[c], M[p]] = [M[p], M[c]];
    for (let r = 0; r < n; r++) if (r !== c) { const f = M[r][c] / M[c][c]; for (let k = c; k <= n; k++) M[r][k] -= f * M[c][k]; }
  }
  return M.map((row, i) => row[n] / row[i]);
}
function invert(A) {
  const n = A.length;
  return Array.from({ length: n }, (_, k) => solve(A, A.map((_, i) => (i === k ? 1 : 0)))).map((col, k, cols) => cols.map((c) => c[k]));
}
