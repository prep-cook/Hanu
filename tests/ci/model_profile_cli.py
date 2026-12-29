"""Black-box Phase 4: RSI shutdown, manual profiles and inert memory on a real SSE turn."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

if not __debug__:
    raise SystemExit('model_profile_cli.py requires Python assertions')

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'm3'))
import fixture as fx


def run(*args, stdin='', code=0, error=None):
    result = subprocess.run([fx.exe, *args], cwd=fx.project, input=stdin, text=True,
                            capture_output=True, timeout=20)
    assert result.returncode == code, (args, result.returncode, result.stdout, result.stderr)
    if error:
        assert error in result.stderr, (args, result.stderr)
    return result.stdout


def read(*args):
    return json.loads(run(*args, '-f', 'json'))


def candidate(name, text):
    rule = {'id': 'build', 'text': text, 'evidence_refs': ['private-evidence']}
    (fx.project / name).write_text(json.dumps({'version': 1, 'base_prompt_version': 1,
                                               'role': 'agent', 'rules': [rule]}))
    canon = json.dumps([1, 1, 'agent', [['build', text]]], separators=(',', ':')).encode()
    return hashlib.sha256(canon).hexdigest()


def turn(lab, sessions, sid, *flags):
    before = len(lab.wires)
    rows = lab.cli('--session-id', sid, '-p', 'verify', '--json-events', *flags)
    assert [r['result']['stop_reason'] for r in rows if 'result' in r] == ['done'], rows
    assert len(lab.wires) == before + 1
    instructions = lab.wires[-1][1]['instructions']
    raw = (sessions / sid / 'session.jsonl').read_text()
    records = [json.loads(line) for line in raw.splitlines()]
    mt, = [n['kind']['model_turn'] for rec in records for n in rec.get('nodes', []) if 'model_turn' in n['kind']]
    return instructions, mt, raw


def disabled(lab, data, sessions, config):
    # A real global profile is already active, but no runtime has yet written route.json.
    for source in ('config', 'env', 'flag'):
        config.write_text(json.dumps({'base_url': lab.base_url, 'rsi': {'mode': 'off' if source == 'config' else 'manual'}}))
        flags = ('--rsi-mode', 'off') if source == 'flag' else ()
        if source != 'config':
            os.environ['HANU_RSI_MODE'] = 'off' if source == 'env' else 'manual'
        sid = 'off-' + source
        wire, mt, raw = turn(lab, sessions, sid, *flags)
        assert 'RULE-ONE' not in wire
        for field in ('route_key', 'effective_prompt_hash', 'run_purpose', 'profile_hash', 'turn_end',
                      'served_model', 'system_fingerprint'):
            assert f'"{field}"' not in raw, (source, field, mt)
        before = len(lab.wires)
        rejected = 'rejected-' + source
        failure = lab.cli('--resume', sid, '--fork', '--session-id', rejected, '--json-events',
                          '--prompt-overlay', 'not-there.json', '-p', 'never', *flags, code=1)
        assert failure[0]['start_error']['code'] == 'RsiDisabled', failure
        assert not (sessions / rejected).exists()
        lines = run('--json-events', *flags, stdin='{"feedback":{"id":"disabled","rating":"up"}}\n')
        ack, = [r['feedback_ack'] for r in map(json.loads, lines.splitlines()) if 'feedback_ack' in r]
        assert not ack['saved'] and ack['error'] == 'RsiDisabled', ack
        for args in [('feedback', 'list'), ('feedback', 'mine'), ('model', 'list', '--memory'),
                     ('model', 'memory', 'show', 'fixture'), ('model', 'prompt', 'show', 'fixture'),
                     ('model', 'prompt', 'promote', 'fixture', 'missing')]:
            run(*args, *flags, code=1, error='RsiDisabled')
        assert len(lab.wires) == before and not (data / 'feedback').exists()
        assert not list(data.glob('models/*/route.json'))
    config.write_text(json.dumps({'base_url': lab.base_url, 'rsi': {'mode': 'off'}}))
    os.environ['HANU_RSI_MODE'] = 'manual'
    assert read('feedback', 'list') == []


def workflow(lab, root):
    config = root / 'XDG_CONFIG_HOME/hanu/config.json'
    data = root / 'XDG_DATA_HOME/hanu'
    project = hashlib.sha256(os.fsencode(fx.project)).hexdigest()
    sessions = data / 'sessions' / project
    first = candidate('one.json', 'RULE-ONE')
    second = candidate('two.json', 'RULE-TWO')
    prompt = ('model', 'prompt')
    memory = ('model', 'memory')
    (fx.project / '.hanu/models.json').write_text(json.dumps({'version': 1, 'models': {'fixture': {'api': 'responses'}}}))
    # An explicit provider prefix selects a gateway but is not part of the wire model.
    config.write_text(json.dumps({'base_url': lab.base_url, 'providers': {
        'local': {'base_url': lab.base_url, 'api_key_env': 'UNSET_LOCAL_KEY'},
    }}))
    state = read(*prompt, 'show', 'fixture')
    route = state['route_key']
    assert len(route) == 64 and state['binding'] is None
    assert read(*prompt, 'show', route) == read(*prompt, 'show', 'local/fixture') == state
    assert read(*prompt, 'show', 'other')['route_key'] != route
    folder = data / 'models' / route
    receipt = fx.project / 'receipt.json'
    valid = {'verdict': 'pass', 'experiment_id': 'experiment-1', 'role': 'agent',
             'digests': {'baseline_profile_hash': None, 'candidate_profile_hash': first},
             'plan': {'baseline': {'profile_hash': None}, 'candidate': {'profile_hash': first}},
             'pairs': [{'baseline': {'route_key': route}, 'candidate': {'route_key': route}}]}
    promote = (*prompt, 'promote', 'fixture', 'one.json', '--global', '--base-rev', '0', '--receipt')
    for changes in [{'verdict': 'fail'}, {'verdict': 'inconclusive'}, {'role': 'advisor'},
                    {'digests': {'baseline_profile_hash': None, 'candidate_profile_hash': second}},
                    {'plan': {'baseline': {'profile_hash': None}, 'candidate': {'profile_hash': second}}},
                    {'digests': {'baseline_profile_hash': second, 'candidate_profile_hash': first}},
                    {'pairs': [{'baseline': {'route_key': '0' * 64}, 'candidate': {'route_key': '0' * 64}}]}]:
        receipt.write_text(json.dumps({**valid, **changes}))
        run(*promote, receipt.name, code=1, error='InvalidReceipt')
    receipt.write_bytes(b' ' * (1024 * 1024 + 1))
    run(*promote, receipt.name, code=1, error='InvalidReceipt')
    receipt.write_text(json.dumps(valid))
    (fx.project / 'link').symlink_to(receipt.name)
    run(*promote, 'link', code=1)
    assert not (folder / 'history.jsonl').exists()
    b1 = json.loads(run(*promote, receipt.name, '--note', 'reviewed'))
    assert b1['rev'] == 1 and b1['profile_hash'] == first and b1['receipt_id'] == 'experiment-1', b1
    assert read(*prompt, 'show', 'fixture')['binding'] == b1
    assert read(*prompt, 'show', route, '--role', 'advisor')['binding'] is None
    diff = read(*prompt, 'diff', route, '0', '1', '--global')
    assert diff['added'][0]['text'] == 'RULE-ONE' and not diff['removed'] and not diff['changed'], diff
    for fmt in ('table', 'json'):
        catalog = ('model', 'list', '--offline', '-f', fmt)
        assert run(*catalog) == run(*catalog, '--rsi-mode', 'off')
    assert not lab.wires and not lab.gets
    disabled(lab, data, sessions, config)

    wire, mt, raw = turn(lab, sessions, 'enabled')
    assert 'RULE-ONE' in wire and 'private-evidence' not in wire
    assert mt['profile_hash'] == first and mt['route_key'] == route and mt['run_purpose'] == 'normal', mt
    assert len(mt['effective_prompt_hash']) == 64 and '"turn_end"' in raw
    assert json.loads((folder / 'route.json').read_text())['wire_model'] == 'fixture'
    assert read(*prompt, 'show', 'fixture', '--rsi-mode', 'manual')['binding'] == b1

    add = (*memory, 'add', 'fixture', '--family', 'tests', '--hypothesis', 'INERT-TEXT',
           '--rationale', 'logged', '--samples', '3', '--ref', 'fb-1', '--ref', 'fb-2', '--contrary', 'fb-3')
    run(*add, '--id', 'local', '--scope', 'project')
    shared = (*add, '--id', 'shared', '--scope', 'global', '--project-ref', project, '--project-ref')
    run(*shared, project, code=1, error='InsufficientProjectSupport')
    run(*shared, 'c' * 64)
    local, shared_entry = read(*memory, 'show', route)['memory']['entries']
    assert local['scope'] == project and local['supporting_refs'] == ['fb-1', 'fb-2']
    assert local['sample_count'] == 3 and local['contrary_refs'] == ['fb-3']
    assert shared_entry['scope'] == 'global' and shared_entry['supporting_projects'] == [project, 'c' * 64]
    run(*memory, 'obsolete', 'fixture', '--id', 'local')
    run(*memory, 'rebuild', route)
    state = read(*memory, 'show', 'fixture')
    assert state['memory']['entries'][0]['status'] == 'obsolete'
    assert state['observations']['everyday_episodes'] >= 1, state
    row, = read('model', 'list', '--memory')
    assert row['route_key'] == route and row['agent'] == b1 and row['advisor'] is None
    assert row['active_entries'] == row['obsolete_entries'] == 1
    assert route in run('model', 'list', '--memory') and 'INERT-TEXT' in run(*memory, 'show', route)
    again, after, _ = turn(lab, sessions, 'after-memory')
    assert again == wire and 'INERT-TEXT' not in again
    assert after['profile_hash'] == first and after['effective_prompt_hash'] == mt['effective_prompt_hash']

    replace = (*prompt, 'promote', 'fixture', 'two.json', '--global')
    run(*replace, '--base-rev', '0', code=1, error='StaleBaseline')
    b2 = json.loads(run(*replace))
    assert b2['rev'] == 2 and b2['profile_hash'] == second
    changed = read(*prompt, 'diff', route, '1', '2', '--global')['changed']
    assert changed[0]['before']['text'] == 'RULE-ONE' and changed[0]['after']['text'] == 'RULE-TWO'
    assert 'RULE-TWO' in turn(lab, sessions, 'inherited')[0]
    run(*prompt, 'promote', route, 'one.json', '--project', '--base-rev', '1', code=1, error='StaleBaseline')
    pin = json.loads(run(*prompt, 'pin-base', route, '--project', '--note', 'no inheritance'))
    assert pin['kind'] == 'base' and pin['scope'] == project and pin['rev'] == 1
    assert read(*prompt, 'show', 'fixture')['binding'] == pin
    base, pinned, _ = turn(lab, sessions, 'pinned')
    assert 'RULE-' not in base and 'profile_hash' not in pinned
    history = folder / 'history.jsonl'
    old = history.read_bytes()
    reverted = json.loads(run(*prompt, 'revert', 'fixture', '1', '--global'))
    assert reverted['rev'] == 3 and reverted['reverted_from_rev'] == 1 and reverted['profile_hash'] == first
    assert history.read_bytes().startswith(old) and history.stat().st_size > len(old)
    assert read(*prompt, 'diff', route, '1', '2', '--global')['changed'] == changed
    assert not read(*prompt, 'diff', route, '1', '3', '--global')['changed']
    assert read(*prompt, 'show', 'fixture')['binding'] == pin
    # Promotion against a pinned base starts from the project revision, not global rev 3.
    receipt.write_text(json.dumps({'receipt_id': 'approved', 'role': 'agent', 'verdict': 'pass',
                                   'candidate_profile_hash': second}))
    local = json.loads(run(*prompt, 'promote', route, 'two.json', '--base-rev', '1', '--receipt', receipt.name))
    assert local['scope'] == project and local['rev'] == 2 and local['receipt_id'] == 'approved'
    assert read(*prompt, 'show', route)['binding'] == local
    assert read(*prompt, 'diff', route, '1', '2')['added'][0]['text'] == 'RULE-TWO'
    assert 'RULE-TWO' in run(*prompt, 'show', route)
    assert len(lab.wires) == 7 and not lab.gets, 'offline commands contacted the gateway'


def main():
    if len(sys.argv) != 2:
        raise SystemExit('usage: model_profile_cli.py HANU_BINARY')
    fx.exe = os.path.realpath(sys.argv[1])
    with tempfile.TemporaryDirectory(prefix='hanu-model-profile-') as tmp:
        root = Path(tmp).resolve()
        path = os.environ['PATH']
        os.environ.clear()
        os.environ.update(PATH=path, LANG='en_US.UTF-8', TERM='xterm-256color', HANU_API_KEY='fixture-only')
        for key in ('HOME', 'XDG_CONFIG_HOME', 'XDG_DATA_HOME', 'XDG_CACHE_HOME', 'XDG_STATE_HOME',
                    'XDG_RUNTIME_DIR', 'TMPDIR'):
            (root / key).mkdir(mode=0o700)
            os.environ[key] = str(root / key)
        fx.project, fx.records = root / 'project', root / 'records'
        (fx.project / '.hanu').mkdir(parents=True)
        fx.records.mkdir()

        def reply(body, i, conn):
            packet = fx.complete(f'r{i}', fx.answer('ok'))
            packet['response'].update(model='served', system_fingerprint='fp-test')
            return [packet], False

        with fx.Lab('profiles', reply, mode='sse') as lab:
            workflow(lab, root)
    print('PASS: RSI shutdown, offline model memory, receipt checks, prompt activation, pin and revert')


if __name__ == '__main__':
    main()
