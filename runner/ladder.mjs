// The ladder's arithmetic and its match pool, shared by runner/gauntlet.mjs (the kit's local
// gauntlet) and runner/place.mjs (the community placement): the anchors and their leagues,
// matches played in parallel worker threads, the sequential stop, the league and the rating.
import { Worker } from 'node:worker_threads';
import { availableParallelism } from 'node:os';
import { createHash } from 'node:crypto';
import { fileURLToPath } from 'node:url';

// The six anchors, lowest first, with the league that beating each one gives
// (notes/compete.md) and its rating on its own scale (notes/limit.md, "The whole ladder").
// Two scales: the sweep between fr-nav and flagrun-v2 (36-0-0) could not be measured, so a
// rating on one scale says nothing about the other.
export const ANCHORS = [
  { name: 'starter', league: 'Bronze', scale: 'bottom', rating: -232 },
  { name: 'stock-aimbot', league: 'Silver', scale: 'bottom', rating: 0 },
  { name: 'fr-nav', league: 'Gold', scale: 'bottom', rating: 314 },
  { name: 'flagrun-v2', league: 'Platinum', scale: 'top', rating: -444 },
  { name: 'flagrun-v2-mid', league: 'Diamond', scale: 'top', rating: -171 },
  { name: 'flagrun-v2-max', league: 'Master', scale: 'top', rating: 0 },
];
export const SCALES = {
  bottom: 'stock-aimbot = 0 (starter -232, fr-nav +314; 324 matches)',
  top: 'flagrun-v2-max = 0 (flagrun-v2-mid -171, flagrun-v2 -444; 1,152 matches)',
};

export const DEV_MAPS = ['ctf_Guardian', 'ctf_Rotten', 'ctf_Spark', 'ctf_Blade', 'ctf_Campeche', 'ctf_newLava'];
export const VALID_MAPS = ['ctf_Mint', 'ctf_Division', 'ctf_Arabic', 'ctf_Ash', 'ctf_Triumph', 'ctf_Dropdown'];
export const REST_MAPS = ['ctf_redshep', 'ctf_Flash', 'ctf_Tv', 'ctf_B2b', 'ctf_oldLava', 'ctf_Catch', 'ctf_Death', 'ctf_Voland', 'ctf_Omen', 'ctf_Nuubia', 'ctf_Crucifix', 'ctf_Hormone'];
// never: Pod, Cobra, Wretch, WretchNB, X, IceBeam, Steel (held back)

export const sha256 = (b) => createHash('sha256').update(b).digest('hex');

// Deterministic choices from a hash: the k-th u32
export function draw(hash, k) {
  return parseInt(sha256(`${hash}:${k}`).slice(0, 8), 16);
}

// Binomial tail: P(X >= k) for X ~ Bin(n, 1/2)
export function tail(n, k) {
  if (k <= 0) return 1;
  let p = 0, c = 1; // C(n, i)
  for (let i = 0; i <= n; i++) {
    if (i >= k) p += c;
    c = (c * (n - i)) / (i + 1);
  }
  return p / 2 ** n;
}

// An anchor's verdict from the bot's W-D-L: the sign test on decisive matches.
//   beaten: P(this many wins or more | even) < alpha; lost: the same for losses
export function verdict({ w, l }, alpha) {
  const n = w + l;
  if (tail(n, w) < alpha) return 'beaten';
  if (tail(n, l) < alpha) return 'lost';
  return 'open';
}

// The bot's rating on one scale from its matches against that scale's anchors: maximum
// likelihood under Bradley-Terry (Elo's 400), draws counting half, with the 95 % interval
// from the likelihood ratio. A result against every anchor of one kind (all wins) has no
// maximum: the estimate is then a bound.
export function rating(results, scale) {
  const games = [];
  for (const a of ANCHORS) {
    if (a.scale !== scale) continue;
    const r = results[a.name];
    if (!r || !(r.w + r.d + r.l)) continue;
    games.push({ ra: a.rating, w: r.w, d: r.d, l: r.l });
  }
  if (!games.length) return null;
  const ll = (R) => {
    let s = 0;
    for (const g of games) {
      const p = 1 / (1 + 10 ** ((g.ra - R) / 400));
      s += (g.w + g.d / 2) * Math.log(Math.max(p, 1e-300)) + (g.l + g.d / 2) * Math.log(Math.max(1 - p, 1e-300));
    }
    return s;
  };
  const LO = -1500, HI = 1500;
  let best = LO, bl = -Infinity;
  const v = [];
  for (let R = LO; R <= HI; R++) { const x = ll(R); v.push(x); if (x > bl) { bl = x; best = R; } }
  const inside = v.map((x, i) => [LO + i, x]).filter(([, x]) => x >= bl - 1.92).map(([R]) => R);
  const lo = inside[0], hi = inside[inside.length - 1];
  const n = games.reduce((s, g) => s + g.w + g.d + g.l, 0);
  const out = { scale, zero: SCALES[scale], matches: n, rating: best, low: lo, high: hi };
  if (best >= HI - 1) { out.rating = null; out.above = lo; out.note = `above every anchor of this scale: at least ${lo}`; }
  if (best <= LO + 1) { out.rating = null; out.below = hi; out.note = `below every anchor of this scale: at most ${hi}`; }
  return out;
}

// The league: the highest anchor beaten (by `beaten(name)`), lowest first.
export function league(beaten) {
  let got = null;
  for (const a of ANCHORS) if (beaten(a.name)) got = a;
  return got ? { league: got.league, anchor: got.name } : { league: 'none', anchor: null };
}

// A pool of worker threads playing matches: run({a, b, map, seed}) -> the result line, or
// {error}. `a`, `b` as runner/play.mjs takes them (a .wasm path, a built-in, an anchor).
export class Pool {
  constructor(jobs = Math.max(1, availableParallelism() - 1)) {
    this.jobs = jobs;
    this.idle = [];
    this.queue = [];
    this.all = [];
    for (let i = 0; i < jobs; i++) {
      const w = new Worker(fileURLToPath(import.meta.url), { workerData: { ladderWorker: true } });
      w.on('message', (r) => { const k = w.job; w.job = null; this.idle.push(w); k.resolve(r); this.next(); });
      w.on('error', (e) => { const k = w.job; w.job = null; this.idle.push(w); if (k) k.resolve({ error: String(e?.message || e) }); this.next(); });
      this.idle.push(w);
      this.all.push(w);
    }
  }
  run(m) { return new Promise((resolve) => { this.queue.push({ m, resolve }); this.next(); }); }
  next() {
    while (this.idle.length && this.queue.length) {
      const w = this.idle.pop(), k = this.queue.shift();
      w.job = k;
      w.postMessage(k.m);
    }
  }
  close() { for (const w of this.all) w.terminate(); }
}

// The worker side: one match a message
import { isMainThread, parentPort, workerData } from 'node:worker_threads';
if (!isMainThread && workerData?.ladderWorker) {
  const { nodeMatch, side } = await import('./play.mjs');
  parentPort.on('message', async (m) => {
    try {
      const t0 = performance.now();
      const match = await nodeMatch({ map: m.map, seed: m.seed, minutes: m.minutes || 10, alpha: side(m.a, m.aTrusted ?? false), bravo: side(m.b, m.bTrusted ?? false), onOut: () => {} });
      while (match.step(600)) { if (match.result()) break; }
      const r = match.result();
      r.wall_s = +((performance.now() - t0) / 1000).toFixed(1);
      r.overruns = r.overruns.slice(0, 10);
      parentPort.postMessage(r);
    } catch (e) {
      parentPort.postMessage({ error: String(e?.message || e) });
    }
  });
}

// One anchor's matches from the bot's side: a pair is the same map and seed with the bot as
// alpha, then as bravo. Returns {w, d, l, caps, opp_caps, matches: [...]}.
export function tally(results, botIsAlpha) {
  const t = { w: 0, d: 0, l: 0, caps: 0, opp_caps: 0, overruns: 0, traps: 0, matches: [] };
  results.forEach((r, i) => {
    const alpha = botIsAlpha[i];
    if (r.error) { t.matches.push({ error: r.error }); return; }
    const mine = alpha ? r.caps : r.opp_caps, theirs = alpha ? r.opp_caps : r.caps;
    const m = alpha ? r.meter.alpha : r.meter.bravo;
    if (mine > theirs) t.w++; else if (mine < theirs) t.l++; else t.d++;
    t.caps += mine; t.opp_caps += theirs;
    if (m) { t.overruns += m.fuel_overruns; t.traps += m.traps; }
    t.matches.push({ map: r.map, seed: r.seed, side: alpha ? 'alpha' : 'bravo', caps: mine, opp_caps: theirs, ticks: r.ticks, overruns: m ? m.fuel_overruns : 0, traps: m ? m.traps : 0, wall_s: r.wall_s });
  });
  return t;
}

// The climb: every anchor at once, a round of `pairs` pairs at a time each, until its verdict
// is in (sequential stop: the sign test at `alpha` after each round) or `maxPairs` were played.
// `game(anchor, k)` gives the k-th pair's {map, seed}. With `alpha` null nothing stops early,
// and an anchor counts as beaten on more wins than losses (a provisional, quick verdict).
export async function climb({ bot, game, pairs, maxPairs, alpha, pool, minutes = 10, log = () => {} }) {
  const state = Object.fromEntries(ANCHORS.map((a) => [a.name, { played: 0, results: [], sides: [], verdict: 'open' }]));
  for (;;) {
    const jobs = [];
    for (const a of ANCHORS) {
      const s = state[a.name];
      if (s.verdict !== 'open' || s.played >= maxPairs) continue;
      for (let k = s.played; k < Math.min(maxPairs, s.played + pairs); k++) {
        const { map, seed } = game(a.name, k);
        for (const botAlpha of [true, false]) {
          const m = botAlpha ? { a: bot, b: a.name, map, seed, minutes, aTrusted: false } : { a: a.name, b: bot, map, seed, minutes, bTrusted: false };
          jobs.push(pool.run(m).then((r) => { s.results.push(r); s.sides.push(botAlpha); }));
        }
      }
      s.played = Math.min(maxPairs, s.played + pairs);
    }
    if (!jobs.length) break;
    await Promise.all(jobs);
    for (const a of ANCHORS) {
      const s = state[a.name];
      const t = tally(s.results, s.sides);
      if (alpha && s.verdict === 'open') s.verdict = verdict(t, alpha);
      log(`${a.name}: ${t.w}-${t.d}-${t.l} (caps ${t.caps}:${t.opp_caps}) ${s.verdict}`);
    }
  }
  const out = {};
  for (const a of ANCHORS) {
    const s = state[a.name];
    const t = tally(s.results, s.sides);
    const v = alpha ? (s.verdict === 'open' ? verdict(t, alpha) : s.verdict) : (t.w > t.l ? 'beaten' : t.l > t.w ? 'lost' : 'open');
    out[a.name] = { league: a.league, ...t, verdict: v };
  }
  return out;
}

// The adaptive placement (the community placement's rule since 2 December 2026): one round of
// `pairs` pairs at a time against an anchor next to the bot's current estimate, until `budget`
// matches are played or the 95 % interval on the bot's own scale is within ±`stop`; then one
// pair against each anchor not played, a check that the ladder holds for this bot. A match
// against an anchor far above or below the bot tells little, so the rounds go where they tell
// the most: the rating is as precise as the climb's with about a quarter fewer matches, and every
// placement has the same size (the climb's reached 360 matches for a bot near several anchors).
// The result is the bot's rating on each scale (rating()), nothing else: no league, no verdicts.
// An estimate between two anchors plays both in turn (the one with fewer matches so far, the
// nearer on a tie): bots are not always consistent between anchors (vanguard v14 beat
// flagrun-v2-max 60% and flagrun-v2-mid only 64%), and a placement that played only the nearer
// one rated vanguard v15 from 120 matches against mid and two against max.
// The next anchor is chosen with the two scales on one line, ROUTE_GAP assumed between the
// bottom scale's top and the top scale's bottom: that only routes the matches and never enters a
// rating. A check pair that goes against that line by more than SURPRISE (lost to an anchor that
// far below the estimate, or won against one that far above) is listed in `surprises`.
export const ROUTE_GAP = 600;
export const SURPRISE = 400;

export async function adapt({ bot, game, pairs = 4, budget = 128, stop = 50, pool, minutes = 10, log = () => {} }) {
  const first = ANCHORS.findIndex((a) => a.scale === 'top');
  const route = ANCHORS.map((a) => a.rating + (a.scale === 'top' ? ANCHORS[first - 1].rating + ROUTE_GAP - ANCHORS[first].rating : 0));
  const state = Object.fromEntries(ANCHORS.map((a) => [a.name, { played: 0, results: [], sides: [] }]));
  const play = (i, n) => {
    const a = ANCHORS[i], s = state[a.name], jobs = [];
    for (let k = s.played; k < s.played + n; k++) {
      const { map, seed } = game(a.name, k);
      for (const botAlpha of [true, false]) {
        const m = botAlpha ? { a: bot, b: a.name, map, seed, minutes, aTrusted: false } : { a: a.name, b: bot, map, seed, minutes, bTrusted: false };
        jobs.push(pool.run(m).then((r) => { s.results.push(r); s.sides.push(botAlpha); }));
      }
    }
    s.played += n;
    return jobs;
  };
  const tallies = () => Object.fromEntries(ANCHORS.map((a) => [a.name, tally(state[a.name].results, state[a.name].sides)]));
  // the estimate on the routing line: its maximum, or which way it runs off (all wins, all losses)
  const routeFit = (t) => {
    const g = ANCHORS.map((a, k) => ({ r: route[k], ...t[a.name] })).filter((x) => x.w + x.d + x.l);
    const LO = -1500, HI = 3500;
    let best = LO, bl = -Infinity;
    for (let R = LO; R <= HI; R += 5) {
      let s = 0;
      for (const x of g) {
        const p = 1 / (1 + 10 ** ((x.r - R) / 400));
        s += (x.w + x.d / 2) * Math.log(Math.max(p, 1e-300)) + (x.l + x.d / 2) * Math.log(Math.max(1 - p, 1e-300));
      }
      if (s > bl) { bl = s; best = R; }
    }
    return { est: best, edge: best >= HI - 5 ? 'up' : best <= LO + 5 ? 'down' : null };
  };

  let i = first, played = 0, f = null;
  while (played + 2 * pairs <= budget) {
    await Promise.all(play(i, pairs));
    played += 2 * pairs;
    const t = tallies(), a = ANCHORS[i];
    log(`${a.name}: ${t[a.name].w}-${t[a.name].d}-${t[a.name].l} (caps ${t[a.name].caps}:${t[a.name].opp_caps}), ${played} of ${budget}`);
    f = routeFit(t);
    const top = rating(t, 'top'), home = top && top.rating !== null ? top : rating(t, 'bottom');
    if (home && home.rating !== null && (home.high - home.low) / 2 <= stop) break;
    const seen = ANCHORS.map((_, k) => k).filter((k) => state[ANCHORS[k].name].played);
    if (f.edge === 'up') i = Math.min(Math.max(...seen) + 1, ANCHORS.length - 1);
    else if (f.edge === 'down') i = Math.max(Math.min(...seen) - 1, 0);
    else i = bracket(route, f.est, (k) => state[ANCHORS[k].name].played);
  }
  const unseen = ANCHORS.map((_, k) => k).filter((k) => !state[ANCHORS[k].name].played);
  await Promise.all(unseen.flatMap((k) => play(k, 1)));
  const t = tallies(), surprises = [];
  for (const k of unseen) {
    const x = t[ANCHORS[k].name];
    log(`${ANCHORS[k].name}: ${x.w}-${x.d}-${x.l} (check pair)`);
    if (f && ((route[k] < f.est - SURPRISE && x.l > x.w) || (route[k] > f.est + SURPRISE && x.w > x.l))) surprises.push(ANCHORS[k].name);
  }
  const anchors = {};
  ANCHORS.forEach((a, k) => { anchors[a.name] = { ...t[a.name], ...(unseen.includes(k) ? { check: true } : {}) }; });
  return { anchors, surprises };
}

// The anchor to play next for an estimate `est` on the routing line: of the two either side of
// it, the one with fewer matches played (`played(k)`), the nearer on a tie; past either end, the
// end one.
export function bracket(route, est, played) {
  const below = route.reduce((b, r, k) => (r <= est ? k : b), -1);
  if (below < 0) return 0;
  if (below === route.length - 1) return below;
  const a = below, b = below + 1, pa = played(a), pb = played(b);
  if (pa !== pb) return pa < pb ? a : b;
  return est - route[a] <= route[b] - est ? a : b;
}

// The bot's ratings on both scales, and a note when it stands in the gap between them: above
// the bottom scale's top anchor, below the top scale's bottom one, where no match has measured.
export function ratings(anchors) {
  const out = { bottom: rating(anchors, 'bottom'), top: rating(anchors, 'top') };
  const first = ANCHORS.findIndex((a) => a.scale === 'top');
  const overBottom = out.bottom && (out.bottom.rating ?? out.bottom.above ?? -Infinity) > ANCHORS[first - 1].rating;
  const underTop = !out.top || (out.top.rating ?? out.top.below ?? Infinity) < ANCHORS[first].rating;
  const gap = overBottom && underTop
    ? `it rates above ${ANCHORS[first - 1].name} (the bottom scale's top) and below ${ANCHORS[first].name} (the top scale's bottom): it sits in the gap between the two scales, which no match has measured (${ANCHORS[first].name} swept ${ANCHORS[first - 1].name} 36-0-0)`
    : null;
  return { ratings: out, gap };
}

// League, ratings on both scales, and where the bot stands relative to the unmeasured gap.
export function summarize(anchors) {
  const lg = league((n) => anchors[n]?.verdict === 'beaten');
  const ratings = { bottom: rating(anchors, 'bottom'), top: rating(anchors, 'top') };
  let gap = null;
  const v = (n) => anchors[n]?.verdict;
  if (v('fr-nav') === 'beaten' && v('flagrun-v2') !== 'beaten') {
    gap = 'it beats fr-nav (the bottom scale\'s top) but not flagrun-v2 (the top scale\'s bottom): it sits in the gap between the two scales, which no match has measured (flagrun-v2 swept fr-nav 36-0-0), so neither rating places it there';
  } else if (v('fr-nav') !== 'beaten' && v('flagrun-v2') === 'beaten') {
    gap = 'it beats flagrun-v2 but not fr-nav: the two scales disagree for this bot';
  }
  return { league: lg.league, league_anchor: lg.anchor, ratings, gap };
}

export function table(anchors, out = console.log) {
  const verdicts = ANCHORS.some((a) => anchors[a.name]?.verdict);
  out(verdicts ? '| anchor | league | W-D-L | captures for:against | overruns | verdict |' : '| anchor | W-D-L | captures for:against | overruns |');
  out(verdicts ? '|---|---|---|---|---|---|' : '|---|---|---|---|');
  for (const a of ANCHORS) {
    const r = anchors[a.name];
    if (!r) continue;
    const o = `${r.overruns}${r.traps ? ` (+${r.traps} traps)` : ''}`;
    out(verdicts ? `| ${a.name} | ${a.league} | ${r.w}-${r.d}-${r.l} | ${r.caps}:${r.opp_caps} | ${o} | ${r.verdict} |` : `| ${a.name}${r.check ? ' (check)' : ''} | ${r.w}-${r.d}-${r.l} | ${r.caps}:${r.opp_caps} | ${o} |`);
  }
}
