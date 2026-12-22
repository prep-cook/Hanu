"""The theme follows the terminal's background, and symbols follow what it can draw."""
import os, pathlib, re, sys
from unittest.mock import patch
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import QUERY, Lab, Terminal, answer, complete, setup, wait
from pty_overlay import reaped

WHITE, BLACK = (b'\x1b]11;rgb:' + b'/'.join([c] * 3) + b'\x1b\\' for c in (b'ffff', b'0000'))
DARK, LIGHT = b'38;2;224;222;244', b'38;2;87;82;121'  # the text of `main` and of `dawn`
WHITE_TEXT = b'38;2;255;255;255'  # the kernel's own bright white
CONSOLE = set('·─│├┤┬┴┼┌┐└┘▀▄█░▒▓↑↓←→≈Σé')


def composer(term, text):
    def shown():
        term.pump(.02)
        return any(re.search(text, line) for line in term.screen.lines())
    wait(shown, text)


def themes():
    for mode in ('default', 'fullscreen'):
        # The last two answer while a key is typed, and not at all.
        for name, reply, colour, draft in [
                ('white', WHITE, LIGHT, 'Message Hanu'), ('black', BLACK, DARK, 'Message Hanu'),
                ('typed', b'he' + WHITE + b'llo', LIGHT, 'hello$'), ('silent', None, DARK, 'Message Hanu')]:
            with patch.dict(os.environ, HANU_TUI=mode, HANU_THEME='auto'), Terminal(f'look-{mode}-{name}', background=reply) as term:
                composer(term, '^❯ ' + draft)
                other = DARK if colour == LIGHT else LIGHT
                assert colour in term.raw and other not in term.raw, (mode, name)
                assert term.raw.count(QUERY) == 1 and term.raw.count(QUERY + b'\x1b[6n') == 1
                if name == 'silent':
                    os.write(term.fd, WHITE)  # too late: nothing changes until `auto` is asked for again
                    os.write(term.fd, b'x')
                    composer(term, '^❯ x$')
                    assert LIGHT not in term.raw
                    os.write(term.fd, b'\x15')
                    term.submit('/theme auto', None)
                    term.until(0, [LIGHT])
                    assert term.raw.count(QUERY) == 1
                os.write(term.fd, b'\x15')
            print('PASS look:', mode, name, flush=True)


def explicit():
    for mode in ('default', 'fullscreen'):
        with patch.dict(os.environ, HANU_TUI=mode, HANU_THEME='moon'), Terminal('look-explicit-' + mode, background=WHITE) as term:
            assert QUERY not in term.raw and DARK in term.raw
            assert term.raw.count(b'\x1b[6n') == (mode == 'default')
            term.submit('/theme auto', None)
            term.until(0, [LIGHT])
            assert term.raw.count(QUERY) == 1
            composer(term, '^❯ Message Hanu')
        print('PASS look: explicit', mode, flush=True)


def shown(term):
    """What the terminal was told to print, without strings such as the title."""
    return re.sub(rb'\x1b[\]_P^X].*?(\x07|\x1b\\)', b'', bytes(term.raw), flags=re.S).decode()


def symbols():
    for mode in ('default', 'fullscreen'):
        console = dict(HANU_TUI=mode, TERM='linux', LANG='zh_TW.UTF-8')
        with patch.dict(os.environ, console), Terminal('look-console-' + mode, background=WHITE) as term:
            composer(term, '^> Message Hanu')  # English, whatever the locale
            term.submit('hello')
            os.write(term.fd, b'/')
            composer(term, '^Session')
            assert QUERY not in term.raw and WHITE_TEXT in term.raw and LIGHT not in term.raw and DARK not in term.raw
            extra = {c for c in shown(term) if ord(c) > 126} - CONSOLE
            assert not extra, extra
            os.write(term.fd, b'\x15\x03\x03')  # a fullscreen session with a turn ends with another line
            wait(lambda: term.pump(.05) or term.closed, 'exit')
            assert reaped(term.pid) == 0
            term.exited = True
        with patch.dict(os.environ, console | dict(HANU_SYMBOLS='unicode', HANU_LANGUAGE='zh-TW')), Terminal('look-named-' + mode) as term:
            composer(term, '^❯ ')
        with patch.dict(os.environ, HANU_TUI=mode, HANU_SYMBOLS='nerd'), Terminal('look-nerd-' + mode) as term:
            composer(term, '^\U000f0142 Message Hanu')
        print('PASS look: symbols', mode, flush=True)


if __name__ == '__main__':
    setup()
    with Lab('look', lambda body, i, conn: ([complete(str(i), answer('Saved ✓ in `a…b`\n\n- one\n\n| a | b |\n|---|---|\n| 1 | 2 |'))], False)):
        themes()
        explicit()
        symbols()
