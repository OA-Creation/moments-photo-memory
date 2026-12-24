"""The drawing kit of drawn films (DrawnFilmKit.swift), run in Node: what it
hands out for a shot, and the error it names. That the code cannot get out is
tested in WebKit on the Mac (DrawnFilmStageTests), not here."""
import json
import re
import shutil
import subprocess
import unittest
from pathlib import Path

SOURCES = Path(__file__).resolve().parents[1] / 'macos/MomentsCore/Sources/MomentsCore/DrawnFilm'
RUN = r'''
const vm = require('vm'), [kit, shots] = JSON.parse(require('fs').readFileSync(0));
const answers = shots.map(([cast, code, t]) => {
  const got = []; let ask;
  const self = vm.createContext({ addEventListener: (_, f) => { ask = f; }, dispatchEvent() {}, TextEncoder, AbortSignal, postMessage: m => got.push(JSON.stringify(m, (k, v) => ArrayBuffer.isView(v) ? [...v] : v)), fetch() {} });
  vm.runInContext('var self = globalThis;' + kit + '\n__film(() => {\n' + cast + '\nreturn function (t, u) {\n' + code + '\n}; });', self);
  ask({ data: { photos: { p1: { index: 0, ratio: .75 } } } });
  ask({ data: { t, u: .5 } }); ask({ data: { t, u: .5 } });
  return got.map(JSON.parse);
});
console.log(JSON.stringify(answers));
'''


def script(name: str) -> str:
    return re.search(r'static let script = #"""\n(.*?)\n"""#', (SOURCES / name).read_text(encoding='utf-8'), re.DOTALL)[1]


@unittest.skipUnless(shutil.which('node'), 'needs Node')
class DrawnFilmKitTests(unittest.TestCase):
    def frames(self, *shots):
        done = subprocess.run(['node', '-e', RUN], input=json.dumps([script('DrawnFilmKit.swift'), shots]),
                              capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stderr)
        return json.loads(done.stdout)

    def test_a_shot_is_handed_out_as_numbers_and_words(self):
        [[first, again]] = self.frames(["const RED = '#d13f34';", "circ(t, u, 3, RED, { flat: 1 }); text('Snow', 1, 2, 30, '#fff');", 2])
        self.assertEqual(first, {'steps': [9, 0xd13f34ff, 1, 24, 2, .5, 3, 0, 7, 0, 0, 11, 0, 1, 2, 30, 0xffffffff, 0, 0], 'words': ['Snow']})
        self.assertEqual(first, again)

    def test_the_same_moment_is_the_same_frame(self):
        code = "say('Snow', 100, 100, 40, '#123456', 0, 9); for (let i = 0; i < 9; i++) circ(rand(i) * W, Math.random(), NOW, '#fff'); photo('p1', 1, 1, 100);"
        [[first, again]] = self.frames(['', code, 1.5])
        self.assertNotIn('fault', first)
        self.assertEqual(first, again)

    def test_what_goes_wrong_is_named(self):
        wrong = {
            'fetch("https://example.org")': 'badCode',
            'document.title': 'badCode',
            'new Uint8Array(9)': 'badCode',
            'new TextEncoder().encode("")': 'badCode',
            'AbortSignal.timeout(9)': 'badCode',
            'dispatchEvent(1)': 'badCode',
            'null.x': 'badCode',
            'photo("p2", 1, 1, 9)': 'badCode',
            'circ(NaN, 1, 2, "#fff")': 'badDrawing',
            'circ(1, 1, 2, "red")': 'badDrawing',
            'G.save()': 'badDrawing',
            'G.restore()': 'badDrawing',
            'for (;;) circ(1, 1, 2, "#fff")': 'tooHeavy',
            'line(g => { for (;;) g.lineTo(1, 1); }, "#fff", 1)': 'tooHeavy',
            'text("x".repeat(81), 1, 1, 9, "#fff")': 'tooHeavy',
        }
        for code, answers in zip(wrong, self.frames(*[['', code, 1] for code in wrong])):
            self.assertEqual([a.get('fault', {}).get('code') for a in answers], [wrong[code]] * 2, code)

    def test_the_figure_the_ai_copies_runs(self):
        """The code and the ways to use it that go with the rules (DrawnFilmLook.figure)."""
        figure = (SOURCES / 'DrawnFilmLook.swift').read_text(encoding='utf-8').split('static let figure = ')[1]
        cast = re.search(r'```\n(.*?)```', figure, re.DOTALL)[1]
        given = 'const x = 300, y = 470, s = 1.2, f = .6, k = .5; '
        backwards = re.search(r'往后坐倒，f 从 0 到 1：(person\(.*?\}\))；', figure)[1]
        jump = re.search(r'跳：(const \[air.*?\}\))', figure)[1]
        poses = ['person(x, y, s, A, {})', 'person(x, y, s, B, { run: t * 11, go: 1, d: -1 })', jump, backwards, 'person(x, y, s, B, { down: 1, mouth: 1, happy: true })',
                 'person(x, y, s, A, { arms: [[-2.15, -BEND], [2.15, BEND]], aw: k, look: -1, up: 1, wind: 1 })']
        for pose, (first, again) in zip(poses, self.frames(*[[cast, given + pose + ';', 1.3] for pose in poses])):
            with self.subTest(pose=pose):
                self.assertNotIn('fault', first)
                self.assertGreater(len(first['steps']), 300)
                self.assertEqual(first, again)

    def test_the_figure_keeps_its_body_without_what_may_go(self):
        """Long hair, glasses and scarf can each be cut out as the rules say; both arms and the coat stay."""
        figure = (SOURCES / 'DrawnFilmLook.swift').read_text(encoding='utf-8').split('static let figure = ')[1]
        cast = re.search(r'```\n(.*?)```', figure, re.DOTALL)[1]
        bare, cut = re.subn(r'\n *// 可去掉：.*?// 去到这里(?=\n)', '', cast, flags=re.DOTALL)
        self.assertEqual(cut, 3)
        for who, coat, dark in (('A', 0x2c4a78ff, 0x213a60ff), ('B', 0xecdcbaff, 0xd3bf97ff)):
            [[frame, _]] = self.frames([bare, f'person(480, 480, 1.2, {who}, {{}});', 1])
            self.assertNotIn('fault', frame)
            self.assertGreaterEqual(frame['steps'].count(coat), 2, 'the coat and the near arm')
            self.assertGreaterEqual(frame['steps'].count(dark), 2, 'the placket and the far arm')

    def test_the_page_script_reads(self):
        done = subprocess.run(['node', '--check', '-'], input=script('DrawnFilmCanvas.swift'), capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stderr)


if __name__ == '__main__':
    unittest.main()
