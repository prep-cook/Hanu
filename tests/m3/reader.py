"""Open a live turn's file from chat and the transcript, then by command.
Without Git, as in the CI image, a turn has no changed-file list; the rest still runs."""
import os, pathlib, shutil, subprocess, sys
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, click, complete, project, setup, tool, wait
from fullscreen import Full


def main():
    setup()
    listed = shutil.which('git')
    if listed:
        subprocess.run(['git', 'init', '-q'], cwd=project, check=True)
    settled = 'click to open' if listed else '◒'
    name = 'src/light.zig'
    (project / 'src').mkdir()
    source = project / name
    source.write_text('const red = 1;\n')

    def reply(body, i, conn):
        item = (tool('edit', f'echo "const blue = 2;" >> {name}') if i == 1 else
                answer(f'Added blue in `{name}:2`.'))
        return [complete(str(i), item)], False

    with Lab('reader', reply) as lab:
        os.environ['HANU_TUI'] = 'fullscreen'
        with Full('reader') as t:
            def see(label):
                t.see(label)
                return t.screen.lines()

            def hit(label, row):
                rows = see(row)
                y = next(i for i, r in enumerate(rows) if row in r)
                os.write(t.fd, click(rows, y, label))

            t.submit('Add blue')
            before = see(settled)
            if listed:
                hit(name, 'click to open')
                assert '1/2' in see('2 + const blue')[0]
                hit('back', '← back')
                assert see(settled) == before
            hit(name, 'Added blue')
            assert '2/2' in see('2 + const blue' if listed else '2   const blue')[0]
            hit('back', '← back')
            assert see(settled) == before
            hit(name, 'Added blue')
            see('const blue')
            os.write(t.fd, b'/red\r')
            see('n next')
            os.write(t.fd, b'q')
            assert see(settled) == before
            os.write(t.fd, b'/open src/light.zig:500\r')
            assert '2/2' in see('2   const blue')[0]
            os.write(t.fd, b'q')
            see(settled)
            if listed:
                source.write_text('const red = 1;\nconst cyan = 3;\n')
                hit(name, 'click to open')
                assert 'File changed after this turn' in see('2   const cyan')[1]
                os.write(t.fd, b'q')
                see(settled)
            os.write(t.fd, b'/open missing\r')
            see('File not found')
            os.write(t.fd, b'\x03\x03')
            t.finish(2)
        del os.environ['HANU_TUI']
        if listed: replay(t.sid, name)
        assert len(lab.wires) == 2
    print('PASS reader:', 'list, answer, find, back, /open and stale marks' if listed else 'answer, find, back and /open; no Git, so no list')


def replay(sid, name):
    with Terminal('replay', ['--resume', sid]) as t:
        assert 'click to open' not in '\n'.join(t.screen.history())
        at = len(t.raw)
        os.write(t.fd, b'\x0f')
        t.until(at, [b'click to open'])
        t.pump(.06)
        before = t.screen.lines()
        y = next(i for i, row in enumerate(before) if 'click to open' in row)
        os.write(t.fd, click(before, y, name))
        wait(lambda: t.pump(.04) or "const cyan" in t.screen.lines()[3], "unmarked replay")
        t.pump(.06)
        rows = t.screen.lines()
        assert not rows[1].strip() and '2   const cyan' in rows[3], rows
        os.write(t.fd, b'q')
        wait(lambda: t.pump(.04) or t.screen.lines() == before, "transcript back")
        assert t.screen.lines() == before
        os.write(t.fd, b'q')
        t.chat_return('Added blue')


if __name__ == '__main__':
    main()
