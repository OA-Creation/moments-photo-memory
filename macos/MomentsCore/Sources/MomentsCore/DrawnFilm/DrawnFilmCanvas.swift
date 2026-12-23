// high-risk: privacy: the page that keeps code an AI wrote away from the network, files and the app
import Foundation

/// The page a drawn film plays in: the app's own code, which starts a worker
/// for each shot, ends one that hangs, checks what it hands out and draws it
/// in the chosen style.
public enum DrawnFilmCanvas {
    /// Nothing may be loaded: no address at all but the workers and photos made on the page itself.
    public static func policy(nonce: String) -> String {
        "default-src 'none'; script-src 'nonce-\(nonce)'; worker-src blob:; img-src data:; base-uri 'none'; form-action 'none'"
    }

    public static func html(nonce: String = UUID().uuidString) -> String {
        // JSON writes "/" as "\/", so nothing in the kit can close the script tag.
        let kit: String = (try? JSONEncoder().encode(DrawnFilmKit.script)).map { String(decoding: $0, as: UTF8.self) } ?? "''"
        return """
        <!DOCTYPE html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(policy(nonce: nonce))">
        <meta http-equiv="x-dns-prefetch-control" content="off">
        <meta name="viewport" content="width=device-width, initial-scale=1, user-scalable=no">
        </head><body>
        <script nonce="\(nonce)">const KIT = \(kit);
        \(script)</script></body></html>
        """
    }

    static let script = #"""
'use strict';
const W = 960, H = 540, BOARD = '#24443c', FIRST = 3000, NEXT = 1500, DRAWING = 5000, CLOSED = 'closed for a newer version';
class Fault extends Error { constructor(code, text) { super(text); this.code = code; } }
const clamp = (x, a = 0, b = 1) => Math.min(b, Math.max(a, x));
const rand = n => { const x = Math.sin(n * 127.1) * 43758.5; return x - Math.floor(x); };

// ---------- one shot, in a worker of its own ----------
class Shot {
  constructor(cast, code) {
    this.castLines = cast.split('\n').length; this.last = Promise.resolve(); this.busy = 0; this.isFresh = true;
    const source = KIT + '\n__film(() => {\n' + cast + '\nreturn function (t, u) {\n' + code + '\n}; });', url = URL.createObjectURL(new Blob([source], { type: 'text/javascript' }));
    this.top = KIT.split('\n').length + 1;
    this.worker = new Worker(url); this.url = url;
    this.worker.onmessage = ({ data }) => data === 'idle' ? clearTimeout(this.idle) : this.settle?.(data);
    this.worker.onerror = e => { e.preventDefault?.(); this.broken = { code: 'badCode', detail: String(e.message).slice(0, 200), line: e.lineno || 0 }; this.settle?.({ fault: this.broken }); };
    this.worker.postMessage({ photos: Object.fromEntries(photos.map((p, index) => [p.id, { index, ratio: p.image ? p.image.height / p.image.width : .75 }])) });
  }
  where(line) { const n = line - this.top; return n < 1 ? '' : n <= this.castLines ? ' (cast, line ' + n + ')' : ' (shot, line ' + (n - this.castLines - 1) + ')'; }
  // One frame at a time; a frame that takes too long ends the worker for good.
  frame(t, u) { this.busy++; return this.last = this.last.catch(() => { }).then(() => new Promise((done, fail) => {
    const lost = f => fail(new Fault(FAULTS.has(f.code) ? f.code : 'badCode', String(f.detail).slice(0, 200) + this.where(+f.line)));
    if (this.broken) return lost(this.broken);
    // An answer that came while the page was busy drawing is taken first.
    let timer = setTimeout(() => { timer = setTimeout(() => this.hang('one frame took longer than ' + (this.isFresh ? FIRST : NEXT) / 1000 + ' s'), 100); }, this.isFresh ? FIRST : NEXT);
    this.settle = data => { try {
      clearTimeout(timer); this.settle = null; this.isFresh = false; if (!this.broken) this.watch();
      // Only the page itself says that the engine is at fault.
      if (data && data.fault) return lost(data.fault !== this.broken && data.fault.code === 'engine' ? { ...data.fault, code: 'badCode' } : data.fault);
      if (!data || !(data.steps instanceof Float64Array) || !Array.isArray(data.words) || data.steps.length > 300000 || data.words.length > 2000) return lost({ code: 'badDrawing', detail: 'not a drawing', line: 0 });
      done(data);
    } catch { lost({ code: 'badCode', detail: 'an answer that cannot be read', line: 0 }); } };
    this.worker.postMessage({ t, u });
  })).finally(() => { this.busy--; }); }
  // Code can go on after its frame (a promise that never ends). It has to come to rest, too.
  watch() { clearTimeout(this.idle); this.idle = setTimeout(() => { this.idle = setTimeout(() => this.hang('the code goes on after its frame'), 100); }, NEXT); this.worker.postMessage({ idle: true }); }
  hang(detail) { this.broken = { code: 'hung', detail, line: 0 }; this.close(); }
  // Whoever still waits for a frame hears that it was closed, not that the code hung.
  close() { clearTimeout(this.idle); this.worker.terminate(); URL.revokeObjectURL(this.url); this.broken ||= { code: 'engine', detail: CLOSED, line: 0 }; this.settle?.({ fault: this.broken }); }
}
const FAULTS = new Set(['badCode', 'badDrawing', 'tooHeavy', 'hung', 'engine']);

// ---------- drawing what the worker wrote down ----------
let photos = [], grain;
const low = document.createElement('canvas'); low.width = 192; low.height = 108;
const hex = c => '#' + (c >>> 8).toString(16).padStart(6, '0'), rgb = h => [1, 3, 5].map(i => parseInt(h.slice(i, i + 2), 16));
const mix = (a, b, k) => { const p = rgb(a), q = rgb(b); return '#' + p.map((v, i) => Math.round(v + (q[i] - v) * k).toString(16).padStart(2, '0')).join(''); };
const css = (h, c) => h + (c & 255).toString(16).padStart(2, '0');
function draw(canvas, { steps, words }, t, style, blanks) {
  // A small picture gets fewer, so that they can be seen there too.
  const across = canvas.width > 240 ? 192 : 72; if (low.width !== across) { low.width = across; low.height = across * 9 / 16; }
  const c = canvas.getContext('2d'), pixel = style === 'pixel', chalk = style === 'chalk', paper = style === 'paper', to = pixel ? low : canvas, g = to.getContext('2d'), rate = to.width / W;
  // Whatever a frame before left behind goes with the size.
  g.reset(); if (pixel) c.reset();
  g.setTransform(1, 0, 0, 1, 0, 0); g.fillStyle = chalk ? BOARD : '#fff'; g.fillRect(0, 0, to.width, to.height); g.setTransform(rate, 0, 0, rate, 0, 0);
  const beat = Math.floor(t * 6), shake = chalk ? 1.6 : paper ? 1 : 0, dx = (rand(beat + 7) - .5) * shake, dy = (rand(beat * 3 + 7) - .5) * shake;
  let i = 0; const top = [], held = []; let cut = null;
  const n = () => { const v = steps[i++]; if (!Number.isFinite(v)) throw new Fault('badDrawing', 'the drawing breaks off'); return v; };
  const path = p => { for (; ;) { const k = n(); switch (k) {
    case 0: return; case 3: p.translate(n(), n()); break; case 4: p.rotate(n()); break; case 5: p.scale(n(), n()); break;
    case 20: p.moveTo(n(), n()); break; case 21: p.lineTo(n(), n()); break; case 22: p.quadraticCurveTo(n(), n(), n(), n()); break; case 23: p.bezierCurveTo(n(), n(), n(), n(), n(), n()); break;
    case 24: p.arc(n(), n(), n(), n(), n(), n() === 1); break; case 25: p.ellipse(n(), n(), n(), n(), n(), n(), n(), n() === 1); break; case 26: p.rect(n(), n(), n(), n()); break;
    case 27: p.roundRect(n(), n(), n(), n(), n()); break; case 28: p.closePath(); break; case 29: p.arcTo(n(), n(), n(), n(), n()); break; default: throw new Fault('badDrawing', 'unknown step ' + k); } } };
  const end = performance.now() + DRAWING, inTime = () => { if (performance.now() > end) throw new Fault('tooHeavy', 'one frame took longer than ' + DRAWING / 1000 + ' s to draw'); };
  while (i < steps.length) { inTime(); switch (n()) {
    case 1: if (held.length > 500) throw new Fault('tooHeavy', 'more than 500 saves inside each other'); g.save(); held.push(cut); break;
    case 2: if (!held.length) throw new Fault('badDrawing', 'restore without save'); g.restore(); cut = held.pop(); break;
    case 3: g.translate(n(), n()); break; case 4: g.rotate(n()); break; case 5: g.scale(n(), n()); break; case 6: g.globalAlpha = clamp(n()); break;
    case 7: { const d = []; for (let k = clamp(n(), 0, 8); k > 0; k--) d.push(n()); g.setLineDash(d); break; }
    case 8: { const both = n() === 1; if (both) cut = { from: i, m: g.getTransform() }; g.beginPath(); path(g); g.clip(); break; }
    case 9: {
      const raw = n(), col = hex(raw), flat = n() === 1; g.save(); g.beginPath(); g.translate(dx, dy); path(g);
      if (chalk) { const q = rgb(col), light = (q[0] * .5 + q[1] * .4 + q[2] * .1) / 255; g.fillStyle = css(mix(col, BOARD, flat ? .62 : light > .72 ? .28 : .56), raw); g.fill(); if (!flat) { g.strokeStyle = css(mix(col, '#ffffff', .45), raw); g.lineWidth = 2.6; g.stroke(); } }
      else if (paper && !flat) { g.shadowColor = 'rgba(50,35,25,.33)'; g.shadowBlur = 7 * rate; g.shadowOffsetY = 4 * rate; g.fillStyle = css(col, raw); g.fill(); g.shadowColor = 'transparent'; g.strokeStyle = 'rgba(255,255,255,.4)'; g.lineWidth = 1.8; g.stroke(); }
      else { g.fillStyle = css(col, raw); g.fill(); }
      g.restore(); break;
    }
    case 10: { const raw = n(), col = hex(raw), w = n(); g.save(); g.beginPath(); path(g); g.strokeStyle = css(chalk ? mix(col, '#ffffff', .8) : col, raw); g.lineWidth = w; g.lineCap = g.lineJoin = 'round'; g.stroke(); g.restore(); break; }
    case 11: { const s = words[n()]; if (typeof s !== 'string' || s.length > 80) throw new Fault('badDrawing', 'a text is missing'); top.push({ m: g.getTransform(), alpha: g.globalAlpha, cut, s, x: n(), y: n(), size: n(), raw: n(), align: ['center', 'left', 'right'][n()] || 'center', keep: n() === 1 }); break; }
    case 12: { const p = photos[n()]; top.push({ m: g.getTransform(), alpha: g.globalAlpha, cut, p, x: n(), y: n(), w: n(), h: n() }); break; }
    default: throw new Fault('badDrawing', 'unknown step');
  } }
  for (; held.length; held.pop()) g.restore();
  // Words and photos lie on top, so that they stay clear in every style.
  c.setTransform(1, 0, 0, 1, 0, 0);
  const f = canvas.width / to.width, k = canvas.width / W;
  if (pixel) { c.imageSmoothingEnabled = false; c.drawImage(low, 0, 0, canvas.width, canvas.height); c.imageSmoothingEnabled = true; }
  if (paper || chalk) { grain ||= grained(); c.save(); c.scale(k * 1.4, k * 1.4); c.fillStyle = c.createPattern(grain, 'repeat'); c.fillRect(0, 0, W, H); c.restore(); }
  const set = m => c.setTransform(m.a * f, m.b * f, m.c * f, m.d * f, m.e * f, m.f * f);
  // What lies in the same clip is drawn in one go: the clip can be thousands of lines.
  let within = null;
  for (const q of top) {
    inTime();
    if (q.cut !== within) { if (within) c.restore(); within = q.cut; if (within) { c.save(); set(within.m); i = within.from; c.beginPath(); path(c); c.clip(); } }
    c.save(); set(q.m); c.globalAlpha = q.alpha;
    if (q.s === undefined) { if (q.p?.image && !blanks) c.drawImage(q.p.image, q.x, q.y, q.w, q.h); else { c.fillStyle = '#e9e2d6'; c.fillRect(q.x, q.y, q.w, q.h); } }
    else { c.font = clamp(q.size, 0, 2000) + 'px "ZCOOL KuaiLe","PingFang SC",-apple-system,"Noto Sans CJK SC",sans-serif'; c.textAlign = q.align; c.textBaseline = 'middle'; c.fillStyle = chalk && !q.keep ? '#fdf8ee' : css(hex(q.raw), q.raw); c.fillText(q.s, q.x, q.y); }
    c.restore();
  }
  if (within) c.restore();
  c.setTransform(1, 0, 0, 1, 0, 0);
}
function grained() { const s = document.createElement('canvas'); s.width = s.height = 220; const g = s.getContext('2d'); for (let i = 0; i < 5200; i++) { g.fillStyle = rand(i) > .5 ? 'rgba(255,255,255,.16)' : 'rgba(70,45,25,.13)'; g.fillRect(rand(i * 3) * 220, rand(i * 7 + 1) * 220, 1 + rand(i * 5) * 6, 1); } return s; }

// ---------- playing ----------
// `spans` are the shots that can be played, end to end on the player's bar.
// Ends with where it stands, the frames it showed and the gaps between them.
const screen = document.body.appendChild(document.createElement('canvas')); let turn = 0, now = null;
Object.assign(document.documentElement.style, { height: '100%', background: '#fff' }); Object.assign(document.body.style, { margin: 0, height: '100%', overflow: 'hidden' }); Object.assign(screen.style, { width: '100%', height: '100%', display: 'block', objectFit: 'contain' });
// A page nobody can see gets no animation frames; the clock goes on slowly.
const tick = () => new Promise(done => { const late = setTimeout(done, 100); requestAnimationFrame(() => { clearTimeout(late); done(); }); });
async function roll({ spans, time, style, plays, calm }) {
  const mine = ++turn, gaps = [], end = spans.length ? spans[spans.length - 1].end : 0; let last = null, warm = null, held = null;
  now = clamp(time, 0, end);
  while (mine === turn && spans.length) {
    let i = spans.length - 1; while (i > 0 && spans[i].start > now) i--;
    const s = spans[i], next = spans[i + 1];
    // Calm: one picture for each shot instead of movement.
    const t = s.from + (calm ? (s.end - s.start) * .6 : clamp(now - s.start, 0, s.end - s.start));
    if (!calm || held !== s.id) {
      let made; try { made = await at(s.id, t); } catch (e) { if (mine !== turn) break; if (e.message === CLOSED) continue; e.shot = s.id; throw e; }
      if (mine !== turn) break;
      const wide = clamp(Math.round((screen.clientWidth || W) * devicePixelRatio), 320, 1920); if (screen.width !== wide) { screen.width = wide; screen.height = Math.round(wide * 9 / 16); }
      try { draw(screen, made, t, style, false); } catch (e) { e.shot = s.id; throw e; } held = s.id;
    }
    if (!plays || now >= end) break;
    // The next shot reads its code and draws once before its turn; what is wrong with it shows then.
    if (next && warm !== next.id && s.end - now < 3) { warm = next.id; at(next.id, next.from).catch(() => { }); }
    await tick(); const stamp = performance.now(); if (last !== null) gaps.push(stamp - last);
    // After a stop of any kind the film goes on where it was; it does not jump.
    if (mine === turn) now = Math.min(end, now + Math.min(100, last === null ? 16 : stamp - last) / 1000); last = stamp;
  }
  gaps.sort((a, b) => a - b);
  return { time: now, frames: gaps.length, median: gaps[gaps.length >> 1] || 0, worst: gaps[gaps.length - 1] || 0, late: gaps.filter(g => g > 34).length };
}

// ---------- what the app asks for ----------
let film = { cast: '', shots: new Map() }, loading = Promise.resolve(); const open = new Map();
function shot(id) {
  const facts = film.shots.get(id); if (!facts) throw new Fault('missing', 'no such shot');
  let made = open.get(id); open.delete(id);
  if (!made || made.broken) { made?.close(); made = new Shot(film.cast, facts.code); }
  // The shots before and after the one on show stay warm, the others go.
  open.set(id, made); for (const [old, w] of open) { if (open.size <= 3) break; if (w.busy || w === made) continue; w.close(); open.delete(old); }
  return made;
}
const at = async (id, t) => { const { start, end } = film.shots.get(id) || { start: 0, end: 1 }; t = clamp(t, start, end - .001); return shot(id).frame(t, clamp((t - start) / (end - start))); };
const answer = async work => { try { return JSON.stringify(await work()); } catch (e) { return JSON.stringify({ fault: { code: e instanceof Fault ? e.code : 'engine', detail: String(e.message).slice(0, 300), shot: e.shot } }); } };
const stage = {
  // A film grows while it plays: shots that stay the same stay open. No pictures: the same as before.
  // One after the other, and all at once at the end: until then the player still asks for the film before.
  load: ({ cast, shots, pictures }) => loading = loading.then(() => answer(async () => {
    const ready = pictures && await Promise.all(pictures.map(async ({ id, data }) => { const image = new Image(); image.src = data; try { await image.decode(); return { id, image }; } catch { return { id, image: null }; } }));
    const before = film; film = { cast, shots: new Map(shots.map(s => [s.id, s])) }; if (ready) photos = ready;
    for (const [id, w] of open) if (ready || cast !== before.cast || film.shots.get(id)?.code !== before.shots.get(id)?.code) { w.close(); open.delete(id); }
    return {};
  })),
  still: ({ id, t, width, style, blanks }) => answer(async () => {
    const canvas = document.createElement('canvas'); canvas.width = clamp(Math.round(width), 16, 1920); canvas.height = Math.round(canvas.width * 9 / 16);
    draw(canvas, await at(id, t), t, style, blanks); return { image: canvas.toDataURL('image/jpeg', .92) };
  }),
  // Goes through a shot from end to end, as playing it would, and times the code alone.
  check: ({ id, every }) => answer(async () => {
    if (!film.shots.has(id)) throw new Fault('missing', 'no such shot');
    const { start, end } = film.shots.get(id), times = [], canvas = document.createElement('canvas'); canvas.width = 480; canvas.height = 270; let seen = false;
    for (let t = start; t < end; t += Math.max(.02, every)) { const from = performance.now(), made = await at(id, t); times.push(performance.now() - from); draw(canvas, made, t, 'flat', true); seen ||= made.steps.length > 0; }
    if (!seen) throw new Fault('blank', 'the shot draws nothing');
    times.sort((a, b) => a - b); return { median: times[times.length >> 1], worst: times[times.length - 1] };
  }),
  roll: a => answer(() => roll(a)), rest: () => answer(async () => { turn++; return { time: now }; }), now: () => answer(async () => ({ time: now })),
  close: () => answer(async () => { turn++; for (const w of open.values()) w.close(); open.clear(); return {}; })
};
"""#
}
