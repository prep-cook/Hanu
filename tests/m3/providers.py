"""Loopback gateways. Reject the other gateway's key, headers or model on every request."""
import json, os, pathlib, subprocess, sys
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from settings import close, see
from config_connection import KEY, DOWN, HOME, REVIEW, UP, keys, paste
from fixture import Gateway, Lab, Terminal, answer, complete, exe, outputs, project, setup, tool, users, wait


class Strict(Gateway):
    def guard(self):
        lab = self.server.env
        lab.seen.append(self.path)
        assert self.headers.get_all('Authorization') == ['Bearer ' + lab.key]
        assert self.headers.get_all('X-Route') == [lab.route]
        assert 'X-Other' not in self.headers
        assert self.path in ('/v1/responses', '/v1/models', '/v1/models/x')

    def exchange(self, body, ws, conn):
        assert body['model'] == self.server.env.model, body['model']
        return super().exchange(body, ws, conn)


def reply(body, i, conn):
    return [complete('r' + str(i), answer('received'))], False


def cli(*args, code=0, **env):
    r = subprocess.run([exe, *args], cwd=project, env=dict(os.environ, **env), stdin=subprocess.DEVNULL,
                       capture_output=True, text=True, timeout=15)
    assert r.returncode == code, (args, r.returncode, r.stderr, r.stdout[:300])
    for secret in ('flat-token', 'red-token', 'blue-token', 'blue-header', 'red-header'):
        assert secret not in r.stderr + r.stdout
    return r.stdout if not code else r.stderr + r.stdout


def install(lab, color):
    lab.srv.RequestHandlerClass = Strict
    lab.model, lab.seen = 'x', []
    lab.route, lab.key = color + '-header', color + '-token'
    lab.catalog = dict(data=[dict(id='x', object='model')])
    var = color.upper() + '_KEY'
    os.environ[var] = lab.key
    return dict(base_url=lab.base_url, api_key_env=var, transport='sse', extra_headers={'X-Route': lab.route})


setup()
user = pathlib.Path(os.environ['XDG_CONFIG_HOME']) / 'hanu'
config = user / 'config.json'
repo = project / '.hanu/config.json'
price = dict(input=1, output=1)
with Lab('red', reply) as red, Lab('blue', reply) as blue:
    providers = dict(local=install(blue, 'blue'), other=install(red, 'red'))
    cfg = dict(base_url=red.base_url, api_key_env='FLAT_KEY', transport='sse', extra_headers={'X-Route': red.route},
               model='local/x', providers=providers, retry=dict(enabled=False))
    os.environ['FLAT_KEY'] = red.key
    config.write_text(json.dumps(cfg))
    repo.write_text('{}')
    models = {'x': dict(api='responses', efforts=['low', 'high'], default_effort='low', context_window=8000, price=price),
              'other/x': dict(price=price), 'vendor/x': dict(api='responses')}
    (user/'models.json').write_text(json.dumps(dict(version=1, models=models)))
    status = cli('status')
    assert 'Provider: local' in status and 'env BLUE_KEY' in status and 'Effort: low' in status, status
    assert 'CostUnenforceable' in cli('--hard-limits', '--max-cost', '1', '-p', 'no', code=2)
    assert 'received' in cli('--session-id', 'first', '--effort', 'high', '-p', 'go')
    assert blue.wires[-1][1]['reasoning']['effort'] == 'high'
    assert 'received' in cli('--model', 'other/x', '-p', 'red', '--hard-limits', '--max-cost', '1')
    assert 'received' in cli('-p', 'env', HANU_MODEL='other/x')
    assert 'PASS' in cli('probe', '--model', 'local/x', HANU_BASE_URL=red.base_url, HANU_API_KEY_ENV='RED_KEY',
                         HANU_EXTRA_HEADERS='{"X-Other":"red-header"}')
    repo.write_text(json.dumps(dict(model='local/x')))
    for name, lab in [('local', blue), ('other', red)]:
        ref = name + '/x'
        assert 'PASS' in cli('probe', '--model', ref, '--api-key-env', 'FLAT_KEY',
                             '--extra-headers', '{"X-Other":"ignored"}', HANU_MODEL='vendor/x')
        assert 'received' in cli('--model', ref, '-p', 'mixed', HANU_MODEL='vendor/x',
                                 HANU_API_KEY_ENV='FLAT_KEY', HANU_EXTRA_HEADERS='{"X-Other":"ignored"}')
        out = json.loads(cli('model', 'list', '--refresh', '-f', 'json', HANU_MODEL=name + '/x'))
        assert any(m['id'] == name + '/x' and m['availability'] == 'listed' for m in out['models']), out
        show = json.loads(cli('model', 'show', name + '/x', '--refresh', '-f', 'json'))['models'][0]
        assert show['context_window'] == 8000 and show.get('price') == (price if name == 'other' else None), show
        assert lab.seen[-2:] == ['/v1/models', '/v1/models/x']
    with Terminal('named-picker', []) as t:
        os.write(t.fd, b'/model\r')
        see(t, 'Switch model')
        os.write(t.fd, b'\t')
        see(t, 'Conversation preserved')
        os.write(t.fd, b'q')
        see(t, 'Message Hanu')
    red.model = 'vendor/x'
    assert 'received' in cli('--model', 'vendor/x', '-p', 'slash')
    red.model = 'x'
    before = len(red.seen), len(blue.seen)
    assert '--base-url' in cli('--base-url', red.base_url, '-p', 'no', code=2)
    for change in [dict(providers={}), dict(providers=providers), dict(model='other/x')]:
        repo.write_text(json.dumps(change))
        cli('-p', 'no', code=1)
    repo.write_text('{}')
    for args, env in [((), dict(HANU_API_KEY_ENV='BLUE_KEY')), (('--api-key-env', 'BLUE_KEY'), {})]:
        error = cli('--model', 'x', *args, '-p', 'no', code=1, **env)
        assert all(part in error for part in ('BLUE_KEY', 'local', 'flat gateway', 'different')), error
    for overrides in [dict(HANU_EXTRA_HEADERS='{"X-Other":"blue-header"}'),
                      dict(HANU_AA_API_KEY_ENV='BLUE_KEY'), dict(HANU_WORKER_API_KEY_ENV='BLUE_KEY')]:
        cli('--model', 'x', '-p', 'no', code=1, **overrides)
    for args in [('probe', '--model', 'x'), ('model', 'list', '--refresh'), ('model', 'show', 'x', '--refresh')]:
        cli(*args, code=1, HANU_MODEL='x', HANU_API_KEY_ENV='BLUE_KEY')
    cli('--model', 'x', '--extra-headers', '{"X-Other":"blue-token"}', '-p', 'no', code=1)
    assert before == (len(red.seen), len(blue.seen))
    print('PASS provider selection, prices, probe, catalog, project and environment isolation', flush=True)

    for var in ('HANU_API_KEY', 'FLAT_KEY', 'MCP_ROUTE'):
        bad = dict(cfg, providers=dict(local=dict(providers['local'], api_key_env=var)))
        if var == 'HANU_API_KEY':
            del bad['api_key_env']
        config.write_text(json.dumps(bad))
        error = cli('status', code=1)
        assert all(part in error for part in ('local', var, 'different')), error
    config.write_text(json.dumps(cfg))

    for model in ('y', 'vendor/y'):
        repo.write_text(json.dumps(dict(model=model, reasoning_effort='high')))
        status = cli('status')
        assert 'Model: local/' + model in status and 'Effort: high' in status, status
        blue.model = model
        assert 'received' in cli('-p', 'project')
        config.write_text(json.dumps(dict(cfg, model='x')))
        assert 'Model: ' + model in cli('status')
        config.write_text(json.dumps(cfg))
    blue.model = 'x'
    repo.write_text('{}')

    short = dict(providers['local'], extra_headers={'X-Level': '1'})
    config.write_text(json.dumps(dict(cfg, providers=dict(local=short))))
    assert 'received' in cli('--model', 'x', '-p', 'headers', HANU_EXTRA_HEADERS='{"X-Route":"red-header","X-Run":"run-12"}')
    cli('--model', 'x', '-p', 'no', code=1, HANU_EXTRA_HEADERS='{"X-Run":"1"}')
    cli('--model', 'x', '-p', 'no', code=1, HANU_EXTRA_HEADERS='{"X-Run":"prefix-blue-token"}')
    config.write_text(json.dumps(cfg))

    credentials = pathlib.Path.home() / '.config/hanu/credentials'
    credentials.parent.mkdir(parents=True, exist_ok=True)
    saved = {'local/': dict(api='responses', base=blue.base_url, key=blue.key),
             'responses': dict(api='responses', base=red.base_url, key=red.key)}
    credentials.write_text(json.dumps(dict(version=1, providers=saved)))
    credentials.chmod(0o600)
    config.write_text(json.dumps(dict(cfg, providers=dict(providers, responses=providers['local']))))
    assert 'BLUE_KEY' in cli('--model', 'responses/x', '-p', 'no', BLUE_KEY='', code=77)
    saved['responses/'] = saved['local/']
    credentials.write_text(json.dumps(dict(version=1, providers=saved)))
    assert 'received' in cli('--model', 'responses/x', '-p', 'collision', BLUE_KEY='')
    config.write_text(json.dumps(cfg))
    assert 'saved (local)' in cli('status', BLUE_KEY='')
    assert 'received' in cli('-p', 'saved', BLUE_KEY='')
    assert 'received' in cli('--model', 'x', '-p', 'flat saved', FLAT_KEY='')
    before = len(red.seen), len(blue.seen)
    alias = dict(providers['local'], base_url=red.base_url)
    config.write_text(json.dumps(dict(cfg, providers=dict(providers, local=alias))))
    assert 'BLUE_KEY' in cli('-p', 'no', BLUE_KEY='', code=77)
    config.write_text(json.dumps(cfg))
    # The user catalog and request agree, but the saved record has the wrong API.
    saved['local/'] = dict(saved['local/'], api='messages')
    credentials.write_text(json.dumps(dict(version=1, providers=saved)))
    assert 'BLUE_KEY' in cli('-p', 'no', BLUE_KEY='', code=77)
    assert 'saved (Responses)' in cli('status', '--model', 'x', FLAT_KEY='')
    saved['local/']['api'] = 'responses'
    credentials.write_text(json.dumps(dict(version=1, providers=saved)))
    overlay = project / '.hanu/models.json'
    overlay.write_text(json.dumps(dict(version=1, models={'local/x': dict(api='messages')})))
    assert 'BLUE_KEY' in cli('-p', 'no', BLUE_KEY='', code=77)
    overlay.unlink()
    assert before == (len(red.seen), len(blue.seen))
    # Review the new destination before replacing a key bound to another base.
    saved['local/'] = dict(saved['local/'], base=red.base_url)
    credentials.write_text(json.dumps(dict(version=1, providers=saved)))
    with Terminal('review-base', []) as t:
        keys(t, b'/config\r' + KEY + b'\r]]' + DOWN + paste(blue.key.encode()) + b'\r' + REVIEW, 'Replace')
        see(t, blue.base_url)
        see(t, 'local (Responses)')
        assert json.loads(credentials.read_bytes())['providers'] == saved
        keys(t, b'\r', 'Restart now')
        assert blue.key.encode() not in t.raw
        close(t)
    saved['local/']['base'] = blue.base_url
    assert json.loads(credentials.read_bytes())['providers'] == saved
    assert 'received' in cli('-p', 'replaced', BLUE_KEY='')
    print('PASS saved keys bind name, base and trusted API; replacing a key requires review', flush=True)

    class Delegated(Strict):
        def guard(self):
            if self.headers.get('Authorization') == 'Bearer child-token':
                assert self.server.env is red and self.headers.get_all('X-Route') == [red.route]
                assert 'X-Other' not in self.headers
                return
            super().guard()

    def delegate(body, i, conn):
        msg = users(body)[-1]
        if msg.startswith('child'):
            item = answer(msg + '-done')
        elif not outputs(body):
            cmd = 'bash verify ' + msg
            if msg == 'background':
                cmd = "hanu task watch --timeout-s 15 -- '" + cmd + "'"
            item = tool('delegate' + str(i), cmd, timeout=15)
        else:
            item = answer('done')
        return [complete('r' + str(i), item)], False

    (project/'verify').write_text('''set -eu
for name in RED_KEY BLUE_KEY FLAT_KEY OVERRIDE_KEY HANU_API_KEY SOURCE HANU_EXTRA_HEADERS; do
    [[ ! -v $name ]] || exit 1
done
if [[ $1 == flat ]]; then
    [[ $HANU_BASE_URL == "''' + red.base_url + '''" && $HANU_API_KEY_ENV == HANU_WORKER_KEY ]]
    # Keep the model flat so only the delegated base check can reject this change.
    if hanu status --model x --base-url "$HANU_BASE_URL/other" > wrong.out 2>&1; then exit 1; fi
    grep -q 'drop --base-url' wrong.out
    if hanu agent --model local/x -p wrong > wrong.out 2>&1; then exit 1; fi
    grep -q 'local.*--model' wrong.out
    if hanu agent --model other/x -p wrong; then exit 1; fi
    hanu agent -p childflat > flat.out
    grep -q childflat-done flat.out
else
    [[ ! -v HANU_WORKER_KEY && ! -v HANU_API_KEY_ENV ]]
    hanu agent -p child > $1.out 2>&1 || status=$?
    [[ $status == 77 ]]
    if [[ $1 == absent || $1 == unset ]]; then
        grep -q 'no gateway request sent' $1.out
        if grep -q 'worker keys are for the flat gateway only' $1.out; then exit 1; fi
    else
        grep -q 'worker keys are for the flat gateway only' $1.out
    fi
fi
touch $1.ok
''')
    assert 'received' in cli('-p', 'ignore missing worker key', HANU_WORKER_API_KEY_ENV='ABSENT')
    blue.reply = red.reply = delegate
    for prompt, env in [('absent', {}), ('unset', dict(HANU_WORKER_API_KEY_ENV='ABSENT'))]:
        assert 'done' in cli('-p', prompt, **env)
        assert (project/(prompt + '.ok')).exists()
    os.environ.update(HANU_WORKER_API_KEY_ENV='SOURCE', SOURCE='child-token')
    config.write_text(json.dumps(dict(cfg, model='other/x')))
    assert 'done' in cli('--model', 'local/x', '-p', 'foreground', HANU_API_KEY_ENV='OVERRIDE_KEY', OVERRIDE_KEY='override-token')
    assert (project/'foreground.ok').exists()
    with Terminal('background', ['advisor', '--model', 'local/x']) as t:
        t.submit('background')
        wait(lambda: (project/'background.ok').exists(), 'background child and environment')
    blue.reply = reply
    red.srv.RequestHandlerClass = Delegated
    for model, prompt in [('other/x', 'named'), ('x', 'flat')]:
        start = len(red.wires)
        assert 'done' in cli('--model', model, '-p', prompt)
        assert (project/(prompt + '.ok')).exists()
        assert len(red.wires) - start == (3 if prompt == 'flat' else 2)
    del os.environ['HANU_WORKER_API_KEY_ENV'], os.environ['SOURCE']
    red.reply = reply
    print('PASS only flat parents delegate a worker key, and only to the flat gateway', flush=True)

    def send(*args, provider='local', effort='high', lab=blue, **env):
        n = len(lab.wires)
        raw = cli(*args, '-p', 'resume', '--json-events', **env)
        start = json.loads(raw.splitlines()[0])['start']
        assert (start['model'], start['effort']) == (provider + '/x', effort), start
        assert len(lab.wires) == n + 1 and lab.wires[-1][1]['reasoning']['effort'] == effort
        return start['session_id']

    send('--resume', 'first', HANU_MODEL='other/x', HANU_REASONING_EFFORT='low')
    assert send('-c') == 'first'
    fork = send('--resume', 'first', '--fork', '--effort', 'low', effort='low')
    send('--resume', fork, effort='low')
    send('--resume', fork, '--model', 'other/x', provider='other', effort='low', lab=red)
    send('--resume', fork, provider='other', effort='low', lab=red)
    turns = [row['kind']['model_turn'] for row in blue.cli('session', 'log', 'first') if 'model_turn' in row['kind']]
    assert all(t['model'] == 'local/x' and t['effort'] == 'high' for t in turns)
    before = len(red.seen), len(blue.seen)
    config.write_text(json.dumps(dict(cfg, providers=dict(providers, local=alias))))
    assert 'BLUE_KEY' in cli('--resume', 'first', '-p', 'no', BLUE_KEY='', code=77)
    assert before == (len(red.seen), len(blue.seen))
    config.write_text(json.dumps(dict(cfg, providers=dict(providers, local=providers['other']))))
    send('--resume', 'first', '--fork', lab=red)
    assert len(blue.seen) == before[1]
    before = len(red.seen), len(blue.seen)
    config.write_text(json.dumps(dict(cfg, model='other/x', providers=dict(other=providers['other']))))
    for flags in [(), ('--fork',), ('--effort', 'low')]:
        error = cli('--resume', 'first', *flags, '-p', 'no', '--json-events', code=1)
        assert '--model' in error and 'local' in error
    assert before == (len(red.seen), len(blue.seen))
    with Terminal('removed', ['--resume', 'first']) as t:
        assert b'local' in t.raw and b'other/x' in t.raw
        t.submit('fallback')
    assert len(red.seen) == before[0] + 1 and len(blue.seen) == before[1]
    send('--resume', 'first', '--model', 'other/x', provider='other', effort='low', lab=red)
    print('PASS last model and effort on continue, resume, fork, explicit switches and removal', flush=True)

    config.write_text(json.dumps(cfg))
    models['local/x'] = dict(price=price)
    (user/'models.json').write_text(json.dumps(dict(version=1, models=models)))
    credentials.unlink()
    secrets = [lab.key.encode() for lab in (red, blue)] + [lab.route.encode() for lab in (red, blue)] + [b'green-token']

    def sent(lab):
        return [users(body)[-1] for _, body in lab.wires]

    def restarts(t, data, title='Message Hanu'):
        """Send the pick, then wait for the new process of the same terminal."""
        at = len(t.raw)
        os.write(t.fd, data)
        t.until(at, [t.osc('idle')])
        see(t, title)

    def private(t):
        assert not any(k in t.raw for k in secrets)
        assert not any(k in pathlib.Path(f'/proc/{t.pid}/cmdline').read_bytes() for k in secrets)

    red.wires.clear(), blue.wires.clear()
    with Terminal('gateways', ['--model', 'x', '--effort', 'low']) as t:
        t.submit('one')
        keys(t, b'/model local/x\r', 'Conversation preserved')
        restarts(t, b']s')
        see(t, 'one')  # the conversation is back
        assert json.loads(config.read_text())['model'] == 'local/x'
        t.submit('two')
        assert blue.wires[-1][1]['reasoning']['effort'] == 'high'
        assert users(blue.wires[-1][1]) == ['one', 'two']
        # Both turns, 13 tokens each at $1 a million.
        rows = keys(t, b'/usage\r', '2 requests')
        assert any('cost $0.000026 ' in row for row in rows), rows
        close(t)
        # Enter also makes it the default, and the launch's own --model no longer decides.
        # The list holds the running provider's models; Tab shows the next one's.
        assert not any('other/x' in row for row in keys(t, b'/model\r', 'Model  1/1'))
        assert not any('other/x' in row for row in keys(t, b'\t', 'Conversation preserved'))
        restarts(t, b'\r')
        assert json.loads(config.read_text())['model'] == 'other/x'
        t.submit('three')
        keys(t, b'/model x\r', 'Conversation preserved')
        restarts(t, b's')
        t.submit('four')
        # The same gateway stays in this process.
        keys(t, b'/model y\r', 'Switching models')
        os.write(t.fd, b's')
        see(t, 'Applied to this session only')
        red.model = 'y'
        t.submit('five')
        red.model = 'x'
        assert sent(red) == ['one', 'three', 'four', 'five'] and sent(blue) == ['two']
        assert b'Hanu session ' not in t.raw
        # A project file can neither pick another gateway nor block the draft.
        repo.write_text(json.dumps(dict(model='local/x')))
        config.write_text(json.dumps(dict(cfg, model='x')))
        keys(t, b'/model local/x\r', 'Cannot read')
        see(t, '/model local/x')
        repo.write_text('{}')
        os.write(t.fd, b'\x15')
        private(t)
    journals = [f for f in pathlib.Path('/tmp/data/hanu/sessions').rglob('*') if f.is_file()]
    assert journals and not any(k in f.read_bytes() for f in journals for k in secrets)
    print('PASS switching gateways both ways, one session, its cost and the right key and headers', flush=True)

    hold = project/'hold'
    red.reply = lambda body, i, conn: ([complete('h' + str(i), answer('done') if outputs(body) else tool('h' + str(i), f'while [[ ! -e {hold} ]]; do sleep .05; done'))], False)
    config.write_text(json.dumps(dict(cfg, model='x')))
    before = config.read_bytes()
    os.environ['BLUE_KEY'] = ''
    with Terminal('refused', []) as t:
        keys(t, b'/model\r', 'Switch model')
        keys(t, b'q/model local/x\r', 'Conversation preserved')
        keys(t, b'\r', 'local has no key. Set BLUE_KEY')
        keys(t, b'\x1b', 'Message Hanu')
        t.submit('busy', 'working')
        keys(t, b'/model other/x\r', 'Conversation preserved')
        keys(t, b'\r', 'Cannot switch until the turn ends')
        at = len(t.raw)
        hold.touch()
        t.until(at, [t.osc('done')])
        keys(t, b'\x1b', 'Message Hanu')
    assert config.read_bytes() == before and not blue.wires[1:]
    os.environ['BLUE_KEY'] = blue.key
    red.reply = reply
    print('PASS a missing key and a running turn refuse the switch and change nothing', flush=True)

    class Plain(Strict):
        def guard(self):
            self.server.env.seen.append(self.path)
            assert self.headers.get_all('Authorization') == ['Bearer green-token']
            assert 'X-Route' not in self.headers and 'X-Other' not in self.headers

    ADD = HOME + DOWN * 6
    with Lab('green', reply) as green:
        green.srv.RequestHandlerClass = Plain
        green.model, green.seen = 'x', []
        config.write_bytes(before)  # Lab wrote its own
        repo.write_text('{}')
        (user/'models.json').write_text(json.dumps(dict(version=1, models=models)))
        with Terminal('add', []) as t:
            keys(t, b'/config\r' + ADD, 'Add provider')
            keys(t, b'\r\r', 'Fill in the name')
            keys(t, b'Third\x1b[B' + green.base_url.encode() + DOWN + b'GREEN_KEY\r', 'start with a letter')
            fields = b'\x7f' * 5
            keys(t, UP * 2 + fields + b'third' + DOWN * 3 + b']]' + DOWN * 2 + paste(b'green-token') + b'\r', 'Pending: 1')
            keys(t, REVIEW, 'third (Responses)')
            see(t, green.base_url)
            assert not credentials.exists() and config.read_bytes() == before
            keys(t, b'\r', 'Restart now')
            close(t)
            keys(t, b'/model\r', 'Tab switch provider')
            keys(t, b'\x1b[Z', 'No models listed · /model third/ID')
            assert any('third/' in row for row in keys(t, b'a', 'Add model'))
            close(t)
            keys(t, b'/model third/x\r', 'Conversation preserved')
            restarts(t, b's')
            t.submit('hello')
            assert sent(green) == ['hello']
            private(t)

            # A new URL leaves the saved key behind.
            kept = credentials.read_bytes()
            keys(t, b'/config\r' + HOME + DOWN * 6 + b'\r/moved\r', 'Pending: 1')
            rows = keys(t, REVIEW, green.base_url + '/moved')
            assert any('Source' in row and 'none' in row for row in rows), rows
            keys(t, b'\r', 'Restart now')
            close(t)
            assert credentials.read_bytes() == kept
            keys(t, b'/model x\r', 'Conversation preserved')
            restarts(t, b's')
            keys(t, b'/model third/x\r', 'Conversation preserved')
            keys(t, b's', 'third has no key. Set GREEN_KEY')
            keys(t, b'\x1b', 'Message Hanu')
            assert sent(green) == ['hello']
    # The default model's gateway: its URL changes, the flat one stays.
    config.write_text(json.dumps(cfg))
    with Terminal('edit-default', []) as t:
        keys(t, b'/config\r' + HOME + DOWN + b'\r', 'local')
        keys(t, b'/moved\r' + REVIEW, blue.base_url + '/moved')
        keys(t, b'\r', 'Restart now')
        close(t)
    after = json.loads(config.read_text())
    assert after['base_url'] == red.base_url and after['providers']['local'] == dict(providers['local'], base_url=blue.base_url + '/moved')
    assert after['providers']['other'] == providers['other']
    print('PASS adding and editing providers; a saved key never follows a new URL', flush=True)
