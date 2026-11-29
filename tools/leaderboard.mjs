// The community leaderboard from the placements (CI, after a merge):
//
//   node tools/leaderboard.mjs <published dir> [--repo owner/soldat-bench]
//
// Reads <published>/results/<login>/<name>.json (modules/place.mjs results, with `meta` added by
// CI: commit, bot.toml's fields) and writes <published>/leaderboard.json, ordered by rating: the
// top scale first (stronger), then the bottom one.
import { readFileSync, readdirSync, writeFileSync, existsSync } from 'node:fs';
import { join } from 'node:path';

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
    beaten: Object.entries(r.anchors || {}).filter(([, a]) => a.verdict === 'beaten').map(([k]) => k),
    matches: r.matches, placed: r.date, commit: m.commit ?? '',
    module: `modules/${login}/${f.replace(/\.json$/, '.wasm')}`,
    source: repo && m.commit ? `https://github.com/${repo}/tree/${m.commit}/bots/${login}/${f.replace(/\.json$/, '')}` : '',
  });
}
const key = (r) => [r.scale === 'top' ? 0 : 1, -(r.rating ?? -1e9)];
rows.sort((a, b) => { const x = key(a), y = key(b); for (let i = 0; i < x.length; i++) if (x[i] !== y[i]) return x[i] - y[i]; return 0; });
rows.forEach((r, i) => { r.rank = i + 1; });
const out = {
  kind: 'soldat-bench-community', version: 1, updated: new Date().toISOString(), repo,
  scales: {
    top: 'flagrun-v2-max = 0, flagrun-v2-mid = -171, flagrun-v2 = -444',
    bottom: 'stock-aimbot = 0, fr-nav = +314, starter = -232',
    note: 'the two scales are not joined; a bot is shown on the top scale once it has a rating there',
  },
  bots: rows,
};
writeFileSync(join(dir, 'leaderboard.json'), JSON.stringify(out, null, 1) + '\n');
console.log(`leaderboard: ${rows.length} bots`);
