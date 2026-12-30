import importlib.machinery, importlib.util, json, os, shutil, subprocess, sys, tempfile, time, unittest

TOOL = os.path.join(os.path.dirname(__file__), '..', 'deploy', 'check', 'dragonleap-check')
loader = importlib.machinery.SourceFileLoader('check', TOOL)
check = importlib.util.module_from_spec(importlib.util.spec_from_loader('check', loader))
loader.exec_module(check)


def conf(d, *checks, **extra):
    return {'check': list(checks), 'notify': [['sh', '-c', f'printf "%s\\n" "$0" >> {d}/sent']], **extra}


def tick(c, state, dry=False):
    return check.act(c, check.run_checks(c), state, dry)


def sent(d):
    if not os.path.exists(f'{d}/sent'):
        return ''
    with open(f'{d}/sent') as f:
        return f.read()


class Check(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.d = self.tmp.name
        self.addCleanup(self.tmp.cleanup)

    def test_two_repairs_then_one_message_and_silence_on_recovery(self):
        c = conf(self.d, {'name': 'svc', 'run': f'test -e {self.d}/up', 'repair': f'echo r >> {self.d}/repairs'})
        state = {}
        for _ in range(10):
            tick(c, state)
        with open(f'{self.d}/repairs') as f:
            self.assertEqual(f.read(), 'r\nr\n')
        self.assertEqual(sent(self.d).count('DragonLeap needs you'), 1)
        self.assertIn('svc: exit 1 (restarted twice, no change)', sent(self.d))
        before = sent(self.d)
        open(f'{self.d}/up', 'w').close()
        for _ in range(3):
            tick(c, state)
        self.assertEqual((sent(self.d), state), (before, {}))

    def test_a_repair_that_works_sends_nothing(self):
        c = conf(self.d, {'name': 'svc', 'run': f'test -e {self.d}/up', 'repair': f'touch {self.d}/up'})
        state = {}
        for _ in range(6):
            tick(c, state)
        self.assertEqual(sent(self.d), '')

    def test_flapping_does_not_repeat_the_message(self):
        c = conf(self.d, {'name': 'svc', 'run': f'test -e {self.d}/up'})
        state = {}
        for up in [0, 0, 0, 1, 0, 0, 0, 1, 1, 0, 0, 0]:
            if up:
                open(f'{self.d}/up', 'w').close()
            elif os.path.exists(f'{self.d}/up'):
                os.unlink(f'{self.d}/up')
            tick(c, state)
        self.assertEqual(sent(self.d).count('DragonLeap needs you'), 1)

    def test_one_root_cause_one_line_and_warn_and_away_are_quiet(self):
        c = conf(self.d, {'name': 'host', 'run': 'false'}, {'name': 'on-host', 'run': 'false', 'needs': ['host']},
                 {'name': 'spare', 'run': 'false', 'severity': 'warn'}, {'name': 'away', 'run': 'exit 75'},
                 {'name': 'elsewhere', 'run': 'false', 'unless': 'true'})
        rows = {r['name']: r['status'] for r in check.run_checks(c)}
        self.assertEqual(rows, {'host': 'fail', 'on-host': 'skip', 'spare': 'warn', 'away': 'skip', 'elsewhere': 'skip'})
        state = {}
        for _ in range(8):
            tick(c, state)
        self.assertEqual([l for l in sent(self.d).splitlines() if l.startswith('- ')], ['- host: exit 1'])

    def test_offline_device_is_away_not_broken(self):
        co = check.Coordinator({})
        co.cache = {'mac': False, 'pi': False}
        self.assertEqual(check.probe({'type': 'node', 'device': 'mac', 'away_is_normal': True}, co)[0], 'skip')
        self.assertEqual(check.probe({'type': 'node', 'device': 'pi'}, co)[0], 'fail')
        self.assertEqual(check.probe({'run': 'false', 'when_online': 'mac'}, co)[0], 'skip')

    def test_unsent_message_is_retried(self):
        c = conf(self.d, {'name': 'svc', 'run': 'false'})
        c['notify'] = [['false']]
        state = {}
        for _ in range(4):
            tick(c, state)
        c['notify'] = conf(self.d)['notify']
        tick(c, state)
        tick(c, state)
        self.assertEqual(sent(self.d).count('DragonLeap needs you'), 1)

    def test_peer_rows_are_shown_but_not_reported_and_a_stopped_peer_is(self):
        last = f'{self.d}/last.json'
        with open(last, 'w') as f:
            json.dump({'at': 10**10, 'checks': [{'name': 'x', 'status': 'fail', 'detail': 'd'}]}, f)
        c = conf(self.d, {'name': 'local', 'run': 'false', 'covered_by': 'b/x'}, peer={'name': 'b', 'run': f'cat {last}'})
        state = {}
        for _ in range(5):
            check.act(c, check.run_checks(c) + check.peer_rows(c), state, False)
        self.assertEqual(sent(self.d), '')
        with open(last, 'w') as f:
            json.dump({'at': 0, 'checks': []}, f)
        for _ in range(3):
            check.act(c, check.run_checks(c) + check.peer_rows(c), state, False)
        self.assertIn('b/watcher: last ran', sent(self.d))

    @unittest.skipUnless(shutil.which('age-keygen'), 'age not installed')
    def test_backup_age_decryption_and_scheduled_run(self):
        key, out = f'{self.d}/key', f'{self.d}/out'
        os.makedirs(out)
        subprocess.run(['age-keygen', '-o', key], check=True, capture_output=True)
        pub = subprocess.run(['age-keygen', '-y', key], check=True, capture_output=True, text=True).stdout.strip()
        subprocess.run(f'tar czf - -C {self.d} key | age -r {pub} -o {out}/plane-1.tar.gz.age', shell=True, check=True)
        c = {'out': out, 'identity': key, 'kinds': ['plane'], 'timer': 'none.timer'}
        old, check.last_trigger = check.last_trigger, lambda _: 0
        self.addCleanup(setattr, check, 'last_trigger', old)
        self.assertIn('no scheduled run yet', check.backup(c)[1])
        check.last_trigger = lambda _: time.time() - 1800  # fired after the newest archive was written
        os.utime(f'{out}/plane-1.tar.gz.age', (time.time() - 7200,) * 2)
        self.assertEqual(check.backup(c), ('fail', 'the last scheduled run wrote no new archive'))
        check.last_trigger = lambda _: time.time() - 9000
        self.assertEqual(check.backup(c)[0], 'ok')
        with open(f'{out}/plane-1.tar.gz.age', 'wb') as f:
            f.write(b'damaged')
        self.assertEqual(check.backup(c), ('fail', 'plane backup does not decrypt'))

    def test_command_line_exit_code_json_and_dry_run(self):
        path = f'{self.d}/check.toml'
        with open(path, 'w') as f:
            f.write(f'state_dir = "{self.d}/s"\nnotify = [["touch"]]\n[[check]]\nname = "svc"\nrun = "false"\n'
                    f'repair = "touch {self.d}/repaired"\n')
        run = lambda *a: subprocess.run([sys.executable, TOOL, '--config', path, *a], capture_output=True, text=True)
        r = run('--json')
        self.assertEqual((r.returncode, json.loads(r.stdout)['verdict']), (1, 'broken'))
        for _ in range(3):
            run('--timer', '--dry-run')
        self.assertFalse(os.path.exists(f'{self.d}/repaired'))
        self.assertFalse(os.path.exists(f'{self.d}/s/state.json'))


if __name__ == '__main__':
    unittest.main()
