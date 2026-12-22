"""/resume: pick another session of this directory and continue it in the same process.

The picker is a bottom panel on the primary screen under a ▔ edge, with the
session header still above it; `hanu --resume` without an id opens it at start."""
import json, os, pathlib, subprocess, sys, termios, threading, time
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fixture
from fixture import Lab, Terminal, answer, click, complete, setup, users, wait


def sessions():
    """The ids `hanu session list` shows for this directory."""
    out = subprocess.run([fixture.exe, 'session', 'list', '-f', 'json'], cwd=fixture.project, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15)
    assert out.returncode == 0, out.stderr
    return sorted(row['id'] for row in json.loads(out.stdout))


def panel(lines):
    """The header's three rows and its gap, then the panel's ▔ edge and title."""
    assert 'Hanu' in lines[0] and lines[3] == '', lines[:4]
    assert lines[4] == '▔' * len(lines[4]) and len(lines[4]) == 110 and lines[5] == '  Resume session', lines[4:6]


def edges(lab):
    def show(t, keys, text):
        if keys:
            os.write(t.fd, keys)
        wait(lambda: t.pump(.03) or text in '\n'.join(t.screen.lines()), text, 8)
        return t.screen.lines()

    # Empty sessions with a name or an extra branch remain selectable.
    lab.cli('--session-id', 'branch-only', '-p', '/branch side', '--json-events')
    with Terminal('no-messages', ('--resume',)) as t:
        lines = show(t, b'', 'This folder: project · 2 sessions')
        assert any('archive' in line for line in lines) and any('branch-only' in line for line in lines)
        show(t, b'\x1b', 'Message Hanu')
    for sid in sessions():
        lab.cli('session', 'rm', sid)
    assert not sessions()
    with Terminal('none', ('--resume',)) as t:
        lines = show(t, b'', 'This folder: project · 0 sessions')
        show(t, b'\x1b', 'Message Hanu')
        assert not any('Ctrl+A' in line for line in lines)
    assert not sessions()
    lab.cli('--session-id', 'legacy', '-p', 'Legacy notes', '--json-events')
    with Terminal('one', ('--resume',)) as t:
        show(t, b'', 'This folder: project · 1 session')
        assert '  ❯ Legacy notes' in show(t, b'\x1b[A\x1b[B', '❯ Legacy notes')
        show(t, b'\x1b', 'Message Hanu')
    lab.cli('--session-id', 'bad', '-p', 'Damaged notes', '--json-events')
    meta = fixture.locate('legacy')/'meta.json'
    meta.write_text(json.dumps(dict(json.loads(meta.read_bytes()), legacy_field=True)))
    (fixture.locate('bad')/'meta.json').write_bytes(b'{')
    with Terminal('unreadable', ('--resume',)) as t:
        lines = show(t, b'', '❯ Damaged notes')
        assert any('written by another version' in line for line in lines)
        show(t, b'\x1b[B', '❯ Legacy notes')
        show(t, b'\r', 'Cannot resume: written by another version')
        show(t, b'\x1b[A', '❯ Damaged notes')
        show(t, b'\r', 'Cannot resume: damaged')
        show(t, b'\x1b', 'Message Hanu')
        t.submit('still here')
        assert users(lab.wires[-1][1]) == ['still here']
    # A separate launch folder makes the expansion hint appear. Filter it
    # out again with Ctrl+A; the original folder keeps its own count.
    other = fixture.P('/tmp/other')
    other.mkdir()
    lab.cli('-C', str(other), '-p', 'Other project', '--json-events')
    with Terminal('all-projects', ('--resume',)) as t:
        show(t, b'', '3 sessions · Ctrl+A all projects')
        show(t, b'\x01', 'All projects · 4 sessions')
        show(t, b'\x01', 'This folder: project · 3 sessions')
        show(t, b'\x1b', 'Message Hanu')
    for sid in sessions():
        lab.cli('session', 'rm', sid)
    print('PASS empty, single and only unreadable rows; arrows and Enter', flush=True)


def guards(lab):
    """A click holds off a different control for 500 ms, whatever happened in between."""
    def rows(t):
        t.pump(.03)
        return t.screen.lines()

    def see(t, needle):
        wait(lambda: any(needle in line for line in rows(t)), needle, 8)
        return t.screen.lines()

    for name in ('keep old', 'keep mid', 'drop new'):
        lab.cli('-n', name, '-p', name, '--json-events')

    def still_open(t, at, keys):
        os.write(t.fd, keys)
        t.pump(.4)
        assert any('Resume session' in line for line in rows(t)), t.screen.lines()
        assert b'Hanu session' not in t.raw[at:], 'the click opened a session'

    with Terminal('click-guard', ('--resume',)) as t:
        see(t, '❯ drop new')
        os.write(t.fd, b'\x1b[B')
        lines = see(t, '❯ keep mid')
        report = click(lines, lines.index('    drop new'), 'drop new')
        for _ in range(3):
            at = len(t.raw)
            os.write(t.fd, report)
            first = time.monotonic()
            see(t, '❯ drop new')
            os.write(t.fd, b'keep')
            see(t, '⌕ keep')
            see(t, '❯ keep mid')
            time.sleep(.15)
            quick = time.monotonic() - first < .45
            if quick:
                break
            os.write(t.fd, b'\x15\x1b[B')  # too slow to prove anything: start over
            see(t, '❯ keep mid')
        assert quick, 'no click within 500 ms'
        still_open(t, at, report)
        os.write(t.fd, b'\x1b')
        see(t, 'type to search')
        os.write(t.fd, b'\x1b')
        see(t, 'Message Hanu')

    with Terminal('preview-guard', ('--resume',)) as t:
        see(t, '❯ drop new')
        t.repaint(30, 120, lambda lines: '❯ drop new' in '\n'.join(lines))
        os.write(t.fd, b' ')
        lines = see(t, 'Esc back')
        report = click(lines, len(lines) - 1, 'Esc back')
        for _ in range(3):
            at = len(t.raw)
            os.write(t.fd, report)
            first = time.monotonic()
            see(t, 'Enter resume · Ctrl+R')
            time.sleep(.15)
            quick = time.monotonic() - first < .45
            if quick:
                break
            os.write(t.fd, b' ')
            see(t, 'Esc back')
        assert quick, 'no click within 500 ms'
        still_open(t, at, report)
        os.write(t.fd, b'\x1b')
        see(t, 'Message Hanu')
    for sid in sessions():
        lab.cli('session', 'rm', sid)
    print('PASS clicks within 500 ms of a reload or a closed preview open nothing', flush=True)


def main():
    setup()

    assert not sessions()
    with Terminal('untouched', ('--resume',)) as empty:
        os.write(empty.fd, b'\x1b')
        wait(lambda: empty.pump(.02) or 'Message Hanu' in '\n'.join(empty.screen.lines()), 'closed')
        live, = sessions()
        with Terminal('other-process'):
            assert len(sessions()) == 2
        assert sessions() == [live]
    assert not sessions()
    with Terminal('named', ('-n', 'archive')):
        pass
    assert len(sessions()) == 1

    release = threading.Event()
    def reply(body, i, conn):
        if users(body)[-1] == 'ACTIVE':
            def stream():
                yield {'type': 'response.output_text.delta', 'delta': 'behind picker'}
                release.wait(20)
                yield complete(str(i), answer('PICKER-COMMIT'))
            return stream(), False
        return [complete(str(i), answer('answer to ' + users(body)[-1]))], False

    with Lab('resume-picker', reply) as lab:
        edges(lab)
        guards(lab)
        first = lab.cli('-n', 'alpha', '-p', 'FIRST', '--json-events')[0]['start']['session_id']
        with Terminal('resume-picker') as term:
            term.submit('SECOND')
            pid = term.pid

            def key(data, needle):
                at = len(term.raw)
                os.write(term.fd, data)
                wait(lambda: term.pump(.02) or any(needle in line for line in term.screen.lines()), needle, 8)
                term.pump(.1)
                return at, term.screen.lines()

            _, lines = key(b'/resume\r', 'Resume session')
            panel(lines)
            assert lines[7] == '  ⌕ type to search' and lines[6] == '  This folder: project · 2 sessions · Ctrl+A all projects', lines[6:8]
            # Two-line entries: the title, then the facts dim below.
            at = next(i for i, line in enumerate(lines) if 'SECOND' in line)
            assert lines[at] == '    SECOND' and lines[at + 1].startswith('    now · ') and lines[at + 1].endswith('current'), lines[at:at + 2]
            at = next(i for i, line in enumerate(lines) if line.strip(' ❯') == 'alpha')
            assert lines[at] == '  ❯ alpha' and lines[at + 1].startswith('    now · '), lines[at:at + 2]
            assert '↑/↓ move · Space preview · Enter resume' in ' '.join(lines[-2:]) and lines[-1].endswith('Esc close'), lines[-2:]
            print('picker:\n' + '\n'.join(lines[:10]), flush=True)
            # Space previews the transcript in the main view's cells; Esc goes back.
            _, lines = key(b' ', 'answer to FIRST')
            assert any('FIRST' in line and 'answer' not in line for line in lines) and lines[-1] == '  ↑/↓ scroll · Enter resume · Esc back', lines
            _, lines = key(b'\x1b', 'type to search')
            panel(lines)
            key(b'\x1b', 'Message Hanu')
            at = term.submit('ACTIVE', 'working')
            term.until(at, [b'behind picker'])
            try:
                key(b'/resume\r', 'Resume session')
                assert term.screen.primary is None
                key(b'alp ', 'answer to FIRST')
                term.panel_sizes('answer to FIRST')
            finally:
                release.set()
            term.until(at, [term.osc('done')])
            assert 'PICKER-COMMIT' not in '\n'.join(term.screen.lines())
            key(b'\x1b', 'Resume session')
            assert term.screen.primary is None
            key(b'\x1b', 'type to search')
            os.write(term.fd, b'\x1b')
            term.chat_return('PICKER-COMMIT')
            term.repaint(32, 110, lambda lines: 'Message Hanu' in '\n'.join(lines))
            _, lines = key(b'/resume\r', 'Resume session')
            panel(lines)
            # A search with no match says so; Esc clears it first.
            _, lines = key(b'zzz', 'No sessions match')
            assert '  No sessions match "zzz"' in lines and lines[-1] == '  Esc clear', lines
            _, lines = key(b'\x1b', 'type to search')
            _, lines = key(b'alp', '⌕ alp')
            assert not any('SECOND' in line for line in lines) and any(line == '  ❯ alpha' for line in lines), lines
            # Enter ends this session as /exit does, then the same process resumes the other.
            at = len(term.raw)
            os.write(term.fd, b'\r')
            term.until(at, [b'hanu session log '])
            term.until(term.raw.find(b'hanu session log ', at), [term.osc('idle')])
            term.pump(.3)
            assert term.pid == pid and os.waitpid(pid, os.WNOHANG) == (0, 0)
            # Its earlier turn is back on screen, and the next turn continues it.
            assert any('answer to FIRST' in line for line in term.screen.history() + term.screen.lines()), term.screen.lines()
            term.submit('THIRD')
            assert users(lab.wires[-1][1]) == ['FIRST', 'THIRD'], users(lab.wires[-1][1])
            end = len(term.raw)
        assert bytes(term.raw[end:]).find(('hanu --resume ' + first).encode()) >= 0
        # `hanu --resume` without an id: the same panel right under the header,
        # without the new session, which stays empty, as after a start and quit.
        before = sessions()
        with Terminal('resume-picker-start', ('--resume',)) as term:
            wait(lambda: term.pump(.02) or any('Resume session' in line for line in term.screen.lines()), 'Resume session', 8)
            term.pump(.1)
            lines = term.screen.lines()
            panel(lines)
            assert any(line.endswith(' alpha') for line in lines) and not any('(empty)' in line or line.endswith('current') for line in lines), lines
            print('--resume:\n' + '\n'.join(lines[:10]), flush=True)
            # Esc closes it: the composer and footer return under the header.
            os.write(term.fd, b'\x1b')
            wait(lambda: term.pump(.02) or not any('Resume session' in line for line in term.screen.lines()), 'closed', 8)
            term.pump(.1)
            lines = term.screen.lines()
            assert 'Hanu' in lines[0] and 'Resume session' not in '\n'.join(lines), lines[:4]
            assert any(line.startswith('◆ Hanu') for line in lines[-3:]), lines[-3:]
            assert len(sessions()) == len(before) + 1
            # /resume again and switch: discard this scratch directory before exec.
            at = len(term.raw)
            os.write(term.fd, b'/resume\r')
            wait(lambda: term.pump(.02) or '    SECOND' in term.screen.lines(), 'Resume session', 8)
            term.pump(.1)
            # A click selects the row, a click on the selected row opens it.
            lines = term.screen.lines()
            assert term.screen.mouse_modes and '    SECOND' in lines, lines
            report = click(lines, lines.index('    SECOND'), 'SECOND')
            os.write(term.fd, report)
            wait(lambda: term.pump(.02) or '  ❯ SECOND' in term.screen.lines(), 'click selects', 8)
            os.write(term.fd, report)
            term.until(at, [b'Hanu session not saved:'])
            term.until(term.raw.find(b'Hanu session not saved:', at), [term.osc('idle')])
            term.pump(.3)
            assert not term.screen.mouse_modes, term.screen.mouse_modes
            assert any('SECOND' in line for line in term.screen.history() + term.screen.lines()), term.screen.lines()
            after = sessions()
            assert len(after) == len(before) and before == after, (after, before)
            # The old process restored the terminal before exec: the new one saved cooked
            # mode, so its own exit leaves cooked mode, not the raw mode a skipped restore leaves.
            at = len(term.raw)
            os.write(term.fd, b'\x03\x03')
            term.until(at, [b'hanu session log '])
            end = time.monotonic() + 5
            while not (got := os.waitpid(term.pid, os.WNOHANG))[0]:
                assert time.monotonic() < end, 'no exit'
                time.sleep(.02)
            term.exited = True
            assert os.waitstatus_to_exitcode(got[1]) == 0, got
            lflag = termios.tcgetattr(term.fd)[3]
            assert all(lflag & f for f in (termios.ICANON, termios.ECHO, termios.ISIG)), 'raw mode after the relaunched exit'
    print('PASS /resume: picker lists both sessions, preview, filter, Enter ends this one and continues', first, flush=True)


if __name__ == '__main__':
    main()
