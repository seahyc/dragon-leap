"""deploy/wifiwatch: restart Wi-Fi, then reboot, never in a tight loop."""
import os, subprocess, tempfile, unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / 'deploy/wifiwatch/wifiwatch'


class WifiWatch(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        for name, body in (('ping', 'test -e "$UP"'), ('ip', ':'),
                           ('systemctl', 'echo "systemctl $*" >> "$CALLS"'),
                           ('networkctl', 'echo "networkctl $*" >> "$CALLS"'), ('sync', ':')):
            path = self.dir / name
            path.write_text(f'#!/bin/sh\n{body}\n')
            path.chmod(0o755)
        self.env = dict(os.environ, PATH=f'{self.dir}:{os.environ["PATH"]}', UP=str(self.dir / 'up'),
                        CALLS=str(self.dir / 'calls'), RUN_DIR=str(self.dir / 'run'),
                        STATE_DIR=str(self.dir / 'state'))

    def run_checks(self, count):
        for _ in range(count):
            subprocess.run(['sh', str(SCRIPT)], env=self.env, check=True, capture_output=True)

    def calls(self):
        path = self.dir / 'calls'
        lines = path.read_text().splitlines() if path.exists() else []
        path.unlink(missing_ok=True)
        return lines

    def boot(self):
        (self.dir / 'run/fails').unlink(missing_ok=True)

    def test_reachable_does_nothing(self):
        (self.dir / 'up').touch()
        self.run_checks(20)
        self.assertEqual(self.calls(), [])

    def test_restarts_wifi_then_reboots(self):
        self.run_checks(2)
        self.assertEqual(self.calls(), [])
        self.run_checks(1)
        self.assertEqual(self.calls(), ['systemctl restart netplan-wpa-wlan0.service', 'networkctl reconfigure wlan0'])
        self.run_checks(7)
        self.assertEqual(self.calls()[-1], 'systemctl reboot')

    def test_later_reboots_wait_longer_until_the_gateway_answers(self):
        for limit in (10, 30, 90, 180, 180):
            self.run_checks(limit - 1)
            self.assertNotIn('systemctl reboot', self.calls())
            self.run_checks(1)
            self.assertIn('systemctl reboot', self.calls())
            self.boot()
        (self.dir / 'up').touch()
        self.run_checks(1)
        (self.dir / 'up').unlink()
        self.run_checks(10)
        self.assertIn('systemctl reboot', self.calls())


if __name__ == '__main__':
    unittest.main()
