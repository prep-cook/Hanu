"""A Bash-launched agent gets a separate credential for one generation."""
import os
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Gateway, Lab, answer, complete, outputs, setup, tool, users


class WorkerGateway(Gateway):
    def guard(self):
        assert self.path == '/v1/responses'

    def exchange(self, body, ws, conn):
        key = 'worker-fixture' if body['model'] == 'worker' else 'fixture-only'
        assert self.headers.get_all('Authorization') == ['Bearer ' + key]
        return super().exchange(body, ws, conn)


# Check names and values locally. Never return the environment to the model.
clean = '''python3 -c 'import os; assert not {"HANU_API_KEY", "SOURCE"}.intersection(os.environ); assert "fixture-only" not in os.environ.values()' '''
skip = '''[[ -z ${HANU_WORKER_KEY+x}${HANU_API_KEY_ENV+x} ]] || exit 1
out=$(hanu -p nested 2>&1); [[ $? == 77 && $out == SKIP:* ]] && echo skipped'''


def reply(body, i, conn):
    if i == 1:
        assert users(body) == ['parent']
        item = tool('delegate', clean + '&& hanu agent --model worker -p child', timeout=10)
    elif i == 2:
        assert body['model'] == 'worker' and users(body) == ['child']
        item = tool('depth', clean + '|| exit 1\n' + skip, timeout=5)
    elif i == 3:
        assert body['model'] == 'worker' and 'skipped' in outputs(body)[-1]['output']
        item = answer('child-finished')
    else:
        assert i == 4 and body['model'] == 'fixture' and 'child-finished' in outputs(body)[-1]['output']
        item = answer('done')
    return [complete(str(i), item)], False


setup()
with Lab('worker', reply, mode='sse', retry={'enabled': False}) as lab:
    lab.srv.RequestHandlerClass = WorkerGateway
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
    rows = lab.cli(*args)
    assert len(lab.wires) == 4 and rows[-1]['result']['stop_reason'] == 'done'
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
