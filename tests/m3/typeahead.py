"""Input that arrives before the first frame, in pieces, or after the key that quits."""
import json, os, pathlib, signal, sys
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, complete, locate, setup, users, wait
from pty_overlay import reaped

ASKED, REPLY = b'\x1b[6n', b'\x1b[2;1R'


def reply(body, i, conn):
    return [complete(str(i), answer('SAW ' + users(body)[-1]))], False


def sent(lab):
    """Every message in order; a steered one may share a request with the first."""
    return [text for _, body in lab.wires for text in users(body)]


def shows(t, text):
    wait(lambda: t.pump(.02) or text in '\n'.join(t.screen.lines()), text)


def left(t):
    wait(lambda: t.pump(.02) or t.closed, 'exit')
    assert reaped(t.pid) == 0
    t.exited = True


def early(name, *args):
    """Hanu waiting for the caret at startup; the test sends the reply."""
    return Terminal('early-' + name, args, silent=True, ready=ASKED)


def forks():
    """A fork that holds a message survives leaving during the caret wait."""
    with Lab('early-fork', reply) as lab:
        lab.cli('--session-id', 'source', '-p', 'old', '--json-events')
        for how in ('exit', 'term'):
            with early(how, '--resume', 'source', '--fork', '--session-id', how) as t:
                journal = locate(how) / 'session.jsonl'
                os.write(t.fd, b'KEEP-ME\r')
                wait(lambda: 'KEEP-ME' in journal.read_text(), 'message')
                if how == 'exit':
                    os.write(t.fd, b'/exit\r')
                else:
                    os.kill(t.pid, signal.SIGTERM)
                left(t)
                assert 'KEEP-ME' in journal.read_text()
    print('PASS typeahead: a fork with a message outlives its startup', flush=True)


def prompts():
    """The initial prompt goes first; keys typed meanwhile keep their order."""
    with Lab('early-text', reply) as lab, early('text', 'first') as t:
        os.write(t.fd, b'abc' + REPLY + b'def')
        t.silent = False
        shows(t, 'SAW first')
        shows(t, '❯ abcdef')
        os.write(t.fd, b'\r')
        shows(t, 'SAW abcdef')
        assert sent(lab) == ['first', 'abcdef']
    with Lab('early-enter', reply) as lab, early('enter', 'first') as t:
        os.write(t.fd, b'second\r' + REPLY)
        t.silent = False
        shows(t, 'SAW second')
        assert sent(lab) == ['first', 'second']
    with Lab('early-idle', reply) as lab, early('idle', 'first') as t:
        os.write(t.fd, REPLY)
        t.silent = False
        shows(t, 'SAW first')
        # Without early keys the first frame is still the idle one.
        assert t.raw.index(b'Message Hanu') < t.raw.index(t.osc('idle')) < t.raw.index(t.osc('working'))
    print('PASS typeahead: the initial prompt, then early keys', flush=True)


def reopens():
    with Lab('early-tui', reply), early('tui') as t:
        os.write(t.fd, b'/tui fullscreen\r' + REPLY)
        t.silent = False
        shows(t, 'Message Hanu')
        assert t.screen.primary and json.loads((pathlib.Path(os.environ['XDG_CONFIG_HOME']) / 'hanu/config.json').read_text())['tui'] == 'fullscreen'
        os.write(t.fd, b'\x03\x03')
        left(t)
    print('PASS typeahead: /tui before the first frame reopens the session', flush=True)


def pastes():
    """ESC acts as a key before the rest of the opener arrives; the text stays a paste."""
    with Lab('paste', reply) as lab, Terminal('paste') as t:
        for cut in (1, 2, 4):
            opener = b'\x1b[200~'
            os.write(t.fd, b'/')
            shows(t, 'Esc close')
            if cut == 1:
                os.write(t.fd, opener[:1])
                wait(lambda: t.pump(.02) or 'Esc close' not in '\n'.join(t.screen.lines()), 'Escape')
            else:
                os.write(t.fd, opener[:cut])
                t.pump(.7)  # past the time a partial sequence may take
            os.write(t.fd, opener[cut:] + b'one\ntwo')
            os.write(t.fd, b'\x1b[201~!')
            shows(t, 'two!')
            assert '❯ /one' in '\n'.join(t.screen.lines()) and not lab.wires, (cut, t.screen.lines())
            os.write(t.fd, b'\x03')
            shows(t, 'Message Hanu')
        os.write(t.fd, b'\x1b[200~' + b'x' * 70000 + b'\x1b[201~')
        shows(t, 'Paste too long')
        shows(t, 'Message Hanu')
    print('PASS typeahead: a split paste opener, a paste over the limit', flush=True)


def interruption():
    def stream(body, i, conn):
        msg = users(body)[-1]
        if msg == 'continue':
            return [complete(str(i), answer('SECOND HALF'))], False
        if msg == 'BEFORE':
            return [{'type': 'response.reasoning_summary_text.delta', 'delta': 'STILL THINKING'}], False
        return [{'type': 'response.output_text.delta', 'delta': 'FIRST HALF'}], False

    def cells(t):
        shows(t, 'SECOND HALF')
        lines = t.screen.history()
        start, = [i for i, line in enumerate(lines) if 'TELL ME' in line]
        end, = [i for i, line in enumerate(lines) if 'SECOND HALF' in line]
        return lines[start:end+1]

    with Lab('interrupt', stream) as lab:
        with Terminal('interrupt', ['--session-id', 'kept-part']) as t:
            at = t.submit('TELL ME', 'working')
            shows(t, 'FIRST HALF')
            os.write(t.fd, b'\x1b')
            t.until(at, [t.osc('idle')])
            shows(t, 'interrupted')
            assert not any('NOT reverted' in line for line in t.screen.lines()), t.screen.lines()
            t.submit('continue')
            first, second = lab.wires
            assert second[0] != first[0]
            assert second[1] == {**first[1], 'input': [
                {'role': 'user', 'content': 'TELL ME'},
                {'role': 'assistant', 'content': 'FIRST HALF\n\n[The user interrupted this response here.]'},
                {'role': 'user', 'content': 'continue'},
            ]}, second[1]['input']
            live = cells(t)
            assert [line.strip() for line in live if line.strip()] == [
                '❯ TELL ME', '◆ FIRST HALF', 'interrupted', '❯ continue', '◆ SECOND HALF'], live
        with Terminal('interrupt-resume', ['--resume', 'kept-part']) as t:
            assert cells(t) == live, t.screen.lines()
            os.write(t.fd, b'\x0f')
            shows(t, 'Transcript')
            shows(t, 'interrupted')
            os.write(t.fd, b'q')
            shows(t, 'Message Hanu')
            t.submit('/rewind', None)
            shows(t, 'interrupted  TELL ME')
            os.write(t.fd, b'q')
            shows(t, 'Message Hanu')

        # CSI-u encodes Escape unambiguously even when more keys follow in one write.
        for name, keys in [('twice', b'\x1b[27u'), ('clear', b'/clear\r'),
                           ('exit', b'/exit\r'), ('before', b'')]:
            session = 'stop-' + name
            with Terminal(session, ['--session-id', session]) as t:
                at = t.submit('BEFORE' if name == 'before' else 'ASK', 'working')
                if name == 'before':
                    wait(lambda: users(lab.wires[-1][1])[-1] == 'BEFORE', 'request before any text')
                else:
                    shows(t, 'FIRST HALF')
                os.write(t.fd, b'\x1b[27u' + keys)
                if name == 'exit':
                    left(t)
                else:
                    t.until(at, [t.osc('idle')])
                    if name == 'clear':
                        wait(lambda: json.loads((locate(session) / 'meta.json').read_text())['head'] == 'root', 'clear')
            meta, context, history = lab.snapshot(locate(session), name)
            # The worker can join before the TTY processes /exit, or observe shutdown first.
            if name == 'twice' or (name == 'exit' and len(history) != 1):
                assert len(history) == 3 and history[-1]['kind']['model_turn']['status'] == 'interrupted', history
                assert [json.loads(line)['text'] for line in context.splitlines()] == [
                    'ASK', 'FIRST HALF\n\n[The user interrupted this response here.]']
            elif name == 'clear':
                assert meta['head'] == 'root' and meta['record_tip'] == 2 and not context, meta
            else:
                assert len(history) == 1 and not context, history
    print('PASS typeahead: interrupted answer, continue, resume, double Esc, clear, exit and no text', flush=True)


def quits():
    """Nothing after the key that quits is carried out."""
    with Lab('quit', reply) as lab:
        lab.cli('--session-id', 'kept', '-p', 'old', '--json-events')
        before = lab.cli('session', 'log', 'kept')
        for keys in (b'/exit\r/clear\r', b'\x03\x03/clear\r', b'/exit\rlate\r'):
            with Terminal('quit', ['--resume', 'kept']) as t:
                os.write(t.fd, keys)
                left(t)
            assert lab.cli('session', 'log', 'kept') == before, keys
        assert sent(lab) == ['old']
    print('PASS typeahead: no command after the exit', flush=True)


if __name__ == '__main__':
    setup()
    cases = dict(interruption=interruption, forks=forks, prompts=prompts, pastes=pastes, quits=quits, reopens=reopens)
    for name in sys.argv[1:] or cases:
        cases[name]()
