"""Drive the same painted targets through a PTY and a tmux pane."""
import os, pathlib, shutil, subprocess, sys, time
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, click, complete, exe, project, setup, tool, wait


def exercise(send, screen, task):
    def see(needle):
        def found():
            rows = screen()
            return rows if any(needle in row for row in rows) else None
        return wait(found, needle)

    def hit(label, result, *, row=False, transition=True):
        rows = screen()
        y = next(i for i, line in enumerate(rows) if label in line) if row else len(rows) - 1
        assert label in rows[y], (label, rows)
        send(click(rows, y, label))
        rows = see(result)
        if transition:
            time.sleep(.55)  # the next panel paints its close hint in the same cell
        return rows

    chat = 'Message Hanu'
    close = 'q close'
    see(chat)
    send(b'/help\r'); see('/ find')
    hit('/ find', 'Enter find')
    send(b'Hanu'); see('/Hanu')
    hit('Enter find', 'n next')
    hit(close, chat)
    send(b'/logs\r'); see('Enter log')
    hit('/ filter', 'Enter apply')
    hit('Enter apply', 'Enter log')
    # The list opens on the last call. The first click must not open the pager.
    rows = hit('#1 ', '1/3', row=True, transition=False)
    assert 'Bash calls' in rows[0] and rows[2].startswith('❯'), rows
    hit('#1 ', 'Bash log pager', row=True)
    hit('c command', 'Bash command')
    hit('b calls', 'Bash calls')
    hit(close, chat)
    send(f'/pager {task}\r'.encode()); see('Background log pager')
    hit(close, chat)
    send(b'/context\r'); see('r file order')
    hit('Enter open', 'Esc back')
    hit('Esc back', 'i raw')
    hit('i raw', 'working/context.jsonl')
    hit(close, chat)
    send(b'/rewind\r'); see('Enter selects')
    hit(close, chat)
    send(b'\x14'); see('o follow')
    hit('o follow', 'Esc back')
    hit('Esc back', 'o follow')
    hit(close, chat)
    send(b'\x0f'); see('Ctrl+P logs')
    hit('Ctrl+P logs', 'Bash calls')
    hit(close, chat)


def main():
    setup()
    def reply(body, i, conn):
        calls = (tool('one', 'echo first'), tool('two', 'echo second'),
                 tool('three', "hanu task watch --timeout-s 30 -- 'echo third'"))
        return [complete(str(i), *calls) if i == 1 else complete(str(i), answer('Ready'))], False

    with Lab('click', reply) as lab:
        args = ['advisor', '--session-id', 'click']
        with Terminal('click', args) as t:
            t.submit('check')
            def settled():
                t.pump(.05)
                return next((n['kind']['background_result']['id'] for n in lab.cli('session', 'log', 'click')
                             if 'background_result' in n['kind']), None)
            task = wait(settled, 'background archive')
            def screen():
                t.pump(.03)
                return t.screen.lines()
            exercise(lambda b: os.write(t.fd, b), screen, task)
            print('PASS PTY click targets', flush=True)
        if shutil.which('tmux'):
            def mux(*cmd):
                return subprocess.check_output(['tmux', '-L', 'click', *cmd], cwd=project, text=True, timeout=8)
            mux('new-session', '-d', '-x', '110', '-y', '32', exe, '--resume', 'click')
            try:
                mux('set-option', '-g', 'mouse', 'on')
                exercise(lambda b: mux('send-keys', '-H', *(f'{v:02x}' for v in b)),
                         lambda: mux('capture-pane', '-p').splitlines(), task)
                print('PASS tmux click targets', flush=True)
            finally:
                mux('kill-server')


if __name__ == '__main__':
    main()
