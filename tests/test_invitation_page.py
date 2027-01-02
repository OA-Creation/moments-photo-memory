"""The page behind an invitation card's code can read the one-time invitation,
so it loads nothing, sends nothing and leads only to an iCloud share."""
import base64
import hashlib
import os
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PAGE = (ROOT / 'web' / 'index.html').read_text()
SWIFT = (ROOT / 'macos/MomentsCore/Sources/MomentsCore/Sharing/InvitationPage.swift').read_text()


def only(pattern: str) -> str:
    found = re.findall(pattern, PAGE, re.DOTALL)
    assert len(found) == 1, f'{pattern}: found {len(found)}'
    return found[0]


class InvitationPage(unittest.TestCase):
    def test_the_policy_allows_this_style_and_this_script_and_nothing_else(self):
        def pin(text: str) -> str:
            return "'sha256-" + base64.b64encode(hashlib.sha256(text.encode()).digest()).decode() + "'"

        policy = only(r'http-equiv="Content-Security-Policy" content="([^"]*)"')
        self.assertEqual(policy, f"default-src 'none'; style-src {pin(only(r'<style>(.*?)</style>'))}; "
                         f"script-src {pin(only(r'<script>(.*?)</script>'))}; base-uri 'none'; form-action 'none'")
        self.assertIn('<meta name="referrer" content="no-referrer">', PAGE)

    def test_the_page_names_no_other_address_than_icloud_and_testflight(self):
        addresses = set(re.findall(r'(?:https?:)?//[\w.-]+[^\s\'"<]*', PAGE))
        self.assertLessEqual({a for a in addresses if not a.startswith('// ')},
                             {'https://www.icloud.com/share/', self.install()})
        for word in ('fetch(', 'XMLHttpRequest', 'sendBeacon', 'WebSocket', 'localStorage', 'cookie', 'console.', ' src=', '<link', '<iframe'):
            self.assertNotIn(word, PAGE)

    def test_the_page_and_the_app_agree_on_the_token(self):
        self.assertIn('/^#([A-Za-z0-9_-]+)$/', PAGE)
        self.assertIn('"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"', SWIFT)

    @staticmethod
    def install() -> str:
        return only(r"const install = '([^']*)';")

    def test_the_install_button_leads_to_testflight(self):
        """Empty until the public link exists; the page can't go online without it."""
        if self.install() or os.environ.get('MOMENTS_PAGE_GOES_ONLINE'):
            self.assertRegex(self.install(), r'^https://testflight\.apple\.com/join/[A-Za-z0-9]+$')

    def test_only_the_page_is_published(self):
        self.assertEqual([p.relative_to(ROOT / 'web').as_posix() for p in (ROOT / 'web').rglob('*')], ['index.html'])


if __name__ == '__main__':
    unittest.main()
