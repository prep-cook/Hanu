"""Three Bash calls in one turn fold into one group line; a failing call keeps its tail."""
import os, pathlib, sys, threading
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, complete, project, setup, tool, wait


def steady_groups(fullscreen=None):
    # Hold each command until its frame arrives, and hold the first answer
    # line to distinguish folding the group from scrolling the next rows.
    release = threading.Event()

    def reply(body, i, conn):
        if i % 3:
            cmd = f'seq 101 104; until test -f seen-{i}; do sleep .05; done'
            return [complete(str(i), tool(f'emit-{i}', cmd))], False
        def stream():
            yield {'type': 'response.output_text.delta', 'delta': 'Finished'}
            release.wait(10)
            yield complete(str(i), answer('Finished' + ''.join(f'\nrow-{n:02d}' for n in range(45))))
        return stream(), False

    terminal = fullscreen or Terminal
    with Lab('steady', reply), terminal('steady') as term:
        for turn in range(2):
            release.clear()
            at = term.submit(f'check commands {turn}', 'working')
            positions = []

            def visible(text):
                term.pump(.05)
                return not term.screen.syncing and any(row.rstrip('▕ ') == text for row in term.screen.lines())

            def sample():
                term.pump(.05)
                if term.screen.syncing: return
                lines = term.screen.lines()
                if fullscreen:
                    lines = [line.removesuffix('▕').rstrip() for line in lines]
                for y, line in enumerate(lines):
                    if line.startswith(('● Running 1 shell', '● Running 2 shell')):
                        assert line.endswith(' (Ctrl+O to expand)'), line
                        positions.append(y)
                        assert y == lines.index(f'❯ check commands {turn}') + 2, lines
                        assert lines[y+1].startswith('  ⎿  $ seq 101 104') and not lines[y+2], lines
                        assert '     104' not in lines, lines
                        if turn == 0 and len(positions) == 1:
                            os.write(term.fd, b'\x0f')
                            # Fullscreen opens the group in place, two columns in.
                            wait(lambda: visible('  ' * bool(fullscreen) + '     104'), 'live output in Ctrl+O')
                            os.write(term.fd, b'\x0f')
                            wait(lambda: visible(line), 'running group restored')
                        (project / f'seen-{turn * 3 + int(line.split()[2])}').touch()
                    elif line.startswith('● Ran 2 shell commands') and lines[y+2].startswith('◆ Finished'):
                        return y
            try:
                closed = wait(sample, 'summary after two calls')
                assert len(positions) >= 2 and all(b <= a for a, b in zip(positions, positions[1:])), positions
                assert positions[-1] == closed, (positions, closed, term.screen.lines())
                # Full: two live rows, their gap, status and four composer/footer rows.
                assert (closed == term.screen.rows - 8) == bool(turn), closed
                print('running and closed rows:', positions, closed, flush=True)
            finally:
                release.set()
            term.until(at, [term.osc('done')])
        if fullscreen:
            term.key(b'\x1b[H', 'check commands 0')
            term.see('● Ran 2 shell commands')
            assert not term.screen.scrollback
            os.write(term.fd, b'/exit\r')
            term.finish(6)
            return
        history = term.screen.history()
        for turn in range(2):
            prompt = f'❯ check commands {turn}'
            assert history.count(prompt) == 1
            y = history.index(prompt)
            assert history[y+1:y+5] == ['', '● Ran 2 shell commands (Ctrl+O to expand)', '', '◆ Finished'], history[y:y+6]
        assert sum(line.startswith('● Ran 2 shell commands') for line in history) == 2
        assert not any(line.startswith('● Running ') for line in history)


def main():
    setup()
    steady_groups()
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
        assert heads == ['● Searched 1 time, ran 2 shell commands · 1 failed (Ctrl+O to expand)'], '\n'.join(rows)
        failing = rows.index(heads[0]) + 1
        assert rows[failing] == '  ⎿  $ echo GROUP-TWO; exit 3 · exit 3 (Ctrl+P logs)', rows[failing]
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
