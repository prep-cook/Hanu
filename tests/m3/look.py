"""The theme follows the terminal's background, and symbols follow what it can draw."""
import json, os, pathlib, re, sys
from unittest.mock import patch
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import QUERY, Lab, Terminal, answer, complete, setup, unsaved, users, wait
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
                term.until(0, [colour])
                # Fullscreen may paint dark first when the answer is slow.
                assert other not in term.raw or (mode, colour) == ('fullscreen', LIGHT), (mode, name)
                assert term.raw.count(QUERY) == 1 and term.raw.count(QUERY + b'\x1b[6n') == 1
                if name == 'silent':
                    os.write(term.fd, b'x' + WHITE + b'y')  # a late answer still counts, and is not text
                    composer(term, '^❯ xy$')
                    term.until(0, [LIGHT])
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


def startup():
    """While the query is unanswered, input, the first prompt, /tui and exit act as they always do."""
    asked = []
    def reply(body, i, conn):
        asked.append(users(body)[-1])
        return [complete(str(i), answer('ok'))], False
    def leave(term):
        os.write(term.fd, b'\x15\x03\x03')
        wait(lambda: term.pump(.05) or term.closed, 'exit')
        assert reaped(term.pid) == 0
        term.exited = True
    answers = WHITE + b'\x1b[1;1R'
    with patch.dict(os.environ, HANU_TUI='fullscreen'), Lab('look-startup', reply):
        with Terminal('look-order', ['first'], silent=True, ready=QUERY) as term:
            os.write(term.fd, b'second\rdraft')
            os.write(term.fd, answers)
            wait(lambda: term.pump(.02) or len(asked) == 2, 'both prompts')
            assert asked == ['first', 'second'], asked
            composer(term, '^❯ draft$')
            # While an answer runs, Ctrl+C stops it instead of leaving.
            def answered():
                term.pump(.02)
                text = '\n'.join(term.screen.lines())
                return re.search(r'❯ second\n[^❯]*\bok\b', text) and 'Esc to interrupt' not in text
            wait(answered, 'the second answer')
            leave(term)
        print('PASS look: startup order', flush=True)
    with patch.dict(os.environ, HANU_TUI=''), Lab('look-restart', reply):
        del os.environ['HANU_TUI']
        config = pathlib.Path(os.environ['XDG_CONFIG_HOME'])/'hanu/config.json'
        config.write_text(json.dumps(dict(json.loads(config.read_text()), tui='fullscreen')))
        with Terminal('look-restart', silent=True, ready=QUERY) as term:
            os.write(term.fd, b'/tui default\r')
            wait(lambda: term.pump(.02) or term.closed or term.raw.count(QUERY) == 2, 'relaunch')
            assert not term.closed
            os.write(term.fd, answers)
            composer(term, '^❯ Message Hanu')
            assert term.screen.primary is None
        print('PASS look: startup restart', flush=True)


def handback():
    """A reply that arrives while Hanu leaves goes to Hanu, not to the shell."""
    for mode in ('default', 'fullscreen'):
        for name, keys in [('exit', b'\x03\x03'), ('suspend', b'\x1a')]:
            with patch.dict(os.environ, HANU_TUI=mode), Terminal(f'look-{mode}-{name}', shell=True, silent=True, ready=QUERY) as term:
                at = len(term.raw)
                os.write(term.fd, keys)
                term.pump(.1)
                os.write(term.fd, WHITE + b'\x1b[1;1R')
                term.until(at, [term.prompt])
                os.write(term.fd, b'echo do""ne\r')
                term.until(at, [b'done'])
                assert b'rgb' not in term.raw[at:] and b'1R' not in term.raw[at:], bytes(term.raw[at:])
                if name == 'suspend':
                    term.silent = False
                    os.write(term.fd, b'fg\r')
                    term.until(at, [LIGHT])  # the answer was kept
                    os.write(term.fd, b'\x03\x03')
                    term.until(at, [b'hanu session log ', *unsaved])
                os.write(term.fd, b'exit\r')
                wait(lambda: term.pump(.05) or term.closed, 'exit')
                reaped(term.pid)
                term.exited = True
            print('PASS look: handback', mode, name, flush=True)


def broken():
    folder = pathlib.Path(os.environ['XDG_CONFIG_HOME'])/'hanu/themes'
    folder.mkdir(parents=True)
    for mode in ('default', 'fullscreen'):
        (folder/'main.json').write_text('{')
        with patch.dict(os.environ, HANU_TUI=mode), Terminal('look-main-' + mode, background=WHITE) as term:
            term.until(0, [LIGHT])
        (folder/'main.json').unlink()
        (folder/'dawn.json').write_text('{')
        with patch.dict(os.environ, HANU_TUI=mode, HANU_THEME='mist'), Terminal('look-dawn-' + mode, background=WHITE) as term:
            term.submit('/theme auto', None)
            composer(term, 'Invalid theme')
            assert DARK not in term.raw and LIGHT not in term.raw
        with patch.dict(os.environ, HANU_TUI=mode), Terminal('look-plain-' + mode, background=WHITE) as term:
            term.until(0, [LIGHT, b'Invalid theme'])  # its own dawn instead
        (folder/'dawn.json').unlink()
        print('PASS look: broken', mode, flush=True)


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
    cases = dict(themes=themes, explicit=explicit, broken=broken, handback=handback, symbols=symbols)
    names = sys.argv[1:] or [*cases, 'startup']
    with Lab('look', lambda body, i, conn: ([complete(str(i), answer('Saved ✓ in `a…b`\n\n- one\n\n| a | b |\n|---|---|\n| 1 | 2 |'))], False)):
        for name in names:
            if name in cases:
                cases[name]()
    if 'startup' in names:
        startup()
