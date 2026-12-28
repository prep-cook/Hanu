"""TUI /fb quick forms, refusal keeping draft, bare /fb picker, and exit flush."""
import hashlib
import json
import os
from pathlib import Path
import stat
import sys
import tempfile
import threading

if not __debug__:
    raise SystemExit('feedback_tui.py requires Python assertions')

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fixture as fx


def screen_text(t):
    return '\n'.join(line.rstrip('▕ ') for line in t.screen.lines())


def shows(t, needle, timeout=10):
    fx.wait(lambda: t.pump(.02) or needle in screen_text(t), needle, timeout=timeout)


def load_envelopes():
    pkey = hashlib.sha256(os.path.realpath(fx.project).encode()).hexdigest()
    fb_dir = Path(os.environ['XDG_DATA_HOME']) / 'hanu' / 'feedback'
    fb_file = fb_dir / f'{pkey}.jsonl'
    assert fb_dir.is_dir() and stat.S_IMODE(fb_dir.stat().st_mode) == 0o700
    assert fb_file.is_file() and stat.S_IMODE(fb_file.stat().st_mode) == 0o600
    return [json.loads(line)['payload'] for line in fb_file.read_text().splitlines() if line.strip()]


def load_feedback_records():
    return [p for p in load_envelopes() if p['type'] == 'feedback']


def run_tui_cases():
    with fx.Terminal('fb-tui') as t:
        # 1. Quick form /fb + note saves non-blocking and clears draft.
        t.submit('/fb + quick tui ok', None)
        shows(t, 'Feedback saved')

        # 2. Invalid /fb usage refuses and preserves draft intact.
        t.submit('/fb bogus-arg', None)
        shows(t, 'Usage: /fb')
        assert '/fb bogus-arg' in screen_text(t), screen_text(t)
        os.write(t.fd, b'\x15')  # Ctrl+U clears the preserved draft
        fx.wait(lambda: t.pump(.02) or '/fb bogus-arg' not in screen_text(t), 'draft cleared')

        # 3. Bare /fb opens full-window target picker; Esc cancels cleanly.
        t.submit('/fb', None)
        shows(t, 'Feedback')
        shows(t, 'Esc cancel')
        os.write(t.fd, b'\x1b')
        fx.wait(lambda: t.pump(.02) or 'Message Hanu' in screen_text(t), 'picker closed')

        # 4. Bare /fb -> switch rating to '-', Tab to note, type note, Enter submits.
        t.submit('/fb', None)
        shows(t, 'Esc cancel')
        os.write(t.fd, b'-\tpicker tui note\r')
        shows(t, 'Feedback saved')
        fx.wait(lambda: t.pump(.02) or 'Message Hanu' in screen_text(t), 'returned to composer')

    records = load_feedback_records()
    assert len(records) == 2, records
    assert records[0]['rating'] == 'up' and records[0]['note'] == 'quick tui ok', records[0]
    assert records[1]['rating'] == 'down' and records[1]['note'] == 'picker tui note', records[1]

    # 5. Live active-turn /fb bug submits non-blocking (pending -> bound on commit).
    release = threading.Event()

    def reply(body, i, conn):
        def stream():
            yield {'type': 'response.output_text.delta', 'delta': 'Working live'}
            release.wait(15)
            yield fx.complete(f'r{i}', fx.answer('Working live, done.'))
        return stream(), False

    with fx.Lab('fb-tui-live', reply) as lab, fx.Terminal('fb-tui-live') as t:
        t.submit('run live turn', 'working')
        shows(t, 'Working live')
        t.submit('/fb bug mid stream note', None)
        shows(t, 'Feedback saved (binding on commit)')
        release.set()
        shows(t, 'Working live, done.')
        assert len(lab.wires) == 1

    envelopes = load_envelopes()
    live_fbs = [p for p in envelopes if p['type'] == 'feedback' and p.get('note') == 'mid stream note']
    assert len(live_fbs) == 1 and live_fbs[0]['kind'] == 'hanu_bug' and live_fbs[0]['binding'] == 'pending', live_fbs
    live_id = live_fbs[0]['id']
    binds = [p for p in envelopes if p['type'] == 'bind' and p['fb_id'] == live_id]
    assert binds and binds[-1]['status'] == 'bound' and binds[-1]['target']['start_node'] is not None, binds
    print('PASS: TUI /fb quick form, refusal keeping draft, bare /fb picker, live pending->bound and exit flush', flush=True)


def main():
    if len(sys.argv) == 1:
        fx.setup()
        run_tui_cases()
        return
    if len(sys.argv) != 2:
        raise SystemExit('usage: feedback_tui.py [HANU_TUI_BINARY]')
    exe = os.path.realpath(sys.argv[1])
    with tempfile.TemporaryDirectory(prefix='hanu-fb-tui-') as tmp:
        root = Path(os.path.realpath(tmp))
        path = os.environ['PATH']
        os.environ.clear()
        os.environ.update(PATH=path, TERM='xterm-256color', LANG='en_US.UTF-8')
        for key in ('HOME', 'XDG_CONFIG_HOME', 'XDG_DATA_HOME', 'XDG_CACHE_HOME', 'XDG_STATE_HOME',
                    'XDG_RUNTIME_DIR', 'TMPDIR'):
            (root / key).mkdir(mode=0o700)
            os.environ[key] = str(root / key)
        user = root / 'XDG_CONFIG_HOME/hanu'
        user.mkdir(mode=0o700)
        (user / 'config.json').write_text('{}')
        fx.exe = exe
        fx.project, fx.records = root / 'project', root / 'records'
        (fx.project / '.hanu').mkdir(parents=True)
        fx.records.mkdir()
        os.environ['HANU_API_KEY'] = 'fixture-only'
        run_tui_cases()


if __name__ == '__main__':
    main()
