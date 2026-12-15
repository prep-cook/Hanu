"""Headless send boundaries and cancellation against a local Responses peer."""
import json
import os
import pathlib
import subprocess
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, answer, complete, exe, outputs, project, setup, tool


setup()
args = ['--json-events', '-p', 'go']
catalog = project / '.hanu/models.json'
with Lab('unpriced', lambda *_: ([complete('end', answer('ok'))], False)) as lab:
    error, = lab.cli(*args, '--max-cost', '1', '--hard-limits', code=2)
    assert error['start_error']['code'] == 'CostUnenforceable' and not lab.wires
    for name in ('HANU_MAX_TURNS', 'HANU_MAX_COST', 'HANU_TIMEOUT', 'HANU_HARD_LIMITS'):
        bad = subprocess.run([exe, *args], cwd=project, env={**os.environ, name: 'bad'},
                             stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=5)
        assert bad.returncode == 2 and name in bad.stderr
        assert name in json.loads(bad.stdout)['start_error']['message']
    rows = lab.cli(*args, '--max-cost', '1')
    assert not rows[0]['start']['limits']['cost_enforced']
    notice, = [r['limit'] for r in rows if 'limit' in r]
    assert not notice['known'] and rows[-1]['result']['cost_total'] is None

catalog.write_text(json.dumps({'version': 1, 'models': {'fixture': {'price': {'input': 1, 'output': 1}}}}))


def retry(body, i, conn):
    if i == 1:
        return [{'type': 'response.failed', 'status': 500,
                 'response': {'usage': {'input_tokens': 1, 'output_tokens': 2}}}], False
    return [complete(str(i), tool('step' + str(i), 'true'))], False


for mode in ('ws', 'sse'):
    with Lab('turns-' + mode, retry, mode=mode) as lab:
        rows = lab.cli(*args, '--max-turns', '2', '--hard-limits', code=3)
        result = rows[-1]['result']
        assert len(lab.wires) == 3 and result['stop_reason'] == 'turn_limit', result
        assert result['status'] == 'blocked' and result['cost_microusd'] == 29
        assert (result['cost_own'], result['cost_children'], result['cost_total']) == (29, 0, 29)
    with Lab('cost-' + mode, retry, mode=mode) as lab:
        rows = lab.cli(*args, '--max-cost', '0.000003', '--hard-limits', code=3)
        assert len(lab.wires) == 1 and rows[-1]['result']['stop_reason'] == 'cost_limit'
    with Lab('drop-' + mode, lambda *_: ([], True), mode=mode) as lab:
        rows = lab.cli(*args, '--max-cost', '1', '--hard-limits', code=3)
        assert len(lab.wires) == 1 and rows[-1]['result']['cost_total'] is None
        assert rows[-1]['result']['stop_reason'] == 'cost_limit'


def tools(body, i, conn):
    if i == 1:
        return [complete('one', tool('a', 'true'), tool('b', 'true'))], False
    return [complete(str(i), tool('c', 'true') if i == 2 else answer('ok'))], False


with Lab('notice', tools) as lab:
    rows = lab.cli(*args, '--max-cost', '0.000013')
    assert rows[-1]['result']['stop_reason'] == 'cost_limit'
    first, last, after = [r['output'] for _, body in lab.wires for r in outputs(body)]
    assert '[host:' not in first + after
    assert last.endswith('[host: cost limit $0.000013 reached. Finishing may be cheaper than restarting; decide whether to wrap up or continue.]'), last
    event, = [r['limit'] for r in rows if 'limit' in r]
    assert (event['cost_own'], event['cost_children'], event['cost_total']) == (13, 0, 13)

with Lab('timeout', lambda *_: ([complete('one', tool('sleep', 'echo $$ > group; exec sleep 60'))], False)) as lab:
    rows = lab.cli(*args, '--timeout', '1s', '--hard-limits', timeout=8, code=124)
    result, = [r['result'] for r in rows if 'result' in r]
    assert result['status'] == 'cancelled' and result['stop_reason'] == 'timeout' and len(lab.wires) == 1
    pgid = int((project / 'group').read_text())
    try:
        os.killpg(pgid, 0)
    except ProcessLookupError:
        pass
    else:
        raise AssertionError(f'process group {pgid} survived cancellation')

with Lab('idle', lambda *_: ([], True)) as lab:
    with subprocess.Popen([exe, '--json-events', '--timeout', '1s', '--hard-limits'], cwd=project,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as proc:
        try:
            assert proc.wait(timeout=6) == 124
            rows = [json.loads(line) for line in proc.stdout]
            assert rows[-1]['limit']['idle'] and not any('result' in r for r in rows)
        finally:
            if proc.poll() is None:
                proc.kill()
print('PASS: attempt charging, soft notice, hard limits and deadline')
