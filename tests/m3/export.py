"""/export: the file, the line in chat, a run during a turn, names in use and a click."""
import os, pathlib, re, stat, sys, threading
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, click, complete, project, setup, tool, wait
from fullscreen import Full

LINE = re.compile(r'● Exported \./(\S+\.md)$')


def lines(t):
    return [line.rstrip('▕ ') for line in t.screen.lines()]


def shows(t, text):
    wait(lambda: t.pump(.02) or text in '\n'.join(lines(t)), text)


def exported(t, n):
    """The nth export line, still on the screen."""
    found = lambda: [m[1] for line in lines(t) if (m := LINE.search(line))]
    wait(lambda: t.pump(.02) or len(found()) >= n, f'export line {n}')
    return project / found()[n - 1]


def chat():
    release = threading.Event()

    def reply(body, i, conn):
        if i == 1:
            return [complete('1', tool('one', 'echo TOOL-OUTPUT; exit 3'))], False
        if i == 2:
            return [complete('2', answer('It failed.'))], False

        def stream():
            yield {'type': 'response.output_text.delta', 'delta': 'Running answer'}
            release.wait(20)
            yield complete(str(i), answer('Running answer, done.'))
        return stream(), False

    with Lab('export', reply) as lab, Terminal('export') as t:
        t.submit('!echo SHELL-OUTPUT; exit 4', 'idle')
        t.submit('why does it fail?')
        t.submit('go on', 'working')
        shows(t, 'Running answer')
        t.submit('/export', None)
        first = exported(t, 1)
        text = first.read_text()
        head, body = text.split('\n## User\n', 1)
        assert re.fullmatch(r'hanu-\w{8}-\d{8}-\d{4}\.md', first.name), first
        assert stat.S_IMODE(first.stat().st_mode) == 0o600
        assert body == '''
- `! echo SHELL-OUTPUT; exit 4` · exit 4

why does it fail?

## Hanu

- `echo TOOL-OUTPUT; exit 3` · exit 3

It failed.
''', text
        # The turn goes on under the line.
        release.set()
        shows(t, 'Running answer, done.')
        t.submit('/export', None)
        second = exported(t, 2)
        assert second != first and first.read_text() == text
        assert second.read_text().endswith('\ngo on\n\n## Hanu\n\nRunning answer, done.\n'), second.read_text()
        t.submit('/export notes.md', None)
        assert exported(t, 3) == project / 'notes.md'
        (project / 'notes.md').write_text('mine')
        t.submit('/export notes.md', None)
        shows(t, 'File already exists')
        assert (project / 'notes.md').read_text() == 'mine'
        t.submit('/export none/notes.md', None)
        shows(t, 'Folder not found')
        assert len(lab.wires) == 3
        # Leaving at once still writes the whole file.
        os.write(t.fd, b'/export last.md\r')
        history = '\n'.join(t.screen.history())
        assert history.count('Exported ./') == 3, history
    left = sorted(path.name for path in project.iterdir() if path.name != '.hanu')
    assert left == sorted([first.name, second.name, 'notes.md', 'last.md']), left
    assert (project / 'last.md').read_text() == second.read_text()
    print('PASS export: during a turn, after it, and names in use', flush=True)


def clicked():
    os.environ['HANU_TUI'] = 'fullscreen'
    try:
        with Lab('export-click', lambda b, i, c: ([complete(str(i), answer('CLICK ANSWER'))], False)), Full('export-click') as t:
            t.submit('hello')
            t.submit('/export chat log.md', None)
            shows(t, '● Exported ./chat log.md')
            rows = t.screen.lines()
            y = next(i for i, row in enumerate(rows) if '● Exported' in row)
            os.write(t.fd, click(rows, y, 'log.md'))
            shows(t, 'y copy · / find')
            shows(t, '  CLICK ANSWER')
            os.write(t.fd, b'q')
            shows(t, '● Exported')
            os.write(t.fd, b'\x03\x03')
            t.finish(1)
    finally:
        del os.environ['HANU_TUI']
    print('PASS export: a click opens the file', flush=True)


if __name__ == '__main__':
    setup()
    chat()
    clicked()
