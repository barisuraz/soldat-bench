// A small WASI (preview 1) over files held in memory, for the arena's runner
// (arena.wasm): what Odin's core:os and wasi-libc ask of it, read only. One implementation
// for the browser's worker and for the tests under Node (arena/test.mjs, arena/probe.mjs).
// Adapted from the game web build's own (soldat-web-reloaded, reloaded/web/js/wasi.js and
// vfs.js, MIT): a single preopened directory "/", relative paths from it.
//
//   const wasi = createWasi({ files, onOpen, onOut })
//     files   { 'data/maps/ctf_Guardian.pms': Uint8Array, ... } (directories follow from the paths)
//     onOpen  (path, found, isDir) for each path opened or looked at (the probe's log)
//     onOut   (line, isErr) for the program's stdout and stderr
//   const inst = await WebAssembly.instantiate(module, { wasi_snapshot_preview1: wasi.imports })
//   wasi.bind(inst)

const E = { SUCCESS: 0, BADF: 8, INVAL: 28, ISDIR: 31, NOENT: 44, NOSYS: 52, NOTDIR: 54, SPIPE: 70, ROFS: 69 };
const FT = { CHAR: 2, DIR: 3, FILE: 4 };
const O_CREAT = 1, O_DIRECTORY = 2, O_TRUNC = 8;

export class WasiExit extends Error {
  constructor(code) { super('exit ' + code); this.code = code; }
}

const norm = (path) => {
  const out = [];
  for (const p of String(path).split('/')) {
    if (!p || p === '.') continue;
    if (p === '..') out.pop(); else out.push(p);
  }
  return out.join('/');
};

export function createWasi({ files = {}, args = ['arena'], onOpen = null, onOut = null } = {}) {
  // the tree: a directory is a Map of name -> node; a file { data }
  const root = new Map();
  for (const [path, data] of Object.entries(files)) {
    const parts = norm(path).split('/');
    let d = root;
    for (const p of parts.slice(0, -1)) {
      if (!d.has(p)) d.set(p, new Map());
      d = d.get(p);
    }
    d.set(parts[parts.length - 1], { data: data instanceof Uint8Array ? data : new Uint8Array(data) });
  }
  const lookup = (path) => {
    let n = root;
    for (const p of norm(path).split('/').filter(Boolean)) {
      if (!(n instanceof Map) || !n.has(p)) return null;
      n = n.get(p);
    }
    return n;
  };
  const isDir = (n) => n instanceof Map;

  let memory = null;
  const u8 = () => new Uint8Array(memory.buffer);
  const dv = () => new DataView(memory.buffer);
  const utf8 = new TextDecoder();
  const enc = new TextEncoder();
  const str = (ptr, len) => utf8.decode(u8().subarray(ptr, ptr + len));

  const fds = new Map();
  fds.set(0, { kind: 'stdin' });
  fds.set(1, { kind: 'out', buf: '' });
  fds.set(2, { kind: 'out', buf: '', err: true });
  fds.set(3, { kind: 'dir', node: root, path: '', preopen: '/' });
  let nextFd = 4;

  const out = (f, final) => {
    let i;
    while ((i = f.buf.indexOf('\n')) >= 0) {
      const line = f.buf.slice(0, i);
      f.buf = f.buf.slice(i + 1);
      if (onOut) onOut(line, !!f.err); else (f.err ? console.error : console.log)(line);
    }
    if (final && f.buf) { if (onOut) onOut(f.buf, !!f.err); f.buf = ''; }
  };
  const resolve = (dirfd, path) => {
    const d = fds.get(dirfd);
    if (!d || d.kind !== 'dir') return null;
    return norm((d.path ? d.path + '/' : '') + path);
  };
  const filestat = (ptr, n) => {
    const v = dv();
    u8().fill(0, ptr, ptr + 64);
    v.setUint8(ptr + 16, isDir(n) ? FT.DIR : FT.FILE);
    v.setBigUint64(ptr + 24, 1n, true);
    v.setBigUint64(ptr + 32, BigInt(isDir(n) ? 0 : n.data.length), true);
  };

  const imports = {
    args_sizes_get(argc, size) {
      dv().setUint32(argc, args.length, true);
      dv().setUint32(size, args.reduce((s, a) => s + enc.encode(a).length + 1, 0), true);
      return E.SUCCESS;
    },
    args_get(argv, buf) {
      let p = buf;
      args.forEach((a, i) => {
        const b = enc.encode(a);
        dv().setUint32(argv + 4 * i, p, true);
        u8().set(b, p);
        u8()[p + b.length] = 0;
        p += b.length + 1;
      });
      return E.SUCCESS;
    },
    environ_sizes_get(count, size) { dv().setUint32(count, 0, true); dv().setUint32(size, 0, true); return E.SUCCESS; },
    environ_get() { return E.SUCCESS; },
    clock_res_get(id, ptr) { dv().setBigUint64(ptr, 1000n, true); return E.SUCCESS; },
    clock_time_get(id, precision, ptr) {
      const ns = id === 0 ? BigInt(Date.now()) * 1000000n : BigInt(Math.round(performance.now() * 1e6));
      dv().setBigUint64(ptr, ns, true);
      return E.SUCCESS;
    },
    random_get(ptr, len) {
      for (let o = 0; o < len; o += 65536) crypto.getRandomValues(u8().subarray(ptr + o, ptr + Math.min(len, o + 65536)));
      return E.SUCCESS;
    },
    poll_oneoff(inPtr, outPtr, n, nev) {
      const v = dv();
      for (let i = 0; i < n; i++) {
        v.setBigUint64(outPtr + 32 * i, v.getBigUint64(inPtr + 48 * i, true), true);
        v.setUint16(outPtr + 32 * i + 8, 0, true);
        v.setUint8(outPtr + 32 * i + 10, v.getUint8(inPtr + 48 * i + 8));
      }
      v.setUint32(nev, n, true);
      return E.SUCCESS;
    },
    proc_exit(code) { throw new WasiExit(code); },
    sched_yield() { return E.SUCCESS; },
    fd_prestat_get(fd, ptr) {
      const f = fds.get(fd);
      if (!f || !f.preopen) return E.BADF;
      dv().setUint8(ptr, 0);
      dv().setUint32(ptr + 4, enc.encode(f.preopen).length, true);
      return E.SUCCESS;
    },
    fd_prestat_dir_name(fd, ptr, len) {
      const f = fds.get(fd);
      if (!f || !f.preopen) return E.BADF;
      u8().set(enc.encode(f.preopen).subarray(0, len), ptr);
      return E.SUCCESS;
    },
    fd_fdstat_get(fd, ptr) {
      const f = fds.get(fd);
      if (!f) return E.BADF;
      u8().fill(0, ptr, ptr + 24);
      dv().setUint8(ptr, f.kind === 'dir' ? FT.DIR : f.kind === 'file' ? FT.FILE : FT.CHAR);
      dv().setBigUint64(ptr + 8, 0xFFFFFFFFFFFFFFFFn, true);
      dv().setBigUint64(ptr + 16, 0xFFFFFFFFFFFFFFFFn, true);
      return E.SUCCESS;
    },
    fd_fdstat_set_flags() { return E.SUCCESS; },
    fd_filestat_get(fd, ptr) {
      const f = fds.get(fd);
      if (!f) return E.BADF;
      if (f.node) filestat(ptr, f.node);
      else { u8().fill(0, ptr, ptr + 64); dv().setUint8(ptr + 16, FT.CHAR); }
      return E.SUCCESS;
    },
    path_filestat_get(dirfd, flags, p, l, ptr) {
      const path = resolve(dirfd, str(p, l));
      const n = path === null ? null : lookup(path);
      if (onOpen) onOpen(path, !!n, isDir(n));
      if (!n) return E.NOENT;
      filestat(ptr, n);
      return E.SUCCESS;
    },
    path_open(dirfd, dirflags, p, l, oflags, rb, ri, fdflags, fdPtr) {
      const path = resolve(dirfd, str(p, l));
      if (path === null) return E.BADF;
      const n = lookup(path);
      if (onOpen) onOpen(path, !!n, isDir(n));
      if (!n) return (oflags & O_CREAT) ? E.ROFS : E.NOENT;
      if ((oflags & O_DIRECTORY) && !isDir(n)) return E.NOTDIR;
      if (oflags & O_TRUNC) return E.ROFS;
      const fd = nextFd++;
      fds.set(fd, isDir(n) ? { kind: 'dir', node: n, path } : { kind: 'file', node: n, path, pos: 0 });
      dv().setUint32(fdPtr, fd, true);
      return E.SUCCESS;
    },
    fd_close(fd) {
      const f = fds.get(fd);
      if (!f) return E.BADF;
      if (f.kind === 'out') { out(f, true); return E.SUCCESS; }
      if (fd > 3) fds.delete(fd);
      return E.SUCCESS;
    },
    fd_read(fd, iovs, n, nread) {
      const f = fds.get(fd);
      if (!f) return E.BADF;
      if (f.kind === 'dir') return E.ISDIR;
      let total = 0;
      if (f.kind === 'file') {
        const v = dv();
        for (let i = 0; i < n; i++) {
          const ptr = v.getUint32(iovs + 8 * i, true), len = v.getUint32(iovs + 8 * i + 4, true);
          const k = Math.max(0, Math.min(len, f.node.data.length - f.pos));
          u8().set(f.node.data.subarray(f.pos, f.pos + k), ptr);
          f.pos += k;
          total += k;
          if (k < len) break;
        }
      }
      dv().setUint32(nread, total, true);
      return E.SUCCESS;
    },
    fd_pread(fd, iovs, n, offset, nread) {
      const f = fds.get(fd);
      if (!f || f.kind !== 'file') return E.BADF;
      const keep = f.pos;
      f.pos = Number(offset);
      const r = imports.fd_read(fd, iovs, n, nread);
      f.pos = keep;
      return r;
    },
    fd_write(fd, iovs, n, nwritten) {
      const f = fds.get(fd);
      if (!f || f.kind !== 'out') return E.BADF;
      const v = dv();
      let total = 0;
      for (let i = 0; i < n; i++) {
        const ptr = v.getUint32(iovs + 8 * i, true), len = v.getUint32(iovs + 8 * i + 4, true);
        f.buf += utf8.decode(u8().subarray(ptr, ptr + len), { stream: true });
        total += len;
      }
      out(f, false);
      dv().setUint32(nwritten, total, true);
      return E.SUCCESS;
    },
    fd_seek(fd, offset, whence, newPtr) {
      const f = fds.get(fd);
      if (!f) return E.BADF;
      if (f.kind !== 'file') return E.SPIPE;
      let pos = Number(offset);
      if (whence === 1) pos += f.pos; else if (whence === 2) pos += f.node.data.length;
      if (pos < 0) return E.INVAL;
      f.pos = pos;
      dv().setBigUint64(newPtr, BigInt(pos), true);
      return E.SUCCESS;
    },
    fd_tell(fd, ptr) {
      const f = fds.get(fd);
      if (!f || f.kind !== 'file') return E.BADF;
      dv().setBigUint64(ptr, BigInt(f.pos), true);
      return E.SUCCESS;
    },
    fd_sync() { return E.SUCCESS; },
    fd_datasync() { return E.SUCCESS; },
    // a directory's entries: dirent (d_next u64, d_ino u64, d_namlen u32, d_type u8, pad) then the name
    fd_readdir(fd, buf, bufLen, cookie, usedPtr) {
      const f = fds.get(fd);
      if (!f || f.kind !== 'dir') return E.BADF;
      const names = [...f.node.keys()].sort();
      let used = 0;
      for (let i = Number(cookie); i < names.length && used < bufLen; i++) {
        const name = enc.encode(names[i]);
        const ent = new Uint8Array(24 + name.length);
        const e = new DataView(ent.buffer);
        e.setBigUint64(0, BigInt(i + 1), true);
        e.setBigUint64(8, BigInt(i + 1), true);
        e.setUint32(16, name.length, true);
        e.setUint8(20, isDir(f.node.get(names[i])) ? FT.DIR : FT.FILE);
        ent.set(name, 24);
        const k = Math.min(ent.length, bufLen - used);
        u8().set(ent.subarray(0, k), buf + used);
        used += k;
      }
      dv().setUint32(usedPtr, used, true);
      if (onOpen) onOpen(f.path, true, true);
      return E.SUCCESS;
    },
    // read only: nothing is written but stdout and stderr
    fd_filestat_set_size() { return E.ROFS; },
    fd_filestat_set_times() { return E.SUCCESS; },
    path_filestat_set_times() { return E.SUCCESS; },
    path_create_directory() { return E.ROFS; },
    path_remove_directory() { return E.ROFS; },
    path_unlink_file() { return E.ROFS; },
    path_rename() { return E.ROFS; },
    path_readlink() { return E.INVAL; },
    path_symlink() { return E.ROFS; },
    fd_pwrite() { return E.ROFS; },
    fd_advise() { return E.SUCCESS; },
    fd_allocate() { return E.ROFS; },
    fd_renumber() { return E.NOSYS; },
    sock_accept() { return E.NOSYS; },
    sock_recv() { return E.NOSYS; },
    sock_send() { return E.NOSYS; },
    sock_shutdown() { return E.NOSYS; },
  };
  return {
    imports,
    bind(instance) { memory = instance.exports.memory; },
  };
}

// The runner, started, with what the page or a test needs of it.
export async function openArena(module, files, { onOpen = null, onOut = null } = {}) {
  const wasi = createWasi({ files, onOpen, onOut });
  // the runner's calls for bot modules (arena/modules.odin): none here, the arena's bots are
  // all linked in (site/arena/host.js serves them for modules)
  const none = () => 0;
  const flagrun = { fr_init: none, fr_attach: none, fr_new_round: none, fr_loadout: none, fr_commands: none, fr_hear: none, fuel_left: () => (1n << 62n) };
  const inst = await WebAssembly.instantiate(module, { wasi_snapshot_preview1: wasi.imports, flagrun });
  wasi.bind(inst);
  const x = inst.exports;
  x._initialize();
  x._start();
  const mem = () => new Uint8Array(x.memory.buffer);
  const text = (n) => (n > 0 ? new TextDecoder().decode(mem().subarray(x.arena_text(), x.arena_text() + n)) : '');
  return {
    exports: x,
    bots: () => text(x.arena_bots()).split('\n').filter(Boolean).map((l) => { const [name, shared] = l.split('\t'); return { name, shared: shared === 'true' }; }),
    start(opt) {
      const cfg = new TextEncoder().encode(Object.entries(opt).map(([k, v]) => `-${k}:${v}`).join('\n'));
      const p = x.arena_input(cfg.length);
      mem().set(cfg, p);
      if (!x.arena_start(cfg.length)) throw new Error(text(x.arena_text_len()) || 'the match could not start');
    },
    step: (n) => x.arena_step(n),
    // the demo's bytes since the last take, copied out
    take() { const n = x.arena_take(); return n > 0 ? mem().slice(x.arena_out(), x.arena_out() + n) : new Uint8Array(0); },
    events: () => JSON.parse(text(x.arena_events()) || '[]'),
    stats: () => JSON.parse(text(x.arena_stats())),
    players: () => JSON.parse(text(x.arena_players()) || '[]'),
    result: () => { const t = text(x.arena_result()); return t ? JSON.parse(t) : null; },
    memoryBytes: () => x.memory.buffer.byteLength,
  };
}
