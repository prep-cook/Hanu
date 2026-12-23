"""Pictures in fullscreen chat on a PTY that keeps Kitty images, and on one that never answers."""
import base64, os, pathlib, random, re, sys, threading, time, zlib
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, click, complete, project, setup, users, wait
from fullscreen import Full, LEAVE
from picture import PLACE, png

TOKEN = re.compile(rb'\x1b_G([^;\x1b]*)(?:;([^\x1b]*))?\x1b\\|\x1b\[([\d;]*)m|(' + PLACE + rb')|(' + re.escape(LEAVE) + rb')|(\x1b\[\?2026l)')
MARKS = [chr(c) for c in (0x305, 0x30d, 0x30e, 0x310, 0x312, 0x33d, 0x33e, 0x33f, 0x346, 0x34a, 0x34b, 0x34c)]


class Kitty(Terminal):
    """A terminal with images. It fails on a command inside another image's transfer, a
    placeholder without its image, a deletion of an unknown ID and an image left behind."""
    def __init__(self, *args, answers=True, **kw):
        self.answers, self.at, self.color, self.frames = answers, 0, None, 0
        self.queries, self.loading, self.images, self.uploads, self.deleted = [], None, {}, [], []
        super().__init__(*args, **kw)

    def pump(self, t):
        super().pump(t)
        for m in TOKEN.finditer(self.raw, self.at):
            self.at = m.end()
            command, data, sgr, cell, left, frame = m.groups()
            if command is not None:
                self.graphics(dict(kv.split('=') for kv in command.decode().split(',')), data or b'')
            elif sgr is not None:
                p = sgr.split(b';')
                if p[:2] == [b'38', b'2']:
                    self.color = int.from_bytes(bytes(map(int, p[2:5])), 'big')
                elif p[0] != b'48':
                    self.color = None
            elif cell:
                assert self.color in self.images, (self.color, list(self.images))
            elif left:
                assert not self.images and self.loading is None, self.images
            elif frame:
                self.frames += 1

    def graphics(self, c, data):
        action = c.get('a')
        if action == 'd':
            ident = int(c['i'])
            if self.loading and self.loading[0] == ident:
                self.loading = None
            else:
                assert self.loading is None
                del self.images[ident]
            self.deleted.append(ident)
            return
        if action == 'q':
            assert self.loading is None
            self.queries.append(int(c['i']))
            if self.answers:
                os.write(self.fd, b'\x1b_Gi=' + c['i'].encode() + b';OK\x1b\\')
            return
        if action == 'p':
            ident, size, pixels = self.loading
            assert ident == int(c['i']) and c['U'] == '1' and pixels is not None
            self.images[ident] = int(c['c']), int(c['r']), size, pixels
            self.uploads.append(ident)
            self.loading = None
            return
        if action == 't':
            # The page sends the PNG file itself.
            assert self.loading is None and (c['f'], c.get('o')) in (('32', 'z'), ('100', None)) and c['q'] == '2'
            self.packed = c['f'] == '32'
            assert int(c['i']) not in self.uploads + self.deleted
            self.loading = [int(c['i']), (int(c['s']), int(c['v'])), None]
            self.body = b''
        else:
            assert set(c) == {'q', 'm'}
        assert len(data) <= 4096
        self.body += data
        if c['m'] == '0':
            w, h = self.loading[1]
            data = base64.b64decode(self.body)
            self.loading[2] = zlib.decompress(data) if self.packed else data
            assert len(self.loading[2]) == w * h * 4 or not self.packed

    def rows(self):
        """The row marks on each screen row that shows placeholders; the columns count from zero."""
        out = {}
        for y, line in enumerate(self.screen.grid):
            cells = [c for c in line if c.startswith(PLACE.decode())]
            if cells:
                assert [c[2] for c in cells[:12]] == MARKS[:len(cells[:12])], cells
                assert {c[1] for c in cells} == {cells[0][1]}
                out[y] = MARKS.index(cells[0][1])
        return list(out.values())

    def quiet(self):
        n = -1
        while n != len(self.raw):
            n = len(self.raw)
            self.pump(.3)

    def sharp(self, rows):
        """Until exactly these picture rows are sharp and no half block is left."""
        wait(lambda: self.pump(.03) or (not self.screen.syncing and self.rows() == rows and '▀' * 20 not in '\n'.join(self.screen.lines())), f'sharp {rows}')
        self.quiet()
        assert self.rows() == rows

    def send(self, data):
        os.write(self.fd, data)
        self.quiet()


class KittyFull(Kitty, Full):
    pass


ALL = list(range(10)) + list(range(11))  # the picture rows of one.png and two.png


def chat():
    with KittyFull('previews') as t:
        t.submit('pictures')
        t.sharp(ALL)
        assert len(t.queries) == 1 and len(t.uploads) == 2 and not t.deleted
        assert [i[:3] for i in t.images.values()] == [(60, 10, (640, 200)), (60, 11, (600, 220))]
        assert all(i[3][:4] == b'\xe0\x10\x20\xff' for i in t.images.values())
        assert 'one · 640×200 (click to open) ─' in '\n'.join(t.screen.lines())

        # A shorter window cuts the first card in half. Scrolling needs no other upload.
        t.resize(23, 110)
        t.quiet()
        cut = t.rows()
        assert 11 < len(cut) < 21 and cut == ALL[-len(cut):], cut
        assert len(t.queries) == 2 and len(t.uploads) == 4 and t.deleted == t.uploads[:2]
        t.send(b'\x1b[<64;2;2M')
        up = t.rows()
        assert up != cut and up == ALL[ALL.index(up[0]):][:len(up)], up
        t.send(b'\x1b[H')
        assert t.rows() == ALL[:len(t.rows())]
        t.send(b'\x1b[F')
        assert t.rows() == cut and len(t.queries) == 2 and len(t.uploads) == 4

        # Beside a file, and half blocks in the transcript over it.
        t.resize(32, 140)
        t.sharp(ALL)
        t.key(b'/open note.txt\r', 'note body')
        t.sharp(ALL)
        n = len(t.uploads)
        t.key(b'\x0f', 'Transcript')
        t.quiet()
        assert not t.rows() and '▀' * 60 in '\n'.join(t.screen.lines())
        t.key(b'q', 'Message Hanu')
        t.sharp(ALL)
        assert len(t.uploads) == n

        # The picture page asks for itself; the chat keeps its images.
        rows = t.screen.lines()
        y = next(i for i, row in enumerate(rows) if 'one ·' in row)
        os.write(t.fd, click(rows, y, 'one'))
        t.see('640 × 200')
        t.quiet()
        assert len(t.queries) == 4 and len(t.uploads) == n + 1 and len(t.images) == 3
        t.key(b'q', 'Message Hanu')
        t.sharp(ALL)
        assert len(t.uploads) == n + 1 and t.deleted[-1] == t.uploads[-1]

        # Another terminal may have attached.
        before = list(t.images)
        t.send(b'\x1b[I')
        t.sharp(ALL)
        assert len(t.queries) == 5 and t.deleted[-2:] == before


def busy(release):
    """While a large picture uploads, the spinner turns and a key shows up."""
    with KittyFull('previews-busy') as t:
        t.submit('noise')
        wait(lambda: t.pump(.03) or len(t.uploads) == 1, 'noise')
        t.submit('wait', 'working')
        try:
            for keys in (b'', b'typed'):
                n, frames, seen = len(t.uploads), None, False
                os.write(t.fd, b'\x1b[I')
                end = time.monotonic() + 30
                while len(t.uploads) == n and time.monotonic() < end:
                    if t.loading:
                        if frames is None:
                            frames = t.frames
                            os.write(t.fd, keys)
                        seen = seen or 'typed' in '\n'.join(t.screen.lines())
                    t.pump(.03)
                    time.sleep(.003)  # a slow link
                assert len(t.uploads) == n + 1
                assert t.frames - frames > 2, t.frames - frames
                assert seen == bool(keys)
        finally:
            release.set()
        t.until(0, [t.osc('done')])


def suspend():
    with KittyFull('previews-suspend', shell=True) as t:
        t.submit('pictures')
        t.sharp(ALL)
        for n in (1, 2):
            at = len(t.raw)
            os.write(t.fd, b'\x1a')
            t.until(at, [t.prompt])
            assert not t.images and t.deleted == t.uploads and len(t.uploads) == 2 * n
            os.write(t.fd, b'fg\r')
            t.sharp(ALL)
            assert len(t.queries) == n + 1


def leave():
    with Kitty('previews-leave') as t:
        t.submit('pictures')
        t.quiet()
        t.send(b'\x1b[I')
        assert '▀' * 60 in '\n'.join(t.screen.lines()) and b'\x1b_G' not in t.raw
        for mode in ('fullscreen', 'default'):
            at = len(t.raw)
            os.write(t.fd, f'/tui {mode}\r'.encode())
            t.until(at, [t.osc('idle')])
            if mode == 'fullscreen':
                t.sharp(ALL)
        t.quiet()
        assert not t.images and t.deleted == t.uploads and len(t.uploads) == 2
        assert b'\x1b_G' not in t.raw[t.raw.rindex(LEAVE):]


def silent():
    with KittyFull('previews-silent', answers=False) as t:
        t.submit('pictures')
        t.quiet()
        time.sleep(.5)
        os.write(t.fd, b'\x1b_Gi=%d;OK\x1b\\' % t.queries[0])
        t.quiet()
        t.send(b'draft')
        assert len(t.queries) == 1 and PLACE not in t.raw and b'a=t,' not in t.raw
        assert sum(row.count('▀') for row in t.screen.lines()) == 60 * 21


def main():
    setup()
    (project / 'one.png').write_bytes(png(640, 200))
    (project / 'two.png').write_bytes(png(600, 220))
    (project / 'noise.png').write_bytes(png(900, 480, random.Random(1).randbytes))
    (project / 'note.txt').write_text('note body\n')
    release = threading.Event()
    def reply(body, i, conn):
        asked = users(body)[-1]
        def events():
            if asked == 'wait':
                release.wait(60)
            yield complete(str(i), answer({'noise': '![noise](noise.png)', 'wait': 'waited'}.get(asked, '![one](one.png)\n![two](two.png)')))
        return events(), False
    with Lab('previews', reply):
        leave()
        os.environ['HANU_TUI'] = 'fullscreen'
        chat()
        busy(release)
        suspend()
        silent()
    print('PASS previews: two pictures, scrolling, pane, transcript, page, focus, busy upload, suspend, /tui, silence')


if __name__ == '__main__':
    main()
