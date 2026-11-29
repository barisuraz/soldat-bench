// The inspector's record of a match (notes/modules.md): host.js's inspect() for every tick,
// kept compact, so that stepping back is reading, not simulating again.
//
//   const rec = new Record(match.info)
//   rec.add(match)          after each tick played (match.inspect() is read here)
//   rec.get(tick)           that tick's inspect() object again (tick 1 .. rec.ticks), or null
//   rec.compute(from, to)   each side's instructions, bank and overrun flag a tick (typed arrays)
//
// What it keeps: the six soldiers' numbers (21 floats each a tick, 504 bytes); each side's
// meter (used, bank, overrun); the bots' roles and their text (as changes); each plan once
// (a plan that is the last one shifted by the ticks since is kept as that: a plan's buttons[k]
// is for tick plan.tick + 1 + k, so the reader shifts it by the ticks since); the say lines of
// each tick that had any. Plans are dropped, oldest first, past PLAN_BYTES.
const SOLDIER_FLOATS = 21;
const PLAN_BYTES = 24 * 1024 * 1024; // (the arena page keeps less than the workshop did)

class Grow {
  constructor(T, n = 4096) { this.T = T; this.a = new T(n); this.n = 0; }
  push(v) { if (this.n === this.a.length) { const b = new this.T(this.a.length * 2); b.set(this.a); this.a = b; } this.a[this.n++] = v; }
  view(from = 0, to = this.n) { return this.a.subarray(from, to); }
}

export class Record {
  constructor(info) {
    this.info = info;
    this.ticks = 0;
    this.soldiers = new Grow(Float32Array, 6 * SOLDIER_FLOATS * 4096);
    this.used = { alpha: new Grow(Float64Array), bravo: new Grow(Float64Array) };
    this.bank = { alpha: new Grow(Float64Array), bravo: new Grow(Float64Array) };
    this.over = { alpha: new Grow(Uint8Array), bravo: new Grow(Uint8Array) };
    this.roles = Array.from({ length: 6 }, () => []); // [tick, name, goal] changes
    this.plans = Array.from({ length: 6 }, () => []); // [tick, plan, shift] changes
    this.says = new Map(); // tick -> [{slot, text, line}]
    this.planBytes = 0;
    this.planFirst = 0; // ticks before this have lost their plans
    this.hostPlan = new Array(6).fill(null); // the host's plan objects last seen
  }

  add(match) {
    const x = match.inspect();
    const t = x.tick;
    if (t !== this.ticks + 1) return; // one record a tick, in order
    this.ticks = t;
    for (const s of x.soldiers) {
      for (const v of [s.active ? 1 : 0, s.team === 'alpha' ? 1 : 2, s.alive ? 0 : 1, s.pos[0], s.pos[1], s.vel[0], s.vel[1], s.health, s.jet, s.jetMax,
        this.info.weapons.indexOf(s.weapon), s.ammo, this.info.weapons.indexOf(s.secondary), s.secondaryAmmo, s.nades, s.flag ? 1 : 0, s.buttonBits, s.aim[0], s.aim[1], s.respawn, s.reload]) this.soldiers.push(v);
      const rl = this.roles[s.slot], lastRole = rl[rl.length - 1];
      if (s.role || s.goal) { if (!lastRole || lastRole[1] !== s.role || lastRole[2] !== s.goal) rl.push([t, s.role, s.goal]); }
      const pl = this.plans[s.slot], lastPlan = pl[pl.length - 1];
      if (s.plan && s.plan !== this.hostPlan[s.slot]) {
        this.hostPlan[s.slot] = s.plan;
        // a plan that is the last one, shifted: the same buttons from the next tick on
        let same = false;
        if (lastPlan) {
          const d = lastPlan[1] ? s.plan.tick - lastPlan[1].tick : 0;
          const a = lastPlan[1]?.buttons || [], b = s.plan.buttons;
          if (d > 0 && b.length === a.length - d) { same = true; for (let i = 0; i < b.length; i++) if (b[i] !== a[i + d]) { same = false; break; } }
        }
        if (!same) {
          const p = { tick: s.plan.tick, buttons: Uint16Array.from(s.plan.buttons), aim: s.plan.aim ? Float32Array.from(s.plan.aim.flat()) : null, path: s.plan.path ? Float32Array.from(s.plan.path.flat()) : null };
          this.planBytes += 2 * p.buttons.length + 4 * ((p.aim?.length || 0) + (p.path?.length || 0)) + 64;
          pl.push([t, p]);
          this.trimPlans();
        }
      }
      if (s.say.length) {
        let v = this.says.get(t);
        if (!v) this.says.set(t, (v = []));
        for (const y of s.say) v.push({ slot: s.slot, text: y.text, line: y.line });
      }
    }
    for (const side of ['alpha', 'bravo']) {
      const mt = x.meter[side];
      this.used[side].push(mt ? mt.used : 0);
      this.bank[side].push(mt ? mt.bank : 0);
      this.over[side].push(mt && mt.overrun ? 1 : 0);
    }
  }

  trimPlans() {
    while (this.planBytes > PLAN_BYTES) {
      // the oldest plan of any soldier goes
      let k = -1, t = Infinity;
      for (let i = 0; i < 6; i++) if (this.plans[i].length > 1 && this.plans[i][0][0] < t) { t = this.plans[i][0][0]; k = i; }
      if (k < 0) return;
      const [, p] = this.plans[k].shift();
      if (p) this.planBytes -= 2 * p.buttons.length + 4 * ((p.aim?.length || 0) + (p.path?.length || 0)) + 64;
      this.planFirst = Math.max(this.planFirst, this.plans[k][0][0]);
    }
  }

  // the last change at or before tick t in a [tick, ...] list
  static at(list, t) {
    let lo = 0, hi = list.length - 1, best = -1;
    while (lo <= hi) { const mid = (lo + hi) >> 1; if (list[mid][0] <= t) { best = mid; lo = mid + 1; } else hi = mid - 1; }
    return best >= 0 ? list[best] : null;
  }

  get(t) {
    if (t < 1 || t > this.ticks) return null;
    const f = this.soldiers.a, base = (t - 1) * 6 * SOLDIER_FLOATS;
    const { weapons, buttons, players } = this.info;
    const says = this.says.get(t) || [];
    const soldiers = [];
    for (let i = 0; i < 6; i++) {
      const o = base + i * SOLDIER_FLOATS;
      const role = Record.at(this.roles[i], t);
      const pe = Record.at(this.plans[i], t);
      let plan = null;
      if (pe && pe[1]) {
        const p = pe[1];
        const two = (a) => (a ? Array.from({ length: a.length / 2 }, (_, k) => [a[2 * k], a[2 * k + 1]]) : null);
        plan = { tick: p.tick, buttons: Array.from(p.buttons), aim: two(p.aim), path: two(p.path) };
      }
      const bits = f[o + 16];
      soldiers.push({
        slot: i, team: i % 2 === 0 ? 'alpha' : 'bravo', name: players[i]?.name, active: !!f[o], alive: !!f[o] && !f[o + 2], pos: [f[o + 3], f[o + 4]], vel: [f[o + 5], f[o + 6]],
        health: f[o + 7], jet: f[o + 8], jetMax: f[o + 9], weapon: weapons[f[o + 10]] || '', ammo: f[o + 11], secondary: weapons[f[o + 12]] || '', secondaryAmmo: f[o + 13],
        nades: f[o + 14], flag: !!f[o + 15], buttons: buttons.filter((_, k) => bits & (1 << k)), buttonBits: bits, aim: [f[o + 17], f[o + 18]], respawn: f[o + 19], reload: f[o + 20],
        role: role ? role[1] : '', goal: role ? role[2] : '', plan, planLost: !plan && t < this.planFirst,
        say: says.filter((s) => s.slot === i).map((s) => ({ text: s.text, line: s.line })),
      });
    }
    const meter = {};
    for (const side of ['alpha', 'bravo']) {
      meter[side] = this.info.sides[side].module ? { used: this.used[side].a[t - 1], bank: this.bank[side].a[t - 1], increment: this.info.clock.increment, overrun: !!this.over[side].a[t - 1] } : null;
    }
    return { tick: t, soldiers, meter };
  }

  compute(from = 1, to = this.ticks) {
    const a = Math.max(0, from - 1), b = Math.min(this.ticks, to);
    const out = { from: a + 1, to: b };
    for (const side of ['alpha', 'bravo']) out[side] = { used: this.used[side].view(a, b).slice(), bank: this.bank[side].view(a, b).slice(), over: this.over[side].view(a, b).slice() };
    return out;
  }
}
