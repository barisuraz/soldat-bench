// A local gauntlet: your bot module against the six anchors, both sides, on the development and
// validation maps, in parallel. It prints each anchor's W-D-L and captures, the league reached
// (Bronze: starter, Silver: stock-aimbot, Gold: fr-nav, Platinum: flagrun-v2, Diamond:
// flagrun-v2-mid, Master: flagrun-v2-max) and a rating on each of the anchors' two scales.
//
//   node modules/gauntlet.mjs bot.wasm --quick     3 maps x both sides an anchor: 36 matches,
//                                                  "beaten" = more wins than losses (provisional)
//   node modules/gauntlet.mjs bot.wasm             up to 12 maps x both sides an anchor, stopped
//                                                  once settled (sign test, p < 0.01): as placement
//   options: --jobs n (matches at once; default cores - 1), --minutes n (default 10),
//            --json out.json (everything, match by match)
// The community placement (modules/place.mjs) is the same with more maps and seeds drawn
// from your module's hash: this is a preview of it, not the official result.
import { readFileSync, writeFileSync } from 'node:fs';
import { ANCHORS, DEV_MAPS, VALID_MAPS, Pool, climb, summarize, table, sha256 } from './ladder.mjs';

const args = process.argv.slice(2);
const opt = (k, d) => { const i = args.indexOf(k); return i >= 0 ? args[i + 1] : d; };
const bot = args.find((a) => a.endsWith('.wasm'));
if (!bot) { console.error('node modules/gauntlet.mjs <bot.wasm> [--quick] [--jobs n] [--minutes n] [--json out.json]'); process.exit(2); }
const quick = args.includes('--quick');
const minutes = +opt('--minutes', 10);
const jobs = +opt('--jobs', 0) || undefined;
const hash = sha256(readFileSync(bot));

const QUICK_MAPS = ['ctf_Guardian', 'ctf_Mint', 'ctf_Arabic'];
const MAPS = quick ? QUICK_MAPS : [...DEV_MAPS, ...VALID_MAPS];
const game = (anchor, k) => ({ map: MAPS[k % MAPS.length], seed: 1 + Math.floor(k / MAPS.length) * 7 + k }); // fixed: the same gauntlet every time

const pool = new Pool(jobs);
const t0 = performance.now();
console.log(`${bot} (${hash.slice(0, 12)}): ${quick ? 'quick' : 'full'} gauntlet, ${pool.jobs} at once, ${minutes} min matches`);
const anchors = await climb({
  bot, game, pairs: quick ? 3 : 3, maxPairs: quick ? 3 : MAPS.length, alpha: quick ? null : 0.01, pool, minutes,
  log: (l) => process.stderr.write(`  ${l}\n`),
});
pool.close();
const s = summarize(anchors);
console.log('');
table(anchors);
console.log('');
console.log(`League: ${s.league}${s.league_anchor ? ` (highest anchor beaten: ${s.league_anchor})` : ' (no anchor beaten)'}${quick ? ' — provisional: 6 matches an anchor' : ''}`);
for (const k of ['bottom', 'top']) {
  const r = s.ratings[k];
  if (!r) continue;
  console.log(`Rating, ${k} scale (${r.zero}): ${r.rating !== null ? `${r.rating} [${r.low}, ${r.high}]` : r.note} over ${r.matches} matches`);
}
if (s.gap) console.log(`Note: ${s.gap}.`);
const errors = Object.values(anchors).flatMap((a) => a.matches.filter((m) => m.error));
if (errors.length) console.log(`${errors.length} matches failed: ${errors[0].error}`);
console.log(`(${((performance.now() - t0) / 1000).toFixed(0)} s)`);
const json = opt('--json', '');
if (json) writeFileSync(json, JSON.stringify({ bot, hash, quick, minutes, maps: MAPS, anchors, ...s, wall_s: Math.round((performance.now() - t0) / 1000) }, null, 1) + '\n');
