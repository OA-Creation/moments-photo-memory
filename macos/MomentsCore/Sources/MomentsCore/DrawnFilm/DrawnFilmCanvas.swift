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
let photos = [], grain, spread;
// Drawn without the graphics chip. On an iPhone the chip draws a shape's first picture a trace differently from the next ones.
const PLAIN = { willReadFrequently: true };
const low = document.createElement('canvas'); low.width = 192; low.height = 108; low.getContext('2d', PLAIN);
const hex = c => '#' + (c >>> 8).toString(16).padStart(6, '0'), rgb = h => [1, 3, 5].map(i => parseInt(h.slice(i, i + 2), 16));
const mix = (a, b, k) => { const p = rgb(a), q = rgb(b); return '#' + p.map((v, i) => Math.round(v + (q[i] - v) * k).toString(16).padStart(2, '0')).join(''); };
const css = (h, c) => h + (c & 255).toString(16).padStart(2, '0');
// ---------- the picture book's hand (style 'flat') ----------
// All its settings, in the film's own units (960 across). An edge strays up to `edge` from straight, always the same way;
// `round` is the share of that left for whole circles, `fine` for faces and thin lines. On top of it only the outline moves,
// up to `shake`, `beats` times a second: a shape itself never changes. `outline` and `dark` say how wide and how dark the
// outline is, `blend` how far colours go towards the paper.
const HAND = { edge: 1.9, round: .5, fine: .35, shake: .84, beats: 12, wave: 34, piece: 9, outline: 2.3, widest: 3, dark: .62, ink: '#2a2420', paper: '#faf6ec', sheet: '#fffdf6', blend: .1 };
const TILE = 64, PHASES = 5, STILL = 5, FINE = 6; let drift, sheet, plain;
// Soft noise between -1 and 1 that repeats after `TILE`: made once, looked up for every point.
const field = seed => { const f = new Float32Array(TILE * TILE); for (let i = 0; i < f.length; i++) { let h = Math.imul(i + 1, 374761393) ^ Math.imul(seed + 1, 668265263); h = Math.imul(h ^ h >>> 13, 1274126177); f[i] = ((h ^ h >>> 16) >>> 0) / 2147483648 - 1; } return f; };
const soft = (f, x, y) => { const a = Math.floor(x), b = Math.floor(y); let u = x - a, v = y - b; u *= u * (3 - 2 * u); v *= v * (3 - 2 * v); const l = a & 63, r = l + 1 & 63, o = (b & 63) * TILE, p = (b + 1 & 63) * TILE; return (f[o + l] * (1 - u) + f[o + r] * u) * (1 - v) + (f[p + l] * (1 - u) + f[p + r] * u) * v; };
// Where the points go: for the outline in each phase, for what lies still, and for what is fine; each once more for whole circles.
const drifts = () => {
  const way = (edge, k) => [0, 1].map(axis => { const g = k < PHASES && field(10 + k * 2 + axis); return field(1 + axis).map((v, i) => v * edge + (g ? g[i] * HAND.shake : 0)); });
  return Array.from({ length: PHASES + 2 }, (_, k) => [1, HAND.round].map(share => way(HAND.edge * share * (k === FINE ? HAND.fine : 1), k)));
};
// Takes a path as a canvas does and hands it on in short pieces, each point a little astray.
class Hand {
  // The waves keep their length on the screen and stay on their shape while the camera moves in: two sizes, one fading into
  // the other. `size` is how large the shape is drawn, across and down: one can be squeezed.
  constructor(to, ways, size, inTime) { const deep = Math.log2(Math.sqrt(size[0] * size[1])), whole = Math.floor(deep), rate = 2 ** (whole - deep) / HAND.wave; Object.assign(this, { to, ways, way: ways[0], size, inTime, rate: [rate * size[0], rate * size[1]], more: deep - whole, m: [1, 0, 0, 1, 0, 0], p: null, first: null, points: 0 }); }
  at(x, y) { const m = this.m; return [m[0] * x + m[2] * y + m[4], m[1] * x + m[3] * y + m[5]]; }
  // Counted from where the shape begins, so that it stays the same shape wherever its points are.
  put(x, y, begins) { if ((++this.points & 4095) === 0) this.inTime(); this.from ||= [x, y]; const a = (x - this.from[0]) * this.rate[0], b = (y - this.from[1]) * this.rate[1], k = this.more, off = f => soft(f, a, b) * (1 - k) + (k && soft(f, a * 2, b * 2) * k); x += off(this.way[0]) / this.size[0]; y += off(this.way[1]) / this.size[1]; begins ? this.to.moveTo(x, y) : this.to.lineTo(x, y); }
  // Into how many pieces a stretch is cut. A path with far too many keeps the ones it came with.
  pieces(long, least, most) { return this.points > PIECES ? least : clamp(Math.ceil(long / HAND.piece), least, most) || least; }
  far(a, b) { return Math.hypot((b[0] - a[0]) * this.size[0], (b[1] - a[1]) * this.size[1]); }
  begin(q) { this.put(q[0], q[1], true); this.p = this.first = q; }
  go(q) { if (!this.p) return this.begin(q); const [a, b] = this.p, n = this.pieces(this.far(this.p, q), 1, 400); for (let i = 1; i <= n; i++) this.put(a + (q[0] - a) * i / n, b + (q[1] - b) * i / n); this.p = q; }
  curve(point, long) { const n = this.pieces(long, 6, 60); for (let i = 1; i <= n; i++) { const q = point(i / n); this.put(q[0], q[1]); this.p = q; } }
  translate(x, y) { const [e, f] = this.at(x, y); this.m[4] = e; this.m[5] = f; }
  rotate(t) { const [a, b, c, d] = this.m, C = Math.cos(t), S = Math.sin(t); this.m.splice(0, 4, a * C + c * S, b * C + d * S, c * C - a * S, d * C - b * S); }
  scale(x, y) { const m = this.m; m[0] *= x; m[1] *= x; m[2] *= y; m[3] *= y; }
  moveTo(x, y) { this.begin(this.at(x, y)); }
  lineTo(x, y) { this.go(this.at(x, y)); }
  quadraticCurveTo(a, b, x, y) { this.bezier([this.at(a, b)], this.at(x, y)); }
  bezierCurveTo(a, b, c, d, x, y) { this.bezier([this.at(a, b), this.at(c, d)], this.at(x, y)); }
  bezier(c, q) {
    if (!this.p) this.begin(c[0]); const p = this.p, all = [p, ...c, q]; let long = 0; for (let i = 1; i < all.length; i++) long += this.far(all[i - 1], all[i]);
    this.curve(c.length === 1 ? k => { const j = 1 - k, a = j * j, b = 2 * j * k, d = k * k; return [a * p[0] + b * c[0][0] + d * q[0], a * p[1] + b * c[0][1] + d * q[1]]; }
      : k => { const j = 1 - k, a = j * j * j, b = 3 * j * j * k, d = 3 * j * k * k, e = k * k * k; return [a * p[0] + b * c[0][0] + d * c[1][0] + e * q[0], a * p[1] + b * c[0][1] + d * c[1][1] + e * q[1]]; }, long);
  }
  arc(x, y, r, a, b, back) { this.ellipse(x, y, r, r, 0, a, b, back); }
  ellipse(x, y, rx, ry, turn, a, b, back) {
    const T = Math.PI * 2, C = Math.cos(turn), S = Math.sin(turn), on = q => { const u = rx * Math.cos(q), v = ry * Math.sin(q); return this.at(x + u * C - v * S, y + u * S + v * C); };
    let w = back ? a - b : b - a; w = w >= T ? T : (w % T + T) % T; if (w === T) this.way = this.ways[1]; const from = on(a); this.p ? this.go(from) : this.begin(from);
    this.curve(k => on(a + (back ? -w : w) * k), Math.max(20 * HAND.piece, w * Math.max(rx, ry) * Math.hypot(this.m[0], this.m[1]) * Math.max(...this.size))); if (w === T) this.to.closePath();
  }
  // What fills the whole picture has no edge to show, and is most of a sky.
  rect(x, y, w, h) { const [e, f] = this.at(x, y); if (Math.abs(w * this.m[0]) * this.size[0] > W * 1.5 && !this.m[1]) { this.points += 4; this.to.rect(e, f, w * this.m[0], h * this.m[3]); return; } this.moveTo(x, y); this.lineTo(x + w, y); this.lineTo(x + w, y + h); this.lineTo(x, y + h); this.closePath(); }
  roundRect(x, y, w, h, r) { r = Math.min(r, Math.abs(w) / 2, Math.abs(h) / 2); const X = x + w, Y = y + h; this.moveTo(x + r, y); this.lineTo(X - r, y); this.quadraticCurveTo(X, y, X, y + r); this.lineTo(X, Y - r); this.quadraticCurveTo(X, Y, X - r, Y); this.lineTo(x + r, Y); this.quadraticCurveTo(x, Y, x, Y - r); this.lineTo(x, y + r); this.quadraticCurveTo(x, y, x + r, y); this.closePath(); }
  // As a canvas does it: a line to where the circle touches, then along the circle to where it touches the other side.
  arcTo(a, b, c, d, r) {
    if (!this.p) return this.begin(this.at(a, b));
    const [A, B, C, D, E, F] = this.m, det = A * D - B * C, X = this.p[0] - E, Y = this.p[1] - F, px = (D * X - C * Y) / det - a, py = (A * Y - B * X) / det - b, qx = c - a, qy = d - b, p = Math.hypot(px, py), q = Math.hypot(qx, qy);
    const turn = Math.acos(clamp((px * qx + py * qy) / (p * q), -1, 1)), far = r / Math.tan(turn / 2); if (!(r > 0 && far < 1e9 && turn < Math.PI - 1e-6)) return this.lineTo(a, b);
    const ux = px / p, uy = py / p, vx = qx / q, vy = qy / q, mid = r / Math.sin(turn / 2) / Math.hypot(ux + vx, uy + vy), x = a + (ux + vx) * mid, y = b + (uy + vy) * mid, side = ux * vy - uy * vx > 0;
    this.arc(x, y, r, Math.atan2(b + uy * far - y, a + ux * far - x), Math.atan2(b + vy * far - y, a + vx * far - x), side);
  }
  closePath() { if (!this.first) return; this.go(this.first); this.to.closePath(); }
}
// Most shapes are the same from frame to frame, only elsewhere: one drawn by hand before is used again, not worked out again.
// Two halves: when the new one is full, the old one goes. `points` counts the numbers a shape came with, too.
// PIECES: from there on a path is not cut any finer; FRAME: from there on a frame goes on without the hand, as the other styles do.
const LONG = { 3: 2, 4: 1, 5: 2, 20: 2, 21: 2, 22: 4, 23: 6, 24: 6, 25: 8, 26: 4, 27: 5, 28: 0, 29: 5 }, FULL = 250000, PIECES = 12000, FRAME = 150000; let fresh = new Map(), stale = new Map(), points = 0;
const same = (kept, steps, from) => { for (let j = 0; j < kept.length; j++) if (kept[j] !== steps[from + j]) return false; return true; };
const drawnBefore = (key, steps, from) => { let k = fresh.get(key); if (!k && (k = stale.get(key))) keep(key, k); return k && same(k.steps, steps, from) ? k : null; };
const keep = (key, k) => { if (k.points > FULL / 4) return; if ((points += k.points) > FULL) { stale = fresh; fresh = new Map(); points = k.points; } fresh.set(key, k); };
// The paper: soft specks and fibres. It lies still under the film, and is kept as large as the picture.
const papered = wide => { if (sheet?.width === wide) return sheet; plain ||= speckled(); sheet = document.createElement('canvas'); sheet.width = wide; sheet.height = Math.round(wide * 9 / 16); sheet.getContext('2d').drawImage(plain, 0, 0, sheet.width, sheet.height); return sheet; };
const speckled = () => { const s = document.createElement('canvas'), f = field(7); s.width = W; s.height = H; const g = s.getContext('2d'), base = rgb(HAND.sheet), d = g.createImageData(W, H);
  for (let y = 0, i = 0; y < H; y++) for (let x = 0; x < W; x++, i += 4) { const k = soft(f, x * .8, y * .8) * 9 + soft(f, x * .3, y * .3) * 7 + soft(f, x * .02, y * .02) * 5 + soft(f, x * .05, y * .7) * 6 - 6; for (let j = 0; j < 3; j++) d.data[i + j] = base[j] + k; d.data[i + 3] = 255; }
  g.putImageData(d, 0, 0); return s; };

// `ease`: 1 leaves out the shake, 2 the paper too, for a device that cannot keep up. What moves stays as it is.
function draw(canvas, { steps, words }, t, style, blanks, ease = 0) {
  const c = canvas.getContext('2d'), pixel = style === 'pixel', chalk = style === 'chalk', paper = style === 'paper', hand = !pixel && !chalk && !paper, to = pixel ? low : canvas, g = to.getContext('2d'), rate = to.width / W;
  // Whatever a frame before left behind goes with the size.
  g.reset(); if (pixel) c.reset();
  g.setTransform(1, 0, 0, 1, 0, 0); g.fillStyle = chalk ? BOARD : hand ? HAND.paper : '#fff'; g.fillRect(0, 0, to.width, to.height); g.setTransform(rate, 0, 0, rate, 0, 0);
  // A little larger, so that an edge gone astray never bares the picture's own.
  if (hand) g.transform(1.014, 0, 0, 1.014, W * -.007, H * -.007);
  const beat = Math.floor(t * 6), shake = chalk ? 1.6 : paper ? 1 : 0, dx = (rand(beat + 7) - .5) * shake, dy = (rand(beat * 3 + 7) - .5) * shake;
  let i = 0; const top = [], held = []; let cut = null;
  const n = () => { const v = steps[i++]; if (!Number.isFinite(v)) throw new Fault('badDrawing', 'the drawing breaks off'); return v; };
  const path = p => { for (; ;) { const k = n(); switch (k) {
    case 0: return; case 3: p.translate(n(), n()); break; case 4: p.rotate(n()); break; case 5: p.scale(n(), n()); break;
    case 20: p.moveTo(n(), n()); break; case 21: p.lineTo(n(), n()); break; case 22: p.quadraticCurveTo(n(), n(), n(), n()); break; case 23: p.bezierCurveTo(n(), n(), n(), n(), n(), n()); break;
    case 24: p.arc(n(), n(), n(), n(), n(), n() === 1); break; case 25: p.ellipse(n(), n(), n(), n(), n(), n(), n(), n() === 1); break; case 26: p.rect(n(), n(), n(), n()); break;
    case 27: p.roundRect(n(), n(), n(), n(), n()); break; case 28: p.closePath(); break; case 29: p.arcTo(n(), n(), n(), n(), n()); break; default: throw new Fault('badDrawing', 'unknown step ' + k); } } };
  const end = performance.now() + DRAWING, inTime = () => { if (performance.now() > end) throw new Fault('tooHeavy', 'one frame took longer than ' + DRAWING / 1000 + ' s to draw'); };
  // A thumbnail is too small for the difference to show.
  const moves = hand && canvas.width >= 480 && (drift ||= drifts()), sizes = () => { const m = g.getTransform(); return [Math.hypot(m.a, m.b), Math.hypot(m.c, m.d)].map(v => Math.max(.02, v / rate)); }, zoom = () => { const [a, b] = sizes(); return Math.sqrt(a * b); };
  let spent = 0;
  const moving = ease ? STILL : Math.floor(t * HAND.beats + 1e-6) % PHASES;
  // Moves inside a path shape only that path, whether it is drawn by hand or not; only those of a clip go on (`goOn`).
  const trace = phase => {
    if (!moves || spent > FRAME) { const m = g.getTransform(); path(g); g.setTransform(m); return null; }
    // Close enough sizes share one drawing.
    const [across, down] = sizes().map(v => Math.round(Math.log2(v) * 8)), from = i; let key = Math.imul(Math.imul(across + 99, 251) + down, 31) + phase, j = i;
    for (; steps[j] in LONG; j += LONG[steps[j]] + 1) for (let q = j; q <= j + LONG[steps[j]]; q++) key = Math.imul(key ^ steps[q] * 4096, 16777619) ^ key >>> 15;
    const before = drawnBefore(key, steps, from); if (before && before.across === across && before.down === down && before.phase === phase) { i = from + before.steps.length; spent += before.points; return before.shape; }
    const shape = new Path2D(), by = new Hand(shape, moves[phase], [2 ** (across / 8), 2 ** (down / 8)], inTime); path(by); const cost = by.points + i - from + 20; spent += cost; keep(key, { shape, across, down, phase, steps: steps.slice(from, i), points: cost }); return shape;
  };
  const goOn = from => { for (let j = from; j < i; j += (LONG[steps[j]] ?? 0) + 1) { if (steps[j] === 3) g.translate(steps[j + 1], steps[j + 2]); else if (steps[j] === 4) g.rotate(steps[j + 1]); else if (steps[j] === 5) g.scale(steps[j + 1], steps[j + 2]); } };
  // The outline of what was just filled, from the step `from` on.
  const edge = from => { i = from; g.beginPath(); return trace(moving); };
  const fill = shape => shape ? g.fill(shape) : g.fill(), stroke = shape => shape ? g.stroke(shape) : g.stroke();
  // The kit's `sky` comes as 18 bands of one size. Here each runs into the next instead of ending in a step; stripes of any other kind stay stripes.
  let band = null; const smooth = (from, above, g) => {
    if (steps[from] !== 26 || i !== from + 6 || steps[from + 1] !== -W || steps[from + 3] !== W * 3 || Math.abs(steps[from + 4] - H / 18 - 2) > 1e-6 || (steps[from - 2] & 255) !== 255 || g.globalAlpha !== 1) return null;
    const next = { col: g.fillStyle, x: steps[from + 1], y: steps[from + 2] + steps[from + 4] / 2, w: steps[from + 3], ends: i };
    if (above && above.ends === from - 3 && Math.abs(next.y - above.y - H / 18) < 1e-6) { const fade = g.createLinearGradient(0, above.y, 0, next.y); fade.addColorStop(0, above.col); fade.addColorStop(1, next.col); g.fillStyle = fade; g.fillRect(next.x, above.y, next.w, next.y - above.y); }
    return next;
  };
  while (i < steps.length) { inTime(); switch (n()) {
    case 1: if (held.length > 500) throw new Fault('tooHeavy', 'more than 500 saves inside each other'); g.save(); held.push(cut); break;
    case 2: if (!held.length) throw new Fault('badDrawing', 'restore without save'); g.restore(); cut = held.pop(); break;
    case 3: g.translate(n(), n()); break; case 4: g.rotate(n()); break; case 5: g.scale(n(), n()); break; case 6: g.globalAlpha = clamp(n()); break;
    case 7: { const d = []; for (let k = clamp(n(), 0, 8); k > 0; k--) d.push(n()); g.setLineDash(d); break; }
    case 8: { const both = n() === 1; if (both) cut = { from: i, m: g.getTransform() }; g.beginPath(); const from = i, shape = trace(STILL); shape ? g.clip(shape) : g.clip(); goOn(from); break; }
    case 9: {
      const raw = n(), col = hex(raw), flat = n() === 1; g.save(); g.beginPath(); g.translate(dx, dy); const from = i, shape = hand ? trace(flat ? FINE : STILL) : path(g);
      if (chalk) { const q = rgb(col), light = (q[0] * .5 + q[1] * .4 + q[2] * .1) / 255; g.fillStyle = css(mix(col, BOARD, flat ? .62 : light > .72 ? .28 : .56), raw); g.fill(); if (!flat) { g.strokeStyle = css(mix(col, '#ffffff', .45), raw); g.lineWidth = 2.6; g.stroke(); } }
      else if (paper && !flat) { g.shadowColor = 'rgba(50,35,25,.33)'; g.shadowBlur = 7 * rate; g.shadowOffsetY = 4 * rate; g.fillStyle = css(col, raw); g.fill(); g.shadowColor = 'transparent'; g.strokeStyle = 'rgba(255,255,255,.4)'; g.lineWidth = 1.8; g.stroke(); }
      else if (hand) { g.fillStyle = css(mix(col, HAND.paper, HAND.blend), raw); fill(shape); if (flat) band = smooth(from, band, g); else { g.strokeStyle = css(mix(col, HAND.ink, HAND.dark), raw); g.lineWidth = Math.min(HAND.widest, HAND.outline / Math.sqrt(zoom())); g.lineCap = g.lineJoin = 'round'; stroke(edge(from)); } }
      else { g.fillStyle = css(col, raw); g.fill(); }
      g.restore(); break;
    }
    case 10: { const raw = n(), col = hex(raw), w = n(); g.save(); g.beginPath(); g.lineCap = g.lineJoin = 'round';
      // A thick line is an arm or a rope and gets an outline underneath, unless one could see it through the line; a thin one is drawn with the pen itself.
      const from = i, thick = hand && w > 5, shape = hand ? trace(thick ? STILL : FINE) : path(g); if (thick && (raw & 255) === 255 && g.globalAlpha === 1) { g.strokeStyle = css(mix(col, HAND.ink, HAND.dark), raw); g.lineWidth = w + HAND.outline * 1.75; stroke(edge(from)); if (!shape) { i = from; g.beginPath(); trace(FINE); } }
      g.strokeStyle = css(chalk ? mix(col, '#ffffff', .8) : hand ? mix(col, HAND.paper, HAND.blend) : col, raw); g.lineWidth = w; stroke(shape); g.restore(); break; }
    case 11: { const s = words[n()]; if (typeof s !== 'string' || s.length > 80) throw new Fault('badDrawing', 'a text is missing'); top.push({ m: g.getTransform(), alpha: g.globalAlpha, cut, s, x: n(), y: n(), size: n(), raw: n(), align: ['center', 'left', 'right'][n()] || 'center', keep: n() === 1 }); break; }
    case 12: { const p = photos[n()]; top.push({ m: g.getTransform(), alpha: g.globalAlpha, cut, p, x: n(), y: n(), w: n(), h: n() }); break; }
    default: throw new Fault('badDrawing', 'unknown step');
  } }
  for (; held.length; held.pop()) g.restore();
  // Words and photos lie on top, so that they stay clear in every style.
  c.setTransform(1, 0, 0, 1, 0, 0);
  const f = canvas.width / to.width, k = canvas.width / W;
  if (pixel) { c.imageSmoothingEnabled = false; c.drawImage(low, 0, 0, canvas.width, canvas.height); c.imageSmoothingEnabled = true; }
  if (paper || chalk) c.drawImage(grainy(canvas.width), 0, 0);
  if (hand && ease < 2) { c.save(); c.globalCompositeOperation = 'multiply'; c.drawImage(papered(canvas.width), 0, 0); c.restore(); }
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
// Laid out once for a size, not anew for every frame.
function grainy(wide) {
  if (spread?.width === wide) return spread;
  grain ||= grained(); spread = document.createElement('canvas'); spread.width = wide; spread.height = Math.round(wide * 9 / 16);
  const g = spread.getContext('2d'), k = wide / W * 1.4; g.scale(k, k); g.fillStyle = g.createPattern(grain, 'repeat'); g.fillRect(0, 0, W, H); return spread;
}
function grained() { const s = document.createElement('canvas'); s.width = s.height = 220; const g = s.getContext('2d'); for (let i = 0; i < 5200; i++) { g.fillStyle = rand(i) > .5 ? 'rgba(255,255,255,.16)' : 'rgba(70,45,25,.13)'; g.fillRect(rand(i * 3) * 220, rand(i * 7 + 1) * 220, 1 + rand(i * 5) * 6, 1); } return s; }

// ---------- playing ----------
// `spans` are the shots that can be played, end to end on the player's bar.
// Ends with where it stands, the frames it showed and the gaps between them.
const screen = document.body.appendChild(document.createElement('canvas')); let turn = 0, now = null, rolled = null;
Object.assign(document.documentElement.style, { height: '100%', background: '#fff' }); Object.assign(document.body.style, { margin: 0, height: '100%', overflow: 'hidden' }); Object.assign(screen.style, { width: '100%', height: '100%', display: 'block', objectFit: 'contain' });
// A page nobody can see gets no animation frames; the clock goes on slowly.
const tick = () => new Promise(done => { const late = setTimeout(done, 100); requestAnimationFrame(() => { clearTimeout(late); done(); }); });
// A device that shows too few frames for most of a second gets less to draw, for good: first no shake, then, from the next
// shot on, no paper either. One late frame, or the start of a shot, is not enough. A saved video always has everything.
const SLOW = { of: 45, over: 21, share: .25 }; let less = 0, recent = [], eased = { shot: null, ease: 0 };
const keepUp = gap => { if (less < 2 && recent.push(gap) >= SLOW.of) { if (recent.filter(g => g > SLOW.over).length > SLOW.of * SLOW.share) less++; recent = []; } };
async function roll({ spans, time, style, plays, calm }) {
  const mine = ++turn, gaps = [], end = spans.length ? spans[spans.length - 1].end : 0; let last = null, warm = null, held = null;
  // What the picture book keeps is of no use to another style: it goes before that one plays.
  if (rolled !== style) { if (rolled === 'flat') { fresh = new Map(); stale = new Map(); points = 0; sheet = null; } rolled = style; }
  now = clamp(time, 0, end); recent = [];
  while (mine === turn && spans.length) {
    let i = spans.length - 1; while (i > 0 && spans[i].start > now) i--;
    const s = spans[i], next = spans[i + 1];
    // Calm: one picture for each shot instead of movement.
    const t = s.from + (calm ? (s.end - s.start) * .6 : clamp(now - s.start, 0, s.end - s.start));
    if (!calm || held !== s.id) {
      let made; try { made = await at(s.id, t); } catch (e) { if (mine !== turn) break; if (e.message === CLOSED) continue; e.shot = s.id; throw e; }
      if (mine !== turn) break;
      const wide = clamp(Math.round((screen.clientWidth || W) * devicePixelRatio), 320, 1920); if (screen.width !== wide) { screen.width = wide; screen.height = Math.round(wide * 9 / 16); }
      try { eased = eased.shot === s.id ? { shot: s.id, ease: Math.max(eased.ease, Math.min(less, 1)) } : { shot: s.id, ease: less }; draw(screen, made, t, style, false, eased.ease); } catch (e) { e.shot = s.id; throw e; } held = s.id;
    }
    if (!plays || now >= end) break;
    // The next shot reads its code and draws once before its turn; what is wrong with it shows then.
    if (next && warm !== next.id && s.end - now < 3) { warm = next.id; at(next.id, next.from).catch(() => { }); }
    await tick(); const stamp = performance.now(); if (last !== null) { gaps.push(stamp - last); if (stamp - last < 100) keepUp(stamp - last); }
    // After a stop of any kind the film goes on where it was; it does not jump.
    if (mine === turn) now = Math.min(end, now + Math.min(100, last === null ? 16 : stamp - last) / 1000); last = stamp;
  }
  gaps.sort((a, b) => a - b);
  return { time: now, frames: gaps.length, median: gaps[gaps.length >> 1] || 0, worst: gaps[gaps.length - 1] || 0, late: gaps.filter(g => g > 34).length, less };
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
  // One moment is always the same picture. A video's frames only pass by: they come from the chip, which is much faster.
  still: ({ id, t, width, style, blanks, passing }) => answer(async () => {
    const canvas = document.createElement('canvas'); if (!passing) canvas.getContext('2d', PLAIN); canvas.width = clamp(Math.round(width), 16, 1920); canvas.height = Math.round(canvas.width * 9 / 16);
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
