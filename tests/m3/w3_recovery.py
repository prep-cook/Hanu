"""Real process loss, cancellation, partial replies and failed calls. Run via namespace.sh."""
import json
import os
import pathlib
import signal
import shutil
import subprocess
import sys
import termios

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, complete, exe, locate, project, setup, tool, wait


WORKSPACE = 'Workspace files and Git are not reverted.'
PARTIAL = 'incomplete · not in model context'
SUMMARY = 'Bash: 1 call · 1 failed · 0 timed out · 0 cancelled'


def frame(t, marker='Hanu'):
    # vaxis normally sends cell diffs. Read the screen ONLY after the repaint a
    # resize forces, so vanished warnings and sealed drafts cannot pass via stale cells.
    # Grow by one column: the inline region survives a wider screen and is erased and
    # repainted in place. A narrower one starts a fresh region below the old rows.
    rows, cols = termios.tcgetwinsize(t.fd)
    width = cols + 1
    def full(lines):
        text = '\n'.join(lines)
        return marker in text and '─' * width in text
    _, lines = t.repaint(rows, width, full)
    return ' '.join('\n'.join(lines).split())


def plain(lab, *args, code=0, error=None, answer=None):
    p = subprocess.run([exe, *args], cwd=project, stdin=subprocess.DEVNULL,
                       text=True, capture_output=True, timeout=10)
    lab.record({'argv': args, 'rc': p.returncode, 'stdout': p.stdout, 'stderr': p.stderr})
    assert p.returncode == code and '\x1b' not in p.stdout, (args, p.stderr, p.stdout)
    if error:
        assert error in p.stderr, p.stderr
    if answer is not None:
        assert p.stdout == answer + '\n', p.stdout
    return p.stderr


def plain_session(stderr):
    line, = [line for line in stderr.splitlines() if line.startswith('[session ')]
    return line.split(']')[0].split()[1]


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
        sd = locate(json.loads(p.stdout.readline())['start']['session_id'])
        pid = int(wait(lambda: pid_file.exists() and pid_file.read_text(), 'Bash is running'))
        assert pid > 1 and os.getpgid(pid) == pid
        p.stdin.write('{"control":"/ack-effects"}\n')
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

    os.environ['AFTER_CRASH'] = 'different'
    args = ['--resume', sd.name]
    journal = (sd / 'session.jsonl').read_bytes()
    # Fork the actual crash image BEFORE recovery so each frontend independently
    # acknowledges the same lost receipt. Never rewrite a meta file for this test.
    for sid in ('plain-ack', 'json-ack'):
        shutil.copytree(sd, sd.with_name(sid), symlinks=True)
    rows = lab.cli(*args, '--json-events')
    notice = 'Launch environment differs from the previous run.'
    assert {'diagnostic': notice} in rows
    assert rows[0]['start']['unknown_effects'] == [dict(call_id='uncertain', command=cmd, cwd=str(project))], rows[0]
    assert rows[0]['start']['auto_rerun'] is False and rows[-1] == {'status': {'idle': {}}}
    facts = ['EffectsUnknown', 'call_id="uncertain"', f'command="{cmd}"', f'cwd="{project}"',
             'not automatically rerun', '/ack-effects']
    text = plain(lab, *args)
    assert f'[session {sd.name}] branch=main head=#0\n' in text and all(x in text for x in facts), text
    for msg in ['DENIED', '/branch denied']:
        plain(lab, *args, '-p', msg, code=4, error='EffectsUnknown')
        denied = lab.cli(*args, '-p', msg, '--json-events', code=4)
        assert denied[0] == rows[0] and [x['status'] for x in denied if 'status' in x] == [{'idle': {}}]
        if msg == 'DENIED':
            result = event(denied, 'result')
            assert result['effects_unknown'] is True and result['stop_reason'] == 'error'
        else:
            assert not any('result' in x for x in denied)
    with Terminal('crash', args) as t:
        warning = '▲ effects unknown (1) · /ack-effects'
        pending = 'These commands may have run. They will not be rerun automatically.'
        initial = t.raw[:t.raw.index(t.osc('idle'))]
        assert pending.encode() in initial and warning.encode() in initial, 'missing first-frame warning'
        start = frame(t)
        assert all(x in start for x in [pending, *facts[1:4], '/ack-effects']) and warning in start, start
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
        # The startup notice stays committed; the status warning and the refusal feedback go.
        assert cleared.count(pending) == 1 and 'effects unknown' not in cleared and 'verify before' not in cleared, cleared
        assert (sd / 'session.jsonl').read_bytes() == journal and len(lab.wires) == before + 1
        t.submit('CONTINUE')
        assert 'continued' in frame(t)
        assert lab.wires[-1][1]['input'][-2] == dict(role='developer', content=notice)
    assert lab.cli(*args, '--json-events')[0]['start']['unknown_effects'] == []
    ack = plain(lab, '--resume', 'plain-ack', '-p', '/ack-effects')
    assert '[effects acknowledged: 1] branch=main head=#0' in ack and WORKSPACE in ack, ack
    ack = lab.cli('--resume', 'json-ack', '-p', '/ack-effects', '--json-events')
    assert event(ack, 'effects_resolved') == dict(branch='main', head='root', cleared=1)
    assert len(lab.wires) == before + 2
    plain(lab, '--resume', 'plain-ack', '-p', 'CONTINUE', answer='continued')
    assert event(lab.cli('--resume', 'json-ack', '-p', 'CONTINUE', '--json-events'), 'answer') == 'continued'
    assert counter.read_text() == 'x' and len(lab.wires) == before + 4
    print('SIGKILL: live ack denied; 3 resume warnings, prompt/branch locked; all 3 ack cleared, continued, ran once')


def cancel(lab):
    for name, hint in [('single', 'Esc to interrupt'), ('movable', 'Ctrl+B to run in background')]:
        with Terminal(name, ['advisor']) as t:
            t.submit('SINGLE', 'working')
            wait(lambda: (project / 'started').exists(), 'single Bash running')
            wait(lambda: t.pump(.05) or any(hint in line for line in t.screen.lines()), hint)
            at = len(t.raw)
            os.write(t.fd, b'\x1b')
            t.until(at, [t.osc('idle')])
            ui = frame(t)
            assert 'partial side effects possible · ' in ui and 'Bash "live"' not in ui and WORKSPACE in ui, ui
            (project / 'started').unlink()
        print('Esc cancelled Bash:', name, flush=True)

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
            result = event(events, 'result')
            assert result['stop_reason'] == 'cancelled' and result['session_id'] == events[0]['start']['session_id'], result
            assert event(events, 'reconciled')['workspace_reverted'] is False
            assert events[-2:] == [{'result': result}, {'status': {'idle': {}}}], events[-3:]
            calls = event(events, 'interrupted')['calls']
            assert [(c['call_id'], c['state']) for c in calls] == [('first', 'ok'), ('live', 'cancelled'), ('last', 'not_started')]
        else:
            assert not out
            text = err
            assert text.count(WORKSPACE) == 1 and '\n[cancel] branch=main head=#' in text and 'Rewinds' not in text, text
    marker.unlink()
    with Terminal('batch') as t:
        at = t.submit('BATCH', 'working')
        running()
        os.write(t.fd, b'\x1b')
        t.until(at, [t.osc('idle')])
        ui = frame(t)
    assert marker.read_text() == '12'
    # The cards show the calls on screen; plain text has no cards and lists them.
    for rendered, facts in [(ui, ['partial side effects possible · ', 'not started']),
                            (text, ['Result available: Bash "first" · ok', 'partial side effects possible: Bash "live" · cancelled',
                                    'never started; no side effects: Bash "last" · not_started'])]:
        for fact in facts + [WORKSPACE]:
            assert fact in rendered, (fact, rendered)
        assert 'Rewinds the conversation' not in rendered, rendered
    assert 'Result available' not in ui, ui
    print('Bash batch: Esc and both SIGINTs agree on ok/cancelled/not_started; only prefix 12 occurred')


def drop(lab):
    rows = lab.cli('-p', 'DROP', '--json-events', code=1)
    assert [r['retrying']['attempt'] for r in rows if 'retrying' in r] == [2, 3, 4]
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
        assert '#1 NOT STARTED $ touch never' in frame(t, 'Bash calls')
        os.write(t.fd, b'q')
    tui_session, = set(root.glob('*/*')) - prior
    for sd in [locate(rows[0]['start']['session_id']), locate(plain_session(plain_text)), tui_session]:
        history = lab.cli('session', 'log', sd.name)
        turn = history[-1]['kind']['model_turn']
        assert turn['status'] == 'incomplete' and turn['tool_calls'] == partial['calls'] and len(history) == 3
        assert (sd / 'working/context.jsonl').read_bytes() == b''
    assert not (project / 'never').exists()
    with Terminal('drop-resume', ['--resume', tui_session.name]) as t:
        resumed = frame(t)
    for screen in [live, resumed]:
        # One partial turn: the streamed cells are sealed in place, never repeated.
        assert screen.count(PARTIAL) == 2 and screen.count('partial answer') == 1, screen
        assert '○ Bash(touch never) ⎿ not started' in screen, screen
        assert 'QUEUED' not in screen and '0.0s' not in screen, screen
    with Terminal('drop-after-tool') as t:
        t.submit('DROP-AFTER-TOOL', 'error')
        screen = frame(t)
        assert 'incomplete · stream cut off after tool work ran' in screen, screen
    print('Drop: matching live/restored TUI captions + NOT STARTED, plain and JSONL, 3 closed empty projections')


def failure(lab):
    marker = project / 'kept'
    rows = lab.cli('-p', 'FAIL', '--json-events')
    result = event(rows, 'tool_summary')
    assert result['failed'] and result['code'] == 7 and not result['log_incomplete']
    assert rows.pop()['result']['status'] == 'done'
    assert rows[-1]['status']['done']['msg'] == SUMMARY and marker.read_text() == 'x'
    rewind = lab.cli('--resume', rows[0]['start']['session_id'], '-p', '/rewind root', '--json-events')
    assert event(rewind, 'reconciled') == dict(action='rewind', branch='main', head='root', workspace_reverted=False)
    assert not any('interrupted' in row for row in rewind) and marker.read_text() == 'x'
    text = plain(lab, '-p', 'FAIL')
    assert '"bad" · failed exit=7' in text and 'printf x >> kept; exit 7' in text and SUMMARY in text, text
    sid = plain_session(text)
    assert WORKSPACE in plain(lab, '--resume', sid, '-p', '/rewind root') and marker.read_text() == 'xx'
    with Terminal('failed') as t:
        at = t.submit('FAIL')
        assert t.osc('done') + b':msg=' in t.raw[at:]
        screen = frame(t)
        assert '● Bash(printf x >> kept; exit 7) (Ctrl+P logs) ⎿ exit 7' in screen and ' · 1 exit≠0' in screen, screen
        t.submit('/rewind root', 'idle')
        screen = frame(t)
        assert WORKSPACE in screen and 'Message Hanu…' in screen and not any(x in screen for x in (SUMMARY, '1 exit≠0', '⎿ exit 7')), screen
        t.submit('/clear', 'idle')
        assert 'Message Hanu…' in frame(t)
    assert marker.read_text() == 'xxx'
    print('Exit 7: three failure summaries, OSC done with msg; rewind keeps files and idle clear restores welcome')


def main():
    setup()

    def reply(body, i, conn):
        if body['input'][-1].get('call_id') == 'ran':
            return [{'type': 'response.output_text.delta', 'delta': 'cut short'}], True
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
            'DROP-AFTER-TOOL': [tool('ran', 'true')],
            'SINGLE': [tool('live', 'touch started; exec sleep 60')],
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
