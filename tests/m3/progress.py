"""The model's plan: todo.md through Bash, the status-row todo and Ctrl+T Progress."""
import os, pathlib, re, sys, time
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, complete, locate, setup, tool, wait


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

    def reply(body, i, conn):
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
        assert re.search(r'esc to interrupt · todo 1/3 ▸ write exporter tests$', row), row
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
        assert re.search(r'▸ implement +[1-9]\d*s  now$', rows[2]), rows
        assert lines[-1].startswith(' 1-9 jump · enter open · o follow') and lines[-1].endswith(' esc'), lines[-1]
        print('Progress expanded:\n' + '\n'.join(lines[:8]), flush=True)
        lines = key(b'o', 'read-only · live')
        assert lines[0].startswith(' main  make a plan  2/3'), lines[0]
        assert any('PLAN DONE' in line for line in lines), lines
        key(b'\x1b', 'Progress')
        at = len(term.raw)
        os.write(term.fd, b'\x1b')
        term.until(at, [b'Message Hanu'])
        assert len(lab.wires) == 5
    print('PASS todo through Bash: status row 1/3 then 2/3; Ctrl+T Progress expands with times and follows', flush=True)


if __name__ == '__main__':
    main()
