// The host of a match between bot modules (notes/modules.md): the runner (runner.wasm: the
// game, the match, the demo, and the built-in bots that cannot be modules) and up to two bot
// modules, each in its own memory under its own instruction meter, all in this thread. The
// same code in a browser's worker (web/arena/match-worker.js) and under Node (modules/play.mjs).
//
//   import { createMatch } from './host.js'
//   const m = await createMatch({ map, seed, minutes, alpha, bravo, onOut })
//     alpha, bravo: { builtin: 'stock' | 'stock-aimbot' | 'starter' }   linked into the runner
//                   { builtin: 'flagrun-v2' }   an anchor: modules/<name>.wasm beside this file
//                   { module: Uint8Array | ArrayBuffer | WebAssembly.Module, name, trusted }
//     optional: alphaDelay, bravoDelay (ticks); runner (bytes or Module); files ({path: bytes},
//     the data the match opens; fetched from data/ by default); anchor(name) -> bytes | Module;
//     clock: { increment, bank, mapLoad, setup } (instructions); onOut(line, isErr, who)
//   m.step(n)      up to n ticks played; 0 at the end
//   m.take()       the demo's bytes since the last take (the player's stream, as the arena's)
//   m.events()     the captures, kills, grabs and returns since the last call (demo ticks)
//   m.stats()      the arena's stats (score, clock, ticks, thinking)
//   m.players()    the six players
//   m.result()     null until the end, then the harness's JSON line (and `meter`, `overruns`)
//   m.inspect()    this tick: { tick, soldiers: [six], meter: { alpha, bravo } } (see below)
//   m.info         { players, weapons, buttons, clock, sides }
//
// The time control: each tick a side's bot module earns `increment` instructions (40 M);
// what it does not spend is kept up to `bank` (2,400 M; the bank starts full); its
// bots_commands, its bots_loadout calls and its bots_hear spend from it. A call that runs out
// traps: the soldiers keep the last commands it gave, its memory stays as it was (the stack
// pointer is put back), its balance is 0, and the overrun is recorded with the tick. A trap of
// the bot's own (a bounds check, unreachable) is handled the same way and recorded as a trap.
// bots_new_round (with the game's own map load) has its own allowance, `mapLoad`, and
// _initialize, _start, bots_init and bots_attach together have `setup`.
import { createWasi, WasiExit } from './wasi.js';

export const CLOCK = {
  increment: 40e6,
  bank: 2400e6,
  mapLoad: 10000e6, // notes/modules.md, "Map load": the game's own load is 0.1 G, the anchors' 0.4-3.4 G
  setup: 100e6,
};
export const BUTTONS = ['Left', 'Right', 'Jump', 'Crouch', 'Prone', 'Jet', 'Fire', 'Throw', 'Reload', 'Change', 'Suicide', 'Drop', 'Flag_Throw'];
const SOLDIER_FLOATS = 21;
const BUILTIN = new Set(['stock', 'stock-aimbot', 'starter']);
const ABI_VERSION = 1;

const here = typeof import.meta !== 'undefined' ? new URL('./', import.meta.url) : null;
const isNode = typeof process !== 'undefined' && !!process.versions?.node;

async function fetchBytes(rel) {
  const r = await fetch(new URL(rel, here));
  if (!r.ok) throw new Error(`${rel}: ${r.status}`);
  return new Uint8Array(await r.arrayBuffer());
}

// the files a match on `map` opens: the pack (what every match opens) and the map's own
export async function matchFiles(map, read = fetchBytes) {
  const list = JSON.parse(new TextDecoder().decode(await read('data/files.json')));
  const want = list.maps[map];
  if (!want) throw new Error(`no map ${map}`);
  const [pack, ...own] = await Promise.all([read('data/' + list.pack), ...want.map((p) => read('data/' + p.replace(/^data\//, '')))]);
  const out = {};
  const dv = new DataView(pack.buffer, pack.byteOffset, pack.byteLength);
  const n = dv.getUint32(0, true);
  const index = JSON.parse(new TextDecoder().decode(pack.subarray(4, 4 + n)));
  let at = 4 + n;
  for (const [path, size] of index) { out[path] = pack.subarray(at, at + size); at += size; }
  want.forEach((p, i) => { out[p] = own[i]; });
  return out;
}

const toModule = async (m) => (m instanceof WebAssembly.Module ? m : WebAssembly.compile(m instanceof ArrayBuffer ? new Uint8Array(m) : m));

// ---------------------------------------------------------------------------------------------
// A bot module, instantiated, with its meter

class Bot {
  constructor(side, name, clock, trusted) {
    this.side = side; // 'alpha' | 'bravo'
    this.name = name;
    this.clock = clock;
    this.trusted = !!trusted;
    this.balance = clock.bank;
    this.tickUsed = 0; // this tick's instructions
    this.overran = false; // this tick
    this.peak = 0; this.peakTick = -1;
    this.total = 0; this.ticks = 0;
    this.overruns = []; // {tick, kind: 'fuel'|'trap', call, message}
    this.setupUsed = 0; this.mapLoadUsed = 0;
    this.roles = new Map(); // slot -> {name, goal, tick}
    this.plans = new Map(); // slot -> {tick, buttons, aim, path}
    this.says = []; // this tick's: {slot, text, line}
    this.dropped = 0;
    this.err = '';
  }

  async open(module, files, onOut, seed) {
    this.wasi = createWasi({ files, args: ['bot'], onOut: (line, isErr) => { if (isErr) this.err = (this.err + line + '\n').slice(-2000); onOut?.(line, isErr, this.side); } });
    const imp = this.wasi.imports;
    // nothing a bot reads from outside may differ between two runs: a fixed clock, a seeded random
    let rs = BigInt.asUintN(64, BigInt(seed) * 0x9E3779B97F4A7C15n + 0x5DEECE66Dn) || 1n;
    const mem = () => new Uint8Array(this.x.memory.buffer);
    imp.clock_time_get = (id, precision, ptr) => { new DataView(this.x.memory.buffer).setBigUint64(ptr, 0n, true); return 0; };
    imp.clock_res_get = (id, ptr) => { new DataView(this.x.memory.buffer).setBigUint64(ptr, 1000n, true); return 0; };
    imp.random_get = (ptr, len) => {
      const u = mem();
      for (let i = 0; i < len; i++) {
        rs ^= rs << 13n; rs &= 0xFFFFFFFFFFFFFFFFn; rs ^= rs >> 7n; rs ^= rs << 17n; rs &= 0xFFFFFFFFFFFFFFFFn;
        u[ptr + i] = Number(rs & 0xFFn);
      }
      return 0;
    };
    imp.poll_oneoff = () => 52; // no sleeping
    // lib.instructions_left() (sdk/lib/budget.odin): the meter writes the fuel back to the
    // global before every call, so the global is exact here
    const flagrun = { fuel_left: () => this.x.fuel.value };
    this.inst = await WebAssembly.instantiate(module, { wasi_snapshot_preview1: imp, flagrun });
    this.wasi.bind(this.inst);
    let x = this.x = this.inst.exports;
    if (!(x.fuel instanceof WebAssembly.Global)) {
      // only for measuring the meter's cost (METER=0 modules/build-bot.sh, and this option)
      if (!this.clock.allowUnmetered) throw new Error(`${this.name}: the module is not metered (build it with modules/build-bot.sh)`);
      this.x = x = { ...x, fuel: { value: 0n } };
      if (x.c_total instanceof WebAssembly.Global) { this.textCounter = x.c_total; this.textSeen = 0; }
    }
    if (!(x.__stack_pointer instanceof WebAssembly.Global)) throw new Error(`${this.name}: the module does not export __stack_pointer`);
    for (const f of ['_initialize', '_start', 'abi_version', 'abi_hash', 'view_layout', 'view_ptr', 'input_ptr', 'init', 'attach', 'new_round', 'loadout', 'commands', 'hear', 'debug_ptr', 'debug_len']) {
      if (typeof x[f] !== 'function') throw new Error(`${this.name}: the module does not export ${f}`);
    }
    this.setupFuel = this.clock.setup;
    if (!this.run('_initialize', [], 'setup') || !this.run('_start', [], 'setup')) throw new Error(`${this.name}: the module failed to start: ${this.lastError}`);
    // fixed from here on: read once, so that the host never calls into the module between its
    // metered calls (a call there would run on what fuel is left, perhaps none)
    this.viewPtr = this.free('view_ptr');
    this.debugPtr = this.free('debug_ptr');
  }

  // a call of the host's own (a pointer, a size), outside the meter
  free(fn, ...args) {
    const x = this.x;
    const keep = x.fuel.value;
    x.fuel.value = 1n << 40n;
    try { return x[fn](...args); } finally {
      x.fuel.value = keep;
      if (this.textCounter) this.textSeen = Number(this.textCounter.value);
    }
  }

  // One metered call; true if it finished. `budget`: 'tick' (the bank), 'setup', 'mapLoad'.
  run(fn, args, budget, tick = -1) {
    const x = this.x;
    let fuel = budget === 'tick' ? this.balance : budget === 'setup' ? this.setupFuel : this.clock.mapLoad;
    x.fuel.value = BigInt(Math.max(0, Math.floor(fuel)));
    const sp = x.__stack_pointer.value;
    let ok = true, out;
    try {
      out = x[fn](...args);
    } catch (e) {
      ok = false;
      x.__stack_pointer.value = sp;
      const left = x.fuel.value;
      const kind = left < 0n ? 'fuel' : 'trap';
      // the bot's own panic says where (its file, as built: the build's directory taken off)
      const said = this.err ? ': ' + this.err.trim().split('\n').pop().replace(/\S*\/botsrc\/bot\//g, '') : '';
      const message = kind === 'fuel' ? 'out of instructions' : (e instanceof WasiExit ? `exit ${e.code}` : String(e?.message || e)) + said;
      this.err = '';
      this.lastError = message;
      this.overruns.push({ tick, kind, call: fn, message });
      if (tick >= 0) this.overran = true;
    }
    let left = x.fuel.value < 0n ? 0 : Number(x.fuel.value);
    let used = ok ? Math.max(0, Math.floor(fuel) - left) : Math.floor(fuel);
    if (this.textCounter) { // a module metered by scratch/limit/meter.py (counting up), for meter-test.mjs
      const c = Number(this.textCounter.value);
      used = c - this.textSeen; this.textSeen = c; left = Math.max(0, Math.floor(fuel) - used);
    }
    if (!ok && x.fuel.value >= 0n) { // a trap of its own: what it spent until then (as last synced)
      left = Number(x.fuel.value);
      used = Math.max(0, Math.floor(fuel) - left);
    }
    if (budget === 'tick') { this.balance = ok ? left : (x.fuel.value < 0n ? 0 : left); this.tickUsed += used; }
    else if (budget === 'setup') { this.setupFuel = ok ? left : 0; this.setupUsed += used; }
    else this.mapLoadUsed += used;
    this.out = out;
    return ok;
  }

  startTick() {
    this.balance = Math.min(this.clock.bank, this.balance + this.clock.increment);
    this.tickUsed = 0;
    this.overran = false;
  }

  endTick(tick) {
    this.total += this.tickUsed; this.ticks++;
    if (this.tickUsed > this.peak) { this.peak = this.tickUsed; this.peakTick = tick; }
  }

  // the unmetered debug hook of a trusted module (the anchors': modules/hooks/)
  hook() {
    if (!this.trusted || typeof this.x.debug_hook !== 'function') return;
    const keep = this.x.fuel.value;
    this.x.fuel.value = 1n << 60n;
    const sp = this.x.__stack_pointer.value;
    try { this.x.debug_hook(); } catch { this.x.__stack_pointer.value = sp; }
    this.x.fuel.value = keep;
    if (this.textCounter) this.textSeen = Number(this.textCounter.value);
  }

  // the record (sdk/lib/debug.odin) since the last commands()
  readDebug(tick) {
    const x = this.x;
    const p = this.debugPtr;
    const head = new DataView(x.memory.buffer, p - 8, 8); // Debug_Buffer: used, dropped, data
    const n = head.getUint32(0, true);
    this.says = [];
    this.dropped = head.getUint32(4, true);
    if (n <= 0) return;
    const buf = new Uint8Array(x.memory.buffer, p, n);
    const dv = new DataView(x.memory.buffer, p, n);
    const td = new TextDecoder();
    for (let at = 0; at + 4 <= n;) {
      const kind = buf[at], slot = buf[at + 1], len = dv.getUint16(at + 2, true);
      const q = at + 4;
      if (q + len > n) break;
      if (kind === 1) {
        const nl = dv.getUint16(q, true), gl = dv.getUint16(q + 2, true);
        this.roles.set(slot, { name: td.decode(buf.subarray(q + 4, q + 4 + nl)), goal: td.decode(buf.subarray(q + 4 + nl, q + 4 + nl + gl)), tick });
      } else if (kind === 2) {
        const k = dv.getUint16(q, true), flags = dv.getUint16(q + 2, true);
        const buttons = new Array(k);
        for (let i = 0; i < k; i++) buttons[i] = dv.getUint16(q + 4 + 2 * i, true);
        let o = q + 4 + ((2 * k + 3) & ~3);
        const pts = () => { const v = new Array(k); for (let i = 0; i < k; i++) { v[i] = [dv.getFloat32(o, true), dv.getFloat32(o + 4, true)]; o += 8; } return v; };
        const aim = flags & 1 ? pts() : null;
        const path = flags & 2 ? pts() : null;
        this.plans.set(slot, { tick, buttons, aim, path });
      } else if (kind === 3) {
        this.says.push({ slot, line: dv.getUint32(q, true), text: td.decode(buf.subarray(q + 4, q + len)) });
      }
      at = q + ((len + 3) & ~3);
    }
  }
}

// ---------------------------------------------------------------------------------------------

export async function createMatch(opt) {
  const { map, seed = 1, minutes = 10, alpha, bravo, onOut = null } = opt;
  const clock = { ...CLOCK, ...(opt.clock || {}) };
  const files = opt.files || await matchFiles(map);
  const runnerMod = await toModule(opt.runner || await fetchBytes('runner.wasm'));
  const anchor = opt.anchor || ((name) => fetchBytes(`modules/${name}.wasm`));

  // the sides: built in, or a module (an anchor's from modules/, or the caller's)
  const sides = {};
  for (const [side, spec] of [['alpha', alpha], ['bravo', bravo]]) {
    if (!spec) throw new Error(`no ${side}`);
    if (spec.builtin && BUILTIN.has(spec.builtin)) sides[side] = { builtin: spec.builtin, name: spec.builtin };
    // (a name of its own: the soldiers' names in the game, which do not change the match)
    else if (spec.builtin) sides[side] = { module: await toModule(await anchor(spec.builtin)), name: spec.name || spec.builtin, trusted: true };
    else if (spec.module) sides[side] = { module: await toModule(spec.module), name: spec.name || 'bot', trusted: !!spec.trusted };
    else throw new Error(`${side}: give {builtin} or {module}`);
  }

  // the runner, with the host's calls for the module sides
  const bots = [null, null]; // by `which`: 0 alpha, 1 bravo
  let runner = null;
  let tick = 0; // harness ticks played (the bots' calls during tick k+1 are told k+1: the tick
  // inspect() shows after it)
  let lay = null; // the runner's game layout
  const rmem = () => new Uint8Array(runner.memory.buffer);
  const view = (b, vp) => {
    // the runner's view of the game, into the module's View, marked fresh
    const r = rmem(), x = b.x;
    const vb = b.viewPtr;
    const m = new Uint8Array(x.memory.buffer);
    m.set(r.subarray(vp + lay.world, vp + lay.world + lay.worldSize), vb + b.vlay[0]);
    m.set(r.subarray(vp + lay.round, vp + lay.round + lay.roundSize), vb + b.vlay[1]);
    m.set(r.subarray(vp + lay.output, vp + lay.output + lay.outputSize), vb + b.vlay[2]);
    new DataView(x.memory.buffer).setUint32(vb, 1, true);
  };
  const names = [];
  for (let i = 0; i < 6; i++) names.push(`${i % 2 === 0 ? sides.alpha.name : sides.bravo.name} ${(i >> 1) + 1}`);
  let copyMs = 0;
  const now = () => performance.now();
  const host = {
    fuel_left: () => (1n << 62n), // a bot linked into the runner has no clock
    fr_init(which, lo, hi) {
      const b = bots[which];
      return b.run('init', [lo, hi], 'setup') ? 1 : 0;
    },
    fr_attach(which, slot, team) {
      return bots[which].run('attach', [slot, team], 'setup') ? 1 : 0;
    },
    fr_new_round(which, vp) {
      const b = bots[which];
      const t0 = now();
      // the input: the runner's settings, then the map and the six names
      const text = new TextEncoder().encode([map, ...names].join('\n'));
      const n = lay.settingsSize + 4 + text.length;
      const ip = b.free('input_ptr', n);
      const m = new Uint8Array(b.x.memory.buffer);
      m.set(rmem().subarray(vp + lay.settings, vp + lay.settings + lay.settingsSize), ip);
      new DataView(b.x.memory.buffer).setUint32(ip + lay.settingsSize, text.length, true);
      new Uint8Array(b.x.memory.buffer).set(text, ip + lay.settingsSize + 4);
      view(b, vp);
      copyMs += now() - t0;
      const ok = b.run('new_round', [], 'mapLoad', -1) && b.out === 1;
      if (!ok && !b.overruns.length) b.overruns.push({ tick: -1, kind: 'trap', call: 'new_round', message: 'the round could not begin in the module' });
      b.readDebug(-1);
      return ok ? 1 : 0;
    },
    fr_loadout(which, vp, fresh, slot, out) {
      const b = bots[which];
      if (b.overran) return 0; // its commands failed this tick: the soldier keeps its loadout
      if (fresh) view(b, vp);
      if (!b.run('loadout', [slot], 'tick', tick + 1)) return 0;
      const p = b.out;
      rmem().set(new Uint8Array(b.x.memory.buffer, p, lay.loadoutSize), out);
      return 1;
    },
    fr_commands(which, vp, fresh, out) {
      const b = bots[which];
      b.startTick();
      const t0 = now();
      if (fresh) view(b, vp);
      copyMs += now() - t0;
      const ok = b.run('commands', [], 'tick', tick + 1);
      b.hook();
      if (!ok) return 0;
      const t1 = now();
      rmem().set(new Uint8Array(b.x.memory.buffer, b.out, 32 * lay.commandSize), out);
      copyMs += now() - t1;
      return 1;
    },
    fr_hear(which, vp) {
      const b = bots[which];
      const t0 = now();
      view(b, vp);
      copyMs += now() - t0;
      if (!b.overran) b.run('hear', [], 'tick', tick + 1);
      b.readDebug(tick + 1);
      b.endTick(tick + 1);
      return 1;
    },
  };

  const wasi = createWasi({ files, onOut: (line, isErr) => (onOut ? onOut(line, isErr, 'runner') : (isErr ? console.warn : console.log)('[runner]', line)) });
  const inst = await WebAssembly.instantiate(runnerMod, { wasi_snapshot_preview1: wasi.imports, flagrun: host });
  wasi.bind(inst);
  runner = inst.exports;
  runner._initialize();
  runner._start();
  {
    const p = runner.arena_game_layout();
    const v = new Int32Array(runner.memory.buffer, p, 10);
    lay = { world: v[0], round: v[1], output: v[2], settings: v[3], worldSize: v[4], roundSize: v[5], outputSize: v[6], settingsSize: v[7], commandSize: v[8], loadoutSize: v[9] };
  }
  const rtext = (n) => (n > 0 ? new TextDecoder().decode(rmem().subarray(runner.arena_text(), runner.arena_text() + n)) : '');
  const runnerHash = runner.arena_abi_hash();

  // the bot modules, opened and checked before the match begins (bots_init runs in it)
  for (const [which, side] of [[0, 'alpha'], [1, 'bravo']]) {
    const s = sides[side];
    if (!s.module) continue;
    const b = new Bot(side, s.name, clock, s.trusted);
    await b.open(s.module, files, onOut, BigInt(seed) * 2n + BigInt(which));
    const version = b.free('abi_version'), hash = b.free('abi_hash');
    if (version !== ABI_VERSION) throw new Error(`${s.name}: ABI version ${version}, the runner's is ${ABI_VERSION}: rebuild it`);
    if (hash !== runnerHash) throw new Error(`${s.name}: its layout of the game (${(hash >>> 0).toString(16)}) is not the runner's (${(runnerHash >>> 0).toString(16)}): rebuild it against this game`);
    const vl = new Int32Array(b.x.memory.buffer, b.free('view_layout'), 8);
    b.vlay = [vl[0], vl[1], vl[2]];
    if (vl[3] !== lay.worldSize || vl[4] !== lay.roundSize || vl[5] !== lay.outputSize || vl[6] !== lay.commandSize || vl[7] !== lay.settingsSize) throw new Error(`${s.name}: its view's sizes are not the runner's`);
    bots[which] = b;
  }

  // the match
  const cfg = { alpha: sides.alpha.module ? `module:${sides.alpha.name}` : sides.alpha.builtin, bravo: sides.bravo.module ? `module:${sides.bravo.name}` : sides.bravo.builtin, map, seed, minutes, 'alpha-delay': opt.alphaDelay || 0, 'bravo-delay': opt.bravoDelay || 0 };
  const cfgText = new TextEncoder().encode(Object.entries(cfg).map(([k, v]) => `-${k}:${v}`).join('\n'));
  const ip = runner.arena_input(cfgText.length);
  rmem().set(cfgText, ip);
  if (!runner.arena_start(cfgText.length)) throw new Error(rtext(runner.arena_text_len()) || 'the match could not start');

  const weapons = rtext(runner.arena_weapons()).split('\n').filter(Boolean);
  const players = JSON.parse(rtext(runner.arena_players()) || '[]');
  const sideOf = (slot) => (slot % 2 === 0 ? 'alpha' : 'bravo');
  const meterOf = (b) => (b ? { used: b.tickUsed, bank: b.balance, increment: clock.increment, overrun: b.overran, peak: b.peak, peakTick: b.peakTick, overruns: b.overruns.length } : null);
  let resultLine = null;

  const m = {
    info: { players, weapons, buttons: BUTTONS, clock, sides: { alpha: { name: sides.alpha.name, module: !!sides.alpha.module }, bravo: { name: sides.bravo.name, module: !!sides.bravo.module } } },
    bots: { alpha: bots[0], bravo: bots[1] },
    step(n) {
      let k = 0;
      // one tick a call into the runner, so that the meter's tick is the runner's
      while (k < n) {
        const d = runner.arena_step(1);
        if (!d) break;
        tick++;
        k++;
      }
      return k;
    },
    take() { const n = runner.arena_take(); return n > 0 ? rmem().slice(runner.arena_out(), runner.arena_out() + n) : new Uint8Array(0); },
    events: () => JSON.parse(rtext(runner.arena_events()) || '[]'),
    stats: () => JSON.parse(rtext(runner.arena_stats())),
    players: () => players,
    tick: () => tick,
    result() {
      if (resultLine) return resultLine;
      const t = rtext(runner.arena_result());
      if (!t) return null;
      resultLine = JSON.parse(t);
      const sum = (b) => (b ? { mean: Math.round(b.total / Math.max(1, b.ticks)), peak: b.peak, peak_tick: b.peakTick, setup: b.setupUsed, map_load: b.mapLoadUsed, overruns: b.overruns.length, fuel_overruns: b.overruns.filter((o) => o.kind === 'fuel').length, traps: b.overruns.filter((o) => o.kind === 'trap').length } : null);
      resultLine.meter = { alpha: sum(bots[0]), bravo: sum(bots[1]), clock };
      resultLine.overruns = [...(bots[0]?.overruns.map((o) => ({ side: 'alpha', ...o })) || []), ...(bots[1]?.overruns.map((o) => ({ side: 'bravo', ...o })) || [])];
      return resultLine;
    },
    // the six soldiers as the runner has them after this tick, with what their bots said
    inspect() {
      const f = new Float32Array(runner.memory.buffer, runner.arena_soldiers(), 6 * SOLDIER_FLOATS);
      const soldiers = [];
      for (let i = 0; i < 6; i++) {
        const o = i * SOLDIER_FLOATS;
        const b = bots[i % 2];
        const role = b?.roles.get(i), plan = b?.plans.get(i);
        const bits = f[o + 16];
        soldiers.push({
          slot: i, team: sideOf(i), name: players[i]?.name, active: !!f[o], alive: !f[o + 2] && !!f[o], pos: [f[o + 3], f[o + 4]], vel: [f[o + 5], f[o + 6]],
          health: f[o + 7], jet: f[o + 8], jetMax: f[o + 9], weapon: weapons[f[o + 10]] || '', ammo: f[o + 11], secondary: weapons[f[o + 12]] || '', secondaryAmmo: f[o + 13],
          nades: f[o + 14], flag: !!f[o + 15], buttons: BUTTONS.filter((_, k) => bits & (1 << k)), buttonBits: bits, aim: [f[o + 17], f[o + 18]],
          respawn: f[o + 19], reload: f[o + 20],
          role: role?.name || '', goal: role?.goal || '', plan: plan || null,
          say: b ? b.says.filter((s) => s.slot === i).map((s) => ({ text: s.text, line: s.line })) : [],
        });
      }
      return { tick, soldiers, meter: { alpha: meterOf(bots[0]), bravo: meterOf(bots[1]) } };
    },
    copyMs: () => copyMs,
    memoryBytes: () => ({ runner: runner.memory.buffer.byteLength, alpha: bots[0]?.x.memory.buffer.byteLength || 0, bravo: bots[1]?.x.memory.buffer.byteLength || 0 }),
  };
  return m;
}

export { isNode };
