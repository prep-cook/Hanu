"""Copying inside tmux, with a fake tmux: delivery, a refusal, and leaving right after a copy.
An empty TMUX means no tmux."""
import base64, os, pathlib, sys
from unittest.mock import patch
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, complete, setup, wait
from pty_overlay import reaped

box = pathlib.Path('/tmp/tmux')
TEXT = '複製 one\n\ntwo'
OSC = b'\x1b]52;c;' + base64.b64encode(TEXT.encode()) + b'\x1b\\'
FAKE = '''#!/bin/sh
echo $$ "$@" >/tmp/tmux/args
case $(cat /tmp/tmux/do) in
fail) exit 1 ;;
hang) exec sleep 60 ;;
esac
cat >/tmp/tmux/part && mv /tmp/tmux/part /tmp/tmux/got
'''


def case(do, leave):
    for name in ('args', 'got'):
        (box / name).unlink(missing_ok=True)
    (box / 'do').write_text(do)
    name = f'tmux-{do}-{leave}'
    with Lab(name, lambda b, i, c: ([complete(str(i), answer(TEXT))], False)), Terminal(name) as t:
        t.submit('hello')
        at = len(t.raw)
        os.write(t.fd, b'/copy\r' + (b'\x03\x03' if leave else b''))
        if leave:
            wait(lambda: t.pump(.02) or t.closed, 'exit')
            assert reaped(t.pid) == 0
            t.exited = True
            t._close()
        elif do == 'take':
            wait(lambda: t.pump(.02) or (box / 'got').exists(), 'the copy')
        else:
            t.until(at, [OSC])
        if do == 'none':
            assert not (box / 'args').exists()
            return
        pid, args = (box / 'args').read_text().strip().split(' ', 1)
        assert args == 'load-buffer -w -', args
        if do == 'take':
            assert (box / 'got').read_text() == TEXT
            assert b'\x1b]52;' not in t.raw
        else:
            assert t.raw.count(OSC, at) == 1
        # A child left behind would now be this process's, running or not.
        wait(lambda: not pathlib.Path('/proc', pid).exists(), 'tmux to be reaped')


if __name__ == '__main__':
    setup()
    box.mkdir()
    fake = pathlib.Path('/tmp/bin/tmux')
    fake.write_text(FAKE)
    fake.chmod(0o755)
    with patch.dict(os.environ, TMUX='/tmp/tmux/none,1,0'):
        for do in ('take', 'fail', 'hang'):
            for leave in (False, True):
                case(do, leave)
    with patch.dict(os.environ, TMUX=''):
        case('none', False)
    print('PASS copying inside tmux: taken, refused and late, also when leaving at once; none', flush=True)
