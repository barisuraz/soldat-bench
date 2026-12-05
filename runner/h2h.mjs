// Head-to-heads between community bots, for the arena rating (tools/leaderboard.mjs): `pairs`
// pairs (a pair: one map and seed, each bot as alpha once), both bots metered and untrusted, the
// maps' order and the seeds drawn from a text fixed after the bots were submitted (CI: the commit,
// the run, the two bots), on the ladder's maps. Each match is appended as one line to the ledger
// (`published`'s matches.jsonl), with both modules' hashes: the board counts a match only while
// both bots are still those modules. Run by hand (place.yml's `h2h`) and by every placement's
// field phase (runner/place.mjs).
//
//   node runner/h2h.mjs <a.wasm> <b.wasm> --names login/a login/b --draw <text> --pairs 32
//                       [--ledger matches.jsonl] [--jobs n] [--minutes 10]
import { readFileSync, appendFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { DEV_MAPS, VALID_MAPS, REST_MAPS, Pool, sha256, draw } from './ladder.mjs';

const MAPS = [...DEV_MAPS, ...VALID_MAPS, ...REST_MAPS];

// Plays one head-to-head on `pool`, appending each match to `ledger`; returns a's {w, d, l, caps, opp_caps, matches}.
export async function headToHead({ a, b, names, drawText, pairs, pool, ledger, minutes = 10, log = () => {} }) {
  if (names[0].split('/')[0] === names[1].split('/')[0]) throw new Error('h2h: the two bots have the same author; their matches would not count');
  const hash = { [a]: sha256(readFileSync(a)), [b]: sha256(readFileSync(b)) };
  const name = { [a]: names[0], [b]: names[1] };
  // the draw does not depend on which bot is named first
  const d = sha256(Buffer.from(`${drawText}:${[...names].sort().join(' ')}`));
  const order = MAPS.map((x, i) => [draw(d, `map:${i}`), x]).sort((p, q) => p[0] - q[0]).map((p) => p[1]);
  const date = new Date().toISOString(), t = { w: 0, d: 0, l: 0, caps: 0, opp_caps: 0, errors: 0, matches: 0 };
  const jobs = [];
  for (let k = 0; k < pairs; k++) {
    const map = order[k % order.length], seed = 1 + (draw(d, `seed:${k}`) % 1000000);
    for (const [x, y] of [[a, b], [b, a]]) {
      jobs.push(pool.run({ a: x, b: y, map, seed, minutes, aTrusted: false, bTrusted: false }).then((r) => {
        const line = { date, draw: drawText, a: name[x], a_hash: hash[x], b: name[y], b_hash: hash[y], map, seed, minutes };
        if (r.error) { Object.assign(line, { error: r.error }); t.errors++; }
        else {
          const ma = r.meter?.alpha, mb = r.meter?.bravo;
          Object.assign(line, { a_caps: r.caps, b_caps: r.opp_caps, ticks: r.ticks,
            a_overruns: ma?.fuel_overruns ?? 0, b_overruns: mb?.fuel_overruns ?? 0, a_traps: ma?.traps ?? 0, b_traps: mb?.traps ?? 0, wall_s: r.wall_s });
          const mine = x === a ? r.caps : r.opp_caps, theirs = x === a ? r.opp_caps : r.caps;
          if (mine > theirs) t.w++; else if (mine < theirs) t.l++; else t.d++;
          t.caps += mine; t.opp_caps += theirs;
        }
        appendFileSync(ledger, JSON.stringify(line) + '\n');
        t.matches++;
        log(`${t.matches}/${2 * pairs} ${map} ${seed} ${name[x]} ${line.a_caps ?? 'error'}:${line.b_caps ?? ''} ${name[y]}  (${names[0]} ${t.w}-${t.d}-${t.l} ${names[1]})`);
      }));
    }
  }
  await Promise.all(jobs);
  return t;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const args = process.argv.slice(2);
  const opt = (k, d) => { const i = args.indexOf(k); return i >= 0 ? args[i + 1] : d; };
  const [a, b] = args.filter((x) => x.endsWith('.wasm'));
  const names = (() => { const i = args.indexOf('--names'); return i >= 0 ? [args[i + 1], args[i + 2]] : []; })();
  const drawText = opt('--draw', '');
  if (!a || !b || names.length !== 2 || !drawText) {
    console.error('node runner/h2h.mjs <a.wasm> <b.wasm> --names login/a login/b --draw <text> [--pairs 32] [--ledger matches.jsonl] [--jobs n]');
    process.exit(2);
  }
  const pairs = +opt('--pairs', 32);
  const pool = new Pool(+opt('--jobs', 0) || undefined);
  const t0 = performance.now();
  console.error(`h2h ${names[0]} vs ${names[1]}: ${pairs} pairs, ${pool.jobs} at once`);
  try {
    const t = await headToHead({ a, b, names, drawText, pairs, pool, ledger: opt('--ledger', 'matches.jsonl'), minutes: +opt('--minutes', 10), log: (l) => console.error('  ' + l) });
    console.log(JSON.stringify({ a: names[0], b: names[1], w: t.w, d: t.d, l: t.l, matches: t.matches, wall_s: Math.round((performance.now() - t0) / 1000) }));
  } catch (e) { console.error(String(e.message || e)); process.exitCode = 2; }
  pool.close();
}
