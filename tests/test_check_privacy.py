"""Tests of the privacy check: what may be published in the repository, and
what may leave the device (an image goes into a language-model request only
from the files it lists)."""
from pathlib import Path
import sys
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts'))

import check_privacy  # noqa: E402

RULE = 'image-to-ai-outside-allowed-flows'
SENDER = 'macos/Sources/Moments/Example/CoverAI.swift'


class PublishedFilesTest(unittest.TestCase):
    def test_privacy_guard_rejects_force_added_data(self):
        inspect = check_privacy.inspect
        self.assertIn('outside-source-allowlist', inspect('private-data/photo.jpg', b'abc'))
        self.assertIn('embedded-media', inspect('scripts/page.py', b'data:image/jpeg;base64,' + b'A' * 90))
        self.assertIn('absolute-user-path', inspect('scripts/page.py', b'/' + b'Users/' + b'sample-user/Pictures/example'))
        # macOS's folder for all users is no one's home.
        self.assertNotIn('absolute-user-path', inspect('scripts/page.py', b'/' + b'Users/' + b'Shared/MomentsLab/owner'))
        self.assertIn('credential', inspect('tests/sample.py', b'gh' + b'p_' + b'A' * 25))
        self.assertNotIn('outside-source-allowlist', inspect('.github/actions/setup-tool/action.yml', b'name: x'))
        self.assertIn('outside-source-allowlist', inspect('.github/actions/setup-tool/data.json', b'{}'))
        self.assertIn('outside-source-allowlist', inspect('.github/actions/action.yml', b'name: x'))
        self.assertNotIn('outside-source-allowlist', inspect('docs/release-notes/0.11.0.md', b'# Notes\n'))
        self.assertIn('outside-source-allowlist', inspect('docs/release-notes/0.11.0.png', b'png'))
        self.assertNotIn('outside-source-allowlist', inspect('.claude/rules/ui.md', b'# UI\n'))
        self.assertNotIn('outside-source-allowlist', inspect('.claude/agents/reviewer.md', b'---\n'))
        self.assertIn('outside-source-allowlist', inspect('.claude/settings.local.json', b'{}'))

    def test_feature_string_catalogs_are_allowed_and_scanned(self):
        inspect = check_privacy.inspect
        for name in ('Translation', 'Recent', 'Review', 'Settings'):
            path = f'macos/Sources/Moments/Resources/{name}.xcstrings'
            with self.subTest(path=path):
                self.assertEqual(inspect(path, b'{"sourceLanguage":"en","strings":{},"version":"1.0"}\n'), [])
                self.assertIn('absolute-user-path', inspect(path, b'{"strings":{"k":"/' + b'Users/' + b'alice/pic"}}\n'))
                self.assertIn('credential', inspect(path, b'{"strings":{"k":"gh' + b'p_' + b'A' * 25 + b'"}}\n'))

    def test_the_first_web_prototype_is_gone_from_the_allowlist(self):
        for name in ['src/page.js', 'src/page.html', 'vendor/leaflet/leaflet.js', 'tests/check-model.mjs']:
            with self.subTest(name=name):
                self.assertIn('outside-source-allowlist', check_privacy.inspect(name, b'x'))

    def test_publishable_tree(self):
        count, failures = check_privacy.scan()
        self.assertGreater(count, 10)
        self.assertEqual(failures, [])


class ImageSendersTest(unittest.TestCase):
    def errors(self, name, text):
        return check_privacy.inspect(name, text.encode())

    def test_an_anthropic_image_block_outside_the_list_fails(self):
        text = 'let block: [String: Any] = ["type": "image", "source": source]\n'
        self.assertIn(RULE, self.errors(SENDER, text))

    def test_an_openai_image_part_outside_the_list_fails(self):
        text = 'let part: [String: Any] = ["type": "image_url", "image_url": ["url": url]]\n'
        self.assertIn(RULE, self.errors(SENDER, text))

    def test_a_media_type_outside_the_list_fails(self):
        text = 'let source = ["type": "base64", "media_type": "image/jpeg", "data": data]\n'
        self.assertIn(RULE, self.errors(SENDER, text))

    def test_a_listed_file_may_send_images(self):
        text = 'let block: [String: Any] = ["type": "image", "source": source]\n'
        with mock.patch.object(check_privacy, 'IMAGE_SENDERS', {SENDER}):
            self.assertNotIn(RULE, self.errors(SENDER, text))

    def test_text_requests_and_other_files_pass(self):
        text = 'let body: [String: Any] = ["messages": [["role": "user", "content": prompt]]]\n'
        self.assertNotIn(RULE, self.errors(SENDER, text))
        # The rule is about app code; a document may describe the payload.
        self.assertNotIn(RULE, self.errors('docs/design/ui.md', '"type": "image"\n'))

    def test_the_repository_passes(self):
        _, failures = check_privacy.scan()
        self.assertEqual([], [f for f in failures if f['rule'] == RULE])


if __name__ == '__main__':
    unittest.main()
