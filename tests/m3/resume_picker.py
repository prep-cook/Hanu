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

            _, lines = key(b'/resume\r', '2 sessions')
            assert lines[0].startswith('─') and lines[1].startswith('  Resume session') and lines[1].endswith('2 sessions'), lines[:2]
            assert lines[3] == '  ⌕ type to search', lines[3]
            # Two-line entries: the title, then the facts dim below.
            at = next(i for i, line in enumerate(lines) if 'SECOND' in line)
            assert lines[at] == '    SECOND' and lines[at + 1].startswith('    now · ') and lines[at + 1].endswith('current'), lines[at:at + 2]
            at = next(i for i, line in enumerate(lines) if 'alpha' in line)
            assert lines[at] == '  ❯ alpha' and lines[at + 1].startswith('    now · '), lines[at:at + 2]
            assert lines[-1] == '  space to preview · enter to resume · ctrl+a to show all projects · ctrl+r to rename · esc to close', lines[-1]
            print('picker:\n' + '\n'.join(lines[:10]), flush=True)
            # Space previews the session's turns; Space again goes back.
            _, lines = key(b' ', '◆ answer to FIRST')
            assert any(line.strip() == '❯ FIRST' for line in lines) and lines[-1].startswith('  space or esc to go back'), lines
            _, lines = key(b' ', 'type to search')
            _, lines = key(b'alp', '⌕ alp')
            assert lines[1].endswith('1/2 sessions') and not any('SECOND' in line for line in lines), lines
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
