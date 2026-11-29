// One match under Node between bot modules and/or the runner's built-in bots, through the
// host the page uses (site/arena/host.js) with the page's data (site/arena/data/).
//
//   node runner/play.mjs <a> <b> <map> <seed> [-minutes:n] [-demo:file] [-ticks:file.csv]
//        [-alpha-delay:n] [-bravo-delay:n] [-untrusted] [-quiet] [-clock:off]
//
//   <a>, <b>: a .wasm file (a bot module from runner/build-bot.sh), a built-in bot of the
//   runner (stock, stock-aimbot, starter), or an anchor's name (site/arena/modules/<name>.wasm)
// Prints the harness's JSON line with `meter` (each module's instructions a tick: mean, peak,
// map load, overruns) and `overruns` (each with its tick). -ticks: each tick's instructions
// for alpha and bravo, a line a tick. -clock:off: no time control (counted, never stopped).
// -untrusted: the anchors' debug hook is not called.
import { readFileSync, writeFileSync, existsSync } from 'node:fs';
import { join, dirname, basename } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createMatch, matchFiles } from '../site/arena/host.js';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const WEB = join(ROOT, 'site/arena');
const read = async (rel) => new Uint8Array(readFileSync(join(WEB, rel)));

export function side(arg, trusted = true) {
  if (arg.endsWith('.wasm')) return { module: new Uint8Array(readFileSync(arg)), name: basename(arg, '.wasm'), trusted };
  return { builtin: arg };
}

// The final score's maps are not in data/ (they are held back): with FLAGRUN_HELDOUT_DIR set
// (by runner/score.mjs only), a map that data/ does not list is read from that folder's
// maps/, beside the pack every match opens.
async function heldoutFiles(map) {
  const dir = process.env.FLAGRUN_HELDOUT_DIR;
  const list = JSON.parse(new TextDecoder().decode(await read('data/files.json')));
  if (list.maps[map] || !dir) return matchFiles(map, read);
  const files = await matchFiles(Object.keys(list.maps)[0], read);
  for (const k of Object.keys(files)) if (k.startsWith('data/maps/')) delete files[k];
  files[`data/maps/${map}.pms`] = new Uint8Array(readFileSync(join(dir, 'maps', `${map}.pms`)));
  return files;
}

export async function nodeMatch(opt) {
  return createMatch({
    files: await heldoutFiles(opt.map),
    runner: new Uint8Array(readFileSync(process.env.RUNNER_WASM || join(WEB, 'runner.wasm'))),
    anchor: async (name) => {
      const p = join(WEB, 'modules', `${name}.wasm`);
      if (!existsSync(p)) throw new Error(`no bot ${name}: not built in, and no ${p}`);
      return new Uint8Array(readFileSync(p));
    },
    ...opt,
  });
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const [, , a, b, map, seed, ...rest] = process.argv;
  if (!map) { console.error('node runner/play.mjs <a> <b> <map> <seed> [-minutes:n] [-demo:file] [-ticks:file.csv]'); process.exit(2); }
  const flag = (k, d) => { const f = rest.find((x) => x.startsWith(`-${k}:`)); return f ? f.slice(k.length + 2) : d; };
  const trusted = !rest.includes('-untrusted');
  const quiet = rest.includes('-quiet');
  const t0 = performance.now();
  const m = await nodeMatch({
    map, seed: +seed, minutes: +flag('minutes', 10), alpha: side(a, trusted), bravo: side(b, trusted),
    alphaDelay: +flag('alpha-delay', 0), bravoDelay: +flag('bravo-delay', 0),
    clock: { ...(rest.includes('-unmetered') ? { allowUnmetered: true } : {}), ...(rest.includes('-clock:off') ? { increment: 1e15, bank: 1e15 } : {}) },
    onOut: (line, isErr, who) => { if (!quiet) process.stderr.write(`[${who}] ${line}\n`); },
  });
  const tStart = performance.now();
  const demo = flag('demo', '');
  const ticksCsv = flag('ticks', '');
  const parts = [];
  const per = [];
  for (;;) {
    const k = m.step(1);
    if (demo) parts.push(m.take()); else m.take();
    m.events();
    if (ticksCsv && k) per.push(`${m.bots.alpha ? m.bots.alpha.tickUsed : ''},${m.bots.bravo ? m.bots.bravo.tickUsed : ''}`);
    if (m.result()) break;
    if (!k) throw new Error('no tick played and no result');
  }
  const r = m.result();
  r.node_wall_s = +((performance.now() - t0) / 1000).toFixed(1);
  r.node_begin_s = +((tStart - t0) / 1000).toFixed(2);
  r.copy_us_per_tick = +(m.copyMs() * 1000 / Math.max(1, r.ticks)).toFixed(1);
  r.memory_mb = Object.fromEntries(Object.entries(m.memoryBytes()).map(([k, v]) => [k, Math.round(v / 2 ** 20)]));
  if (demo) writeFileSync(demo, Buffer.concat(parts));
  if (ticksCsv) writeFileSync(ticksCsv, per.join('\n') + '\n');
  if (r.overruns.length > 20) { r.overrun_ticks = r.overruns.length; r.overruns = r.overruns.slice(0, 20); }
  console.log(JSON.stringify(r));
}
