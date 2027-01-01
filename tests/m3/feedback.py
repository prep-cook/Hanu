"""Headless JSONL feedback input, live pending->bound/unbound binding, dedup, and flush."""
import hashlib
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import threading

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fixture as fx


def project_key():
    return hashlib.sha256(os.path.realpath(fx.project).encode()).hexdigest()


def load_envelopes(stem):
    path = Path(os.environ['XDG_DATA_HOME']) / 'hanu' / 'feedback' / f'{stem}.jsonl'
    assert path.is_file() and path.stat().st_mode & 0o777 == 0o600, (path, oct(path.stat().st_mode) if path.exists() else None)
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


def fold_by_id(envelopes):
    folded = {}
    for env in envelopes:
        p = env['payload']
        if p['type'] == 'feedback':
            folded.setdefault(p['id'], {'feedback': p, 'binding': p['binding'], 'target': p['target'], 'binds': []})
        elif p['type'] == 'bind':
            entry = folded[p['fb_id']]
            entry['binding'] = p['status']
            if 'target' in p:
                entry['target'] = p['target']
            entry['binds'].append(p)
    return folded


def unexpected_stderr(stderr):
    return [line for line in stderr.splitlines()
            if line and line != 'warning: API unconfirmed; assuming Responses']


def _stream_json(initial, on_row, *, code=0, on_finally=None):
    with subprocess.Popen(
        [fx.exe, '--json-events'], cwd=fx.project,
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    ) as child:
        rows = []

        def collect():
            for line in child.stdout:
                row = json.loads(line)
                rows.append(row)
                on_row(row, child.stdin)

        reader = threading.Thread(target=collect)
        child.stdin.write(initial + '\n')
        child.stdin.flush()
        reader.start()
        try:
            rc = child.wait(timeout=15)
            assert rc == code, (rc, code, child.stderr.read())
        finally:
            if on_finally is not None:
                on_finally()
            if child.poll() is None:
                child.kill()
                child.wait(timeout=3)
            reader.join(timeout=3)
        assert not reader.is_alive()
        return rows, child.stderr.read()


def run_cases():
    # 1. Ordinary run without feedback emits zero feedback_ack events.
    with fx.Lab('fb-ordinary', lambda b, i, c: ([fx.complete(f'r{i}', fx.answer('ok'))], False)) as lab:
        rows = lab.cli('-p', 'ordinary', '--json-events')
        assert not any('feedback_ack' in row for row in rows) and [row['result']['turn'] for row in rows if 'result' in row] == [1]

    # 2. Idle feedback: bound, dup/conflict, host auto-ID, and invalid secret non-echo.
    with fx.Lab('fb-idle', lambda b, i, c: ([fx.complete(f'r{i}', fx.answer('never'))], False)) as lab:
        lines = [
            json.dumps({'feedback': {'id': 'fb-idle-1', 'rating': 'up', 'kind': 'project', 'note': 'idle ok', 'acceptance': 'accepted'}}),
            json.dumps({'feedback': {'id': 'fb-idle-1', 'rating': 'up', 'kind': 'project', 'note': 'idle ok', 'acceptance': 'accepted'}}),
            json.dumps({'feedback': {'id': 'fb-idle-1', 'rating': 'down', 'kind': 'project', 'note': 'conflict'}}),
            json.dumps({'feedback': {'rating': 'note', 'kind': 'hanu_bug', 'target_type': 'host', 'note': 'host note'}}),
            json.dumps({'feedback': {'rating': 'up', 'SECRET_FIELD': 'SECRET_VALUE'}}),
        ]
        res = subprocess.run([fx.exe, '--json-events'], cwd=fx.project, input='\n'.join(lines) + '\n',
                             capture_output=True, text=True, timeout=15)
        assert res.returncode == 0 and not lab.wires, (res.returncode, res.stderr, lab.wires)
        assert 'SECRET_VALUE' not in res.stdout and 'SECRET_FIELD' not in res.stdout
        rows = [json.loads(line) for line in res.stdout.splitlines()]
        assert not any('result' in row for row in rows), rows
        acks = [row['feedback_ack'] for row in rows if 'feedback_ack' in row]
        assert len(acks) == 4 and acks[:3] == [
            {'id': 'fb-idle-1', 'saved': True, 'binding': 'bound', 'deduplicated': False},
            {'id': 'fb-idle-1', 'saved': True, 'binding': 'bound', 'deduplicated': True},
            {'id': 'fb-idle-1', 'saved': False, 'deduplicated': False, 'error': 'ConflictingSubmissionId'},
        ], acks
        assert acks[3]['id'].startswith('fb-') and acks[3]['saved'] is True and acks[3]['binding'] == 'bound'
        assert [row['diagnostic'] for row in rows if 'diagnostic' in row] == ['InvalidInput at line 5: unknown feedback field']
        assert '1 failed' in res.stderr, res.stderr
        proj = fold_by_id(load_envelopes(project_key()))
        assert proj['fb-idle-1']['binding'] == 'bound' and proj['fb-idle-1']['target']['type'] == 'session'
        assert fold_by_id(load_envelopes('_global'))[acks[3]['id']]['target']['type'] == 'host'

    # 3. Live mid-turn tool feedback (pending -> bound) + explicit node_id feedback after turn.
    release = fx.project / 'release-live-tool'
    release.unlink(missing_ok=True)

    def tool_reply(body, i, conn):
        if i == 1:
            cmd = f'while [ ! -f {shlex.quote(str(release))} ]; do sleep 0.02; done; echo done'
            return [fx.complete('t1', fx.tool('live-c1', cmd))], False
        return [fx.complete('t2', fx.answer('finished'))], False

    sent_live = released = sent_after = False

    def on_live(row, stdin):
        nonlocal sent_live, released, sent_after
        if not sent_live and row.get('tool_started') == 'live-c1':
            sent_live = True
            stdin.write(json.dumps({'feedback': {'id': 'fb-live-1', 'rating': 'down', 'note': 'mid tool'}}) + '\n')
            stdin.flush()
        elif not released and row.get('feedback_ack', {}).get('id') == 'fb-live-1':
            released = True
            release.write_text('go')
        elif not sent_after and row.get('result', {}).get('turn') == 1:
            sent_after = True
            stdin.write(json.dumps({'feedback': {'id': 'fb-node-1', 'rating': 'up', 'node_id': row['result']['head']}}) + '\n')
            stdin.flush()
        elif row.get('feedback_ack', {}).get('id') == 'fb-node-1':
            # The idle controller delivered it without another line. Now end the input right after one.
            stdin.write(json.dumps({'feedback': {'id': 'fb-eof', 'rating': 'up', 'target_type': 'host'}}) + '\n')
            stdin.close()

    with fx.Lab('fb-live', tool_reply, mode='sse'):
        rows, stderr = _stream_json('{"user":"run tool"}', on_live, on_finally=lambda: release.write_text('go'))
    assert sent_live and released and sent_after and unexpected_stderr(stderr) == [], (sent_live, released, sent_after, stderr)
    results = [row['result'] for row in rows if 'result' in row]
    assert len(results) == 1 and results[0]['turn'] == 1 and results[0]['stop_reason'] == 'done'
    acks = {row['feedback_ack']['id']: row['feedback_ack'] for row in rows if 'feedback_ack' in row}
    assert acks == {
        'fb-live-1': {'id': 'fb-live-1', 'saved': True, 'binding': 'pending', 'deduplicated': False},
        'fb-node-1': {'id': 'fb-node-1', 'saved': True, 'binding': 'bound', 'deduplicated': False},
        'fb-eof': {'id': 'fb-eof', 'saved': True, 'binding': 'bound', 'deduplicated': False},
    }, acks
    proj = fold_by_id(load_envelopes(project_key()))
    assert proj['fb-live-1']['binding'] == 'bound' and proj['fb-live-1']['target']['type'] == 'tool_call'
    assert proj['fb-live-1']['target']['call_id'] == 'live-c1' and proj['fb-live-1']['target']['node_id'] is not None
    assert proj['fb-node-1']['binding'] == 'bound' and proj['fb-node-1']['target']['type'] == 'model_turn'
    assert proj['fb-node-1']['target']['node_id'] == results[0]['head']

    # 4. Live feedback during a cancelled turn binds to the cancelled call, which stays in the history.
    sent_fb = sent_cancel = False

    def on_cancel(row, stdin):
        nonlocal sent_fb, sent_cancel
        if not sent_fb and row.get('tool_started') == 'slow-c1':
            sent_fb = True
            stdin.write(json.dumps({'feedback': {'id': 'fb-cancel-1', 'rating': 'down', 'note': 'too slow'}}) + '\n')
            stdin.flush()
        elif not sent_cancel and row.get('feedback_ack', {}).get('id') == 'fb-cancel-1':
            sent_cancel = True
            stdin.write('{"cancel":true}\n')
            stdin.close()

    with fx.Lab('fb-cancel', lambda b, i, c: ([fx.complete('c1', fx.tool('slow-c1', 'sleep 30'))], False), mode='sse'):
        rows, stderr = _stream_json('{"user":"wait"}', on_cancel, code=130)
    assert sent_fb and sent_cancel and unexpected_stderr(stderr) == [], (sent_fb, sent_cancel, stderr)
    assert [row['result']['stop_reason'] for row in rows if 'result' in row] == ['cancelled']
    assert [row['feedback_ack'] for row in rows if 'feedback_ack' in row] == [
        {'id': 'fb-cancel-1', 'saved': True, 'binding': 'pending', 'deduplicated': False}
    ]
    proj = fold_by_id(load_envelopes(project_key()))
    assert proj['fb-cancel-1']['binding'] == 'bound' and proj['fb-cancel-1']['target']['call_id'] == 'slow-c1'

    print('PASS: headless JSONL feedback idle, live pending->bound, cancel->bound, explicit node_id, dedup, conflict and diagnostics', flush=True)


def main():
    if len(sys.argv) == 1:
        fx.setup()
        run_cases()
        return
    if len(sys.argv) != 2:
        raise SystemExit('usage: feedback.py [HANU_BINARY]')
    exe = os.path.realpath(sys.argv[1])
    with tempfile.TemporaryDirectory(prefix='hanu-fb-') as tmp:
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
        (user / 'config.json').write_text('{}')
        fx.exe = exe
        fx.project, fx.records = root / 'project', root / 'records'
        (fx.project / '.hanu').mkdir(parents=True)
        fx.records.mkdir()
        os.environ['HANU_API_KEY'] = 'fixture-only'
        run_cases()


if __name__ == '__main__':
    main()
