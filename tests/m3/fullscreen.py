"""Only tests/check.sh's disposable executable enters fullscreen."""
import os, pathlib, shutil, signal, sys, threading, time
from unittest.mock import patch
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Screen, Terminal, answer, complete, exe, project, setup, tool, users, wait
from groups import steady_groups
from pty_overlay import BP_RESET, CLEAR, check_hangup, check_tmux, cooked, reaped

PRIMARY = b'PRIMARY-SENTINEL'
ENTER, LEAVE = b'\x1b[?1049h', b'\x1b[?1049l'
ON, OFF = b'\x1b[?1002;1003;1004;1006h', b'\x1b[?1002;1003;1004;1006;1016l'
HIDE, SHOW = b'\x1b[?25l', b'\x1b[?25h'
END = b'\x1b[F'
SECRET = 'TRANSCRIPT-ONLY'
HELD = b'warning: held during fullscreen\r\nerror: background shutdown\r\n'


def sessions():
    return {p.parent.name for p in pathlib.Path('/tmp/data/hanu/sessions').glob('*/*/meta.json')}


class Full(Terminal):
    def __init__(self, name, *, shell=False, resume=None, early=False):
        old = sessions()
        super().__init__('full-' + name, ['--resume', resume] if resume else (), shell, sentinel=PRIMARY, ready=CLEAR if early else None)
        self.sid = resume or (None if early else (sessions() - old).pop())
        if early:
            assert b'Message Hanu' not in self.raw
            return
        assert self.screen.primary and self.screen.mouse_modes and not cooked(self.fd)
        first = self.raw[:self.raw.index(self.osc('idle'))]
        assert first.index(PRIMARY) < first.index(ENTER) < first.index(ON) < first.index(b'Message Hanu')
        assert b'\x1b[?2026l' in first

    def see(self, text):
        wait(lambda: self.pump(.03) or text in '\n'.join(self.screen.lines()), text)

    def key(self, data, text):
        os.write(self.fd, data)
        self.see(text)

    def restored(self, n=1):
        raw = bytes(self.raw)
        assert self.screen.primary is None and self.screen.cursor_visible and not self.screen.mouse_modes
        assert cooked(self.fd)
        history = '\n'.join(self.screen.history())
        assert PRIMARY.decode() in history and SECRET not in history, history
        assert not self.screen.ops['ED3'] and b'\x1b[6n' not in raw
        for mode in (ENTER, ON, OFF, BP_RESET, LEAVE):
            assert raw.count(mode) == n, (mode, n, raw[-500:])
        # Check all primary writes, including ones a later frame could have erased.
        parts = raw.split(ENTER)
        for part in parts[1:]:
            assert part.index(ON) < part.index(OFF) < part.index(LEAVE)
            outside = part.split(LEAVE)[1]
            assert not any(s in outside for s in (SECRET.encode(), b'Message Hanu', b'\x1b[J', b'\x1b[2J')), outside[:500]

    def summary(self, turns):
        if self.sid not in sessions():
            assert turns == 0
            return b'Hanu session not saved: no messages.\r\n'
        return f'Hanu session {self.sid} · {10*turns} input / {3*turns} output tokens · hanu --resume {self.sid}\r\n'.encode()

    def finish(self, turns, code=0, extra=b''):
        wait(lambda: self.pump(.05) or self.closed, 'exit')
        actual = reaped(self.pid)
        self.exited = True
        assert actual == code, (actual, self.raw[-900:])
        self.restored()
        # The summary starts at the shell's saved cursor, not at home.
        if self.screen.rows == 32:
            before = Screen(32, 110)
            before.feed(bytes(self.raw).split(CLEAR)[0])
            assert (before.y, before.x) == (1, 0)
            assert [line for line in before.history() if line] == [PRIMARY.decode()]
        assert self.raw.count(CLEAR) == 1
        tail = self.raw.split(CLEAR + b'\x1b\\')[1]
        assert tail == (self.summary(turns) if turns is not None else b'') + extra, tail

    def __exit__(self, *_):
        self._close()


def reply(body, i, conn):
    item = answer(SECRET + '-' + users(body)[-1])
    if users(body)[-1] == 'BUSY':
        item = tool('hold', "trap '' TERM; touch running; while :; do sleep .05; done", 120)
    return [complete(str(i), item)], False


def stream():
    release = threading.Event()
    text = 'EARLY-ROW\n' + ''.join(f'line-{i:04} streaming in 中文\n' for i in range(1500)) + SECRET
    def respond(b, i, c):
        def events():
            for start in range(0, len(text), 2048):
                yield {'type':'response.output_text.delta', 'delta':text[start:start+2048]}
            release.wait(25)
            yield complete(str(i), answer(text + '\nFINAL-ROW'))
        return events(), False
    with Lab('stream', respond), Full('stream') as t:
        try:
            start = time.monotonic()
            t.submit('prompt', 'working')
            t.see(SECRET)
            at = len(t.raw)
            os.write(t.fd, b'\x1b]7501;?\x1b\\')
            t.until(at, [t.osc('working')])
            for rows, cols in ((30, 100), (8, 36), (1, 1), (2, 1), (3, 2), (4, 3), (5, 4), (6, 5), (8, 36), (30, 100)):
                t.repaint(rows, cols, lambda lines: rows < 8 or SECRET in '\n'.join(lines))
                assert t.screen.cursor_visible and (t.screen.x < cols and t.screen.y < rows)
            t.key(b'\x1b[<64;2;2M', '↑ 3L')
            t.key(b'\x1b[5~', '↑ 27L')
            t.key(b'\x1b[H', 'EARLY-ROW')
            t.key(b'draft\x06', 'Esc cancel')
            t.key(b'final-row\r', 'not found')
            t.key(b'/early-row\r', 'match')
            t.key(b'q', 'draft')
            t.see('EARLY-ROW')
            t.key(b'\x14', 'Progress')
            t.key(b'q', 'draft')
            print(f'1,500 streamed lines, resize and panels: {time.monotonic()-start:.3f}s', flush=True)
        finally:
            release.set()
        t.until(at, [t.osc('done')])
        t.key(b'\x1b[H' + END + b'X', 'draftX')
        t.see('EARLY-ROW')
        t.key(b'\x15' + END, 'FINAL-ROW')
        assert '\n'.join(t.screen.lines()).count(SECRET) == 1
        t.key(b'/branch side\r', '(side)')
        t.key(b'/clear\r', 'branch side')
        assert SECRET not in '\n'.join(t.screen.lines())
        os.write(t.fd, b'/exit\r')
        t.finish(0)


def early():
    with patch.dict(os.environ, TEST_EARLY_EXIT='1'), Lab('early', reply), Full('early', early=True) as t:
        t.finish(0, extra=b'warning: API unconfirmed; assuming Responses\r\n')


def exits():
    with Lab('exits', reply) as lab:
        sid = lab.cli('-n', 'alpha', '-p', 'old', '--json-events')[0]['start']['session_id']
        with Full('exit', resume=sid) as t:
            t.see(SECRET + '-old')
            t.submit('new')
            t.see(SECRET + '-new')
            for command, label in ((b'/help', 'Help · Hanu'), (b'/status', 'Setting sources'), (b'/resume', 'Resume session')):
                t.key(command + b'\r', label)
                t.key(b'\x1b', 'Message Hanu')
            os.write(t.fd, b'/exit\r')
            t.finish(2, extra=HELD)
        with Full('interrupt') as t:
            os.write(t.fd, b'\x1b[?1u')
            t.submit('private')
            t.see(SECRET)
            os.write(t.fd, b'\x03\x03')
            t.finish(1)
            assert t.raw.count(b'\x1b[<u') == 1
        for sig in (signal.SIGTERM, signal.SIGHUP):
            with Full(sig.name) as t:
                t.submit('private')
                t.see(SECRET)
                t.key(b'\x14', 'Progress')
                os.kill(t.pid, sig)
                t.finish(1 if sig == signal.SIGTERM else None)
        for sig in (signal.SIGTERM, signal.SIGHUP):
            with Full('join-' + sig.name) as t:
                (project/'running').unlink(missing_ok=True)
                t.submit('BUSY', 'working')
                wait(lambda: (project/'running').exists(), 'Bash call')
                os.kill(t.pid, signal.SIGTERM)
                t.until(0, [CLEAR])
                wait(lambda: cooked(t.fd), 'cooked before joins', 1.5)
                assert os.waitpid(t.pid, os.WNOHANG) == (0, 0)
                t.restored()
                os.kill(t.pid, sig)
                t.finish(0 if sig == signal.SIGTERM else None)
        with Full('exec') as t:
            t.key(b'/resume\r', 'Resume session')
            t.key(b'alp ', SECRET + '-old')
            t.key(b'\x1b', 'Resume session')
            keep = exe + '.keep'
            shutil.copy2(exe, keep)
            try:
                os.unlink(exe)
                os.write(t.fd, b'\r')
                t.finish(0, 1, HELD + f'could not relaunch: FileNotFound · hanu --resume {sid}\r\n'.encode())
            finally:
                os.replace(keep, exe)


def panic():
    with Lab('panic', reply):
        for where in ('chat', 'panel'):
            with Full('panic-' + where) as t:
                t.submit('private')
                t.see(SECRET)
                os.write(t.fd, b'panic-chat' if where == 'chat' else b'panic-panel\x14')
                t.until(0, [b'test fullscreen panic'])
                before = bytes(t.raw).split(b'held during fullscreen')[0].split(b'test fullscreen panic')[0]
                assert before.rindex(HIDE) < before.index(OFF) < before.index(LEAVE) < before.rindex(SHOW)
                assert BP_RESET + b'\x1b[?2026l\x1b[m\x1b]22;default\x1b\\' + LEAVE + SHOW in before
                assert (b'Progress' in before) == (where == 'panel')
                screen = Screen(32, 110)
                screen.feed(before)
                assert screen.primary is None and screen.cursor_visible and not screen.mouse_modes
                assert PRIMARY.decode() in screen.history() and cooked(t.fd)
                wait(lambda: t.pump(.05) or t.closed, 'panic exit')
                code = reaped(t.pid)
                t.exited = True
                assert code != 0 and b'Hanu session ' not in t.raw
                t.restored()


def suspend():
    with Lab('suspend', reply), Full('suspend', shell=True) as t:
        hanu = os.tcgetpgrp(t.fd)
        try:
            t.submit('private')
            t.see(SECRET)
            for n in (1, 2, 3):
                if n == 2:
                    t.key(b'\x14', 'Progress')
                at = len(t.raw)
                os.write(t.fd, b'\x1a')
                t.until(at, [b'Stopped'])
                t.until(at, [t.prompt])
                t.restored(n)
                assert b'Hanu session' not in t.raw
                at = len(t.raw)
                os.write(t.fd, b'stty tostop; bg; echo shell-output\r')
                t.until(at, [b'\r\nshell-output\r\n'])
                t.resize(24 + n, 86)
                t.pump(.3)
                assert not any(seq in t.raw[at:] for seq in (ENTER, b'\x1b[?2026h', b'\x1b]7501'))
                if n == 3:
                    os.write(t.fd, b'kill -TERM %1; wait %1; echo "status=$?"\r')
                    t.until(at, [b'status=0'])
                    assert b'Hanu session' not in t.raw and CLEAR not in t.raw[at:]
                    break
                os.write(t.fd, b'fg\r')
                t.until(at, [t.osc('done')])
                t.see('Progress' if n == 2 else SECRET)
                assert not cooked(t.fd)
                if n == 2:
                    t.key(b'q', 'Message Hanu')
            os.write(t.fd, b'exit\r')
            assert reaped(t.pid) == 0
            t.exited = True
            assert 'shell-output' in '\n'.join(t.screen.history())
        finally:
            try: os.killpg(hanu, signal.SIGKILL)
            except ProcessLookupError: pass


if __name__ == '__main__':
    setup()
    cases = dict(stream=stream, groups=lambda: steady_groups(Full), exits=exits, early=early, panic=panic, suspend=suspend, hangup=lambda: check_hangup(PRIMARY))
    if sys.argv[1:] == ['tmux']:
        cases = dict(tmux=lambda: check_tmux(fullscreen=True))
    for name in sys.argv[1:] or cases:
        cases[name]()
        print('PASS fullscreen:', name, flush=True)
