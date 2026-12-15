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
            assert lines[0].startswith(' Resume') and lines[0].endswith('2 sessions · this directory'), lines[0]
            mine = next(line for line in lines if 'SECOND' in line)
            assert mine.startswith('  SECOND') and mine.endswith('current'), mine
            picked = next(line for line in lines if 'alpha' in line)
            assert picked.startswith('❯ alpha') and first[:8] in picked and 'now' in picked, picked
            assert lines[-1].startswith(' type to filter · enter resume') and lines[-1].endswith('esc'), lines[-1]
            print('picker:\n' + '\n'.join(lines[:5]), flush=True)
            _, lines = key(b'alp', 'filter alp')
            assert lines[0].endswith('1/2 sessions · this directory') and not any('SECOND' in line for line in lines), lines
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
    print('PASS /resume: picker lists both sessions, filter, Enter ends this one and continues', first, flush=True)


if __name__ == '__main__':
    main()
