import importlib.machinery, importlib.util, os, unittest

TOOL = os.path.join(os.path.dirname(__file__), '..', 'deploy', 'check', 'dragonleap-uptime')
loader = importlib.machinery.SourceFileLoader('uptime', TOOL)
uptime = importlib.util.module_from_spec(importlib.util.spec_from_loader('uptime', loader))
loader.exec_module(uptime)


def run(state, minutes, up, sent, ok=True):
    def tell(message):
        if ok:
            sent.append(message)
        return ok
    for m in minutes:
        uptime.step(['pi'], {'pi': up}, state, m * 60, tell)


class Uptime(unittest.TestCase):
    def test_one_message_at_five_minutes_and_one_on_return(self):
        state, sent = {}, []
        run(state, range(0, 5), False, sent)
        self.assertEqual(sent, [])
        run(state, range(5, 60), False, sent)
        run(state, range(60, 63), True, sent)
        self.assertEqual(len(sent), 2)
        self.assertIn('pi is offline since', sent[0])
        self.assertIn('pi is back (was offline 60 min', sent[1])

    def test_a_short_drop_is_silent(self):
        state, sent = {}, []
        run(state, range(0, 4), False, sent)
        run(state, range(4, 6), True, sent)
        self.assertEqual(sent, [])

    def test_quiet_window_then_five_more_minutes(self):
        state, sent = {'quiet': {'pi': [0, 20 * 60]}}, []
        run(state, range(1, 25), False, sent)
        self.assertEqual(sent, [])
        run(state, [25], False, sent)
        self.assertEqual(len(sent), 1)

    def test_a_message_that_fails_is_tried_again(self):
        state, sent = {}, []
        run(state, range(0, 7), False, sent, ok=False)
        run(state, [7], False, sent)
        run(state, [8], True, sent, ok=False)
        run(state, [9], True, sent)
        self.assertEqual(len(sent), 2)


if __name__ == '__main__':
    unittest.main()
