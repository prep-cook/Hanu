"""Ctrl+G: the draft in a fake $VISUAL, in both display modes and around every way out."""
import fcntl, json, os, pathlib, re, signal, struct, sys, threading, time
from unittest.mock import patch
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, complete, project, setup, wait
from fullscreen import Full, PRIMARY, sessions
from pty_overlay import cooked, reaped

P = pathlib.Path
box = P('/tmp/editor')
FAILED, UNREADABLE, LIMIT = 'Editor failed', 'not readable UTF-8', 'exceeds 64 KiB'
# Reports what it was given, then does what `do` says once `go` exists.
FAKE = r'''
import fcntl, json, os, pathlib, signal, stat, sys, termios, time, tty
box, name = pathlib.Path('/tmp/editor'), pathlib.Path(sys.argv[2])
fds = {n: os.readlink('/proc/self/fd/' + n) for n in os.listdir('/proc/self/fd') if int(n) > 2 and os.path.lexists('/proc/self/fd/' + n)}
do = (box / 'do').read_text()
if do.startswith('raw'):
    tty.setraw(0)
    os.write(1, b'\x1b[>9u\x1b[?1049h\x1b[?25l\x1b[?1000h\x1b[?2004hEDITOR-SCREEN')
if do == 'raw-tree':
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    if os.fork() == 0:
        signal.pause()
if do == 'stop':
    os.kill(0, signal.SIGSTOP)
report = dict(flag=sys.argv[1], name=str(name), text=name.read_text(), pid=os.getpid(), group=os.getpgrp(),
              front=os.tcgetpgrp(0), tty=[os.readlink(f'/proc/self/fd/{n}') for n in range(3)],
              waits=[not fcntl.fcntl(n, fcntl.F_GETFL) & os.O_NONBLOCK for n in range(3)], cwd=os.getcwd(), fds=fds, keys=sorted(os.environ),
              modes=[stat.S_IMODE(p.stat().st_mode) for p in (name.parent, name)])
(box / 'report.tmp').write_text(json.dumps(report))
(box / 'report.tmp').rename(box / 'report')
while not (box / 'go').exists():
    time.sleep(.01)
(name.parent / 'draft.md~').write_text('backup')
if do == 'edit' or do == 'stop':
    name.write_text(name.read_text() + ' edited\n')
elif do == 'link':
    name.unlink(); name.symlink_to('/tmp/editor/do')
elif do == 'fifo':
    name.unlink(); os.mkfifo(name)
elif do == 'gone':
    name.unlink()
elif do == 'bytes':
    name.write_bytes(b'\xff\xfe')
elif do == 'long':
    name.write_text('x' * 65536 + '\0')
elif do == 'note':
    print('EDITOR-NOTE')
elif do.endswith('fail'):
    name.write_text('lost'); sys.exit(3)
'''


def alive(group):
    try:
        while os.waitpid(-group, 0)[0]: pass  # orphans come to this PID 1
    except ChildProcessError:
        pass
    try:
        os.killpg(group, 0)
    except ProcessLookupError:
        return False
    return True


def press(t, do):
    """Ctrl+G with an editor that does `do`; returns its report."""
    for name in ('go', 'report'):
        (box / name).unlink(missing_ok=True)
    (box / 'do').write_text(do)
    os.write(t.fd, b'\x07')
    wait(lambda: t.pump(.03) or (box / 'report').exists(), 'editor started')
    return json.loads((box / 'report').read_text())


def composer(t, draft, notice=''):
    def shown():
        t.pump(.03)
        rows = t.screen.lines()
        return not t.screen.syncing and rows[t.screen.y].startswith('❯ ' + draft) and rows[t.screen.y].rstrip().endswith(draft) and notice in '\n'.join(rows)
    wait(shown, f'{draft!r} {notice!r}')


def leave(t, seen):
    (box / 'go').touch()
    wait(lambda: t.pump(.02) or not P(seen['name']).parent.exists(), 'temporary directory removed')
    assert not alive(seen['group'])


def edits(t):
    os.write(t.fd, b'hello')
    composer(t, 'hello')
    hanu = os.tcgetpgrp(t.fd)
    seen = press(t, 'edit')
    assert seen['flag'] == '--wait' and seen['text'] == 'hello' and seen['modes'] == [0o700, 0o600], seen
    assert seen['front'] == seen['group'] != hanu and seen['waits'] == [True] * 3, seen
    # The terminal itself, not Hanu's /dev/tty, which kqueue refuses on macOS.
    assert seen['tty'] == [pts(t.fd)] * 3, seen
    # The standard library's own, and this test's. No journal, wake pipe or socket.
    assert set(seen['fds'].values()) <= {'/dev/null', '/dev/ptmx', '/dev/pts/ptmx'}, seen
    assert seen['cwd'] == str(project) and 'HANU_API_KEY' not in seen['keys'] and 'PATH' in seen['keys'], seen
    assert cooked(t.fd) and t.screen.primary is None
    os.write(t.fd, b'stray\r')  # the editor leaves it unread
    leave(t, seen)
    composer(t, 'hello edited')
    assert os.tcgetpgrp(t.fd) == hanu and not cooked(t.fd) and t.screen.focus_reports
    os.write(t.fd, b'\x1f')
    composer(t, 'hello')
    leave(t, press(t, 'stop'))
    composer(t, 'hello edited')
    os.write(t.fd, b'\x1f')
    composer(t, 'hello')
    for do, notice in (('fail', FAILED), ('link', UNREADABLE), ('fifo', UNREADABLE), ('gone', UNREADABLE), ('bytes', UNREADABLE), ('long', LIMIT)):
        leave(t, press(t, do))
        composer(t, 'hello', notice + ' ')
    # An editor that ends in raw mode with its screen and mouse still on.
    modes = t.screen.primary is None, set(t.screen.mouse_modes)
    for do, notice in (('raw', ''), ('raw-fail', FAILED + ' ')):
        leave(t, press(t, do))
        composer(t, 'hello', notice)
        assert (t.screen.primary is None, t.screen.mouse_modes) == modes, t.screen.mouse_modes
    # One that used no screen of its own: what it printed stays, above Hanu.
    leave(t, press(t, 'note'))
    composer(t, 'hello')
    assert t.screen.primary or 'EDITOR-NOTE' in '\n'.join(t.screen.lines()[:t.screen.y])
    # A resize while it is open: one full redraw at the new size.
    seen = press(t, 'edit')
    at = len(t.raw)
    t.resize(20, 70)
    t.pump(.2)
    assert len(t.raw) == at
    leave(t, seen)
    composer(t, 'hello edited')
    assert len(t.screen.lines()) == 20 and '─' * 60 in '\n'.join(t.screen.lines())
    t.resize(32, 110)
    composer(t, 'hello edited')
    # A collapsed paste is written in full and stays collapsed if nothing changed.
    os.write(t.fd, b'\x05\x15\x1b[200~' + b'line\r' * 20 + b'\x1b[201~')
    composer(t, '[pasted 20 lines]')
    seen = press(t, 'same')
    assert seen['text'] == 'line\n' * 20, seen
    leave(t, seen)
    composer(t, '[pasted 20 lines]')


def turn(t, hold):
    at = t.submit('question', None)
    t.until(at, [t.osc('working')])
    os.write(t.fd, b'next')
    composer(t, 'next')
    seen = press(t, 'edit')
    at = len(t.raw)
    hold.set()
    end = time.monotonic() + 1.3
    while time.monotonic() < end:
        t.pump(.05)
    assert len(t.raw) == at, bytes(t.raw[at:])
    leave(t, seen)
    composer(t, 'next edited', 'ANSWER-TEXT')
    assert t.osc('done') in t.raw[at:]


def pts(fd):  # os.ptsname needs Python 3.13
    return f"/dev/pts/{struct.unpack('i', fcntl.ioctl(fd, 0x80045430, bytes(4)))[0]}"  # TIOCGPTN


def keyboard(raw):
    """The keyboard modes left on the primary screen's stack."""
    stacks, alternate = ([], []), False
    for m in re.finditer(rb'\x1b\[(?:\?1049([hl])|>(\d+)u|<\d*u)', raw):
        if m[1]:
            alternate = m[1] == b'h'
        elif m[2]:
            stacks[alternate].append(m[2])
        else:
            del stacks[alternate][-1:]
    return stacks[0]


def killed(t):
    seen = press(t, 'raw')
    wait(lambda: t.pump(.03) or 'EDITOR-SCREEN' in '\n'.join(t.screen.lines()), 'editor screen')
    os.killpg(seen['group'], signal.SIGKILL)
    composer(t, 'next edited', FAILED)
    assert b'9' not in keyboard(t.raw)
    assert not alive(seen['group']) and not P(seen['name']).parent.exists()


def terminated(t, sid):
    seen = press(t, 'raw-tree')
    at = len(t.raw)
    os.kill(t.pid, signal.SIGTERM)
    assert reaped(t.pid) == 0
    t.exited = True
    t.pump(.1)
    s = t.screen
    assert not alive(seen['group']) and not P(seen['name']).parent.exists()
    assert s.primary is None and s.cursor_visible and not s.mouse_modes and not s.focus_reports, s.mouse_modes
    assert t.raw.rfind(b'\x1b[?2004l') > t.raw.rfind(b'\x1b[?2004h')
    assert t.raw[at:].count(f'hanu --resume {sid}\r\n'.encode()) == 1, t.raw[at:]
    assert not keyboard(t.raw)


def case(make):
    hold = threading.Event()
    def reply(body, i, conn):
        assert hold.wait(20)
        return [complete(str(i), answer('ANSWER-TEXT'))], False
    old = sessions()
    with Lab('external', reply), make() as t:
        sid, = sessions() - old
        sane = os.open(pts(t.fd), os.O_RDWR | os.O_NOCTTY)  # keeps the line discipline readable after the exit
        try:
            edits(t)
            os.write(t.fd, b'\x05\x15')
            turn(t, hold)
            killed(t)
            terminated(t, sid)
            assert cooked(sane)
        finally:
            os.close(sane)


def redirected():
    """With stderr in a file, the editor's stderr is the terminal."""
    with Lab('external-stderr', lambda *_: ([], False)), Terminal('external-stderr', ['2>/tmp/stderr'], shell=True) as t:
        os.write(t.fd, b'hello')
        composer(t, 'hello')
        seen = press(t, 'edit')
        assert seen['tty'] == [pts(t.fd)] * 3, seen
        leave(t, seen)
        composer(t, 'hello edited')
        os.write(t.fd, b'\x05\x15')


def fallback(programs, want):
    """No editor is set; `programs` are all that PATH holds."""
    path = box / want
    path.mkdir()
    for name in programs:
        (path / name).write_text(f'#!/bin/sh\nprintf " {name}" >> "$1"\n')
        (path / name).chmod(0o755)
    with patch.dict(os.environ, PATH=str(path), VISUAL='', EDITOR=''):
        if want == 'vi':  # unset is the same as empty
            del os.environ['VISUAL'], os.environ['EDITOR']
        with Lab('external-' + want, lambda *_: ([], False)), Terminal('external-' + want) as t:
            os.write(t.fd, b'hello')
            composer(t, 'hello')
            os.write(t.fd, b'\x07')
            composer(t, 'hello ' + want)
            os.write(t.fd, b'\x05\x15')


def main():
    setup()
    box.mkdir()
    (box / 'fake.py').write_text(FAKE)
    with patch.dict(os.environ, VISUAL='python3 -I /tmp/editor/fake.py --wait', EDITOR='false'):
        case(lambda: Terminal('external'))
        redirected()
        with patch.dict(os.environ, HANU_TUI='fullscreen'):
            case(lambda: Full('external'))
    fallback(['nano', 'vi'], 'nano')
    fallback(['vi'], 'vi')
    print('PASS external editor: edit, failures, stop, turn, resize, kill, SIGTERM, both display modes')


if __name__ == '__main__':
    main()
