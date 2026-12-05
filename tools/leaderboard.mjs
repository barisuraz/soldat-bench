// The community leaderboard from the placements and the head-to-heads (CI, after a merge or a
// head-to-head run):
//
//   node tools/leaderboard.mjs <published dir> [--repo owner/soldat-bench]
//
// Reads <published>/results/<login>/<name>.json (runner/place.mjs results, with `meta` added by
// CI: commit, bot.toml's fields) and <published>/matches.jsonl (runner/h2h.mjs: the community
// bots' matches against each other), and writes <published>/leaderboard.json:
//   bots     ordered by the arena rating (tools/arena.mjs: among all the bots), each with `house`,
//            its placement's rating on the house bots' scales alone (the "vs house" view);
//   pairings each pair of community bots' record against each other.
// A head-to-head match counts only while both bots are the modules it was played with (their
// hashes), and only a full-length one between two different authors; a repeat counts once.
import { readFileSync, readdirSync, writeFileSync, existsSync } from 'node:fs';
import { join } from 'node:path';
import { board, HOUSE_CAP, PRIOR_DRAWS } from './arena.mjs';

const [dir] = process.argv.slice(2);
const args = process.argv.slice(2);
const repo = (() => { const i = args.indexOf('--repo'); return i >= 0 ? args[i + 1] : ''; })();
if (!dir) { console.error('node tools/leaderboard.mjs <published dir> [--repo owner/name]'); process.exit(2); }
const rows = [];
const res = join(dir, 'results');
if (existsSync(res)) for (const login of readdirSync(res)) for (const f of readdirSync(join(res, login))) {
  if (!f.endsWith('.json')) continue;
  const r = JSON.parse(readFileSync(join(res, login, f), 'utf8'));
  const m = r.meta || {};
  const top = r.ratings?.top, bottom = r.ratings?.bottom;
  // the scale a bot is placed on: the top one once it is above flagrun-v2's reach, else the bottom one
  const onTop = top && top.rating !== null && top.rating !== undefined;
  rows.push({
    login, name: f.replace(/\.json$/, ''),
    description: m.description ?? '', model: m.model ?? '', based_on: m.based_on ?? '',
    scale: onTop ? 'top' : 'bottom',
    rating: onTop ? top.rating : (bottom?.rating ?? null),
    low: onTop ? top.low : bottom?.low, high: onTop ? top.high : bottom?.high,
    matches: r.matches, placed: r.date, commit: m.commit ?? '',
    id: `${login}/${f.replace(/\.json$/, '')}`, hash: r.hash, anchors: Object.fromEntries(Object.entries(r.anchors || {}).map(([k, t]) => [k, { w: t.w, d: t.d, l: t.l }])),
    module: `modules/${login}/${f.replace(/\.json$/, '.wasm')}`,
    source: repo && m.commit ? `https://github.com/${repo}/tree/${m.commit}/bots/${login}/${f.replace(/\.json$/, '')}` : '',
  });
}
const key = (r) => [r.scale === 'top' ? 0 : 1, -(r.rating ?? -1e9)];
rows.sort((a, b) => { const x = key(a), y = key(b); for (let i = 0; i < x.length; i++) if (x[i] !== y[i]) return x[i] - y[i]; return 0; });
rows.forEach((r, i) => { r.rank = i + 1; });

// the head-to-heads that still count
const cur = new Map(rows.map((r) => [`${r.login}/${r.name}`, r]));
const seen = new Set(), pairs = new Map();
const ledger = join(dir, 'matches.jsonl');
if (existsSync(ledger)) for (const line of readFileSync(ledger, 'utf8').split('\n')) {
  if (!line.trim()) continue;
  const m = JSON.parse(line), A = cur.get(m.a), B = cur.get(m.b);
  if (m.error || m.minutes !== 10 || !A || !B || A.login === B.login || A.hash !== m.a_hash || B.hash !== m.b_hash) continue;
  const k = `${m.a_hash}:${m.b_hash}:${m.map}:${m.seed}`;
  if (seen.has(k)) continue;
  seen.add(k);
  const [x, y] = [m.a, m.b].sort(), flip = x !== m.a;
  const p = pairs.get(`${x} ${y}`) || { a: x, b: y, w: 0, d: 0, l: 0, caps: 0, opp_caps: 0 };
  const ca = flip ? m.b_caps : m.a_caps, cb = flip ? m.a_caps : m.b_caps;
  if (ca > cb) p.w++; else if (ca < cb) p.l++; else p.d++;
  p.caps += ca; p.opp_caps += cb;
  pairs.set(`${x} ${y}`, p);
}
const pairings = [...pairs.values()];

// the arena rating: bots with a match against the top scale or another bot
const fitted = rows.filter((r) => Object.keys(r.anchors).some((n) => n.startsWith('flagrun-v2')) || pairings.some((p) => p.a === r.id || p.b === r.id));
const arena = new Map(board(fitted.map((r) => ({ id: r.id, login: r.login, house: r.anchors })), pairings).map((a) => [a.id, a]));
const bots = rows.map((r) => {
  const a = arena.get(r.id), h2h = pairings.filter((p) => p.a === r.id || p.b === r.id).reduce((n, p) => n + p.w + p.d + p.l, 0);
  const { id, hash, anchors, rating, low, high, scale, rank, matches, ...rest } = r;
  return {
    ...rest,
    scale: a ? 'top' : scale, rating: a ? a.rating : null, low: a?.low ?? null, high: a?.high ?? null,
    ranks: a?.ranks ?? null, clear_of_next: a?.clear_of_next ?? null,
    matches: matches + h2h, h2h_matches: h2h,
    house: { scale, rating, low, high, rank, matches },
  };
});
bots.sort((x, y) => (y.rating ?? -1e9) - (x.rating ?? -1e9) || x.house.rank - y.house.rank);
bots.forEach((b, i) => { b.rank = i + 1; });
const out = {
  kind: 'soldat-bench-community', version: 2, updated: new Date().toISOString(), repo,
  arena: `among all the bots: one Bradley-Terry fit over every bot's matches against the house bots and against each other, flagrun-v2-max = 0, flagrun-v2-mid = -171, flagrun-v2 = -444 pinned; a bot's matches against one house bot count at most ${HOUSE_CAP} matches' worth, every pairing gets ${PRIOR_DRAWS} more draw; same-author matches do not count; bots in a run of neighbours not told apart (95 %) share a rank range`,
  scales: {
    top: 'flagrun-v2-max = 0, flagrun-v2-mid = -171, flagrun-v2 = -444',
    bottom: 'stock-aimbot = 0, fr-nav = +314, starter = -232',
    note: 'house view: the two scales are not joined; a bot is shown on the top scale once it has a rating there',
  },
  bots,
  pairings,
};
writeFileSync(join(dir, 'leaderboard.json'), JSON.stringify(out, null, 1) + '\n');
console.log(`leaderboard: ${bots.length} bots, ${pairings.length} pairings`);
