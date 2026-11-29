// What the bots are thinking, drawn and stored: each soldier's plan (the path it expects to take
// over the next second) over the picture, and each side's compute a tick. Used by embed.js (the
// match on the arena page and the viewer) and by tools/featured.mjs, which keeps it beside each
// featured match's demo in two small files:
//
//   featured/<n>.meter.gz   each side's compute: the most it spent in each block of BLOCK ticks
//                           (units of 0.1 M instructions) and its bank at the block's end (units of 1 M)
//   featured/<n>.plans.gz   every EVERY ticks, each soldier's plan from that tick on: up to PTS
//                           points, STEP ticks apart (the first in whole pixels, the rest as steps of
//                           2 px), fetched only when the plans are drawn
//
// Ticks here are the match's (host.js inspect().tick, from 1); the player's demo tick k shows
// match tick k + 1.

export const BLOCK = 6, EVERY = 4, PTS = 15, STEP = 4;
export const INCREMENT = 40e6, BANK = 2400e6;

// ------------------------------------------------------------------ drawing

// soldiers: [{team: 'alpha'|'bravo', alive, path: [[x, y], ...], t0, step}]: path[i] is where the
// soldier expects to be at match tick t0 + i * step; view: the player's camera, {t: [a, b, c, d], w, h}
// (a world point (x, y) is at (a x + b, c y + d) in a w x h frame). Drawn to be calm while it plays:
// a solid line, strongest at the soldier and fading out toward the plan's far end (the part that
// changes most from tick to tick), dots on whole quarter seconds of the match (so they move with
// the soldier, not along the line), sized with the camera's zoom in steps.
export function drawPlans(cv, soldiers, view) {
  const r = cv.getBoundingClientRect();
  const dpr = Math.min(2, devicePixelRatio || 1);
  const W = Math.round(r.width * dpr), H = Math.round(r.height * dpr);
  if (cv.width !== W || cv.height !== H) { cv.width = W; cv.height = H; }
  const g = cv.getContext('2d');
  g.setTransform(1, 0, 0, 1, 0, 0);
  g.clearRect(0, 0, W, H);
  if (!soldiers || !view || !view.w) return;
  const fx = r.width / view.w, fy = r.height / view.h;
  const [a, b, c, d] = view.t;
  const P = (p) => [(a * p[0] + b) * fx, (c * p[1] + d) * fy];
  g.setTransform(dpr, 0, 0, dpr, 0, 0);
  g.lineCap = 'round';
  g.lineJoin = 'round';
  // a: CSS pixels a world pixel; in tenths, so a slow zoom does not make the lines breathe
  const z = Math.round(Math.max(0.4, Math.min(1.1, a * fx)) * 10) / 10;
  for (const s of soldiers) {
    const path = s.path;
    if (!s.alive || !path || path.length < 2) continue;
    const rgb = s.team === 'alpha' || s.team === 1 ? '255,138,126' : '138,184,255';
    const pts = path.map(P);
    const [x0, y0] = pts[0], [x1, y1] = pts[pts.length - 1];
    const fade = (alpha, color) => {
      const gr = g.createLinearGradient(x0, y0, x1 === x0 && y1 === y0 ? x0 + 1 : x1, y1);
      gr.addColorStop(0, `rgba(${color},${alpha})`);
      gr.addColorStop(1, `rgba(${color},${alpha * 0.15})`);
      return gr;
    };
    const line = (w, style) => {
      g.strokeStyle = style; g.lineWidth = w * z;
      g.beginPath();
      pts.forEach(([x, y], i) => { if (i) g.lineTo(x, y); else g.moveTo(x, y); });
      g.stroke();
    };
    line(3, fade(0.28, '0,0,0'));    // a faint dark edge, for light maps
    line(1.4, fade(0.75, rgb));
    // a dot where each quarter second of the match falls on the plan
    const step = s.step || 1, t0 = s.t0 || 0;
    g.fillStyle = `rgb(${rgb})`;
    for (let i = 1; i < pts.length; i++) {
      const t = t0 + i * step;
      if (Math.floor(t / 15) === Math.floor((t - step) / 15)) continue;
      g.globalAlpha = 0.75 * (1 - 0.8 * (i / (pts.length - 1)));
      g.beginPath(); g.arc(pts[i][0], pts[i][1], 1.8 * z, 0, 7); g.fill();
    }
    g.globalAlpha = 1;
  }
}

// a soldier's plan as inspect() gives it, from the tick after match tick t on: one point a tick
// (a plan's entry k is for tick plan.tick + 1 + k)
export function pathFrom(plan, t) {
  if (!plan || !plan.path) return null;
  const k = Math.max(0, t - plan.tick);
  const p = plan.path.slice(k, k + 61);
  return p.length > 1 ? p : null;
}

// ------------------------------------------------------------------ the stored form

const MAGIC_METER = 0x544d5246, MAGIC_PLANS = 0x4c505246; // 'FRMT', 'FRPL'

// Collects a match tick by tick (featured.mjs: rec.add(match.inspect()) after each tick) and
// writes the two files' bytes.
export class ThinkRecord {
  constructor(sides) { // sides: {alpha: bool, bravo: bool}: is it a module (metered)?
    this.sides = sides;
    this.used = { alpha: [], bravo: [] };
    this.bank = { alpha: [], bravo: [] };
    this.plans = []; // bytes, one sample after another
    this.samples = 0;
    this.ticks = 0;
  }

  add(x) {
    const t = x.tick;
    this.ticks = t;
    const b = Math.floor((t - 1) / BLOCK);
    for (const side of ['alpha', 'bravo']) {
      const m = x.meter[side];
      if (!m) continue;
      this.used[side][b] = Math.max(this.used[side][b] || 0, m.used);
      this.bank[side][b] = m.bank;
    }
    if ((t - 1) % EVERY) return;
    const out = [];
    for (const s of x.soldiers) {
      const full = s.alive ? pathFrom(s.plan, t) : null;
      const pts = [];
      if (full) for (let i = 0; i < full.length && pts.length < PTS; i += STEP) pts.push(full[i]);
      if (pts.length < 2) { out.push(0); continue; }
      out.push(pts.length);
      const i16 = (v) => Math.max(-32768, Math.min(32767, Math.round(v)));
      let rx = i16(pts[0][0]), ry = i16(pts[0][1]);
      out.push(rx & 255, (rx >> 8) & 255, ry & 255, (ry >> 8) & 255);
      for (let i = 1; i < pts.length; i++) {
        const dx = Math.max(-127, Math.min(127, Math.round((pts[i][0] - rx) / 2)));
        const dy = Math.max(-127, Math.min(127, Math.round((pts[i][1] - ry) / 2)));
        rx += dx * 2; ry += dy * 2;
        out.push(dx & 255, dy & 255);
      }
    }
    this.plans.push(Uint8Array.from(out));
    this.samples++;
  }

  meterBytes() {
    const blocks = Math.ceil(this.ticks / BLOCK);
    const present = ['alpha', 'bravo'].filter((s) => this.sides[s]);
    const buf = new ArrayBuffer(16 + present.length * 4 * blocks + 4);
    const dv = new DataView(buf);
    dv.setUint32(0, MAGIC_METER, true); dv.setUint16(4, 1, true); dv.setUint16(6, BLOCK, true);
    dv.setUint32(8, blocks, true); dv.setUint32(12, this.ticks, true);
    dv.setUint8(16, this.sides.alpha ? 1 : 0); dv.setUint8(17, this.sides.bravo ? 1 : 0);
    let o = 20;
    for (const side of present) {
      for (let i = 0; i < blocks; i++, o += 2) dv.setUint16(o, Math.min(65535, Math.round((this.used[side][i] || 0) / 1e5)), true);
      for (let i = 0; i < blocks; i++, o += 2) dv.setUint16(o, Math.min(65535, Math.round((this.bank[side][i] || 0) / 1e6)), true);
    }
    return new Uint8Array(buf, 0, o);
  }

  plansBytes() {
    const n = this.plans.reduce((t, p) => t + p.length, 0);
    const out = new Uint8Array(16 + n);
    const dv = new DataView(out.buffer);
    dv.setUint32(0, MAGIC_PLANS, true); dv.setUint16(4, 1, true); dv.setUint8(6, EVERY); dv.setUint8(7, PTS);
    dv.setUint8(8, STEP); dv.setUint32(12, this.samples, true);
    let o = 16;
    for (const p of this.plans) { out.set(p, o); o += p.length; }
    return out;
  }
}

// the meter file read: meter.at(side, t) -> {used, bank} (the block's most and its bank), or null
export function readMeter(bytes) {
  const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  if (dv.getUint32(0, true) !== MAGIC_METER) throw new Error('not a meter file');
  const block = dv.getUint16(6, true), blocks = dv.getUint32(8, true), ticks = dv.getUint32(12, true);
  const has = { alpha: !!dv.getUint8(16), bravo: !!dv.getUint8(17) };
  const sides = {};
  let o = 20;
  for (const side of ['alpha', 'bravo']) {
    if (!has[side]) continue;
    const used = new Float64Array(blocks), bank = new Float64Array(blocks);
    for (let i = 0; i < blocks; i++, o += 2) used[i] = dv.getUint16(o, true) * 1e5;
    for (let i = 0; i < blocks; i++, o += 2) bank[i] = dv.getUint16(o, true) * 1e6;
    sides[side] = { used, bank };
  }
  return {
    ticks, block,
    at(side, t) {
      const s = sides[side];
      if (!s) return null;
      const i = Math.max(0, Math.min(blocks - 1, Math.floor((t - 1) / block)));
      return { used: s.used[i], bank: s.bank[i] };
    },
  };
}

// the plans file read: plans.at(t) -> six {team, alive, path, step} (the sample at or before t)
export function readPlans(bytes) {
  const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  if (dv.getUint32(0, true) !== MAGIC_PLANS) throw new Error('not a plans file');
  const every = dv.getUint8(6), step = dv.getUint8(8), samples = dv.getUint32(12, true);
  const starts = new Uint32Array(samples);
  let o = 16;
  for (let s = 0; s < samples; s++) {
    starts[s] = o;
    for (let k = 0; k < 6; k++) { const n = bytes[o++]; if (n) o += 4 + 2 * (n - 1); }
  }
  const i8 = (v) => (v > 127 ? v - 256 : v);
  return {
    every, step, samples,
    at(t) {
      const s = Math.floor((t - 1) / every);
      if (s < 0 || s >= samples) return null;
      let p = starts[s];
      const out = [];
      for (let k = 0; k < 6; k++) {
        const n = bytes[p++];
        const team = k % 2 === 0 ? 'alpha' : 'bravo';
        if (!n) { out.push({ team, alive: false, path: null }); continue; }
        let x = dv.getInt16(p, true), y = dv.getInt16(p + 2, true);
        p += 4;
        const path = [[x, y]];
        for (let i = 1; i < n; i++, p += 2) { x += i8(bytes[p]) * 2; y += i8(bytes[p + 1]) * 2; path.push([x, y]); }
        out.push({ team, alive: true, path, step, t0: s * every + 2 });
      }
      return out;
    },
  };
}

// a .gz fetched and unpacked (the browser's own DecompressionStream)
export async function fetchGz(url) {
  const r = await fetch(url);
  if (!r.ok) throw new Error(`${url}: HTTP ${r.status}`);
  const body = r.body.pipeThrough(new DecompressionStream('gzip'));
  return new Uint8Array(await new Response(body).arrayBuffer());
}
