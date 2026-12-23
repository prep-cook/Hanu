"""The `@` list: outside Git, in repositories good and slow, narrow, clicked, and what goes out.
Without Git, as in the CI image, the bad names in the index and the ignored folder are not checked."""
import os, pathlib, shutil, subprocess, sys, time
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, click, complete, project, setup, users, wait

KEYS = '↑/↓ select · Tab or Enter insert · Esc close'


def reply(body, i, conn):
    return [complete(str(i), answer(f'SAW {i}'))], False


def shows(t, *texts):
    for text in texts:
        wait(lambda: t.pump(.02) or text in '\n'.join(t.screen.lines()), text)


def gone(t, text):
    wait(lambda: t.pump(.02) or text not in '\n'.join(t.screen.lines()), 'no ' + text)


def rows(t):
    """The painted list under its row of keys."""
    lines = t.screen.lines()
    at = next(i for i, line in enumerate(lines) if KEYS[-9:] in line)
    end = next(i for i in range(at, len(lines)) if lines[i].startswith('───'))
    return [line.rstrip() for line in lines[at + 1:end]]


def sent(t, lab, n):
    os.write(t.fd, b'\r')
    shows(t, f'SAW {n}')
    return users(lab.wires[-1][1])[-1]


def git(*args):
    subprocess.run(['git', '-C', project, *args], check=True, capture_output=True)


def lists():
    for name in ('src/tax.zig', 'src/tax_test.zig', 'data/tax-rates.json', 'docs/taxes/2026.md', 'docs/syntax.md', '.cache/tax', '!run', 'my notes.md'):
        path = project / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text('')
    (project / 'taxlink').symlink_to('src')
    with Lab('at-list', reply) as lab, Terminal('at-list') as t:
        os.write(t.fd, b'move it to @tax')
        shows(t, KEYS)
        want = ['❯ src/tax.zig', '  src/tax_test.zig', '  data/tax-rates.json', '  docs/taxes/', '  docs/syntax.md', '  docs/taxes/2026.md']
        assert rows(t) == want, rows(t)
        os.write(t.fd, b'\x1b[B\r')
        gone(t, KEYS)
        assert not lab.wires
        assert sent(t, lab, 1) == 'move it to src/tax_test.zig '
        # A name that starts a command goes in as a path.
        os.write(t.fd, b'@!ru')
        shows(t, '❯ !run')
        os.write(t.fd, b'\t')
        shows(t, '❯ ./!run')
        os.write(t.fd, b'and @notes')
        shows(t, '❯ my notes.md')
        os.write(t.fd, b'\t')
        assert sent(t, lab, 2) == "./!run and 'my notes.md' "
        # Pasted, mid-word or without a match: Enter sends.
        os.write(t.fd, b'\x1b[200~see @tax\x1b[201~')
        shows(t, '❯ see @tax')
        assert sent(t, lab, 3) == 'see @tax'
        os.write(t.fd, b'me@tax')
        shows(t, '❯ me@tax')
        assert sent(t, lab, 4) == 'me@tax'
        os.write(t.fd, b'@tax')
        shows(t, KEYS)
        os.write(t.fd, b'zzz')
        gone(t, KEYS)
        assert sent(t, lab, 5) == '@taxzzz'
        os.write(t.fd, b'@tax')
        shows(t, KEYS)
        os.write(t.fd, b'\x1b')
        gone(t, KEYS)
        os.write(t.fd, b'@')
        time.sleep(.3)
        t.pump(.1)
        assert KEYS not in '\n'.join(t.screen.lines())
        os.write(t.fd, b'\x03')
    print('PASS file_picker: list, keys, paste, mid-word, no match', flush=True)


def narrow():
    deep = project / 'a/long/way/down/to/one/more/folder/with/taxonomy.md'
    deep.parent.mkdir(parents=True)
    deep.write_text('')
    with Lab('at-narrow', reply), Terminal('at-narrow') as t:
        t.resize(24, 46)
        os.write(t.fd, b'@taxo')
        shows(t, '/with/taxonomy.md')
        assert rows(t)[0].startswith('❯ …') and len(rows(t)[0]) <= 46, rows(t)
        os.write(t.fd, b'\x7f')
        shows(t, KEYS)
        os.write(t.fd, b'\x03\x03')
    print('PASS file_picker: 46 columns', flush=True)


def repository():
    listed = shutil.which('git')
    if listed:
        git('init', '-q')
    (project / '.gitignore').write_text('/data\n')
    (project / 'tax\nbad').write_text('')
    if listed:
        git('add', 'src')
        git('update-index', '--add', '--cacheinfo', '100644,e69de29bb2d1d6434b8b29ae775ad8c2e48c5391,tax\udcff')
    os.environ['HANU_TUI'] = 'fullscreen'
    try:
        with Lab('at-git', reply), Terminal('at-git') as t:
            os.write(t.fd, b'@tax')
            shows(t, KEYS, 'src/tax_test.zig')
            text = '\n'.join(t.screen.lines())
            assert (not listed or 'rates' not in text) and 'bad' not in text and '\ufffd' not in text, text
            lines = t.screen.lines()
            y = next(i for i, line in enumerate(lines) if 'src/tax_test.zig' in line)
            os.write(t.fd, click(lines, y, 'src/tax_test.zig'))
            shows(t, '❯ src/tax_test.zig')
            gone(t, KEYS)
            # Beside the reader, Tab inserts while the list shows and moves the focus otherwise.
            os.write(t.fd, b'\x03')
            t.resize(32, 130)
            os.write(t.fd, b'/open .gitignore\r')
            shows(t, 'Tab chat')
            os.write(t.fd, b'\t')
            shows(t, 'Tab reader')
            os.write(t.fd, b'@tax_')
            shows(t, 'Tab or Enter insert')
            gone(t, 'Tab reader')
            os.write(t.fd, b'\t')
            shows(t, '❯ src/tax_test.zig', 'Tab reader')
            os.write(t.fd, b'\x03')
    finally:
        del os.environ['HANU_TUI']
    print('PASS file_picker: a repository with bad names, a click', flush=True)


def slow():
    """100,000 paths from a Git that answers late: keys go on, and a late list opens."""
    (project / '.git').mkdir(exist_ok=True)
    tools = pathlib.Path('/tmp/tools')
    tools.mkdir()
    go = tools / 'go'
    fake = tools / 'git'
    fake.write_text(f'''#!/usr/bin/env python3
import os, sys, time
if 'ls-files' not in sys.argv: sys.exit(1)
while not os.path.exists('{go}'): time.sleep(.01)
sys.stdout.write(''.join(f'folder-{{i % 500}}/file-{{i}}.txt\\0' for i in range(100000)) + 'src/tax.zig\\0')
''')
    fake.chmod(0o755)
    path = os.environ['PATH']
    os.environ['PATH'] = f'{tools}:{path}'
    try:
        with Lab('at-slow', reply) as lab, Terminal('at-slow') as t:
            os.write(t.fd, b'look at @ta')
            start = time.monotonic()
            shows(t, '❯ look at @ta')
            took = time.monotonic() - start
            assert took < 1, took
            assert KEYS not in '\n'.join(t.screen.lines())
            # Sent before the list came: nothing is inserted.
            assert sent(t, lab, 1) == 'look at @ta'
            os.write(t.fd, b'@ta')
            shows(t, '❯ @ta')
            go.write_text('')
            shows(t, KEYS[KEYS.index('Tab'):])  # one match needs no arrows
            os.write(t.fd, b'x.')
            shows(t, '❯ @tax.')
            assert rows(t) == ['❯ src/tax.zig'], rows(t)
            start = time.monotonic()
            for ch in b'\x7f\x7f\x7f\x7f' + b'file-99999':
                os.write(t.fd, bytes([ch]))
            wait(lambda: t.pump(.01) or rows(t) == ['❯ folder-499/file-99999.txt'], 'the last path')
            print(f'14 keys over 100,000 paths: {time.monotonic() - start:.2f} s', flush=True)
            os.write(t.fd, b'\x03\x03')
    finally:
        os.environ['PATH'] = path
    print('PASS file_picker: a slow, large repository', flush=True)


if __name__ == '__main__':
    setup()
    lists()
    narrow()
    repository()
    slow()
