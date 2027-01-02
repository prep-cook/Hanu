"""Native Darwin black boxes, not an emulation of the Linux M3 sandbox."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import threading

if sys.platform != 'darwin':
    raise SystemExit('macos_smoke.py requires native Darwin; cross-compilation is not a smoke test')
if not __debug__:
    raise SystemExit('macos_smoke.py requires Python assertions')

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'm3'))
import fixture as fx


def prerequisites():
    for command in (['sw_vers'], ['uname', '-m'], ['bash', '--version']):
        subprocess.run(command, check=True)
    env = shutil.which('env')
    print('bash:', shutil.which('bash'), 'env:', env)
    probe = subprocess.run([env, '-0', '-i', 'HANU_PROBE=1'], stdout=subprocess.PIPE)
    print('env -0 -i:', probe.returncode, repr(probe.stdout))
    assert probe.returncode == 0 and probe.stdout == b'HANU_PROBE=1\0'


def controlling_pty(tui):
    # Terminal uses pty.fork + exec. Do this BEFORE starting any Lab/server threads.
    assert threading.active_count() == 1
    fx.exe = tui
    with fx.Terminal('darwin') as t:
        initial = t.raw[:t.raw.index(t.osc('idle'))]
        end = b'\x1b[?2026l'
        assert end in initial and b'Message Hanu' in initial[:initial.rindex(end)], initial[-800:]
        assert b'\x1b[?1049h' not in initial, 'the main view is inline on the primary screen'
        rows, cols = 36, 112
        divider = '─' * cols
        _, lines = t.repaint(rows, cols, lambda lines: divider in lines)
        paint = '\n'.join(lines)
        assert len(lines) == rows and 'Message Hanu' in paint and lines[-1].startswith('◆ Hanu'), paint
        # /fb quick form, refusal keeping draft, and bare /fb target picker smoke on Darwin PTY.
        t.submit('/fb + darwin quick', None)
        fx.wait(lambda: t.pump(.02) or 'Feedback saved' in '\n'.join(t.screen.lines()), 'Feedback saved')
        t.submit('/fb bad-usage', None)
        fx.wait(lambda: t.pump(.02) or 'Usage: /fb' in '\n'.join(t.screen.lines()), 'Usage: /fb')
        assert '/fb bad-usage' in '\n'.join(t.screen.lines()), t.screen.lines()
        os.write(t.fd, b'\x15')
        fx.wait(lambda: t.pump(.02) or '/fb bad-usage' not in '\n'.join(t.screen.lines()), 'draft cleared')
        t.submit('/fb', None)
        fx.wait(lambda: t.pump(.02) or 'Esc cancel' in '\n'.join(t.screen.lines()), '/fb picker')
        os.write(t.fd, b'-\tdarwin picker\r')
        fx.wait(lambda: t.pump(.02) or 'Message Hanu' in '\n'.join(t.screen.lines()), 'picker submit')
    # Terminal.__exit__ sends two Ctrl+C bytes, checks the exit line and wait status 0.
    pkey = hashlib.sha256(os.path.realpath(fx.project).encode()).hexdigest()
    fb_file = Path(os.environ['XDG_DATA_HOME']) / 'hanu/feedback' / f'{pkey}.jsonl'
    assert fb_file.is_file() and stat.S_IMODE(fb_file.stat().st_mode) == 0o600
    fb_rows = [json.loads(ln)['payload'] for ln in fb_file.read_text().splitlines()
               if ln.strip() and json.loads(ln)['payload']['type'] == 'feedback']
    assert [(r['rating'], r['note']) for r in fb_rows] == [('up', 'darwin quick'), ('down', 'darwin picker')], fb_rows
    print('controlling PTY: inline first paint before OSC 7501 idle, 36x112 redraw, /fb quick+picker, double Ctrl+C → 0')


def positive():
    def reply(body, i, conn):
        item = fx.tool('echo', 'printf darwin-ok') if i == 1 else fx.answer('committed')
        packet = fx.complete(f'r{i}', item)
        packet['response']['usage']['input_tokens'] = 150000
        return [packet], False

    with fx.Lab('positive', reply) as lab:
        header, *events = lab.cli('-p', 'SMOKE', '--json-events', '--context-budget', '0.5',
                                  '--context-window', '200000')
        first = header['start']
        sid = first['session_id']
        assert first['budget']['soft_budget'] == 100000 and first['budget']['capacity'] == 200000
        assert any(e.get('budget', {}).get('last_in') == 150000 for e in events)
        assert (lab.gets, lab.posts) == (1, 0)
        (_, request), (_, continuation) = lab.wires
        assert fx.users(request) == ['SMOKE'] and continuation['previous_response_id'] == 'r1'
        receipt, = fx.outputs(continuation)
        text = receipt['output']
        assert text.startswith('darwin-ok\n[meter ') and ' soft=100000(150%) ' in text, text
        history = lab.cli('session', 'log', sid)
        kinds = [row['kind'] for row in history]
        assert kinds[0]['session_init']['initial_shell']['cwd'] == str(fx.project)
        assert [k['user_message']['text'] for k in kinds if 'user_message' in k] == ['SMOKE']
        tool, = [k['tool_exec'] for k in kinds if 'tool_exec' in k]
        assert tool['call_id'] == receipt['call_id'] == 'echo' and tool['head_tail_output'] == text
        assert tool['exit_code'] == 0 and not tool.get('timed_out') and not tool.get('cancelled'), tool
        assert text.endswith('result=exit:0]'), text
        assert kinds[-1]['model_turn']['assistant_text'] == 'committed'
        print(f'WS: two frames, {text!r}; hanu session log {sid}: committed through #{history[-1]["id"]}')


def group_gone(pgid):
    try:
        os.killpg(pgid, 0)
    except ProcessLookupError:
        return True
    return False


def interrupt():
    # Bash leads its own process group; also verify that its sleep belongs to it.
    cmd = r'''sleep 60 & child=$!
trap 'wait "$child"; exit 143' TERM
printf '%s %s\n' "$$" "$child" > ready
wait "$child"'''
    ready = fx.project / 'ready'

    def reply(body, i, conn):
        return [fx.complete('busy', fx.tool('live', cmd))], False

    with fx.Lab('sigint', reply) as lab:
        pgid = None
        p = subprocess.Popen([fx.exe, '-p', 'WAIT', '--json-events'], cwd=fx.project,
                             stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            fx.wait(lambda: ready.exists() and ready.read_text().endswith('\n'), 'Bash PGID marker')
            leader, child = map(int, ready.read_text().split())
            assert leader > 1 and os.getpgid(leader) == leader
            pgid = leader
            assert os.getpgid(child) == pgid
            p.send_signal(signal.SIGINT)
            out, err = p.communicate(timeout=10)
            assert p.returncode == 130, (p.returncode, out, err)
            events = [json.loads(line) for line in out.splitlines()]
            result, = [e['result'] for e in events if 'result' in e]
            sid = events[0]['start']['session_id']
            assert result['stop_reason'] == 'cancelled' and result['session_id'] == sid, result
            calls, = [e['interrupted']['calls'] for e in events if 'interrupted' in e]
            assert [(c['call_id'], c['state']) for c in calls] == [('live', 'cancelled')], calls
            assert events[-2:] == [{'result': result}, {'status': {'idle': {}}}] and len(lab.wires) == 1, events[-3:]
            sessions = Path(os.environ['XDG_DATA_HOME']) / 'hanu/sessions'
            meta_file, = sessions.glob('*/' + sid + '/meta.json')
            meta = json.loads(meta_file.read_text())
            assert meta['status'] == 'idle' and not meta['intents'], meta
            fx.wait(lambda: group_gone(pgid), f'PGID {pgid} still present', timeout=3)
            print(f'SIGINT to hanu → 130, interrupted, idle; PGID {pgid} gone')
            pgid = None
        finally:
            if p.poll() is None:
                p.send_signal(signal.SIGINT)  # Let Hanu cancel and reap its own tool first.
                try:
                    p.communicate(timeout=4)
                except subprocess.TimeoutExpired:
                    p.kill()
                    p.wait()
            if pgid is not None:
                try:
                    os.killpg(pgid, signal.SIGKILL)
                except ProcessLookupError:
                    pass


def main():
    if len(sys.argv) != 3:
        raise SystemExit('usage: macos_smoke.py HEADLESS TUI')
    headless, tui = map(os.path.realpath, sys.argv[1:])
    with tempfile.TemporaryDirectory(prefix='hanu-darwin-') as tmp:
        # Match the physical path Hanu records (/tmp can be a symlink to /private/tmp).
        root = Path(os.path.realpath(tmp))
        path = os.environ['PATH']
        os.environ.clear()
        os.environ.update(PATH=path, TERM='xterm-256color', LANG='en_US.UTF-8')
        for key in ('HOME', 'XDG_CONFIG_HOME', 'XDG_DATA_HOME', 'XDG_CACHE_HOME', 'XDG_STATE_HOME',
                    'XDG_RUNTIME_DIR', 'TMPDIR'):
            (root / key).mkdir(mode=0o700)
            os.environ[key] = str(root / key)
        user = root / 'XDG_CONFIG_HOME/hanu'
        user.mkdir()
        (user / 'config.json').write_text('{}')  # Without one, a plain start opens setup.
        # Use the shared Gateway/Lab and Terminal only, never weaken Linux setup().
        fx.project, fx.records = root / 'project', root / 'records'
        (fx.project / '.hanu').mkdir(parents=True)
        fx.records.mkdir()
        prerequisites()
        controlling_pty(tui)
        # Run the shared, gateway-free case before starting any server threads.
        from progress import pane_smoke
        pane_smoke()
        fx.exe = headless
        os.environ['HANU_API_KEY'] = 'fixture-only'
        positive()
        interrupt()
        fx.headless_signals()
        fx.exe = tui
        fx.no_terminal()


if __name__ == '__main__':
    main()
