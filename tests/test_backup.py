import os, shutil, sqlite3, subprocess, sys, tarfile, io, tempfile, unittest

TOOL = os.path.join(os.path.dirname(__file__), '..', 'deploy', 'backup', 'dragonleap-backup')


@unittest.skipUnless(shutil.which('age') and shutil.which('age-keygen'), 'age not installed')
class Backup(unittest.TestCase):
    def test_run_encrypts_a_consistent_copy_and_prunes(self):
        with tempfile.TemporaryDirectory() as d:
            state = os.path.join(d, 'plane')
            os.makedirs(state)
            db = sqlite3.connect(os.path.join(state, 'db.sqlite'))
            db.execute('pragma journal_mode=wal')
            db.execute('create table nodes(name)')
            db.execute("insert into nodes values('only-in-the-wal')")
            db.commit()  # left open: the row is in the write-ahead log, not yet in the database file
            key = os.path.join(d, 'key')
            subprocess.run(['age-keygen', '-o', key], check=True, capture_output=True)
            pub = subprocess.run(['age-keygen', '-y', key], check=True, capture_output=True).stdout
            with open(os.path.join(d, 'recipients'), 'wb') as f:
                f.write(pub)
            conf = os.path.join(d, 'backup.env')
            with open(conf, 'w') as f:
                f.write(f'PLANE_PATHS={state}\nCP_PATHS=\nRECIPIENTS={d}/recipients\nOUT={d}/out\nKEEP=1\n')
            os.makedirs(f'{d}/out')
            open(f'{d}/out/plane-20000101T000000Z.tar.gz.age', 'w').close()  # must be pruned
            subprocess.run([sys.executable, TOOL, '--config', conf, 'run'], check=True, capture_output=True)
            kept = os.listdir(f'{d}/out')
            self.assertEqual(len(kept), 1)
            self.assertNotIn('2000', kept[0])
            self.assertEqual(os.stat(f'{d}/out/{kept[0]}').st_mode & 0o777, 0o600)
            plain = subprocess.run(['age', '-d', '-i', key, f'{d}/out/{kept[0]}'], check=True, capture_output=True).stdout
            with tarfile.open(fileobj=io.BytesIO(plain), mode='r:gz') as t:
                t.extractall(f'{d}/back', filter='data')
            copy = sqlite3.connect(f'{d}/back{state}/db.sqlite')
            self.assertEqual(copy.execute('select name from nodes').fetchone()[0], 'only-in-the-wal')
            db.close()


if __name__ == '__main__':
    unittest.main()
