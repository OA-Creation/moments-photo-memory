"""Tests for scripts/mac_session_state.py: the runner session's state, named without accounts."""
import importlib.util, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('mac_session_state', ROOT / 'scripts' / 'mac_session_state.py')
state = importlib.util.module_from_spec(spec)
spec.loader.exec_module(state)

OWNER = {'kCGSSessionUserIDKey': 501, 'kCGSSessionUserNameKey': 'owner', 'kCGSSessionOnConsoleKey': True, 'kCGSessionLoginDoneKey': True}
RUNNER = {'kCGSSessionUserIDKey': 502, 'kCGSSessionUserNameKey': 'runner', 'kCGSSessionOnConsoleKey': False,
          'kCGSessionLoginDoneKey': True, 'CGSSessionScreenIsLocked': True}


class Describe(unittest.TestCase):
    def test_runner_in_the_background_behind_the_owner(self):
        line = state.describe([OWNER, RUNNER], 502)
        self.assertEqual(line, 'runner session: logged in yes, on the screen no, locked yes; another account is on the screen')

    def test_runner_on_the_screen_unlocked(self):
        me = dict(RUNNER, kCGSSessionOnConsoleKey=True)
        del me['CGSSessionScreenIsLocked']
        self.assertEqual(state.describe([me], 502), 'runner session: logged in yes, on the screen yes, locked no')

    def test_no_runner_session(self):
        self.assertIn('not logged in to the screen', state.describe([OWNER], 502))

    def test_names_no_account(self):
        self.assertNotIn('owner', state.describe([OWNER, RUNNER], 502).replace('another account', ''))

    def test_finds_the_list_anywhere(self):
        self.assertEqual(state.console_users({'IORegistryEntryChildren': [{'IOConsoleUsers': [RUNNER]}]}), [RUNNER])
        self.assertIsNone(state.console_users({'a': 1}))


if __name__ == '__main__':
    unittest.main()
