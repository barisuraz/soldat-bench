// The community placement of a submitted bot module (ours, for the leaderboard; not in the kit):
// the six anchors, both sides, on the ladder's maps (development, validation and the rest of the
// pool; never the held-back maps), the maps' order and the seeds drawn from the module's hash so
// that nobody can tune to them (with --draw, from a value fixed after the submission), the
// anchors chosen as the bot's estimate moves (ladder.mjs adapt()). Writes a JSON result.
//
//   node runner/place.mjs <submission.wasm> [--out result.json] [--jobs n] [--budget 128]
//                          [--round 4] [--stop 50] [--minutes 10]
//
// The rule: rounds of `round` pairs (a pair: one map and seed, the bot as alpha and as bravo),
// the first against flagrun-v2, each next one against the anchor nearest the bot's estimate
// (the one above after a run of wins, below after a run of losses), until `budget` matches are
// played or the 95 % interval on the bot's scale is within ±`stop`; then one pair against each
// anchor not played. Verdicts from the ratings: an anchor is beaten when the bot's interval at
// two-sided 0.002 lies above it, lost when below; those under the highest beaten count as beaten
// and those over the lowest lost as lost, unless the bot's record against one says otherwise
// (`surprises`).
// League: the highest anchor beaten (Bronze starter, Silver stock-aimbot, Gold fr-nav, Platinum
// flagrun-v2, Diamond flagrun-v2-mid, Master flagrun-v2-max).
// Rating: maximum likelihood on each of the two scales of notes/limit.md, separately:
//   top scale     flagrun-v2-max = 0, flagrun-v2-mid = -171, flagrun-v2 = -444
//   bottom scale  stock-aimbot = 0, fr-nav = +314, starter = -232
// The scales are not joined: flagrun-v2 swept fr-nav 36-0-0, so the distance between them
// is unmeasured, and a bot between them gets no rating that places it in that gap (a gap is
// assumed only to choose the next anchor).
import { readFileSync, writeFileSync } from 'node:fs';
import { basename } from 'node:path';
import { ANCHORS, DEV_MAPS, VALID_MAPS, REST_MAPS, Pool, adapt, ROUTE_GAP, VERDICT_DELTA, summarize, table, sha256, draw } from './ladder.mjs';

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
const budget = +opt('--budget', 128), round = +opt('--round', 4), stop = +opt('--stop', 50), minutes = +opt('--minutes', 10);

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
pool.close();
const s = summarize(anchors);
table(anchors, (l) => console.error(l));
const result = {
  kind: 'placement', version: 1, file: basename(bot), hash, date: new Date().toISOString(),
  rule: {
    kind: 'adaptive', drawn_from: opt('--draw', '') || 'the module hash', maps: MAPS, round_pairs: round, budget, stop_within: stop, minutes, sides: 'both, per pair',
    choice: `first flagrun-v2, then the anchor nearest the estimate (the scales routed as one, ${ROUTE_GAP} apart); then one pair against each anchor not played`,
    verdicts: `from each scale's rating: beaten when the interval at a likelihood ratio of ${VERDICT_DELTA} (two-sided 0.002) lies above the anchor, lost when below`,
  },
  anchors, league: s.league, league_anchor: s.league_anchor,
  ratings: s.ratings,
  scales: {
    top: 'flagrun-v2-max = 0, flagrun-v2-mid = -171, flagrun-v2 = -444 (notes/limit.md, 1,152 matches)',
    bottom: 'stock-aimbot = 0, fr-nav = +314, starter = -232 (notes/limit.md, 324 matches)',
    gap: 'the two scales are not joined: flagrun-v2 swept fr-nav 36-0-0, so their distance is unmeasured; a rating on one scale is not comparable with one on the other',
  },
  gap: s.gap,
  surprises,
  matches: Object.values(anchors).reduce((n, a) => n + a.matches.length, 0),
  wall_s: Math.round((performance.now() - t0) / 1000),
};
const out = opt('--out', '');
if (out) writeFileSync(out, JSON.stringify(result, null, 1) + '\n');
console.log(JSON.stringify({ league: result.league, ratings: result.ratings, gap: result.gap, matches: result.matches, wall_s: result.wall_s }));
