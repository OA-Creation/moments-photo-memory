"""The Photos probe against two made-up libraries that share a made-up iCloud."""
import importlib.util
import json
import random
import tempfile
import unittest
from pathlib import Path

SPEC = importlib.util.spec_from_file_location('photos_probe_under_test',
                                              Path(__file__).resolve().parents[1] / 'scripts' / 'photos_probe.py')
probe = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(probe)


class World:
    """Two sides; what one saves the other sees `delay` seconds later."""

    def __init__(self, *faults, delay=30, edit_at=None):
        self.now, self.faults, self.delay, self.edit_at = 1000.0, set(faults), delay, edit_at
        self.first_look = {'first': 1000.0, 'second': 1000.0}
        self.made, self.done = [], {name: {} for name in probe.SIDES}
        self.known, self.said, self.fails = {}, {}, set()

    def sleep(self, seconds):
        self.now += seconds

    def look(self, picture, side, at):
        lost = side != picture['side']
        name = picture['name']
        if lost and ('name' in self.faults or ('name later' in self.faults and at < picture['at'] + self.delay + 20)):
            name = 'IMG_0001.JPG'
        kinds = [{'type': 1, 'name': name}]
        cloud = 'cloud ' + picture['label']
        if self.edit_at and picture['label'] == 'EDIT ME' and at >= self.edit_at + (0 if side == 'second' else self.delay):
            kinds.append({'type': 5, 'name': 'FullSizeRender.jpg'})
            if 'edit changes ID' in self.faults:
                cloud += ' new'
        if lost and 'cloud' in self.faults:
            cloud = None
        if lost and 'empty at first' in self.faults and at < picture['at'] + self.delay + 20:
            kinds, cloud = [], None
        return {'copies': 2 if lost and 'twice' in self.faults else 1, 'resources': kinds, 'cloud': cloud,
                'marked': not (lost and 'mark' in self.faults)}

    def state(self, side):
        seen = {}
        for picture in self.made:
            start = picture['at'] + (0 if side == picture['side'] else self.delay)
            if side != picture['side'] and ('never arrives' in self.faults
                                            or 'marked never arrives' in self.faults and picture['label'] == 'A 1'):
                continue
            for at in range(int(start), int(self.now) + 1, 5):
                look = self.look(picture, side, at)
                rows = seen.setdefault(picture['key'], [])
                if not rows or rows[-1]['look'] != look:
                    rows.append({'at': at, 'look': look})
        phase = 'strangers' if 'strangers' in self.faults else 'ready'
        return {'phase': phase, 'at': self.now, 'strangers': 3 if phase == 'strangers' else 0, 'seen': seen,
                'done': dict(self.done[side]), 'firstLook': self.first_look[side]}

    def write(self, side, name, value):
        if name == 'say.json':
            self.said[side] = value
        elif name == 'known.json':
            self.known[side] = value
        elif name == 'command.json':
            key = f"{value['width']}x{value['height']}"
            assert all(key in self.known[one] for one in probe.SIDES), 'saved before both know it'
            assert value['marked'] == value['name'].startswith('MomentsSaved1-')
            if 'restarted while saving' in self.faults and value['label'] == 'A 1':
                self.done[side][value['id']] = 'started before'
                self.faults.discard('restarted while saving')
                self.made.append({**value, 'key': key, 'side': side, 'at': self.now})
                return
            if value['label'] in self.fails:
                self.done[side][value['id']] = 'failed: x 1'
                return
            self.made.append({**value, 'key': key, 'side': side, 'at': self.now})
            self.done[side][value['id']] = 'saved'


class FakeSide:
    def __init__(self, name, world):
        self.name, self.world = name, world

    def state(self):
        return self.world.state(self.name)

    def write(self, name, value):
        self.world.write(self.name, name, value)


class PhotosProbeTests(unittest.TestCase):
    def run_in(self, world, book=None):
        with tempfile.TemporaryDirectory() as folder:
            book = book or Path(folder) / 'pictures.json'
            run = probe.Run({name: FakeSide(name, world) for name in probe.SIDES}, book, clock=lambda: world.now,
                            sleep=world.sleep, say=lambda _: None, rng=random.Random(1))
            return run.run()

    def test_everything_kept(self):
        lines, report = self.run_in(World(edit_at=1100))
        self.assertEqual(lines, [
            'FACTS synced only: name KEPT, name at first sight KEPT, mark KEPT, cloud ID KEPT',
            'FACTS edited in Photos: name KEPT, name at first sight KEPT, mark KEPT, cloud ID KEPT'])
        self.assertEqual(len(report['synced only']), 5)
        self.assertEqual({row['read on'] for row in report['edited']}, {'first', 'second'})
        json.dumps(report)

    def test_each_loss_shows_by_itself(self):
        for fault, said in (('name', 'name LOST, name at first sight LOST, mark KEPT, cloud ID KEPT'),
                            ('name later', 'name KEPT, name at first sight LOST, mark KEPT, cloud ID KEPT'),
                            ('mark', 'name KEPT, name at first sight KEPT, mark LOST, cloud ID KEPT'),
                            ('cloud', 'name KEPT, name at first sight KEPT, mark KEPT, cloud ID UNCLEAR'),
                            ('twice', 'name UNCLEAR, name at first sight KEPT, mark UNCLEAR, cloud ID UNCLEAR')):
            with self.subTest(fault):
                self.assertEqual(self.run_in(World(fault))[0][0], f'FACTS synced only: {said}')

    def test_no_answer_yet_is_not_a_loss(self):
        lines, report = self.run_in(World('empty at first'))
        self.assertEqual(lines[0], 'FACTS synced only: name KEPT, name at first sight UNCLEAR, mark KEPT, cloud ID KEPT')
        self.assertEqual({row['cloud ID at first sight'] for row in report['synced only']}, {None})

    def test_a_picture_that_was_not_saved_is_made_again(self):
        for label in ('TEST', 'A 1'):
            world = World()
            world.fails = {label}
            with self.subTest(label), tempfile.TemporaryDirectory() as folder:
                book = Path(folder) / 'pictures.json'
                with self.assertRaisesRegex(probe.ProbeError, 'was not saved'):
                    self.run_in(world, book)
                self.assertIn('停下了', world.said['second'])
                world.fails = set()
                self.assertIn('cloud ID KEPT', self.run_in(world, book)[0][0])
                self.assertEqual(sorted(one['label'] for one in world.made), ['A 1', 'A 2', 'B 1', 'B 2', 'EDIT ME', 'TEST'])

    def test_a_save_whose_end_was_not_heard_makes_no_second_picture(self):
        world = World()
        with tempfile.TemporaryDirectory() as folder:
            book = Path(folder) / 'pictures.json'
            self.run_in(world, book)
            pictures = json.loads(book.read_text())
            pictures[0]['state'] = pictures[2]['state'] = 'planned'
            book.write_text(json.dumps(pictures))
            self.run_in(world, book)
        self.assertEqual(len(world.made), 6)

    def test_a_restart_while_saving_makes_no_second_picture(self):
        world = World('restarted while saving')
        with tempfile.TemporaryDirectory() as folder:
            book = Path(folder) / 'pictures.json'
            with self.assertRaisesRegex(probe.ProbeError, 'UNCLEAR'):
                self.run_in(world, book)
            self.assertIn('cloud ID KEPT', self.run_in(world, book)[0][0])
        self.assertEqual(len(world.made), 6)

    def test_removing_keeps_which_pictures_are_ours(self):
        with tempfile.TemporaryDirectory() as folder:
            shared, root = Path(folder) / 'shared', Path(folder) / 'root'
            (shared / 'second').mkdir(parents=True)
            root.mkdir()
            (shared / 'second' / 'ours.json').write_text('{"a": "1x1"}')
            probe.remove(shared, root)
            self.assertFalse(shared.exists())
            self.assertEqual((root / 'ours-second.json').read_text(), '{"a": "1x1"}')

    def test_an_edit_that_changes_the_id_shows(self):
        lines, _ = self.run_in(World('edit changes ID', edit_at=1100))
        self.assertIn('synced only: name KEPT, name at first sight KEPT, mark KEPT, cloud ID KEPT', lines[0])
        self.assertIn('cloud ID LOST', lines[1])

    def test_nothing_comes_across_and_the_person_is_done(self):
        world = World('never arrives')
        with self.assertRaisesRegex(probe.ProbeError, 'UNCLEAR.*within 10 min'):
            self.run_in(world)
        self.assertEqual([one['label'] for one in world.made], ['TEST'])
        self.assertIn('到这里就好', world.said['second'])
        self.assertLess(world.now, 1000 + 700)

    def test_a_marked_picture_that_never_arrives_is_unclear_not_lost(self):
        lines, _ = self.run_in(World('marked never arrives'))
        self.assertNotIn('LOST', lines[0])
        self.assertIn('UNCLEAR: not on the other side', lines[1])

    def test_a_picture_there_before_the_first_look_says_nothing_of_first_sight(self):
        world = World()
        world.first_look['second'] = 1e9
        self.assertIn('name KEPT, name at first sight UNCLEAR', self.run_in(world)[0][0])

    def test_a_photo_of_somebody_stops_everything(self):
        world = World('strangers')
        with self.assertRaisesRegex(probe.ProbeError, 'STOP'):
            self.run_in(world)
        self.assertEqual(world.made, [])

    def test_a_second_run_makes_no_second_set(self):
        world = World()
        with tempfile.TemporaryDirectory() as folder:
            book = Path(folder) / 'pictures.json'
            self.assertIn('No picture was edited', self.run_in(world, book)[0][1])
            world.edit_at = world.now
            self.assertIn('FACTS edited in Photos', self.run_in(world, book)[0][1])
        self.assertEqual(len(world.made), 6)

    def test_who_may_take_part(self):
        config = {'owner': {'user': 'mainaccount'}, 'partner': {'user': 'testaccount'}}

        def refused(user, config=config, groups='staff'):
            return probe.refuse_user(user, me='runner', config=config, groups=groups)

        self.assertIsNone(refused('testaccount'))
        self.assertIn('real photos', refused('mainaccount'))
        self.assertIn('runs this', refused('runner'))
        self.assertIn('administrator', refused('testaccount', groups='staff admin'))
        self.assertIn('missing', refused('testaccount', config=None))
        for unsaid in ({}, {'owner': {}}, {'owner': {'user': ''}}):
            self.assertIn('does not say', refused('mainaccount', config=unsaid))


if __name__ == '__main__':
    unittest.main()
