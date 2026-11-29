// Native matches, with the same Odin as Soldat Reloaded (dev-2026-09): no WebAssembly needed.
//
//   node tools/native.mjs <bot> <opponent> [--maps ctf_Guardian,ctf_Mint] [--seeds 2] [--jobs n]
//
// A bot is a folder holding its package in bot/: bots/<login>/<name>, house/<name>
// (starter, stock, stock-aimbot, fr-nav, flagrun-v2, flagrun-v2-mid, flagrun-v2-max).
// Each map and seed is played twice, the bot as alpha and as bravo. Prints a line a match and
// the total. Odin: `odin` on the PATH, or ODIN=/path/to/odin.
//
// Natively there is no compute limit: the limit (40 M WebAssembly instructions a tick, banked
// up to 2,400 M) is measured by the pull request's checks, which build your bot as a module
// and report its instructions a tick. Matches are the same natively and as modules.
import { execFileSync, execFile } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, readdirSync, readFileSync } from 'node:fs';
import { availableParallelism } from 'node:os';
import { join, resolve, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const args = process.argv.slice(2);
const opt = (k, d) => { const i = args.indexOf(k); return i >= 0 ? args[i + 1] : d; };
const [bot, opp] = args.filter((a, i) => !a.startsWith('--') && !(i > 0 && args[i - 1].startsWith('--')));
if (!bot || !opp) { console.error('node tools/native.mjs <bot folder> <opponent folder> [--maps a,b] [--seeds 2] [--jobs n] [--minutes 10]'); process.exit(2); }
const DEV = ['ctf_Guardian', 'ctf_Rotten', 'ctf_Spark', 'ctf_Blade', 'ctf_Campeche', 'ctf_newLava'];
const maps = opt('--maps', DEV.join(',')).split(',');
const seeds = +opt('--seeds', 1), jobs = +opt('--jobs', Math.max(1, availableParallelism() - 1));
const ODIN = process.env.ODIN || 'odin';

const folder = (f) => { const p = resolve(f); if (!existsSync(join(p, 'bot'))) { console.error(`${f}: no bot/ package in it`); process.exit(2); } return p; };
const a = folder(bot), b = folder(opp);
const digest = (dir) => { const h = createHash('sha256'); for (const f of readdirSync(join(dir, 'bot')).sort()) h.update(f).update(readFileSync(join(dir, 'bot', f))); return h.digest('hex').slice(0, 12); };
const out = join(ROOT, 'build', 'native', `${digest(a)}-${digest(b)}`);
mkdirSync(dirname(out), { recursive: true });
if (!existsSync(out)) {
  // the game builds with dev-2026-09 only (a newer Odin, as Homebrew's, fails deep in game/)
  let ver = '';
  try { ver = execFileSync(ODIN, ['version'], { encoding: 'utf8' }).trim(); } catch { console.error(`no Odin at "${ODIN}": install dev-2026-09 (README.md) or set ODIN=/path/to/odin`); process.exit(2); }
  if (!ver.includes('dev-2026-09')) console.error(`warning: ${ver}; this repository builds with Odin dev-2026-09 (https://github.com/odin-lang/Odin/releases/tag/dev-2026-09). Set ODIN=/path/to/that/odin if the build fails.`);
  console.error(`building ${bot} against ${opp} ...`);
  try {
    execFileSync(ODIN, ['build', join(ROOT, 'runner', 'native'), `-collection:sr=${join(ROOT, 'game')}`, `-collection:sdk=${join(ROOT, 'sdk')}`,
      `-collection:cand=${a}`, `-collection:opp=${b}`, '-o:speed', `-out:${out}`], { cwd: join(ROOT, 'game', 'assets'), stdio: 'inherit' });
  } catch { process.exit(1); }
}
const games = [];
for (const map of maps) for (let s = 1; s <= seeds; s++) for (const side of ['alpha', 'bravo']) games.push({ map, seed: s, side });
const run = (g) => new Promise((ok) => execFile(out, [`-map:${g.map}`, `-seed:${g.seed}`, `-side:${g.side}`, '-delay:0', `-minutes:${opt('--minutes', 10)}`],
  { cwd: join(ROOT, 'game', 'assets'), maxBuffer: 1 << 24 }, (err, stdout, stderr) => {
    const line = stdout.split('\n').reverse().find((l) => l.startsWith('{'));
    ok(line ? { ...g, ...JSON.parse(line) } : { ...g, error: (stderr || String(err)).slice(-300) });
  }));
const results = [];
let next = 0;
await Promise.all(Array.from({ length: Math.min(jobs, games.length) }, async () => {
  while (next < games.length) {
    const g = games[next++];
    const r = await run(g);
    results.push(r);
    console.log(r.error ? `${g.map} seed ${g.seed} ${g.side}: error ${r.error}` : `${g.map} seed ${g.seed} as ${g.side}: ${r.result ?? ''} ${r.caps}-${r.opp_caps} (kills ${r.kills}-${r.opp_kills})`);
  }
}));
const t = { w: 0, d: 0, l: 0, caps: 0, opp: 0 };
for (const r of results) { if (r.error) continue; t.caps += r.caps; t.opp += r.opp_caps; if (r.caps > r.opp_caps) t.w++; else if (r.caps < r.opp_caps) t.l++; else t.d++; }
console.log(`${bot} vs ${opp}: ${t.w}-${t.d}-${t.l} (wins-draws-losses), captures ${t.caps}:${t.opp}`);
