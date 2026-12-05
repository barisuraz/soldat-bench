// The community placement of a submitted bot module (ours, for the leaderboard; not in the kit):
// the six anchors, both sides, on the ladder's maps (development, validation and the rest of the
// pool; never the held-back maps), the maps' order and the seeds drawn from the module's hash so
// that nobody can tune to them (with --draw, from a value fixed after the submission), the
// anchors chosen as the bot's estimate moves (ladder.mjs adapt()). Writes a JSON result.
//
//   node runner/place.mjs <submission.wasm> [--out result.json] [--jobs n] [--budget 64]
//                          [--round 4] [--stop 50] [--minutes 10]
//                          [--field <published dir> --name login/name [--ledger file]
//                           [--field-matches 96] [--field-max 48] [--field-bots 6]]
//
// Two phases. The house phase, below, gives the bot's rating against the house bots (the board's
// "vs house" view). The field phase (with --field) then plays the other community bots placed in
// <published dir> (their modules and results; not the bot's own author's): `field-matches`
// matches split evenly over at most `field-bots` of them, at most `field-max` against one, each a
// head-to-head (runner/h2h.mjs) appended to the ledger (default <published dir>/matches.jsonl),
// which the board's arena rating reads. With more bots than that: the board's number 1, the two
// just above the bot's house rating and the two just below, and one drawn; then the nearest.
//
// The rule: rounds of `round` pairs (a pair: one map and seed, the bot as alpha and as bravo),
// the first against flagrun-v2, each next one against an anchor next to the bot's estimate
// (the one above after a run of wins, below after a run of losses), until `budget` matches are
// played or the 95 % interval on the bot's scale is within ±`stop`; then one pair against each
// anchor not played (a check: one that goes far against the estimate is listed in `surprises`).
// The result is the rating, with no league and no verdicts against single anchors.
// Rating: maximum likelihood on each of the two scales of notes/limit.md, separately:
//   top scale     flagrun-v2-max = 0, flagrun-v2-mid = -171, flagrun-v2 = -444
//   bottom scale  stock-aimbot = 0, fr-nav = +314, starter = -232
// The scales are not joined: flagrun-v2 swept fr-nav 36-0-0, so the distance between them
// is unmeasured, and a bot between them gets no rating that places it in that gap (a gap is
// assumed only to choose the next anchor).
import { readFileSync, writeFileSync, existsSync, readdirSync } from 'node:fs';
import { basename, join } from 'node:path';
import { ANCHORS, DEV_MAPS, VALID_MAPS, REST_MAPS, Pool, adapt, ROUTE_GAP, SURPRISE, ratings, table, sha256, draw } from './ladder.mjs';
import { headToHead } from './h2h.mjs';

const args = process.argv.slice(2);
const opt = (k, d) => { const i = args.indexOf(k); return i >= 0 ? args[i + 1] : d; };
const bot = args.find((a) => a.endsWith('.wasm'));
if (!bot) { console.error('node runner/place.mjs <submission.wasm> [--out result.json] [--jobs n] [--budget 128] [--round 4] [--stop 50]'); process.exit(2); }
const bytes = readFileSync(bot);
const hash = sha256(bytes);
// --draw <text>: the maps' order and the seeds come from this (Soldat Bench: the merge commit, which
// the author cannot know before the merge) rather than the module's own hash (which they can)
const drawFrom = opt('--draw', '') ? sha256(Buffer.from(opt('--draw', ''))) : hash;
const MAPS = [...DEV_MAPS, ...VALID_MAPS, ...REST_MAPS];
const budget = +opt('--budget', 64), round = +opt('--round', 4), stop = +opt('--stop', 50), minutes = +opt('--minutes', 10);

// each anchor's own order of the maps (a shuffle by the hash), and a seed for each pair
const order = {};
for (const a of ANCHORS) {
  const m = MAPS.map((x, i) => [draw(drawFrom, `${a.name}:map:${i}`), x]).sort((p, q) => p[0] - q[0]).map((p) => p[1]);
  order[a.name] = m;
}
const game = (anchor, k) => ({ map: order[anchor][k % MAPS.length], seed: 1 + (draw(drawFrom, `${anchor}:seed:${k}`) % 1000000) });

const pool = new Pool(+opt('--jobs', 0) || undefined);
const t0 = performance.now();
console.error(`placing ${bot} (${hash.slice(0, 12)}), ${pool.jobs} at once`);
const { anchors, surprises } = await adapt({ bot, game, pairs: round, budget, stop, pool, minutes, log: (l) => console.error('  ' + l) });
const s = ratings(anchors);
table(anchors, (l) => console.error(l));

// the field phase
const fieldDir = opt('--field', ''), me = opt('--name', '');
const fieldMatches = +opt('--field-matches', 96), fieldMax = +opt('--field-max', 48), fieldBots = +opt('--field-bots', 6);
let field = null;
if (fieldDir) {
  if (!/^[^/]+\/[^/]+$/.test(me)) { console.error('--field needs --name login/name'); process.exit(2); }
  const ledger = opt('--ledger', join(fieldDir, 'matches.jsonl'));
  const est = s.ratings.top?.rating ?? s.ratings.top?.above ?? -1e4;
  const opponents = chooseField(fieldDir, me, est);
  const per = Math.min(Math.floor(fieldMax / 2), Math.floor(fieldMatches / 2 / Math.max(1, opponents.length)));
  field = { draw: `${opt('--draw', '') || hash}:field`, pairs_each: per, opponents: [] };
  for (const o of opponents) console.error(`field: ${me} vs ${o.id} (${o.rating ?? 'unrated'}), ${per} pairs`);
  const ts = await Promise.all(opponents.map((o) => headToHead({ a: bot, b: o.module, names: [me, o.id], drawText: field.draw, pairs: per, pool, ledger, minutes, log: (l) => console.error('  ' + l) })));
  opponents.forEach((o, k) => {
    const t = ts[k];
    field.opponents.push({ bot: o.id, hash: o.hash, w: t.w, d: t.d, l: t.l, caps: t.caps, opp_caps: t.opp_caps, errors: t.errors });
    console.error(`field: ${me} vs ${o.id}: ${t.w}-${t.d}-${t.l} (caps ${t.caps}:${t.opp_caps})`);
  });
}
pool.close();
const result = {
  kind: 'placement', version: 1, file: basename(bot), hash, date: new Date().toISOString(),
  rule: {
    kind: 'adaptive', drawn_from: opt('--draw', '') || 'the module hash', maps: MAPS, round_pairs: round, budget, stop_within: stop, minutes, sides: 'both, per pair',
    choice: `first flagrun-v2, then the two anchors either side of the estimate in turn, the one with fewer matches first (the scales routed as one, ${ROUTE_GAP} apart); then one pair against each anchor not played`,
    field: 'with --field: the other community bots, not its author\'s, at most 6 (the board\'s number 1, two just above and two just below its house rating, one drawn, then the nearest), 96 matches split evenly, at most 48 against one; head-to-heads in the ledger',
    surprises: `a check pair lost to an anchor over ${SURPRISE} below the estimate, or won against one over ${SURPRISE} above it`,
  },
  anchors,
  ratings: s.ratings,
  scales: {
    top: 'flagrun-v2-max = 0, flagrun-v2-mid = -171, flagrun-v2 = -444 (notes/limit.md, 1,152 matches)',
    bottom: 'stock-aimbot = 0, fr-nav = +314, starter = -232 (notes/limit.md, 324 matches)',
    gap: 'the two scales are not joined: flagrun-v2 swept fr-nav 36-0-0, so their distance is unmeasured; a rating on one scale is not comparable with one on the other',
  },
  gap: s.gap,
  surprises,
  field,
  matches: Object.values(anchors).reduce((n, a) => n + a.matches.length, 0),
  wall_s: Math.round((performance.now() - t0) / 1000),
};
const out = opt('--out', '');
if (out) writeFileSync(out, JSON.stringify(result, null, 1) + '\n');
console.log(JSON.stringify({ ratings: result.ratings, gap: result.gap, matches: result.matches, field: field?.opponents, wall_s: result.wall_s }));

// The community bots this one plays: placed (a module and a result of the same hash), not its own
// author's; their strength from the board (the arena rating), else their placement.
function chooseField(dir, me, est) {
  const board = existsSync(join(dir, 'leaderboard.json')) ? JSON.parse(readFileSync(join(dir, 'leaderboard.json'), 'utf8')) : { bots: [] };
  const arena = new Map((board.bots || []).map((b) => [`${b.login}/${b.name}`, b.rating]));
  const all = [], res = join(dir, 'results');
  if (existsSync(res)) for (const login of readdirSync(res)) for (const f of readdirSync(join(res, login))) {
    if (!f.endsWith('.json')) continue;
    const id = `${login}/${f.slice(0, -5)}`, module = join(dir, 'modules', login, f.replace(/\.json$/, '.wasm'));
    if (id === me || login === me.split('/')[0] || !existsSync(module)) continue;
    const r = JSON.parse(readFileSync(join(res, login, f), 'utf8'));
    const h = sha256(readFileSync(module));
    if (r.hash !== h) continue;
    all.push({ id, module, hash: h, rating: arena.get(id) ?? r.ratings?.top?.rating ?? null });
  }
  const val = (o) => o.rating ?? -1e4;
  all.sort((x, y) => val(y) - val(x) || (x.id < y.id ? -1 : 1));
  if (all.length <= fieldBots) return all;
  const pick = new Set([all[0]]);
  const above = all.filter((o) => val(o) >= est).slice(-2), below = all.filter((o) => val(o) < est).slice(0, 2);
  for (const o of [...above, ...below]) if (pick.size < fieldBots) pick.add(o);
  const rest = all.filter((o) => !pick.has(o));
  if (rest.length && pick.size < fieldBots) pick.add(rest[draw(drawFrom, 'field:pick') % rest.length]);
  for (const o of [...all].sort((x, y) => Math.abs(val(x) - est) - Math.abs(val(y) - est))) if (pick.size < fieldBots) pick.add(o);
  return [...pick].sort((x, y) => val(y) - val(x));
}
