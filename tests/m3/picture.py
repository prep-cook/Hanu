"""Answer Kitty probes on a PTY, then repeat with a silent terminal."""
import base64, os, pathlib, re, signal, struct, sys, time, zlib
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, click, complete, project, setup, wait
from fullscreen import Full, ENTER, LEAVE


PLACE = '\U0010eeee'.encode()
BLOCK = '▀'.encode()
QUERY = rb'\x1b_Ga=q,i=(\d+),s=1,v=1,t=d,f=24;AAAA\x1b\\'


def png(width, height, noise=None, channels=3):
    def chunk(tag, data):
        return struct.pack('>I', len(data)) + tag + data + struct.pack('>I', zlib.crc32(tag + data))
    row = lambda: b'\0' + (noise(channels * width) if noise else b'\xe0\x10\x20' * width)
    return (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', width, height, 8, 2 if channels == 3 else 6, 0, 0, 0))
            + chunk(b'IDAT', zlib.compress(b''.join(row() for _ in range(height)), 0)) + chunk(b'IEND', b''))


def probe(t, at):
    def query():
        t.pump(.02)
        return re.search(QUERY, t.raw[at:])
    return wait(query, 'Kitty query', 4)[1]


def sharp(t, ident, data):
    at = len(t.raw)
    os.write(t.fd, b'\x1b_Gi=' + ident + b';OK\x1b\\')
    t.until(at, [PLACE], 4)
    t.until(t.raw.index(PLACE, at), [b'\x1b[?2026l'])
    stream = bytes(t.raw[at:])
    chunks = re.findall(rb'\x1b_G([^;]*?m=([01]));([^\x1b]*)\x1b\\', stream)
    assert b'a=t,i=' + ident + b',f=100' in chunks[0][0]
    assert all(b'q=2' in h and len(b) <= 4096 for h, _, b in chunks)
    assert b''.join(m for _, m, _ in chunks) == b'1' * (len(chunks) - 1) + b'0'
    assert b''.join(b for _, _, b in chunks) == base64.b64encode(data)
    assert b'a=p,U=1,i=' + ident + b',c=80,r=20,q=2' in stream
    assert stream.count(PLACE) == 1600


def deleted(t, at, ident):
    seq = b'\x1b_Ga=d,d=I,i=' + ident + b',q=2\x1b\\'
    t.until(at, [seq], 3)
    if LEAVE in t.raw[at:]:
        assert t.raw.index(seq, at) < t.raw.index(LEAVE, at)


def responding(data):
    os.environ['HANU_TUI'] = 'fullscreen'
    with Full('picture') as t:
        t.submit('Show the sample')
        t.see('sample · 640×320 (click to open) ─')
        # This terminal answers the page's queries only: the chat keeps half blocks.
        probe(t, 0)
        assert t.raw.count(b'\x1b_G') == 1 and '\U0001f5bc'.encode() not in t.raw
        at = len(t.raw)
        t.repaint(32, 140, lambda lines: 'sample ·' in '\n'.join(lines))
        probe(t, at)
        t.key(b'/open note.txt\r', 'Tab chat')
        before = t.screen.lines()
        at = len(t.raw)
        y = next(i for i, row in enumerate(before) if '▀' * 40 in row)
        os.write(t.fd, click(before, y, '▀'))
        ident = probe(t, at)
        rows = t.screen.lines()
        assert '640 × 320' in rows[0] and '← back  sample.png' in rows[0], rows
        assert 'y copy path' in rows[-1] and rows[-1].endswith('Esc/q close')
        assert rows[6:26] == [' ' * 30 + '▀' * 80] * 20, rows
        sharp(t, ident, data)
        at = len(t.raw)
        t.resize(30, 136)
        second = probe(t, at)
        deleted(t, at, ident)
        assert second != ident and BLOCK in t.raw[at:]
        sharp(t, second, data)
        at = len(t.raw)
        os.write(t.fd, b'\x1b[I')
        third = probe(t, at)
        deleted(t, at, second)
        assert third != second and BLOCK in t.raw[at:]
        sharp(t, third, data)
        at = len(t.raw)
        os.write(t.fd, click(t.screen.lines(), t.screen.rows - 1, 'copy path'))
        t.until(at, [base64.b64encode(str(project / 'sample.png').encode())])
        os.write(t.fd, b'\x1b')
        deleted(t, at, third)
        t.see('Tab chat')
        probe(t, t.raw.index(b'a=d,d=I,i=' + third, at))  # the chat asks again after the resize
        assert 'note body' in ''.join(t.screen.lines()) and PLACE.decode() not in ''.join(t.screen.lines())
        t.key(b'q', 'Message Hanu')
        wait(lambda: t.pump(.03) or 'note body' not in ''.join(t.screen.lines()), 'pane closed')
        rows = t.screen.lines()
        y = next(i for i, row in enumerate(rows) if './sample.png' in row)
        at = len(t.raw)
        os.write(t.fd, click(rows, y, './sample.png'))
        fourth = probe(t, at)
        assert fourth != third
        sharp(t, fourth, data)
        at = len(t.raw)
        os.kill(t.pid, signal.SIGTERM)
        t.until(at, [LEAVE])
        deleted(t, at, fourth)
    del os.environ['HANU_TUI']


def silent():
    with Terminal('picture-silent') as t:
        at = t.submit('/image sample.png', None)
        t.until(at, [b'sample.png'])
        t.until(t.raw.index(b'sample.png', at), [b'\x1b[?2026l'])
        assert b'\x1b_G' not in t.raw and b'click to open' not in t.raw
        at = len(t.raw)
        os.write(t.fd, b'\x0f')
        t.until(at, [b'sample.png'])
        t.until(t.raw.index(b'sample.png', at), [b'\x1b[?2026l'])
        rows = t.screen.lines()
        y = next(i for i, row in enumerate(rows) if 'sample.png' in row)
        os.write(t.fd, click(rows, y, 'sample.png'))
        ident = probe(t, at)
        time.sleep(.55)
        os.write(t.fd, b'\x1b_Gi=' + ident + b';OK\x1b\\')
        t.pump(.1)
        assert 'y copy path' in t.screen.lines()[-1]
        assert sum(row.count('▀') for row in t.screen.lines()) == 1600
        os.write(t.fd, click(t.screen.lines(), 0, 'back'))
        wait(lambda: t.pump(.03) or t.screen.lines() == rows, 'same transcript')
        os.write(t.fd, b'q')
        t.until(at, [LEAVE])
        assert PLACE not in t.raw and b'a=t,' not in t.raw
        assert b'y copy path' not in t.raw.split(ENTER)[0]


def handback(data):
    with Terminal('picture-handback', shell=True) as t:
        at = t.submit('/open sample.png', None)
        ident = probe(t, at)
        assert t.raw.index(ENTER, at) < t.raw.index(b'\x1b_G', at)
        sharp(t, ident, data)
        at = len(t.raw)
        os.write(t.fd, b'\x1a')
        t.until(at, [t.prompt])
        deleted(t, at, ident)
        at = len(t.raw)
        os.write(t.fd, b'fg\r')
        new = probe(t, at)
        assert new != ident
        os.write(t.fd, b'\x1b_Gi=' + new + b';OK\x1b\\')
        t.until(at, [b'm=1;'])
        os.write(t.fd, b'\x1b')
        t.until(at, [LEAVE])
        deleted(t, at, new)
        assert b'm=0;' not in t.raw[at:] and PLACE not in t.raw[at:]


def main():
    setup()
    data = png(640, 320)
    (project / 'sample.png').write_bytes(data)
    (project / 'note.txt').write_text('note body\n')
    def reply(body, i, conn):
        return [complete(str(i), answer('See `./sample.png`\n\n![sample](sample.png)'))], False
    with Lab('picture', reply):
        responding(data)
        silent()
        handback(data)
    print('PASS picture: previews, pane, Kitty and blocks, resize, focus, suspend, interrupted upload, exit')


if __name__ == '__main__':
    main()
