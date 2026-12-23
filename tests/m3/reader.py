"""Open a live turn's file from chat and the transcript, then by command.
Without Git, as in the CI image, a turn has no changed-file list; the rest still runs."""
import os, pathlib, shutil, subprocess, sys, threading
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

    (project / 'src/dark.zig').write_text('const night = 4;\n' * 60)
    guide = 'src/read.Md'
    (project / guide).write_text('# Guide\n')
    (project / 'README.MARKDOWN').write_text(
        '| Name | Count |\n| --- | --- |\n| first | 1 |\n' + 'early\n' * 35 +
        '- **bold** `code`茶needle!\n# Place\nsecond needle\n' + 'late\n' * 36)
    finish = threading.Event()

    def stream():
        text = 'See `src/dark.zig` for night mode and `src/read.Md` for setup.'
        yield {'type': 'response.output_text.delta', 'delta': text}
        finish.wait(12)
        yield complete('3', answer(text))

    def reply(body, i, conn):
        if i == 3:
            return stream(), False
        item = (tool('edit', f'echo "const blue = 2;" >> {name}; echo "**Setup**" >> {guide}') if i == 1 else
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

            def closed():
                # Beside the pane the chat shows all along, so wait for the whole screen.
                wait(lambda: t.pump(.03) or t.screen.lines() == before, 'same chat')

            t.submit('Add blue')
            before = see(settled)
            if listed:
                hit(guide, guide + '  +')
                assert '2 + **Setup**' in see('m preview')[3]
                hit('m preview', 'm preview')
                assert see('m source')[3] == '  Setup'
                os.write(t.fd, b'q')
                closed()
                hit(name, 'click to open')
                assert '1/2' in see('2 + const blue')[0]
                hit('back', '← back')
                closed()
            hit(name, 'Added blue')
            assert '2/2' in see('2 + const blue' if listed else '2   const blue')[0]
            hit('back', '← back')
            closed()
            hit(name, 'Added blue')
            see('const blue')
            os.write(t.fd, b'/red\r')
            see('n next')
            hit('q close', 'n next')
            closed()
            if listed:
                # Before the next turn, whose file scan would claim the change.
                text = source.read_text()
                source.write_text('const red = 1;\nconst cyan = 3;\n')
                hit(name, 'click to open')
                assert 'File changed after this turn' in see('2   const cyan')[1]
                os.write(t.fd, b'q')
                closed()
                source.write_text(text)
            hit(name, 'Added blue')
            t.see('const blue')
            t.key(b'/red\r', 'n next')
            for cols in (121, 120, 140):
                _, rows = t.repaint(32, cols, lambda rows: 'n next' in rows[-1])
                assert ('Tab chat' in rows[-1]) == (cols >= 121), rows
                assert ('Added blue' in '\n'.join(rows)) == (cols >= 121), rows
                assert ('2 + const blue' if listed else '2   const blue') in rows[3]
            assert not t.screen.cursor_visible
            t.key(b'x\tCheck night mode', '❯ Check night mode')
            assert 'Tab reader' in see('Tab reader')[-1] and t.screen.cursor_visible
            for command, label in ((b'/help', 'Help · Hanu'), (b'/model', 'Switch model')):
                t.key(b'\x15' + command + b'\r', label)
                assert '← back' not in t.screen.lines()[0]
                t.key(b'\x1b', 'Tab reader')
                assert 'n next' in t.screen.lines()[-1]
            try:
                at = t.submit('Check night mode', end=None)
                see('for night mode')
                assert '← back' in t.screen.lines()[0]
                hit(guide, 'for setup.')
                assert 'Guide' in see('m source')[2] and not t.screen.cursor_visible
                t.key(b'\t', 'Tab reader')
                t.key(b'\t', 'Tab chat')
                hit('src/dark.zig', 'for night mode')
                assert 'Tab chat' in see('1/60')[-1] and not t.screen.cursor_visible
                t.key(b'\x1b[<65;112;8M', '4/60')
            finally:
                finish.set()
            t.until(at, [t.osc('done')])
            hit('back', '← back')
            wait(lambda: t.pump(.04) or '← back' not in t.screen.lines()[0], 'pane closed')
            t.repaint(32, 110, lambda rows: '← back' not in rows[0])
            os.write(t.fd, b'/open src/light.zig:500\r')
            assert '2/2' in see('2   const blue')[0]
            os.write(t.fd, b'q')
            see(settled)
            t.key(b'/open src/read.Md:2\r', 'm preview')
            assert '2   **Setup**' in t.screen.lines()[3]
            t.key(b'q', settled)
            t.key(b'/open README.MARKDOWN\r', 'm source')
            assert '╭' in t.screen.lines()[2]
            at = len(t.raw)
            t.key(b'/needle\r', '39/77')
            assert b'\x1b[48;2;246;193;119m\x1b[1mneedle' in t.raw[at:]
            assert t.screen.lines()[2] == '  • bold code茶needle!'
            hit('m source', 'm source')
            assert '39   - **bold** `code`茶needle!' in see('m preview')[2]
            t.key(b'n', '41/77')
            for cols in (136, 80):
                _, rows = t.repaint(32, cols, lambda rows: '41/77' in rows[0])
                assert ('Tab chat' in rows[-1]) == (cols >= 121)
                assert 'second needle' in rows[2]
                t.key(b'm', 'm source' if cols == 136 else 'm preview')
                assert '41/77' in t.screen.lines()[0]
            t.key(b'N', '39/77')
            t.key(b'\x1b[B', '40/77')
            t.key(b'm', 'm source')
            assert t.screen.lines()[2] == '  Place'
            t.key(b'\x1b', settled)
            os.write(t.fd, b'/open missing\r')
            see('File not found')
            t.repaint(32, 140, lambda rows: 'Message Hanu' in '\n'.join(rows))
            t.key(b'/open src/light.zig\r', 'Tab chat')
            os.write(t.fd, b'\x03\x03')
            t.finish(3)
        del os.environ['HANU_TUI']
        if listed:
            source.write_text('const red = 1;\nconst cyan = 3;\n')
            replay(t.sid, name)
        assert len(lab.wires) == 3
    print('PASS reader: Markdown, source, pane, resize, focus, panels, streaming, replacement,', 'list, answer, find, back, /open and stale marks' if listed else 'answer, find, back and /open; no Git, so no list')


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
