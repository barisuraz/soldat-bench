// A head-to-head between two community bots, for the arena rating (tools/leaderboard.mjs): `pairs`
// pairs (a pair: one map and seed, each bot as alpha once), both bots metered and untrusted, the
// maps' order and the seeds drawn from --draw (CI: the run's commit and the two bots), on the
// ladder's maps. Each match is appended as one line to the ledger (`published`'s matches.jsonl),
// with both modules' hashes: the board counts a match only while both bots are still those modules.
//
//   node runner/h2h.mjs <a.wasm> <b.wasm> --names login/a login/b --draw <text> --pairs 32
//                       [--ledger matches.jsonl] [--jobs n] [--minutes 10]
import { readFileSync, appendFileSync } from 'node:fs';
import { DEV_MAPS, VALID_MAPS, REST_MAPS, Pool, sha256, draw } from './ladder.mjs';

const args = process.argv.slice(2);
const opt = (k, d) => { const i = args.indexOf(k); return i >= 0 ? args[i + 1] : d; };
const [a, b] = args.filter((x) => x.endsWith('.wasm'));
const names = (() => { const i = args.indexOf('--names'); return i >= 0 ? [args[i + 1], args[i + 2]] : []; })();
const drawText = opt('--draw', '');
if (!a || !b || names.length !== 2 || !drawText) {
  console.error('node runner/h2h.mjs <a.wasm> <b.wasm> --names login/a login/b --draw <text> [--pairs 32] [--ledger matches.jsonl] [--jobs n]');
  process.exit(2);
}
if (names[0].split('/')[0] === names[1].split('/')[0]) { console.error('h2h: the two bots have the same author; their matches would not count'); process.exit(2); }
const pairs = +opt('--pairs', 32), minutes = +opt('--minutes', 10), ledger = opt('--ledger', 'matches.jsonl');
const hash = { [a]: sha256(readFileSync(a)), [b]: sha256(readFileSync(b)) };
const name = { [a]: names[0], [b]: names[1] };

// the draw does not depend on which bot is named first
const d = sha256(Buffer.from(`${drawText}:${[...names].sort().join(' ')}`));
const MAPS = [...DEV_MAPS, ...VALID_MAPS, ...REST_MAPS];
const order = MAPS.map((x, i) => [draw(d, `map:${i}`), x]).sort((p, q) => p[0] - q[0]).map((p) => p[1]);

const pool = new Pool(+opt('--jobs', 0) || undefined);
const t0 = performance.now(), date = new Date().toISOString();
let done = 0, score = { [a]: 0, [b]: 0, d: 0 };
console.error(`h2h ${names[0]} vs ${names[1]}: ${pairs} pairs, ${pool.jobs} at once`);
const jobs = [];
for (let k = 0; k < pairs; k++) {
  const map = order[k % order.length], seed = 1 + (draw(d, `seed:${k}`) % 1000000);
  for (const [x, y] of [[a, b], [b, a]]) {
    jobs.push(pool.run({ a: x, b: y, map, seed, minutes, aTrusted: false, bTrusted: false }).then((r) => {
      const line = { date, draw: drawText, a: name[x], a_hash: hash[x], b: name[y], b_hash: hash[y], map, seed, minutes };
      if (r.error) Object.assign(line, { error: r.error });
      else {
        const ma = r.meter?.alpha, mb = r.meter?.bravo;
        Object.assign(line, { a_caps: r.caps, b_caps: r.opp_caps, ticks: r.ticks,
          a_overruns: ma?.fuel_overruns ?? 0, b_overruns: mb?.fuel_overruns ?? 0, a_traps: ma?.traps ?? 0, b_traps: mb?.traps ?? 0, wall_s: r.wall_s });
        if (r.caps > r.opp_caps) score[x]++; else if (r.caps < r.opp_caps) score[y]++; else score.d++;
      }
      appendFileSync(ledger, JSON.stringify(line) + '\n');
      done++;
      console.error(`  ${done}/${2 * pairs} ${map} ${seed} ${name[x]} ${line.a_caps ?? 'error'}:${line.b_caps ?? ''} ${name[y]}  (${names[0]} ${score[a]}-${score.d}-${score[b]} ${names[1]})`);
    }));
  }
}
await Promise.all(jobs);
pool.close();
console.log(JSON.stringify({ a: names[0], b: names[1], w: score[a], d: score.d, l: score[b], matches: done, wall_s: Math.round((performance.now() - t0) / 1000) }));
