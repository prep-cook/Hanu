"""Real process loss, cancellation, partial replies and failed calls. Run via namespace.sh."""
import json
import os
import pathlib
import re
import signal
import shutil
import subprocess
import sys
import termios
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, complete, exe, locate, project, setup, tool, wait


WORKSPACE = 'Workspace files and Git are NOT reverted.'
PARTIAL = 'incomplete · not in model context'
SUMMARY = 'Bash: 1 call · 1 failed · 0 timed out · 0 cancelled'


def frame(t, marker='Hanu'):
    # vaxis normally sends cell diffs. Read ONLY the repaint after a resize, so
    # vanished warnings and sealed drafts cannot pass via stale PTY bytes.
    rows, cols = termios.tcgetwinsize(t.fd)
    at = len(t.raw)
    width = 111 if cols == 110 else 110
    termios.tcsetwinsize(t.fd, (rows, width))
    # The preceding status OSC can arrive before its cell diff. Even a diff
    # containing "Hanu" is not a full repaint (it may skip unchanged letters).
    start, end = b'\x1b[?2026h', b'\x1b[?2026l'
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        t.until(at, [start], deadline-time.monotonic())
        pos = t.raw.index(start, at) + len(start)
        t.until(pos, [end], deadline-time.monotonic())
        at = t.raw.index(end, pos)
        raw = bytes(t.raw[pos:at]).decode()
        if marker not in raw or '─'*width not in raw or len(re.findall(r'\x1b\[\d+;1H', raw)) < rows:
            continue
        text = re.sub(r'\x1b\[[0-9;?]*[a-zA-Z]', '', raw)
        return ' '.join(text.replace('┃', ' ').split())
    raise AssertionError(('missing full repaint', marker, rows, width))


def plain(lab, *args, code=0, error=None):
    p = subprocess.run([exe, *args], cwd=project, stdin=subprocess.DEVNULL,
                       text=True, capture_output=True, timeout=10)
    lab.record({'argv': args, 'rc': p.returncode, 'stdout': p.stdout, 'stderr': p.stderr})
    assert p.returncode == code and '\x1b' not in p.stdout, (args, p.stderr, p.stdout)
    if error:
        assert error in p.stderr, p.stderr
    return p.stdout


def event(events, key):
    value, = [e[key] for e in events if key in e]
    return value


def crash(lab):
    before = len(lab.wires)
    counter, pid_file = project / 'once', project / 'pid'
    cmd = 'printf x >> once; echo $$ > pid; exec sleep 60'
    p = subprocess.Popen([exe, '-p', 'CRASH', '--json-events'], cwd=project, stdin=subprocess.PIPE,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        sd = locate(json.loads(p.stdout.readline())['session'])
        pid = int(wait(lambda: pid_file.exists() and pid_file.read_text(), 'Bash is running'))
        assert pid > 1 and os.getpgid(pid) == pid
        p.stdin.write('/ack-effects\n')
        p.stdin.flush()
        for line in p.stdout:
            if 'diagnostic' in json.loads(line):
                break
        assert 'refused' in line
        assert json.loads((sd / 'meta.json').read_text())['intents'] == ['uncertain']
        p.kill()
        p.communicate(timeout=5)
        assert p.returncode == -signal.SIGKILL
        os.killpg(pid, signal.SIGKILL)
        os.waitpid(pid, 0)  # namespace PID 1 adopted this process
    finally:
        if p.poll() is None:
            p.kill()
            p.wait()

    args = ['--resume', sd.name]
    journal = (sd / 'session.jsonl').read_bytes()
    # Fork the actual crash image BEFORE recovery so each frontend independently
    # acknowledges the same lost receipt. Never rewrite a meta file for this test.
    for sid in ('plain-ack', 'json-ack'):
        shutil.copytree(sd, sd.with_name(sid), symlinks=True)
    rows = lab.cli(*args, '--json-events')
    assert rows[0]['unknown_effects'] == [dict(call_id='uncertain', command=cmd, cwd=str(project))], rows[0]
    assert rows[0]['auto_rerun'] is False and rows[-1] == {'status': {'idle': {}}}
    facts = ['EffectsUnknown', 'call_id="uncertain"', f'command="{cmd}"', f'cwd="{project}"',
             'not automatically rerun', '/ack-effects']
    text = plain(lab, *args)
    assert text.startswith(f'[session {sd.name}] branch=main head=#0\n') and all(x in text for x in facts), text
    for msg in ['DENIED', '/branch denied']:
        plain(lab, *args, '-p', msg, code=1, error='EffectsUnknown')
        denied = lab.cli(*args, '-p', msg, '--json-events', code=1)
        assert denied[0] == rows[0] and [x['status'] for x in denied if 'status' in x] == [{'idle': {}}]
    with Terminal('crash', args) as t:
        warning = '▲ effects unknown (1) · /ack-effects'
        initial = t.raw[:t.raw.index(t.osc('idle'))]
        assert b'EffectsUnknown' in initial and warning.encode() in initial, 'missing first-frame warning'
        start = frame(t)
        assert all(x in start for x in facts) and warning in start, start
        for msg in ['DENIED', '/branch denied']:
            at = t.submit(msg, None)
            t.until(at, [b'\x1b[?2026l'])
            refused = wait(lambda: (s if 'verify before' in (s := frame(t)) else None), 'refusal on screen')
            assert warning in refused and 'EffectsUnknown: verify before /ack-effects' in refused, refused
        assert len(lab.wires) == before + 1 and counter.read_text() == 'x'
        at = len(t.raw)
        os.write(t.fd, b'/ack\t\r')
        t.until(at, [t.osc('idle')])
        cleared = frame(t)
        assert 'Unlocked main #0' in cleared and WORKSPACE in cleared, cleared
        assert 'EffectsUnknown' not in cleared and 'effects unknown' not in cleared, cleared
        assert (sd / 'session.jsonl').read_bytes() == journal and len(lab.wires) == before + 1
        t.submit('CONTINUE')
        assert 'continued' in frame(t)
    assert lab.cli(*args, '--json-events')[0]['unknown_effects'] == []
    ack = plain(lab, '--resume', 'plain-ack', '-p', '/ack-effects')
    assert '[effects acknowledged: 1] branch=main head=#0' in ack and WORKSPACE in ack, ack
    ack = lab.cli('--resume', 'json-ack', '-p', '/ack-effects', '--json-events')
    assert event(ack, 'effects_resolved') == dict(branch='main', head='root', cleared=1)
    assert len(lab.wires) == before + 2
    assert 'continued' in plain(lab, '--resume', 'plain-ack', '-p', 'CONTINUE')
    assert event(lab.cli('--resume', 'json-ack', '-p', 'CONTINUE', '--json-events'), 'answer') == 'continued'
    assert counter.read_text() == 'x' and len(lab.wires) == before + 4
    print('SIGKILL: live ack denied; 3 resume warnings, prompt/branch locked; all 3 ack cleared, continued, ran once')


def cancel(lab):
    marker = project / 'progress'

    def running():
        wait(lambda: marker.exists() and marker.read_text() == '12', 'second Bash running')

    for json_mode in (False, True):
        marker.unlink(missing_ok=True)
        args = [exe, '-p', 'BATCH'] + (['--json-events'] if json_mode else [])
        with subprocess.Popen(args, cwd=project, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as p:
            try:
                running()
                p.send_signal(signal.SIGINT)
                out, err = p.communicate(timeout=8)
            finally:
                if p.poll() is None:
                    p.kill()
        lab.record({'argv': args, 'rc': p.returncode, 'stdout': out, 'stderr': err})
        assert p.returncode == 130 and marker.read_text() == '12', (out, err)
        if json_mode:
            events = [json.loads(line) for line in out.splitlines()]
            result = events.pop()['result']
            assert result['status'] == 'cancelled' and result['session_id'] == events[0]['session'], result
            assert events[-3]['reconciled']['workspace_reverted'] is False and events[-1] == {'status': {'idle': {}}}, events[-3:]
            calls = events[-2]['interrupted']['calls']
            assert [(c['call_id'], c['state']) for c in calls] == [('first', 'ok'), ('live', 'cancelled'), ('last', 'not_started')]
        else:
            text = out
    marker.unlink()
    with Terminal('batch') as t:
        at = t.submit('BATCH', 'working')
        running()
        os.write(t.fd, b'\x1b')
        t.until(at, [t.osc('idle')])
        ui = frame(t)
    assert marker.read_text() == '12'
    for rendered in [ui, text]:
        for fact in ['Result available: Bash "first" · ok', 'partial side effects possible: Bash "live" · cancelled',
                     'never started; no side effects: Bash "last" · not_started', WORKSPACE]:
            assert fact in rendered, (fact, rendered)
    print('Bash batch: Esc and both SIGINTs agree on ok/cancelled/not_started; only prefix 12 occurred')


def drop(lab):
    rows = lab.cli('-p', 'DROP', '--json-events', code=1)
    partial = event(rows, 'turn_incomplete')
    assert partial['text'] == 'partial answer' and partial['reasoning'] == 'thought'
    assert partial['calls'][0]['call_id'] == 'sealed' and partial['reason'] and not any('tool_started' in e for e in rows)
    plain_text = plain(lab, '-p', 'DROP', code=1)
    assert PARTIAL in plain_text and 'partial answer' in plain_text and '"sealed" · not_started' in plain_text, plain_text
    root = pathlib.Path('/tmp/data/hanu/sessions')
    prior = set(root.glob('*/*'))
    with Terminal('drop') as t:
        t.submit('DROP', 'error')
        live = frame(t)
        at = t.submit('/logs', None)
        t.until(at, [b'Bash calls'])
        assert '#1 NOT STARTED $touch never' in frame(t, 'Bash calls')
        os.write(t.fd, b'q')
    tui_session, = set(root.glob('*/*')) - prior
    for sd in [locate(rows[0]['session']), locate(plain_text.split(']')[0].split()[1]), tui_session]:
        history = lab.cli('session', 'log', sd.name)
        turn = history[-1]['kind']['model_turn']
        assert turn['status'] == 'incomplete' and turn['tool_calls'] == partial['calls'] and len(history) == 3
        assert (sd / 'working/context.jsonl').read_bytes() == b''
    assert not (project / 'never').exists()
    with Terminal('drop-resume', ['--resume', tui_session.name]) as t:
        resumed = frame(t)
    for screen in [live, resumed]:
        assert screen.count(PARTIAL) == 2 and 'partial answer' in screen, screen
        assert 'NOT STARTED touch never' in screen, screen
        assert 'QUEUED' not in screen and '0ms' not in screen, screen
    print('Drop: matching live/restored TUI captions + NOT STARTED, plain and JSONL, 3 closed empty projections')


def failure(lab):
    marker = project / 'kept'
    rows = lab.cli('-p', 'FAIL', '--json-events')
    result = event(rows, 'tool_summary')
    assert result['failed'] and result['code'] == 7 and not result['log_incomplete']
    assert rows.pop()['result']['status'] == 'done'
    assert rows[-1]['status']['done']['msg'] == SUMMARY and marker.read_text() == 'x'
    rewind = lab.cli('--resume', rows[0]['session'], '-p', '/rewind root', '--json-events')
    assert event(rewind, 'reconciled') == dict(action='rewind', branch='main', head='root', workspace_reverted=False)
    assert not any('interrupted' in row for row in rewind) and marker.read_text() == 'x'
    text = plain(lab, '-p', 'FAIL')
    assert '"bad" · failed exit=7' in text and 'printf x >> kept; exit 7' in text and SUMMARY in text, text
    sid = text.split(']')[0].split()[1]
    assert WORKSPACE in plain(lab, '--resume', sid, '-p', '/rewind root') and marker.read_text() == 'xx'
    with Terminal('failed') as t:
        at = t.submit('FAIL')
        assert t.osc('done') + b':msg=' in t.raw[at:]
        screen = frame(t)
        assert 'exit=7' in screen and '● done · 1 exit≠0' in screen, screen
        t.submit('/rewind root', 'idle')
        screen = frame(t)
        assert WORKSPACE in screen and 'Ask a question.' in screen and not any(x in screen for x in (SUMMARY, '● done · 1 exit≠0', 'exit=7')), screen
        t.submit('/clear', 'idle')
        assert 'Ask a question.' in frame(t)
    assert marker.read_text() == 'xxx'
    print('Exit 7: three failure summaries, OSC done with msg; rewind keeps files and idle clear restores welcome')


def main():
    setup()

    def reply(body, i, conn):
        if body['input'][-1].get('role') != 'user':
            return [complete(str(i), answer('finished'))], False
        msg = body['input'][-1]['content']
        if msg == 'DROP':
            return [{'type': 'response.reasoning_summary_text.delta', 'delta': 'thought'},
                    {'type': 'response.output_text.delta', 'delta': 'partial answer'},
                    {'type': 'response.output_item.done', 'output_index': 0, 'item': tool('sealed', 'touch never')}], True
        items = {
            'CRASH': [tool('uncertain', 'printf x >> once; echo $$ > pid; exec sleep 60')],
            'CONTINUE': [answer('continued')],
            'BATCH': [tool('first', 'printf 1 >> progress'), tool('live', 'printf 2 >> progress; exec sleep 60'),
                      tool('last', 'printf 3 >> progress')],
            'FAIL': [tool('bad', 'printf x >> kept; exit 7')],
        }
        return [complete(str(i), *items[msg])], False

    cases = {'crash': crash, 'cancel': cancel, 'drop': drop, 'failure': failure}
    with Lab('w3', reply) as lab:
        for name in sys.argv[1:] or cases:
            cases[name](lab)


if __name__ == '__main__':
    main()
