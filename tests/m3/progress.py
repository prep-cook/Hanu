"""The model's plan: todo.md through Bash, the status-row todo and Ctrl+T Progress."""
import os, pathlib, re, sys, threading, time
from contextlib import ExitStack
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, complete, locate, project, setup, tool, wait


def plan(*marks):
    items = ['read the old exporter', 'write exporter tests', 'implement']
    return "printf '%s\\n' " + ' '.join(f"'- [{m}] {text}'" for m, text in zip(marks, items)) + ' > "$HANU_TODO_FILE"'


def main():
    setup()
    gate = pathlib.Path('/tmp/project/release')
    # Each item is current for over a second before it is checked off.
    calls = [
        tool('one', '[[ $HANU_TODO_FILE == */working/todo.md ]] && ' + plan('>', ' ', ' ')),
        tool('two', 'sleep 1.1; ' + plan('x', '>', ' ')),
        tool('three', f'while [[ ! -e {gate}-2 ]]; do sleep .05; done; ' + plan('x', 'x', '>')),
        tool('four', f'while [[ ! -e {gate}-3 ]]; do sleep .05; done'),
    ]

    release = threading.Event()
    def reply(body, i, conn):
        if i == 6:
            def stream():
                yield {'type': 'response.output_text.delta', 'delta': 'working behind progress'}
                release.wait(20)
                yield complete('6', answer('PROGRESS-COMMIT'))
            return stream(), False
        if i <= len(calls):
            return [complete(str(i), calls[i - 1])], False
        return [complete(str(i), answer('PLAN DONE'))], False

    def status(term, needle):
        def seen():
            term.pump(.02)
            return any(needle in line for line in term.screen.lines())
        wait(seen, 'status row: ' + needle, 12)
        return next(line for line in term.screen.lines() if needle in line)

    with Lab('progress', reply) as lab, Terminal('progress') as term:
        at = term.submit('make a plan', end='working')
        row = status(term, 'todo 1/3')
        assert re.search(r'Esc to interrupt · todo 1/3 ▸ write exporter tests$', row), row
        print('status row after call two:', row, flush=True)
        time.sleep(1.1)
        pathlib.Path(f'{gate}-2').touch()
        row = status(term, 'todo 2/3')
        assert row.endswith('todo 2/3 ▸ implement'), row
        print('status row after call three:', row, flush=True)
        time.sleep(1.1)  # the current item's clock moves past zero
        pathlib.Path(f'{gate}-3').touch()
        term.until(at, [term.osc('done')])
        assert 'HANU_TODO_FILE' in lab.wires[0][1]['instructions']
        sd = locate()
        assert (sd / 'working' / 'todo.md').read_text().count('- [x]') == 2
        # Idle: no status row, so no plan on it.
        term.pump(.2)
        assert not any('todo 2/3' in line for line in term.screen.lines()), term.screen.lines()

        def key(data, needle):
            os.write(term.fd, data)
            wait(lambda: term.pump(.02) or any(needle in line for line in term.screen.lines()), needle, 5)
            term.pump(.1)
            return term.screen.lines()

        lines = key(b'\x14', 'Progress')
        main = next(line for line in lines if ' main ' in line)
        assert main.startswith('❯ 1  ●  main') and 'make a plan' in main and 'idle' not in main, lines
        lines = key(b'\r', 'implement')
        rows = [line for line in lines if any(t in line for t in ('read the old', 'write exporter', 'implement'))]
        assert len(rows) == 3, lines
        assert re.search(r'✓ read the old exporter +[1-9]\d*s$', rows[0]), rows
        assert re.search(r'✓ write exporter tests +[1-9]\d*s$', rows[1]), rows
        assert re.search(r'▸ implement +now +[1-9]\d*s$', rows[2]), rows
        assert lines[-1].startswith('  Enter todos · o follow') and lines[-1].endswith(' Esc/q close'), lines[-1]
        print('Progress expanded:\n' + '\n'.join(lines[:8]), flush=True)
        lines = key(b'o', 'read-only · live')
        assert lines[0].startswith('  main  make a plan  2/3') and 'esc' not in lines[0], lines[0]
        assert lines[-1].startswith('  Esc back · [ prev · ] next · read-only · live') and lines[-1].endswith(' q close'), lines[-1]
        assert any('PLAN DONE' in line for line in lines), lines
        key(b'\x1b', 'Progress')
        at = len(term.raw)
        os.write(term.fd, b'\x1b')
        term.until(at, [b'Message Hanu'])
        assert len(lab.wires) == 5
        at = term.submit('more work', 'working')
        term.until(at, [b'working behind progress'])
        try:
            key(b'draft\x14o', 'read-only · live')
            term.panel_sizes('working behind progress')
        finally:
            release.set()
        term.until(at, [term.osc('done')])
        status(term, 'PROGRESS-COMMIT')
        os.write(term.fd, b'q')
        term.chat_return('PROGRESS-COMMIT', 'draft')
        os.write(term.fd, b'\x15')
    print('PASS todo through Bash: status row 1/3 then 2/3; Ctrl+T Progress expands with times and follows', flush=True)



def paging():
    """Past 100 tasks, PgDn in Progress during a silent Bash call shows the
    next window at once: no report, output or model request brings it."""
    gate, hold = project / 'paging-release', project / 'paging-hold'

    def watch(n):
        return f"hanu task watch --timeout-s 600 -- ': t{n:03d}; until test -e {gate}; do sleep .5; done'"

    # Three turns of three calls with 12 watches each: 108 tasks in slot order.
    starts = [[tool(f'w{turn}{call}', '\n'.join(watch(36 * turn + 12 * call + n) for n in range(1, 13)))
               for call in range(3)] for turn in range(3)]

    def reply(body, i, conn):
        if i <= 6 and i % 2:
            return [complete(str(i), *starts[i // 2])], False
        if i == 7:
            return [complete(str(i), tool('silent', f'until test -e {hold}; do sleep .05; done', 120))], False
        return [complete(str(i), answer('ok'))], False

    def shown(needle):
        return term.pump(.05) or any(needle in line for line in term.screen.lines())

    with Lab('paging', reply) as lab, Terminal('paging', ['advisor']) as term, ExitStack() as cleanup:
        cleanup.callback(hold.touch)
        for turn in range(3):
            term.submit(f'start batch {turn}')
        term.submit('wait', end='working')
        wait(lambda: len(lab.wires) == 7, 'silent call')
        os.write(term.fd, b'\x14')
        wait(lambda: shown('t002'), 'Progress page 1')
        assert not any('saved 0/0 B' in line for line in term.screen.lines()), term.screen.lines()
        assert not any('t101' in line for line in term.screen.lines()), term.screen.lines()
        wires = len(lab.wires)
        # PgDn scrolls to the end of the first window, then asks for the next.
        deadline = time.monotonic() + 8
        while not shown('t101') and time.monotonic() < deadline:
            os.write(term.fd, b'\x1b[6~')
            for _ in range(4):
                term.pump(.05)
        # The window can paint t101 before its last row arrives on a slow runner.
        wait(lambda: shown('t101') and shown('t108'), 'Progress page 2', 5)
        lines = term.screen.lines()
        assert any('t101' in line for line in lines) and any('t108' in line for line in lines), lines
        assert not any('t100' in line for line in lines), lines
        # PgUp at the top goes back to the first window, again without an event.
        os.write(term.fd, b'\x1b[5~')
        wait(lambda: shown('t001'), 'Progress page 1 again', 5)
        assert len(lab.wires) == wires and not hold.exists(), lab.wires[wires:]
        at = len(term.raw)
        hold.touch()
        term.until(at, [term.osc('done')], 20)
        os.write(term.fd, b'\x1b')
        wait(lambda: shown('Message Hanu'), 'Progress closed', 5)
    print('PASS Progress pages past 100 tasks with PgDn and PgUp during a silent Bash call', flush=True)


if __name__ == '__main__':
    main()
    paging()
