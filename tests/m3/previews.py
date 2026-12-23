"""Pictures in fullscreen chat on a PTY that keeps Kitty images, and on one that never answers."""
import base64, os, pathlib, random, re, shutil, subprocess, sys, threading, time, zlib
from unittest.mock import patch
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, click, complete, exe, project, setup, users, wait
from fullscreen import Full, LEAVE
from picture import PLACE, png

TOKEN = re.compile(rb'\x1b_G([^;\x1b]*)(?:;([^\x1b]*))?\x1b\\|\x1b\[([\d;]*)m|' + PLACE + rb'((?:[\xc2-\xdf].|[\xe0-\xef]..|[\xf0-\xf4]...){3})|(' + re.escape(LEAVE) + rb')|(\x1b\[\?2026l)', re.S)
# Kitty's rowcolumn-diacritics.txt, 0 to 255.
MARKS = [chr(int(c, 16)) for c in '''
305 30D 30E 310 312 33D 33E 33F 346 34A 34B 34C 350 351 352 357 35B 363 364 365 366 367
368 369 36A 36B 36C 36D 36E 36F 483 484 485 486 487 592 593 594 595 597 598 599 59C 59D
59E 59F 5A0 5A1 5A8 5A9 5AB 5AC 5AF 5C4 610 611 612 613 614 615 616 617 657 658 659 65A
65B 65D 65E 6D6 6D7 6D8 6D9 6DA 6DB 6DC 6DF 6E0 6E1 6E2 6E4 6E7 6E8 6EB 6EC 730 732 733
735 736 73A 73D 73F 740 741 743 745 747 749 74A 7EB 7EC 7ED 7EE 7EF 7F0 7F1 7F3 816 817
818 819 81B 81C 81D 81E 81F 820 821 822 823 825 826 827 829 82A 82B 82C 82D 951 953 954
F82 F83 F86 F87 135D 135E 135F 17DD 193A 1A17 1A75 1A76 1A77 1A78 1A79 1A7A 1A7B 1A7C 1B6B 1B6D 1B6E 1B6F
1B70 1B71 1B72 1B73 1CD0 1CD1 1CD2 1CDA 1CDB 1CE0 1DC0 1DC1 1DC3 1DC4 1DC5 1DC6 1DC7 1DC8 1DC9 1DCB 1DCC 1DD1
1DD2 1DD3 1DD4 1DD5 1DD6 1DD7 1DD8 1DD9 1DDA 1DDB 1DDC 1DDD 1DDE 1DDF 1DE0 1DE1 1DE2 1DE3 1DE4 1DE5 1DE6 1DFE
20D0 20D1 20D4 20D5 20D6 20D7 20DB 20DC 20E1 20E7 20E9 20F0 2CEF 2CF0 2CF1 2DE0 2DE1 2DE2 2DE3 2DE4 2DE5 2DE6
2DE7 2DE8 2DE9 2DEA 2DEB 2DEC 2DED 2DEE 2DEF 2DF0 2DF1 2DF2 2DF3 2DF4 2DF5 2DF6 2DF7 2DF8 2DF9 2DFA 2DFB 2DFC
2DFD 2DFE 2DFF A66F A67C A67D A6F0 A6F1 A8E0 A8E1 A8E2 A8E3 A8E4 A8E5
'''.split()]


class Kitty(Terminal):
    """A terminal with images. It fails on a command inside another image's transfer, more data
    than Kitty accepts, a placeholder without its image, a deletion of an unknown ID and an
    image left behind."""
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
                p = [int(n or 0) for n in sgr.split(b';')]
                while p:
                    n = p.pop(0)
                    if n in (38, 48):
                        value = tuple(p[:2 if p[0] == 5 else 4])
                        del p[:len(value)]
                        if n == 38:
                            self.color = value
                    elif n in (0, 39, *range(30, 38), *range(90, 98)):
                        self.color = None
            elif cell:
                assert self.color and self.color[0] == 5 and self.color[1] > 15, self.color
                ident = MARKS.index(cell.decode()[2]) << 24 | self.color[1]
                assert ident in self.images, (ident, list(self.images))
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
            assert self.loading is None and (c['f'], c.get('o')) in (('32', 'z'), ('32', None), ('100', None)) and c['q'] == '2'
            self.packed = 'o' in c
            self.png = c['f'] == '100'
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
            assert self.png or len(data) <= w * h * 4 + 1024, len(data)
            self.loading[2] = zlib.decompress(data) if self.packed else data
            assert self.png or len(self.loading[2]) == w * h * 4

    def rows(self):
        """The row marks on each screen row that shows placeholders; the columns count from zero."""
        out = {}
        for y, line in enumerate(self.screen.grid):
            cells = [c for c in line if c.startswith(PLACE.decode())]
            if any(len(c) != 4 for c in cells):
                return None  # tmux draws without synchronized updates: the rest is on its way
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

        # Too narrow for a picture, and back.
        for cols in (4, 3, 2):
            t.resize(64, cols)
            t.quiet()
            assert not t.rows() and not t.images

        # Beside a file, and half blocks in the transcript over it.
        t.resize(32, 140)
        t.sharp(ALL)
        t.key(b'/open note.txt\r', 'note body')
        t.sharp(ALL)
        n, asked = len(t.uploads), len(t.queries)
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
        assert len(t.queries) == asked + 1 and len(t.uploads) == n + 1 and len(t.images) == 3
        t.key(b'q', 'Message Hanu')
        t.sharp(ALL)
        assert len(t.uploads) == n + 1 and t.deleted[-1] == t.uploads[-1]

        # Without tmux this is still the same terminal.
        at = len(t.raw)
        t.send(b'\x1b[I')
        assert t.rows() == ALL and b'\x1b_G' not in t.raw[at:]


def busy(release):
    """While a large picture uploads, the spinner turns and a key shows up."""
    with KittyFull('previews-busy') as t:
        t.submit('noise')
        wait(lambda: t.pump(.03) or t.loading, 'noise')
        t.quiet()
        assert len(t.uploads) == 1
        t.submit('wait', 'working')
        try:
            for rows, keys in ((31, b''), (32, b'typed')):
                n, frames, seen = len(t.uploads), None, False
                t.resize(rows, 110)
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
        # In the middle of the second picture.
        t.submit('both')
        wait(lambda: t.pump(.003) or t.loading and len(t.uploads) == 7, 'second picture')
        at, second = len(t.raw), t.loading[0]
        os.write(t.fd, b'\x1a')
        t.until(at, [t.prompt])
        assert not t.images and t.loading is None and second in t.deleted
        os.write(t.fd, b'fg\r')
        t.see('Message Hanu')


def multiplexer():
    """A real tmux whose client has no true colour, as with a plain xterm-256color."""
    def mux(*args):
        return subprocess.check_output(['tmux', '-L', 'previews', *args], cwd=project, text=True, timeout=8)
    (project / 'tmux.conf').write_text('set -g allow-passthrough on\nset -g focus-events on\nset -g status off\n')
    with patch('fixture.exe', shutil.which('tmux')):
        t = Kitty('previews-tmux', ['-L', 'previews', '-f', 'tmux.conf', 'new-session', exe], ready=b'Message Hanu')
    try:
        assert 'RGB' not in mux('display-message', '-p', '#{client_termfeatures}').split(',')
        t.submit('pictures', None)
        t.sharp(ALL)
        assert len(t.queries) == 1 and len(t.uploads) == 2
        # Another terminal may have attached.
        before = list(t.images)
        t.send(b'\x1b[O\x1b[I')
        t.sharp(ALL)
        assert len(t.queries) == 2 and t.deleted == before
        t.send(b'\x03\x03')
        assert not t.images
    finally:
        mux('kill-server') if not t.closed else None
        t._close()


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
    # Random in all four channels, so zlib makes it larger.
    (project / 'noise.png').write_bytes(png(900, 512, random.Random(22).randbytes, 4))
    (project / 'note.txt').write_text('note body\n')
    release = threading.Event()
    def reply(body, i, conn):
        asked = users(body)[-1]
        def events():
            if asked == 'wait':
                release.wait(60)
            yield complete(str(i), answer({'noise': '![noise](noise.png)', 'both': '![one](one.png)\n![noise](noise.png)', 'wait': 'waited'}.get(asked, '![one](one.png)\n![two](two.png)')))
        return events(), False
    with Lab('previews', reply):
        leave()
        os.environ['HANU_TUI'] = 'fullscreen'
        chat()
        busy(release)
        suspend()
        silent()
        if shutil.which('tmux'):
            multiplexer()
    print('PASS previews: two pictures, scrolling, pane, transcript, page, focus, busy upload, narrow, suspend, /tui, silence, tmux')


if __name__ == '__main__':
    main()
