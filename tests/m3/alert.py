"""Notifications at the end of a turn, read as bytes: channel, focus, 10 s, cancel, query and /config."""
import json, os, pathlib, re, sys, time
from unittest.mock import patch
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Reject, Terminal, answer, complete, setup, users, wait

IN, OUT = b'\x1b[I', b'\x1b[O'
OSC = re.compile(rb'\x1b\]9;([^\x07\x1b]*)\x1b\\')
SLOW = 10.2


def reply(body, i, conn):
    asked = users(body)[-1]
    text = asked if isinstance(asked, str) else asked[0]['text']
    if 'quick' not in text:
        time.sleep(SLOW + 3 * ('cancel' in text))
    if 'fail' in text:
        return Reject(400, {'error': {'type': 'content_filter', 'message': 'PRIVATE-ERROR'}})
    return [complete(str(i), answer('PRIVATE-ANSWER'))], False


def sent(t, at=0):
    """The notifications since `at`: OSC 9 texts, and a bell as None."""
    raw = bytes(t.raw[at:])
    texts = [m.decode() for m in OSC.findall(raw)]
    rest = re.sub(rb'\x1b[\]P_^X].*?(?:\x07|\x1b\\)', b'', raw, flags=re.S)
    return texts + [None] * rest.count(b'\x07')


def start(name, program='ghostty', **env):
    with patch.dict(os.environ, TERM_PROGRAM=program, **env):
        return Terminal('alert-' + name)


def pump(terms, seconds):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        for t in terms:
            t.pump(.01)


def main():
    setup()
    user = pathlib.Path(os.environ['XDG_CONFIG_HOME']) / 'hanu/config.json'
    with Lab('alert', reply, mode='sse', retry={'max_attempts': 1}) as lab:
        t = dict(
            unknown=start('unknown', HANU_LANGUAGE='zh-TW'),
            plain=start('plain', '', HANU_TUI='fullscreen'),
            tmux=start('tmux', TMUX='/tmp/none,1,0'),
            here=start('here'),
            fail=start('fail'),
            cancel=start('cancel'),
            lent=start('lent', VISUAL='sleep 11; :'),
        )
        user.write_text(json.dumps({'base_url': lab.base_url, 'notify': 'off'}))
        t['off'], t['live'] = start('off'), start('live')
        try:
            assert all(x.screen.focus_reports for x in t.values())
            # Off to bell in /config, which applies at once.
            live = t['live']
            live.submit('/config', None)
            wait(lambda: live.pump(.03) or 'Write to: User' in '\n'.join(live.screen.lines()), '/config')
            os.write(live.fd, b'\x1b[F')
            wait(lambda: live.pump(.03) or re.search(r'notify +off', '\n'.join(live.screen.lines())), 'the row')
            os.write(live.fd, b'\r[\r\x13\r')
            wait(lambda: live.pump(.03) or 'Saved' in '\n'.join(live.screen.lines()), 'saved')
            assert json.loads(user.read_text())['notify'] == 'bell'
            os.write(live.fd, b'\x1b')
            wait(lambda: live.pump(.03) or live.screen.primary is None and not live.screen.mouse_modes, 'chat')
            assert live.screen.focus_reports  # the mouse reset took them along
            for name in ('fail', 'cancel', 'off', 'live'):
                os.write(t[name].fd, OUT)
            os.write(t['here'].fd, OUT + IN)
            assert not sent(t['fail'])
            t['fail'].submit('quick')
            pump([t['fail']], .3)
            assert not sent(t['fail'])  # under 10 s
            at = {name: len(x.raw) for name, x in t.items()}
            for name, x in t.items():
                x.submit(name, None)
                x.until(at[name], [x.osc('working')])
            os.write(t['lent'].fd, b'\x07')  # its turn ends while an editor has the terminal
            pump(t.values(), SLOW + .2)
            os.write(t['cancel'].fd, b'\x1b')
            pump(t.values(), 1.5)
            for name, state in dict(fail='error', cancel='idle', lent='done').items():
                t[name].until(at[name], [t[name].osc(state)])
            for x in t.values():  # a status query repeats the state alone
                asked = len(x.raw)
                os.write(x.fd, b'\x1b]7501;?\x1b\\')
                x.until(asked, [x.osc(state) for state in ('done', 'error', 'idle')])
            got = {name: sent(x, at[name]) for name, x in t.items()}
            for name, text in dict(unknown=r'Hanu · project · 完成，1\d 秒', fail=r'Hanu · project · Failed, 1\ds').items():
                assert len(got[name]) == 1 and re.fullmatch(text, got[name][0] or ''), (name, got)
            assert {k: got[k] for k in ('plain', 'tmux', 'live')} == dict(plain=[None], tmux=[None], live=[None]), got
            assert not (got['here'] or got['cancel'] or got['off'] or got['lent']), got
            t.pop('plain')._close()  # fullscreen.py checks that exit
            for x in t.values():
                x.exit()
                assert not x.screen.focus_reports
        finally:
            for x in t.values():
                x._close()
    print('PASS alert: OSC 9, bell, tmux, focus, 10 s, cancel, editor, query, off and /config')


if __name__ == '__main__':
    main()
