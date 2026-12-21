"""Three Bash calls in one turn fold into one group line; a failing call keeps its tail."""
import os, pathlib, sys, threading
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, complete, project, setup, tool, wait


def main():
    setup()
    (project / 'sample').write_text('GROUP-ONE\nGROUP-THREE\n')
    calls = [tool('one', 'cat sample | head -1'), tool('two', 'echo GROUP-TWO; exit 3'), tool('three', 'grep THREE sample')]

    release = threading.Event()

    def reply(body, i, conn):
        if i == 1:
            return [complete('1', *calls)], False
        if i == 2:
            return [complete(str(i), answer('GROUP DONE'))], False
        def stream():
            yield {'type': 'response.output_text.delta', 'delta': 'behind viewer'}
            release.wait(20)
            yield complete(str(i), answer('\n'.join(f'line-{n:03d}' for n in range(80)) + '\nFINAL-MARK'))
        return stream(), False

    with Lab('groups', reply) as lab, Terminal('groups') as term:
        term.submit('run three commands')
        wait(lambda: term.pump(.05) or any('GROUP DONE' in row for row in term.screen.history()), 'answer committed', 10)
        rows = term.screen.history()
        heads = [row for row in rows if row.startswith('● ')]
        assert heads == ['● Searched 1 time, ran 2 shell commands · 1 failed (ctrl+o to expand)'], '\n'.join(rows)
        failing = rows.index(heads[0]) + 1
        assert rows[failing] == '  ⎿  $ echo GROUP-TWO; exit 3 · exit 3', rows[failing]
        assert rows[failing + 1] == '     GROUP-TWO', rows[failing + 1]
        assert not any('GROUP-ONE' in row or 'GROUP-THREE' in row for row in rows), '\n'.join(rows)
        assert len(lab.wires) == 2
        at = term.submit('long answer', 'working')
        term.until(at, [b'behind viewer'])
        os.write(term.fd, b'draft\x0f')
        term.until(at, [b'Transcript'])
        try:
            term.panel_sizes('Transcript')
            assert 'GROUP-ONE' in '\n'.join(term.screen.lines())
        finally:
            release.set()
        term.until(at, [term.osc('done')])
        term.until(at, [b'FINAL-MARK'])
        os.write(term.fd, b'\x0f')
        term.chat_return('FINAL-MARK', 'draft')
        assert 'GROUP DONE' not in '\n'.join(term.screen.lines())
        assert '\n'.join(term.screen.scrollback).count('GROUP DONE') == 1
        assert 'GROUP-ONE' not in '\n'.join(term.screen.history())
        os.write(term.fd, b'\x15')
        print('group line:\n' + '\n'.join(rows[failing - 1:failing + 3]), flush=True)
    print('PASS groups: three calls in one turn show one line and the failing tail', flush=True)


if __name__ == '__main__':
    main()
