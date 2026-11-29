// The instruction meter for a bot module, as a direct binary rewrite (no dependencies), and
// the module's checks (notes/modules.md).
//
//   node modules/meter.mjs in.wasm out.wasm [--check] [--no-meter] [--bulk-shift n | --no-bulk]
//   node modules/meter.mjs --check-only in.wasm
//
// The count is scratch/limit/meter.py's (gas metering over binaryen's IR): every straight-line
// segment of code is charged its number of instructions where it starts, at the start of each
// body (a function, block, loop, if arm, else arm) and after each nested block, loop, if and
// br_if that is a statement of that body. An instruction is a binaryen IR node: every opcode
// but `end` and `else`. The binary must be in tree form (wasm-opt --no-stack-ir; a StackIR
// binary reads back into binaryen with extra scratch locals that the text pass counts), and then
// the two passes charge the same amounts in the same places.
//
// What the meter adds:
//   - a mutable i64 global, exported as `fuel`: the host sets it before a call;
//   - at each charge: fuel -= n;
//   - at the start of every function and every loop body, after its charge: trap (unreachable)
//     if fuel < 0. Unbounded work needs a loop or a call, so a call that has spent its fuel
//     stops within one straight-line stretch of code; where it stops is deterministic;
//   - memory.copy and memory.fill are charged their length >> BULK_SHIFT on top (1 per 16
//     bytes by default), as they are one instruction for any length.
// After a trap the host restores __stack_pointer; fuel < 0 tells a meter trap from a bot's own.
//
// The checks (--check): only the WASI imports the host gives (read only files, stdout and
// stderr, args, a fixed clock, a seeded random); the ABI's exports and nothing else; one
// memory of its own, not shared, at most 256 MB; no start function; no threads (atomics), no
// SIMD, no tail calls, no exceptions; at most 4 MB.

import { readFileSync, writeFileSync } from 'node:fs';

export const LIMITS = { bytes: 4 * 1024 * 1024, pages: 4096 };
export const WASI_ALLOWED = new Set([
  'args_get', 'args_sizes_get', 'environ_get', 'environ_sizes_get', 'clock_res_get', 'clock_time_get',
  'fd_advise', 'fd_close', 'fd_datasync', 'fd_fdstat_get', 'fd_fdstat_set_flags', 'fd_filestat_get',
  'fd_filestat_set_size', 'fd_filestat_set_times', 'fd_pread', 'fd_prestat_dir_name', 'fd_prestat_get',
  'fd_pwrite', 'fd_read', 'fd_readdir', 'fd_seek', 'fd_sync', 'fd_tell', 'fd_write', 'path_filestat_get',
  'path_open', 'poll_oneoff', 'proc_exit', 'random_get', 'sched_yield', 'fd_allocate', 'fd_renumber',
  'path_create_directory', 'path_remove_directory', 'path_unlink_file', 'path_rename', 'path_readlink',
  'path_symlink', 'path_filestat_set_times', 'path_link',
]);
export const ABI_EXPORTS = ['memory', '_initialize', '_start', 'abi_version', 'abi_hash', 'view_layout', 'view_ptr',
  'debug_ptr', 'debug_len', 'debug_dropped', 'input_ptr', 'init', 'attach', 'new_round', 'loadout', 'commands', 'hear',
  'debug_hook', '__stack_pointer'];
const EXPORTS_ALLOWED = new Set([...ABI_EXPORTS, 'fuel', '_end', '__heap_base', '__data_end']);

// ---------------------------------------------------------------------------------------------
// bytes

class Reader {
  constructor(buf, pos = 0, end = buf.length) { this.b = buf; this.p = pos; this.end = end; }
  u8() { if (this.p >= this.end) throw new Error('unexpected end'); return this.b[this.p++]; }
  u32() {
    let r = 0, s = 0, x;
    do { x = this.u8(); r |= (x & 0x7f) << s; s += 7; } while (x & 0x80);
    return r >>> 0;
  }
  skipLeb() { while (this.u8() & 0x80); }
  s33() { // a block type's index or a value type
    let r = 0n, s = 0n, x;
    do { x = this.u8(); r |= BigInt(x & 0x7f) << s; s += 7n; } while (x & 0x80);
    if (s < 64n && (x & 0x40)) r -= 1n << s;
    return r;
  }
  bytes(n) { const v = this.b.subarray(this.p, this.p + n); this.p += n; return v; }
  name() { const n = this.u32(); return new TextDecoder().decode(this.bytes(n)); }
}

class Writer {
  constructor(n = 1 << 16) { this.b = new Uint8Array(n); this.n = 0; }
  room(k) { if (this.n + k > this.b.length) { const c = new Uint8Array(Math.max(this.b.length * 2, this.n + k)); c.set(this.b.subarray(0, this.n)); this.b = c; } }
  u8(x) { this.room(1); this.b[this.n++] = x; }
  bytes(v) { this.room(v.length); this.b.set(v, this.n); this.n += v.length; }
  u32(x) { x >>>= 0; do { let c = x & 0x7f; x >>>= 7; if (x) c |= 0x80; this.u8(c); } while (x); }
  s64(x) { // BigInt
    x = BigInt(x);
    for (;;) {
      const c = Number(x & 0x7fn); x >>= 7n;
      if ((x === 0n && !(c & 0x40)) || (x === -1n && (c & 0x40))) { this.u8(c); return; }
      this.u8(c | 0x80);
    }
  }
  out() { return this.b.subarray(0, this.n); }
}

const lebBytes = (x) => { const w = new Writer(8); w.u32(x); return w.out(); };

// ---------------------------------------------------------------------------------------------
// the module

const SEC = { custom: 0, type: 1, import: 2, func: 3, table: 4, memory: 5, global: 6, export: 7, start: 8, elem: 9, code: 10, data: 11, datacount: 12, tag: 13 };

function readValType(r) {
  const t = r.u8();
  if (t === 0x64 || t === 0x63) { r.s33(); } // (ref ht) / (ref null ht)
  return t;
}

export function parseModule(buf) {
  if (buf[0] !== 0 || buf[1] !== 0x61 || buf[2] !== 0x73 || buf[3] !== 0x6d) throw new Error('not a WebAssembly module');
  const r = new Reader(buf, 8);
  const m = { sections: [], types: [], imports: [], funcTypes: [], importedFuncs: 0, importedGlobals: 0, globals: 0, exports: [], memories: [], importedMemories: 0, start: null };
  while (r.p < buf.length) {
    const id = r.u8();
    const size = r.u32();
    const start = r.p;
    const body = buf.subarray(start, start + size);
    const s = { id, body };
    m.sections.push(s);
    const q = new Reader(buf, start, start + size);
    if (id === SEC.type) {
      const n = q.u32();
      for (let i = 0; i < n; i++) {
        const form = q.u8();
        if (form !== 0x60) throw new Error(`type ${i}: only function types are supported`);
        const np = q.u32(); for (let k = 0; k < np; k++) readValType(q);
        const nr = q.u32(); for (let k = 0; k < nr; k++) readValType(q);
        m.types.push({ params: np, results: nr });
      }
    } else if (id === SEC.import) {
      const n = q.u32();
      for (let i = 0; i < n; i++) {
        const module = q.name(), name = q.name(), kind = q.u8();
        const imp = { module, name, kind };
        if (kind === 0) { imp.type = q.u32(); m.funcTypes.push(imp.type); m.importedFuncs++; }
        else if (kind === 1) { readValType(q); const f = q.u8(); q.u32(); if (f & 1) q.u32(); if (f & 4) q.u32(); }
        else if (kind === 2) { const f = q.u8(); imp.min = q.u32(); if (f & 1) imp.max = q.u32(); imp.shared = !!(f & 2); m.importedMemories++; m.memories.push(imp); }
        else if (kind === 3) { readValType(q); q.u8(); m.importedGlobals++; }
        else if (kind === 4) { q.u8(); q.u32(); }
        m.imports.push(imp);
      }
    } else if (id === SEC.func) {
      const n = q.u32();
      for (let i = 0; i < n; i++) m.funcTypes.push(q.u32());
    } else if (id === SEC.memory) {
      const n = q.u32();
      for (let i = 0; i < n; i++) { const f = q.u8(); const mem = { min: q.u32(), shared: !!(f & 2), memory64: !!(f & 4) }; if (f & 1) mem.max = q.u32(); m.memories.push(mem); }
    } else if (id === SEC.global) {
      m.globals = q.u32();
    } else if (id === SEC.export) {
      const n = q.u32();
      for (let i = 0; i < n; i++) m.exports.push({ name: q.name(), kind: q.u8(), index: q.u32() });
    } else if (id === SEC.start) {
      m.start = q.u32();
    } else if (id === SEC.custom) {
      s.name = q.name();
    }
    r.p = start + size;
  }
  return m;
}

// ---------------------------------------------------------------------------------------------
// the code: decode, count, rewrite

const LOAD_LO = 0x28, LOAD_HI = 0x35, STORE_LO = 0x36, STORE_HI = 0x3e;

// [pops, pushes] of the plain numeric opcodes 0x45..0xc4
function numeric(op) {
  if (op === 0x45 || op === 0x50) return [1, 1]; // eqz
  if (op <= 0x66) return [2, 1]; // comparisons
  if ((op >= 0x67 && op <= 0x69) || (op >= 0x79 && op <= 0x7b) || (op >= 0x8b && op <= 0x91) || (op >= 0x99 && op <= 0x9f)) return [1, 1];
  if (op <= 0xa6) return [2, 1];
  return [1, 1]; // conversions, reinterpretations, sign extensions
}

class MeterError extends Error {}

// One function body: its instructions decoded with their stack effects, the segments found, and
// the body written again with the charges. `fuel` is the new global's index.
function meterBody(m, fidx, body, opt, stats) {
  const r = new Reader(body);
  // locals
  const nLocalDecls = r.u32();
  const localDecls = [];
  for (let i = 0; i < nLocalDecls; i++) { const c = r.u32(); const t = readValType(r); localDecls.push([c, t]); }
  const codeStart = r.p;
  const ftype = m.types[m.funcTypes[fidx]];

  // inserts: [position in body, kind, n]  kind 'c' charge, 'k' charge + check, 'b' bulk (before op)
  const inserts = [];
  let usesBulk = false;
  // frames: {kind, h, seg: {at, k, check}, results, params, isLoop}
  const frames = [];
  const blockType = (bt) => {
    if (bt === -64n) return { params: 0, results: 0 }; // 0x40
    if (bt < 0n) return { params: 0, results: 1 }; // a value type
    const t = m.types[Number(bt)];
    if (!t) throw new MeterError(`function ${fidx}: bad block type`);
    return t;
  };
  const open = (kind, at, params, results) => { // eslint-disable-line
    frames.push({ kind, h: params, dead: false, params, results, seg: { at, k: 0, check: opt.check !== false && (kind === 'loop' || kind === 'func') } });
  };
  const flush = (f) => {
    const s = f.seg;
    if (s.k > 0 || s.check) inserts.push([s.at, s.check ? 'k' : 'c', s.k]);
    if (s.k > 0) { stats.counters++; stats.charged += s.k; if (stats.trace) stats.trace.push([s.at, s.k]); }
  };
  // a split in frame f: the segment so far is charged, a new one starts at `at`
  const split = (f, at) => { flush(f); f.seg = { at, k: 0, check: false }; };
  const pop = (f, n) => { if (f.dead) { f.h = Math.max(0, f.h - n); return; } f.h -= n; if (f.h < 0) throw new MeterError(`function ${fidx}: stack underflow at ${r.p}`); };

  open('func', codeStart, 0, ftype.results);
  while (frames.length) {
    const at = r.p;
    if (at >= body.length) throw new MeterError(`function ${fidx}: body ends inside a block`);
    const f = frames[frames.length - 1];
    const op = r.u8();
    stats.instructions++;
    if (op === 0x0b) { // end
      stats.instructions--;
      flush(f);
      frames.pop();
      if (!frames.length) { inserts.push([at, 'pre', 0]); break; } // the function's end: fuel back to the global
      const p = frames[frames.length - 1];
      p.h += f.results;
      // a block, loop or if that is a statement of its body: the next statement starts a segment
      if (p.h === 0 || p.dead) split(p, r.p);
      continue;
    }
    if (op === 0x05) { // else
      stats.instructions--;
      flush(f);
      f.h = f.params; f.dead = false;
      f.seg = { at: r.p, k: 0, check: false };
      continue;
    }
    f.seg.k++;
    if (op === 0x02 || op === 0x03 || op === 0x04) {
      const t = blockType(r.s33());
      if (op === 0x04) pop(f, 1);
      pop(f, t.params);
      open(op === 0x03 ? 'loop' : op === 0x04 ? 'if' : 'block', r.p, t.params, t.results);
      continue;
    }
    let pp = 0, pu = 0, ends = false; // pops, pushes, the rest of the body unreachable
    switch (op) {
      case 0x00: ends = true; inserts.push([at, 'pre', 0]); break; // unreachable (the bot's own trap)
      case 0x01: break; // nop
      case 0x0c: { const l = r.u32(); pp = labelArity(frames, l); ends = true; if (l === frames.length - 1) inserts.push([at, 'pre', 0]); break; } // br
      case 0x0d: { // br_if
        const l = r.u32(); const a = labelArity(frames, l);
        if (l === frames.length - 1) inserts.push([at, 'pre', 0]); // a branch out of the function
        pop(f, a + 1); f.h += a;
        if (f.h === 0 && !f.dead) split(f, r.p);
        continue;
      }
      case 0x0e: {
        const n = r.u32(); let l = 0, out = false;
        for (let i = 0; i <= n; i++) { l = r.u32(); if (l === frames.length - 1) out = true; }
        if (out) inserts.push([at, 'pre', 0]);
        pp = labelArity(frames, l) + 1; ends = true; break;
      }
      case 0x0f: pp = ftype.results; ends = true; inserts.push([at, 'pre', 0]); break; // return
      case 0x10: { const t = m.types[m.funcTypes[r.u32()]]; pp = t.params; pu = t.results; inserts.push([at, 'pre', 0], [r.p, 'post', 0]); break; }
      case 0x11: { const t = m.types[r.u32()]; r.u32(); pp = t.params + 1; pu = t.results; inserts.push([at, 'pre', 0], [r.p, 'post', 0]); break; }
      case 0x12: case 0x13: throw new MeterError('tail calls are not allowed');
      case 0x1a: pp = 1; break; // drop
      case 0x1b: pp = 3; pu = 1; break; // select
      case 0x1c: { const n = r.u32(); for (let i = 0; i < n; i++) readValType(r); pp = 3; pu = 1; break; }
      case 0x20: r.u32(); pu = 1; break;
      case 0x21: r.u32(); pp = 1; break;
      case 0x22: r.u32(); pp = 1; pu = 1; break;
      case 0x23: r.u32(); pu = 1; break;
      case 0x24: r.u32(); pp = 1; break;
      case 0x25: r.u32(); pp = 1; pu = 1; break; // table.get
      case 0x26: r.u32(); pp = 2; break; // table.set
      case 0x3f: r.u32(); pu = 1; break; // memory.size
      case 0x40: r.u32(); pp = 1; pu = 1; break; // memory.grow
      case 0x41: r.skipLeb(); pu = 1; break;
      case 0x42: r.skipLeb(); pu = 1; break;
      case 0x43: r.bytes(4); pu = 1; break;
      case 0x44: r.bytes(8); pu = 1; break;
      case 0xd0: r.s33(); pu = 1; break; // ref.null
      case 0xd1: pp = 1; pu = 1; break; // ref.is_null
      case 0xd2: r.u32(); pu = 1; break; // ref.func
      case 0xfc: {
        const sub = r.u32();
        if (sub <= 7) { pp = 1; pu = 1; }
        else if (sub === 8) { r.u32(); r.u32(); pp = 3; }
        else if (sub === 9) { r.u32(); }
        else if (sub === 10 || sub === 11) {
          if (sub === 10) { r.u32(); r.u32(); } else r.u32();
          pp = 3;
          if (opt.bulkShift !== null) { inserts.push([at, 'b', 0]); usesBulk = true; stats.bulk++; }
        }
        else if (sub === 12) { r.u32(); r.u32(); pp = 3; }
        else if (sub === 13) { r.u32(); }
        else if (sub === 14) { r.u32(); r.u32(); pp = 3; }
        else if (sub === 15) { r.u32(); pp = 2; pu = 1; }
        else if (sub === 16) { r.u32(); pu = 1; }
        else if (sub === 17) { r.u32(); pp = 3; }
        else throw new MeterError(`unknown instruction 0xfc ${sub}`);
        break;
      }
      case 0xfd: throw new MeterError('SIMD is not allowed');
      case 0xfe: throw new MeterError('threads (atomics) are not allowed');
      case 0x06: case 0x07: case 0x08: case 0x09: case 0x0a: case 0x18: case 0x19: case 0x1f:
        throw new MeterError('exceptions are not allowed');
      default:
        if (op >= LOAD_LO && op <= STORE_HI) {
          const align = r.u32(); if (align & 0x40) r.u32(); r.u32();
          if (op <= LOAD_HI) { pp = 1; pu = 1; } else pp = 2;
        } else if (op >= 0x45 && op <= 0xc4) {
          [pp, pu] = numeric(op);
        } else throw new MeterError(`unknown instruction 0x${op.toString(16)} in function ${fidx}`);
    }
    pop(f, pp);
    f.h += pu;
    if (ends) { f.dead = true; f.h = 0; }
  }
  if (r.p !== body.length) throw new MeterError(`function ${fidx}: bytes after the body's end`);

  // write it again: the local declarations as they were (byte for byte), then an i64 local
  // holding the fuel while the function runs (written back to the global before every call,
  // branch out and trap, read again after every call: a register, not memory, takes the
  // charges), and an i32 for a bulk operation's length; then the code with the charges in
  const L = ftype.params + localDecls.reduce((s, [c]) => s + c, 0);
  const tmp = L + 1;
  const w2 = new Writer(body.length + inserts.length * 20 + 16);
  w2.u32(localDecls.length + (usesBulk ? 2 : 1));
  w2.bytes(body.subarray(lebSkip(body), codeStart));
  w2.u32(1); w2.u8(0x7e);
  if (usesBulk) { w2.u32(1); w2.u8(0x7f); }
  inserts.push([codeStart, 'init', 0]);
  inserts.sort((a, b) => a[0] - b[0] || RANK[a[1]] - RANK[b[1]]);
  let pos = codeStart;
  const F = opt.fuelIndex;
  const lget = () => { w2.u8(0x20); w2.u32(L); };
  for (const [at, kind, n] of inserts) {
    w2.bytes(body.subarray(pos, at)); pos = at;
    switch (kind) {
      case 'init': case 'post': w2.u8(0x23); w2.u32(F); w2.u8(0x21); w2.u32(L); break;
      case 'pre': lget(); w2.u8(0x24); w2.u32(F); break;
      case 'b': // [.. len] -> local.tee t; fuel -= extend(t >> shift)
        w2.u8(0x22); w2.u32(tmp);
        lget(); w2.u8(0x20); w2.u32(tmp); w2.u8(0x41); w2.s64(opt.bulkShift); w2.u8(0x76); w2.u8(0xad); w2.u8(0x7d); w2.u8(0x21); w2.u32(L);
        break;
      case 'c': lget(); w2.u8(0x42); w2.s64(n); w2.u8(0x7d); w2.u8(0x21); w2.u32(L); break;
      case 'k':
        lget();
        if (n > 0) { w2.u8(0x42); w2.s64(n); w2.u8(0x7d); w2.u8(0x22); w2.u32(L); }
        // if fuel < 0: the global told, trap
        w2.u8(0x42); w2.u8(0); w2.u8(0x53); w2.u8(0x04); w2.u8(0x40); lget(); w2.u8(0x24); w2.u32(F); w2.u8(0x00); w2.u8(0x0b);
        break;
    }
  }
  w2.bytes(body.subarray(pos));
  return w2.out();
}
// at one position: what follows the instruction before (a call's reload), then the segment's
// charge, then what precedes the instruction there (a sync, a bulk charge)
const RANK = { init: -1, post: 0, c: 1, k: 1, pre: 2, b: 2 };
function lebSkip(body) { let p = 0; while (body[p] & 0x80) p++; return p + 1; }

function labelArity(frames, l) {
  const f = frames[frames.length - 1 - l];
  if (!f) throw new MeterError('branch to no label');
  return f.kind === 'loop' ? f.params : f.results;
}

// ---------------------------------------------------------------------------------------------

export function check(m, buf) {
  const errs = [];
  if (buf.length > LIMITS.bytes) errs.push(`the module is ${buf.length} bytes, over the limit of ${LIMITS.bytes}`);
  for (const i of m.imports) {
    if (i.kind === 0 && i.module === 'wasi_snapshot_preview1' && WASI_ALLOWED.has(i.name)) continue;
    if (i.kind === 0 && i.module === 'flagrun' && i.name === 'fuel_left') continue; // sdk/lib/budget.odin
    errs.push(`import not allowed: ${i.module}.${i.name} (${['function', 'table', 'memory', 'global', 'tag'][i.kind]})`);
  }
  if (m.importedMemories) errs.push('the memory must be the module\'s own');
  if (m.memories.length !== 1) errs.push(`one memory expected, found ${m.memories.length}`);
  for (const mem of m.memories) {
    if (mem.shared) errs.push('shared memory (threads) is not allowed');
    if (mem.memory64) errs.push('64-bit memory is not allowed');
    if (mem.max === undefined || mem.max > LIMITS.pages) errs.push(`memory maximum must be at most ${LIMITS.pages} pages (256 MB); it is ${mem.max ?? 'unbounded'}`);
  }
  if (m.start !== null) errs.push('a start function is not allowed');
  const names = new Set(m.exports.map((e) => e.name));
  for (const e of ABI_EXPORTS) if (!names.has(e)) errs.push(`missing export ${e}`);
  for (const e of m.exports) if (!EXPORTS_ALLOWED.has(e.name)) errs.push(`export not allowed: ${e.name}`);
  return errs;
}

// The metered module's bytes.
export function meter(buf, { bulkShift = 4, trace = false, check = true } = {}) {
  const m = parseModule(buf);
  if (m.exports.some((e) => e.name === 'fuel')) throw new MeterError('the module is metered already');
  const fuelIndex = m.importedGlobals + m.globals;
  const stats = { functions: 0, instructions: 0, counters: 0, charged: 0, bulk: 0, perFunction: trace ? [] : null, trace: null };
  const out = new Writer(buf.length * 2);
  out.bytes(buf.subarray(0, 8));
  const section = (id, body) => { out.u8(id); out.u32(body.length); out.bytes(body); };
  let haveGlobal = m.sections.some((s) => s.id === SEC.global);
  const globalSection = () => {
    const w = new Writer();
    w.u32(m.globals + 1);
    const old = m.sections.find((s) => s.id === SEC.global);
    if (old) { const r = new Reader(old.body); r.u32(); w.bytes(old.body.subarray(r.p)); }
    w.u8(0x7e); w.u8(1); w.u8(0x42); w.u8(0); w.u8(0x0b); // (mut i64) (i64.const 0)
    return w.out();
  };
  for (const s of m.sections) {
    if (s.id === SEC.custom && s.name !== 'name' && s.name !== 'target_features' && s.name !== 'producers') continue; // debug info points at old offsets
    if (!haveGlobal && (s.id > SEC.global && s.id !== SEC.custom)) { section(SEC.global, globalSection()); haveGlobal = 'done'; }
    if (s.id === SEC.global) { section(SEC.global, globalSection()); continue; }
    if (s.id === SEC.export) {
      const w = new Writer();
      const r = new Reader(s.body); const n = r.u32();
      w.u32(n + 1); w.bytes(s.body.subarray(r.p));
      const nm = new TextEncoder().encode('fuel');
      w.u32(nm.length); w.bytes(nm); w.u8(3); w.u32(fuelIndex);
      section(SEC.export, w.out());
      continue;
    }
    if (s.id === SEC.code) {
      const r = new Reader(s.body); const n = r.u32();
      const w = new Writer(s.body.length * 2);
      w.u32(n);
      for (let i = 0; i < n; i++) {
        const size = r.u32();
        const body = s.body.subarray(r.p, r.p + size);
        r.p += size;
        if (trace) stats.trace = [];
        const nb = meterBody(m, m.importedFuncs + i, body, { fuelIndex, bulkShift, check }, stats);
        if (trace) stats.perFunction.push(stats.trace.sort((a, b) => a[0] - b[0]).map((x) => x[1]));
        stats.functions++;
        w.u32(nb.length); w.bytes(nb);
      }
      section(SEC.code, w.out());
      continue;
    }
    section(s.id, s.body);
  }
  return { bytes: out.out().slice(), stats };
}

// ---------------------------------------------------------------------------------------------

if (import.meta.url === `file://${process.argv[1]}` || process.argv[1]?.endsWith('/meter.mjs')) {
  const args = process.argv.slice(2);
  const flag = (k) => args.includes(k);
  const val = (k) => { const i = args.indexOf(k); return i >= 0 ? args[i + 1] : undefined; };
  const files = args.filter((a, i) => !a.startsWith('--') && !(i > 0 && args[i - 1] === '--bulk-shift'));
  try {
    if (flag('--check-only')) {
      const buf = readFileSync(files[0]);
      const errs = check(parseModule(buf), buf);
      if (errs.length) { for (const e of errs) console.error(e); process.exit(1); }
      console.log('ok');
      process.exit(0);
    }
    const [inp, outp] = files;
    const buf = readFileSync(inp);
    let bytes = buf, stats = null;
    if (!flag('--no-meter')) {
      const bulkShift = flag('--no-bulk') ? null : +(val('--bulk-shift') ?? 4);
      ({ bytes, stats } = meter(buf, { bulkShift, check: !flag('--no-trap') }));
    }
    if (flag('--check')) {
      const m = parseModule(bytes);
      const errs = check(m, bytes);
      if (!flag('--no-meter') && !m.exports.some((e) => e.name === 'fuel')) errs.push('not metered');
      if (errs.length) { for (const e of errs) console.error(e); process.exit(1); }
      await WebAssembly.compile(bytes); // valid
    }
    writeFileSync(outp, bytes);
    console.log(stats ? `metered: ${stats.functions} functions, ${stats.instructions} instructions, ${stats.counters} counters, ${stats.bulk} bulk ops; ${buf.length} -> ${bytes.length} bytes` : `not metered: ${bytes.length} bytes`);
  } catch (e) {
    console.error(e instanceof MeterError ? e.message : (e.stack || String(e)));
    process.exit(1);
  }
}
