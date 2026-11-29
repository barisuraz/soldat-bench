// A pull request's quick test of a bot module: three-minute matches against each anchor on two
// development maps, both sides, under the time control. Writes a Markdown report (the PR
// check's summary) and exits 1 if the bot traps or overruns in every match (it does not play).
//
//   node tools/smoke.mjs <bot.wasm> <bots/login/name> [--out report.md] [--jobs n]
import { readFileSync, writeFileSync, statSync } from 'node:fs';
import { Pool, ANCHORS } from '../modules/ladder.mjs';

const args = process.argv.slice(2);
const opt = (k, d) => { const i = args.indexOf(k); return i >= 0 ? args[i + 1] : d; };
const [wasm, folder] = args;
const MAPS = ['ctf_Guardian', 'ctf_Blade'];
const pool = new Pool(+opt('--jobs', 0) || undefined);
const jobs = [];
for (const a of ANCHORS) for (const map of MAPS) for (const alpha of [true, false]) {
  const m = alpha ? { a: wasm, b: a.name, map, seed: 1, minutes: 3, aTrusted: false } : { a: a.name, b: wasm, map, seed: 1, minutes: 3, bTrusted: false };
  jobs.push(pool.run(m).then((r) => ({ anchor: a.name, map, alpha, r })));
}
const done = await Promise.all(jobs);
pool.close();
const rows = {};
let peak = 0, mapLoad = 0, means = [], over = 0, traps = 0, errors = 0, played = 0;
const notes = [];
for (const { anchor, alpha, r } of done) {
  const t = (rows[anchor] ??= { w: 0, d: 0, l: 0, caps: 0, opp: 0 });
  if (r.error) { errors++; notes.push(`${anchor}: ${r.error.slice(0, 200)}`); continue; }
  played++;
  const mine = alpha ? r.caps : r.opp_caps, theirs = alpha ? r.opp_caps : r.caps;
  if (mine > theirs) t.w++; else if (mine < theirs) t.l++; else t.d++;
  t.caps += mine; t.opp += theirs;
  const m = alpha ? r.meter.alpha : r.meter.bravo;
  if (m) { peak = Math.max(peak, m.peak); mapLoad = Math.max(mapLoad, m.map_load); means.push(m.mean); over += m.fuel_overruns; traps += m.traps; }
  for (const o of r.overruns || []) if (notes.length < 8) notes.push(`tick ${o.tick}: ${o.message ?? o.kind ?? JSON.stringify(o)}`);
}
const M = (x) => (x / 1e6).toFixed(1) + ' M';
const mean = means.length ? means.reduce((a, b) => a + b, 0) / means.length : 0;
const size = statSync(wasm).size;
let md = `## ${folder}\n\nModule: ${(size / 1024).toFixed(0)} KB. Quick test: 3-minute matches, seed 1, ${MAPS.join(' and ')}, both sides, the time control on.\n\n`;
md += `| anchor | wins | draws | losses | captures |\n|---|---:|---:|---:|---|\n`;
for (const a of ANCHORS) { const t = rows[a.name]; md += `| ${a.name} | ${t.w} | ${t.d} | ${t.l} | ${t.caps}:${t.opp} |\n`; }
md += `\n| compute | value | limit |\n|---|---:|---:|\n| mean a tick | ${M(mean)} | 40 M (banked up to 2,400 M) |\n| peak a tick | ${M(peak)} | |\n| map load | ${M(mapLoad)} | 10,000 M |\n| ticks over the limit | ${over} | |\n| traps (crashes) | ${traps} | |\n`;
if (errors) md += `\n${errors} match(es) failed to run.\n`;
if (notes.length) md += `\n<details><summary>first events</summary>\n\n${notes.map((n) => '- ' + n).join('\n')}\n</details>\n`;
md += `\nThis is not the placement: after the merge the bot plays the anchors on 24 maps, with maps and seeds drawn from the merge commit.\n`;
const out = opt('--out', '');
if (out) writeFileSync(out, md); else console.log(md);
const broken = played === 0 || (traps + over > 0 && done.every(({ r }) => r.error || (r.overruns || []).length));
process.exit(broken ? 1 : 0);
