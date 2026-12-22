"""A Bash-launched agent gets a separate credential for one generation."""
import json
import os
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Gateway, Lab, answer, complete, outputs, project, setup, tool, users


class WorkerGateway(Gateway):
    def guard(self):
        assert self.path == '/v1/responses'

    def exchange(self, body, ws, conn):
        key = 'worker-fixture' if body['model'] == 'worker' else 'fixture-only'
        if 'HANU_EXTRA_HEADERS' in os.environ:
            expected = None if body['model'] == 'worker' else 'private-proxy'
            assert self.headers.get('x-route') == expected
        assert self.headers.get_all('Authorization') == ['Bearer ' + key]
        return super().exchange(body, ws, conn)


# Check names and values locally. Never return the environment to the model.
clean = '''python3 -c 'import os; assert not {"HANU_API_KEY", "HANU_EXTRA_HEADERS", "SOURCE"}.intersection(os.environ); assert "fixture-"+"only" not in os.environ.values()' '''
skip = '''[[ -z ${HANU_WORKER_KEY+x}${HANU_API_KEY_ENV+x} ]] || exit 1
out=$(hanu -p nested 2>&1); [[ $? == 77 && $out == SKIP:* ]] && echo skipped'''


def reply(body, i, conn):
    if i == 1:
        assert users(body) == ['parent']
        item = tool('delegate', clean + '''&& [[ $HANU_MAX_COST == 0.000026 && $HANU_MAX_TURNS == 0 ]] &&
            hanu agent --model worker -p child 2>/dev/null &&
            hanu usage --agents -f json -c cost | python3 -c 'import json, sys; assert [x["cost"] for x in json.load(sys.stdin)] == [26, 26]' && echo reported''', timeout=10)
    elif i == 2:
        assert body['model'] == 'worker' and users(body) == ['child']
        item = tool('depth', clean + '|| exit 1\n' + skip, timeout=5)
    elif i == 3:
        assert body['model'] == 'worker' and 'skipped' in outputs(body)[-1]['output']
        assert '[host: turn limit 0 reached.' in outputs(body)[-1]['output']
        item = answer('child-finished')
    else:
        assert i == 4 and body['model'] == 'fixture' and 'child-finished' in outputs(body)[-1]['output']
        receipt = outputs(body)[-1]['output']
        assert 'reported' in receipt and 'Includes workers.' in receipt
        assert receipt.count('cost=') == 1 and 'cost=$0.000039/$0.000039' in receipt
        assert 'children_cost' not in receipt and 'child_run' not in receipt
        item = answer('done')
    return [complete(str(i), item)], False


setup()
price = {'price': {'input': 1, 'output': 1}}
(pathlib.Path(os.environ['XDG_CONFIG_HOME']) / 'hanu/models.json').write_text(json.dumps({'version': 1, 'models': {'fixture': price, 'worker': price}}))
with Lab('worker', reply, mode='sse', retry={'enabled': False}) as lab:
    lab.srv.RequestHandlerClass = WorkerGateway
    path = pathlib.Path.home() / '.config/hanu/credentials'
    path.parent.mkdir(parents=True, exist_ok=True)
    record = dict(api='responses', base=lab.base_url, key=os.environ.pop('HANU_API_KEY'))
    path.write_text(json.dumps(dict(version=1, providers=dict(responses=record))))
    path.chmod(0o600)
    os.environ['HANU_EXTRA_HEADERS'] = '{"x-route":"private-proxy"}'
    os.environ['HANU_WORKER_API_KEY_ENV'] = 'SOURCE'
    args = ['--json-events', '-p', 'parent']
    for value in (None, '', 'fixture-only'):
        if value is not None:
            os.environ['SOURCE'] = value
        bad, = lab.cli(*args, code=1)
        message = 'worker key equals the parent key' if value else 'worker key is unset or empty'
        assert bad == {'start_error': {'schema': 2, 'code': 'InvalidConfig', 'message': message}}
        assert not lab.wires
    os.environ['SOURCE'] = 'worker-fixture'
    rows = lab.cli(*args, '--max-turns', '1', '--max-cost', '0.000039')
    result = rows[-1]['result']
    assert len(lab.wires) == 4 and result['stop_reason'] == 'cost_limit'
    assert (result['cost_own'], result['cost_children'], result['cost_total']) == (26, 26, 52)
    event, = [r['limit'] for r in rows if r.get('limit', {}).get('kind') == 'cost']
    assert (event['cost_own'], event['cost_children'], event['cost_total']) == (13, 26, 39)
    usage, = lab.cli('usage', '--agents', rows[0]['start']['session_id'], '-f', 'json')
    worker, total = usage
    assert worker['model'] == 'worker' and worker['state'] == 'exited' and worker['turns'] == 2
    assert total['run'] == 'total' and worker['cost'] == total['cost'] == 26
    assert json.loads(pathlib.Path(result['handoff']['json']).read_text())['usage']['children_cost_microusd'] == 26
    for name, zero in [('HANU_MAX_COST', '0'), ('HANU_MAX_TURNS', '0'), ('HANU_TIMEOUT', '0s')]:
        os.environ[name] = zero
        error, = lab.cli(*args, '--hard-limits', code=3)
        assert error['start_error']['code'] == 'BudgetExhausted' and len(lab.wires) == 4
        del os.environ[name]
    del os.environ['HANU_EXTRA_HEADERS']
    os.environ['HANU_API_KEY'] = record['key']
    path.unlink()
    for artifact in pathlib.Path('/tmp/data').rglob('*'):
        if artifact.is_file():
            data = artifact.read_bytes()
            assert b'private-proxy' not in data and b'fixture-only' not in data


def hard(body, i, conn):
    if i == 1:
        item = tool('worker', '[[ $HANU_HARD_LIMITS == 1 ]] && hanu agent --model worker -p child', timeout=10)
    else:
        assert i == 2 and body['model'] == 'worker'
        item = answer('paid')
    return [complete(str(i), item)], False


with Lab('hard-worker', hard, mode='sse', retry={'enabled': False}) as lab:
    lab.srv.RequestHandlerClass = WorkerGateway
    rows = lab.cli(*args, '--max-cost', '0.000026', '--hard-limits', code=3)
    result = rows[-1]['result']
    assert len(lab.wires) == 2 and result['stop_reason'] == 'cost_limit'
    assert (result['cost_own'], result['cost_children'], result['cost_total']) == (13, 13, 26)
    del os.environ['HANU_WORKER_API_KEY_ENV'], os.environ['SOURCE']


def without_key(body, i, conn):
    if i == 1:
        return [complete('one', tool('skip', clean + '|| exit 1\n' + skip, timeout=5))], False
    assert i == 2 and 'skipped' in outputs(body)[-1]['output']
    return [complete('two', answer('done'))], False


with Lab('no-worker', without_key, mode='sse', retry={'enabled': False}) as lab:
    lab.cli(*args)
    assert len(lab.wires) == 2
print('PASS separate worker Bearer, no parent in Bash, no pass-down, missing key skips')
