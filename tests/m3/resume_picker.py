"""/resume: pick another session of this directory and continue it in the same process."""
import os, pathlib, sys
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, complete, setup, users, wait


def main():
    setup()

    def reply(body, i, conn):
        return [complete(str(i), answer('answer to ' + users(body)[-1]))], False

    with Lab('resume-picker', reply) as lab:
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
            assert lines[0].startswith('─') and lines[1] == '  Resume session', lines[:2]
            assert lines[3] == '  ⌕ type to search' and lines[4].startswith('    ') and lines[4].strip(), lines[3:5]
            # Two-line entries: the title, then the facts dim below.
            at = next(i for i, line in enumerate(lines) if 'SECOND' in line)
            assert lines[at] == '    SECOND' and lines[at + 1].startswith('    now · ') and lines[at + 1].endswith('current'), lines[at:at + 2]
            at = next(i for i, line in enumerate(lines) if 'alpha' in line)
            assert lines[at] == '  ❯ alpha' and lines[at + 1].startswith('    now · '), lines[at:at + 2]
            assert lines[-1] == '  space to preview · enter to resume · ctrl+a to show all projects · ctrl+r to rename · esc to close', lines[-1]
            print('picker:\n' + '\n'.join(lines[:10]), flush=True)
            # Space previews the transcript in the main view's cells; Esc goes back.
            _, lines = key(b' ', 'answer to FIRST')
            assert any('FIRST' in line and 'answer' not in line for line in lines) and lines[-1] == '  ↑/↓ to scroll · enter to resume · esc to go back', lines
            _, lines = key(b'\x1b', 'type to search')
            # A search with no match says so; Esc clears it first.
            _, lines = key(b'zzz', 'No sessions match')
            assert '  No sessions match "zzz".' in lines and lines[-1] == '  esc to clear', lines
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
    print('PASS /resume: picker lists both sessions, preview, filter, Enter ends this one and continues', first, flush=True)


if __name__ == '__main__':
    main()
