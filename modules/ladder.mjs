// The ladder's arithmetic and its match pool, shared by modules/gauntlet.mjs (the kit's local
// gauntlet) and modules/place.mjs (the community placement): the anchors and their leagues,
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
// {error}. `a`, `b` as modules/play.mjs takes them (a .wasm path, a built-in, an anchor).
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
  out('| anchor | league | W-D-L | captures for:against | overruns | verdict |');
  out('|---|---|---|---|---|---|');
  for (const a of ANCHORS) {
    const r = anchors[a.name];
    if (!r) continue;
    out(`| ${a.name} | ${a.league} | ${r.w}-${r.d}-${r.l} | ${r.caps}:${r.opp_caps} | ${r.overruns}${r.traps ? ` (+${r.traps} traps)` : ''} | ${r.verdict} |`);
  }
}
