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


def feedback_dir():
    return Path(os.environ['XDG_DATA_HOME']) / 'hanu' / 'feedback'


def project_key():
    return hashlib.sha256(os.path.realpath(fx.project).encode()).hexdigest()


def load_envelopes(stem):
    path = feedback_dir() / f'{stem}.jsonl'
    assert path.is_file(), f'missing feedback log: {path}'
    assert path.stat().st_mode & 0o777 == 0o600, oct(path.stat().st_mode)
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


def fold_by_id(envelopes):
    folded = {}
    for env in envelopes:
        payload = env['payload']
        kind = payload['type']
        if kind == 'feedback':
            folded.setdefault(payload['id'], {
                'feedback': payload,
                'binding': payload['binding'],
                'target': payload['target'],
                'binds': [],
            })
        elif kind == 'bind':
            entry = folded[payload['fb_id']]
            entry['binding'] = payload['status']
            if 'target' in payload:
                entry['target'] = payload['target']
            entry['binds'].append(payload)
    return folded


def unexpected_stderr(stderr):
    return [line for line in stderr.splitlines()
            if line and line != 'warning: API unconfirmed; assuming Responses']


def run_cases():
    # 1. Ordinary run without feedback emits zero feedback_ack events.
    with fx.Lab('fb-ordinary', lambda b, i, c: ([fx.complete(f'r{i}', fx.answer('ok'))], False)) as lab:
        rows = lab.cli('-p', 'ordinary', '--json-events')
        assert not any('feedback_ack' in row for row in rows), rows
        assert [row['result']['turn'] for row in rows if 'result' in row] == [1]

    # 2. Idle feedback, auto ID, host feedback, duplicate idempotency, conflict error, invalid diagnostics.
    with fx.Lab('fb-idle', lambda b, i, c: ([fx.complete(f'r{i}', fx.answer('never'))], False)) as lab:
        lines = [
            json.dumps({'feedback': {'id': 'fb-idle-1', 'rating': 'up', 'kind': 'project', 'note': 'idle ok', 'acceptance': 'accepted'}}),
            json.dumps({'feedback': {'id': 'fb-idle-1', 'rating': 'up', 'kind': 'project', 'note': 'idle ok', 'acceptance': 'accepted'}}),
            json.dumps({'feedback': {'id': 'fb-idle-1', 'rating': 'down', 'kind': 'project', 'note': 'conflict'}}),
            json.dumps({'feedback': {'rating': 'note', 'kind': 'hanu_bug', 'target_type': 'host', 'note': 'host note'}}),
            json.dumps({'feedback': {'rating': 'up', 'SECRET_FIELD': 'SECRET_VALUE'}}),
            json.dumps({'feedback': {'rating': 'up', 'target_type': 'tool_call', 'acceptance': 'accepted'}}),
            json.dumps({'feedback': {'rating': 'up', 'note': 'x' * 1025}}),
        ]
        res = subprocess.run(
            [fx.exe, '--json-events'],
            cwd=fx.project,
            input='\n'.join(lines) + '\n',
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert res.returncode == 0, (res.returncode, res.stderr)
        assert not lab.wires, 'feedback must never trigger a model request'
        assert 'SECRET_VALUE' not in res.stdout and 'SECRET_FIELD' not in res.stdout
        rows = [json.loads(line) for line in res.stdout.splitlines()]
        assert not any('result' in row for row in rows), rows
        acks = [row['feedback_ack'] for row in rows if 'feedback_ack' in row]
        assert len(acks) == 4, acks
        assert acks[0] == {'id': 'fb-idle-1', 'saved': True, 'binding': 'bound', 'deduplicated': False}
        assert acks[1] == {'id': 'fb-idle-1', 'saved': True, 'binding': 'bound', 'deduplicated': True}
        assert acks[2] == {'id': 'fb-idle-1', 'saved': False, 'deduplicated': False, 'error': 'ConflictingSubmissionId'}
        assert acks[3]['id'].startswith('fb-') and acks[3]['saved'] is True and acks[3]['binding'] == 'bound'
        diags = [row['diagnostic'] for row in rows if 'diagnostic' in row]
        assert diags == [
            'InvalidInput at line 5: unknown feedback field',
            'InvalidInput at line 6: acceptance requires task target',
            'InvalidInput at line 7: feedback note too long',
        ], diags
        assert '1 failed' in res.stderr, res.stderr
        proj = fold_by_id(load_envelopes(project_key()))
        assert proj['fb-idle-1']['binding'] == 'bound' and proj['fb-idle-1']['target']['type'] == 'session'
        glob = fold_by_id(load_envelopes('_global'))
        assert glob[acks[3]['id']]['target']['type'] == 'host'

    # 3. Live mid-turn tool feedback (pending -> bound) + explicit node_id feedback after turn.
    release = fx.project / 'release-live-tool'
    if release.exists():
        release.unlink()

    def tool_reply(body, i, conn):
        if i == 1:
            cmd = f'while [ ! -f {shlex.quote(str(release))} ]; do sleep 0.02; done; echo done'
            return [fx.complete('t1', fx.tool('live-c1', cmd))], False
        return [fx.complete('t2', fx.answer('finished'))], False

    with fx.Lab('fb-live', tool_reply, mode='sse') as lab:
        with subprocess.Popen(
            [fx.exe, '--json-events'],
            cwd=fx.project,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        ) as child:
            rows = []
            sent_live = False
            released = False
            sent_after = False

            def collect():
                nonlocal sent_live, released, sent_after
                for line in child.stdout:
                    row = json.loads(line)
                    rows.append(row)
                    if not sent_live and row.get('tool_started') == 'live-c1':
                        sent_live = True
                        child.stdin.write(json.dumps({
                            'feedback': {'id': 'fb-live-1', 'rating': 'down', 'note': 'mid tool'}
                        }) + '\n')
                        child.stdin.flush()
                    elif not released and row.get('feedback_ack', {}).get('id') == 'fb-live-1':
                        released = True
                        release.write_text('go')
                    elif not sent_after and row.get('result', {}).get('turn') == 1:
                        sent_after = True
                        head = row['result']['head']
                        child.stdin.write(json.dumps({
                            'feedback': {'id': 'fb-node-1', 'rating': 'up', 'node_id': head}
                        }) + '\n')
                        child.stdin.write(json.dumps({
                            'feedback': {'id': 'fb-node-bad-acc', 'rating': 'up', 'node_id': head, 'acceptance': 'accepted'}
                        }) + '\n')
                        child.stdin.close()

            reader = threading.Thread(target=collect)
            child.stdin.write('{"user":"run tool"}\n')
            child.stdin.flush()
            reader.start()
            try:
                assert child.wait(timeout=15) == 0, child.stderr.read()
            finally:
                release.write_text('go')
                if child.poll() is None:
                    child.kill()
                    child.wait(timeout=3)
                reader.join(timeout=3)
            assert not reader.is_alive()
            stderr = child.stderr.read()
        assert sent_live and released and sent_after, (sent_live, released, sent_after)
        assert unexpected_stderr(stderr) == [], stderr
        results = [row['result'] for row in rows if 'result' in row]
        assert len(results) == 1 and results[0]['turn'] == 1 and results[0]['stop_reason'] == 'done'
        acks = {row['feedback_ack']['id']: row['feedback_ack'] for row in rows if 'feedback_ack' in row}
        assert acks['fb-live-1'] == {'id': 'fb-live-1', 'saved': True, 'binding': 'pending', 'deduplicated': False}
        assert acks['fb-node-1'] == {'id': 'fb-node-1', 'saved': True, 'binding': 'bound', 'deduplicated': False}
        assert acks['fb-node-bad-acc'] == {'id': 'fb-node-bad-acc', 'saved': False, 'deduplicated': False, 'error': 'AcceptanceRequiresTaskTarget'}
        proj = fold_by_id(load_envelopes(project_key()))
        assert proj['fb-live-1']['binding'] == 'bound'
        assert proj['fb-live-1']['target']['type'] == 'tool_call'
        assert proj['fb-live-1']['target']['call_id'] == 'live-c1'
        assert proj['fb-live-1']['target']['node_id'] is not None
        assert proj['fb-node-1']['binding'] == 'bound'
        assert proj['fb-node-1']['target']['type'] == 'model_turn'
        assert proj['fb-node-1']['target']['node_id'] == results[0]['head']

    # 4. Live feedback during a cancelled turn transitions pending -> unbound.
    with fx.Lab('fb-cancel', lambda b, i, c: ([fx.complete('c1', fx.tool('slow-c1', 'sleep 30'))], False), mode='sse') as lab:
        with subprocess.Popen(
            [fx.exe, '--json-events'],
            cwd=fx.project,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        ) as child:
            rows = []
            sent_fb = False
            sent_cancel = False

            def collect():
                nonlocal sent_fb, sent_cancel
                for line in child.stdout:
                    row = json.loads(line)
                    rows.append(row)
                    if not sent_fb and row.get('tool_started') == 'slow-c1':
                        sent_fb = True
                        child.stdin.write(json.dumps({
                            'feedback': {'id': 'fb-cancel-1', 'rating': 'down', 'note': 'too slow'}
                        }) + '\n')
                        child.stdin.flush()
                    elif not sent_cancel and row.get('feedback_ack', {}).get('id') == 'fb-cancel-1':
                        sent_cancel = True
                        child.stdin.write('{"cancel":true}\n')
                        child.stdin.close()

            reader = threading.Thread(target=collect)
            child.stdin.write('{"user":"wait"}\n')
            child.stdin.flush()
            reader.start()
            try:
                assert child.wait(timeout=15) == 130, child.stderr.read()
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait(timeout=3)
                reader.join(timeout=3)
            assert not reader.is_alive()
            stderr = child.stderr.read()
        assert sent_fb and sent_cancel and unexpected_stderr(stderr) == [], (sent_fb, sent_cancel, stderr)
        results = [row['result'] for row in rows if 'result' in row]
        assert len(results) == 1 and results[0]['stop_reason'] == 'cancelled'
        acks = [row['feedback_ack'] for row in rows if 'feedback_ack' in row]
        assert acks == [{'id': 'fb-cancel-1', 'saved': True, 'binding': 'pending', 'deduplicated': False}], acks
        proj = fold_by_id(load_envelopes(project_key()))
        assert proj['fb-cancel-1']['binding'] == 'unbound'
        assert proj['fb-cancel-1']['binds'][-1]['reason'] == 'cancelled'

    print('PASS: headless JSONL feedback idle, live pending->bound, cancel->unbound, explicit node_id, dedup, conflict and diagnostics', flush=True)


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
