// not-high-risk: the drawing kit; keeps nothing
/// The drawing kit an AI's code is written against (`DrawnFilm.kit`), as the
/// JavaScript that runs before it in a worker of its own. The code in there is
/// not trusted. A worker has no page and no way to the app; the page's policy
/// (`DrawnFilmCanvas`) keeps the network and files away from it. It only ever
/// hands out numbers and words: what to draw, which the page checks and draws.
///
/// A film must look the same for as long as it is kept: change what a function
/// here draws only together with `DrawnFilm.kit`.
public enum DrawnFilmKit {
    public static let script = #"""
'use strict';
const __film = (() => {
const send = self.postMessage.bind(self), FILL = Float64Array;
// What shuts the code in is the page's policy, and that a worker has no page
// and no way to the app. This only turns a forbidden name into an error the
// AI can be told about, and takes away what would make a frame differ or go on
// after it. The names that stay are listed, so a new one of the system's is gone too.
const listen = self.addEventListener.bind(self), stays = new Set(('Infinity NaN undefined Object Function Array RegExp Iterator String Promise BigInt Symbol Math Number Boolean Map Set WeakMap WeakSet Proxy Reflect JSON console structuredClone '
  + 'Error AggregateError EvalError RangeError ReferenceError SyntaxError TypeError URIError isNaN isFinite parseInt parseFloat decodeURI decodeURIComponent encodeURI encodeURIComponent escape unescape globalThis self').split(' '));
for (let o = self; o && o !== Object.prototype; o = Object.getPrototypeOf(o)) for (const k of Object.getOwnPropertyNames(o)) if (!stays.has(k)) try { delete o[k]; } catch { }
Math.random = () => .5;
for (const name of ['repeat', 'padStart', 'padEnd']) { const was = String.prototype[name]; String.prototype[name] = function (n, ...rest) { return was.call(this, Math.min(n, 1000), ...rest); }; }

const MOST = { steps: 20000, numbers: 300000, texts: 2000, letters: 80 };
class Fault extends Error { constructor(code, text) { super(text); this.code = code; } }
let main, sink, words, steps, depth, photos = {};
const put = (to, n) => {
  for (const v of n) { if (typeof v !== 'number' || !(Math.abs(v) < 1e10)) throw new Fault('badDrawing', 'not a usable number: ' + String(v).slice(0, 40)); to.push(v); }
  if (to.length > MOST.numbers) throw new Fault('tooHeavy', 'more than ' + MOST.numbers + ' numbers in one frame');
};
const step = (...n) => { count(); put(main, n); };
const count = () => { if (++steps > MOST.steps) throw new Fault('tooHeavy', 'more than ' + MOST.steps + ' drawing steps in one frame'); };
const colour = c => {
  if (!/^#([0-9a-f]{3}|[0-9a-f]{6}|[0-9a-f]{8})$/i.test(c)) throw new Fault('badDrawing', 'colours are #rrggbb, not ' + String(c).slice(0, 40));
  let h = c.slice(1); if (h.length === 3) h = [...h].map(x => x + x).join(''); return parseInt(h.length === 6 ? h + 'ff' : h, 16);
};
// The steps of a path go to `sink`: the shape being painted, or the loose path G.clip() takes.
const trace = (...n) => { count(); put(sink, n); };
const withPath = (path, ...n) => { step(...n); put(main, path); put(main, [0]); };
const shape = path => { const was = sink; sink = []; path(G); const made = sink; sink = was; return made; };
const size = v => Math.max(0, v);
const move = (...n) => sink === loose ? step(...n) : trace(...n);
let loose = [], alpha = 1;
const G = {
  save() { depth++; step(1); }, restore() { if (--depth < 0) throw new Fault('badDrawing', 'restore without save'); step(2); },
  translate(x, y) { move(3, x, y); }, rotate(a) { move(4, a); }, scale(x, y = x) { move(5, x, y); },
  set globalAlpha(a) { alpha = clamp(a); step(6, alpha); }, get globalAlpha() { return alpha; },
  setLineDash(d) { step(7, Math.min(8, d.length), ...d.slice(0, 8).map(size)); },
  beginPath() { sink.length = 0; }, clip() { withPath(sink, 8, 0); },
  moveTo(x, y) { trace(20, x, y); }, lineTo(x, y) { trace(21, x, y); }, quadraticCurveTo(a, b, x, y) { trace(22, a, b, x, y); }, bezierCurveTo(a, b, c, d, x, y) { trace(23, a, b, c, d, x, y); },
  arc(x, y, r, a, b, back) { trace(24, x, y, size(r), a, b, back ? 1 : 0); }, ellipse(x, y, rx, ry, turn, a, b, back) { trace(25, x, y, size(rx), size(ry), turn, a, b, back ? 1 : 0); },
  rect(x, y, w, h) { trace(26, x, y, w, h); }, roundRect(x, y, w, h, r = 0) { trace(27, x, y, w, h, size(typeof r === 'number' ? r : r[0] || 0)); }, closePath() { trace(28); }, arcTo(a, b, c, d, r) { trace(29, a, b, c, d, size(r)); }
};

const W = 960, H = 540;
const clamp = (x, a = 0, b = 1) => Math.min(b, Math.max(a, x)), lerp = (a, b, k) => a + (b - a) * k;
const seg = (t, a, b) => clamp((t - a) / (b - a)), io = x => { x = clamp(x); return x * x * (3 - 2 * x); }, out = x => 1 - (1 - clamp(x)) ** 3;
// How a letter of `say` lands. A film has nothing that goes too far and comes back: its people would look like jelly.
const land = x => { x = clamp(x); return x === 0 ? 0 : 1 + 2.2 * (x - 1) ** 3 + 1.2 * (x - 1) ** 2; };
const rand = n => { const x = Math.sin(n * 127.1) * 43758.5; return x - Math.floor(x); };
const rgb = h => { h = h.length === 4 ? '#' + [...h.slice(1)].map(c => c + c).join('') : h; return [1, 3, 5].map(i => parseInt(h.slice(i, i + 2), 16)); };
const mix = (a, b, k) => { const p = rgb(a), q = rgb(b); k = clamp(k); return '#' + p.map((v, i) => Math.round(v + (q[i] - v) * k).toString(16).padStart(2, '0')).join(''); };
const paint = (path, col, o = {}) => withPath(shape(path), 9, colour(col), o.flat ? 1 : 0);
const line = (path, col, w = 1) => withPath(shape(path), 10, colour(col), size(w));
const rect = (x, y, w, h, c, o) => paint(g => g.rect(x, y, w, h), c, o);
const rr = (x, y, w, h, r, c, o) => paint(g => g.roundRect(x, y, w, h, r), c, o);
const circ = (x, y, r, c, o) => paint(g => g.arc(x, y, r, 0, 7), c, o);
const oval = (x, y, rx, ry, c, o) => paint(g => g.ellipse(x, y, rx, ry, 0, 0, 7), c, o);
const poly = (pts, c, o) => paint(g => { pts.forEach((p, i) => i ? g.lineTo(p[0], p[1]) : g.moveTo(p[0], p[1])); g.closePath(); }, c, o);
const at = (x, y, s, r, fn) => { if (Math.abs(s) < .01) return; G.save(); G.translate(x, y); G.rotate(r); G.scale(s, s); fn(); G.restore(); };
const clip = (path, fn) => { G.save(); withPath(shape(path), 8, 1); fn(); G.restore(); };
const sky = (...stops) => { const n = 18; for (let i = 0; i < n; i++) { const k = (i + .5) / n * (stops.length - 1), j = Math.min(stops.length - 2, Math.floor(k)); rect(-W, i * H / n - 1, W * 3, H / n + 2, stops.length > 1 ? mix(stops[j], stops[j + 1], k - j) : stops[0], { flat: 1 }); } };
const text = (s, x, y, size, col, o = {}) => {
  s = String(s); if (s.length > MOST.letters || words.length >= MOST.texts) throw new Fault('tooHeavy', 'at most ' + MOST.texts + ' texts of ' + MOST.letters + ' letters in one frame');
  step(11, words.length, x, y, size, colour(col), { left: 1, start: 1, right: 2, end: 2 }[o.align] || 0, o.keep ? 1 : 0); words.push(s);
};
const widths = (s, size) => [...s].map(c => size * (c === ' ' ? .3 : c < '~' ? .58 : 1.04)), textWidth = (s, size) => widths(s, size).reduce((a, b) => a + b, 0);
const say = (s, x, y, size, col, a, b, o = {}) => { const t = self.NOW, L = [...s], wd = widths(s, size), all = textWidth(s, size); let run = 0; L.forEach((c, i) => { const dx = run + wd[i] / 2 - all / 2; run += wd[i]; const k = land((t - a - i * .055) * 4.5) * (1 - io(seg(t, b + i * .03, b + i * .03 + .22))); at(x + dx, y + Math.sin(t * 2.6 + i * .7) * 3, k, (rand(i + 3) - .5) * .12, () => text(c, 0, 0, size, col, o)); }); };
const photo = (id, x, y, w) => {
  if (!Object.hasOwn(photos, id)) throw new Fault('badCode', 'there is no photo ' + String(id).slice(0, 20)); const p = photos[id], h = w * p.ratio;
  rr(x - w / 2 - w * .03, y - h / 2 - w * .03, w * 1.06, h + w * .1, 5, '#fefefd'); step(12, p.index, x - w / 2, y - h / 2, w, h);
};
Object.assign(self, { W, H, NOW: 0, G, clamp, lerp, seg, io, out, rand, mix, paint, line, rect, rr, circ, oval, poly, at, clip, sky, text, textWidth, say, photo });

return make => {
  let draw;
  const named = e => ({ code: e instanceof Fault ? e.code : 'badCode', detail: String(e && e.message || e).slice(0, 200), line: e && e.line || 0 });
  // Not self.onmessage: the code could call that itself, and hand out frames nobody asked for.
  listen('message', ({ data }) => {
    if (data.idle) return send('idle');
    try {
      if (data.photos) { photos = data.photos; draw = make(); return; }
      main = []; sink = loose = []; words = []; steps = depth = 0; alpha = 1; self.NOW = data.t; draw(data.t, data.u);
      if (depth) throw new Fault('badDrawing', depth + ' save without restore');
      const all = FILL.from(main); send({ steps: all, words }, [all.buffer]);
    } catch (e) { send({ fault: named(e) }); }
  });
};
})();
"""#
}
