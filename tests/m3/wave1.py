"""Real CLI, frozen pre-role session, PTY and both Responses wires. M3 only."""
import hashlib, json, os, pathlib, subprocess, sys
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, P, Terminal, answer, complete, exe, locate, project, setup, tool, users


# Original journal and checksums from before responses recorded their model.
# The final complete batch has no corresponding meta publication, then a torn line.
FROZEN = {
    'blobs/f738a4fada216fae8c20b2b949adc362fc1527edf16e6ef96bc0edd0c61cb0fe': (
        b'{"kind":"note","text":"frozen edit"}\n'
    ),
    'meta.json': (
        b'{"head":6,"branch":"fork","branches":[{"name":"main","head":3},{"name":"fork","head":6}],"epoch":4,"context_hash":{"digest":[235,239,147,166,140,197,59,32,67,136,207,117,184,29,75,98,179,181,50,72,13,51,233,245,54,114,76,85,181,176,221,238]},"intents":[],"intent_details":[],"record_tip":6,"unpublished":[],"status":"idle","turn_count":2,"usage":{"context":0,"capacity":0,"input":0,"cached":0,"output":0,"cost_microusd":null,"cost_estimated":false,"turn":2,"elapsed_s":0},"context_edits":1,"cwd":"/tmp/project"}'
    ),
    'session.jsonl': (
        b'{"hash":"8759a588d4ac8cf486ed5acf5f4b16c0b49cbe8b8b8878021f842e36ba7c6911","nodes":[{"id":"root","parent_id":null,"kind":{"session_init":{"initial_shell":{"cwd":"/tmp/project","env_delta":[]},"base_env_hash":{"digest":[191,233,119,123,102,169,118,98,0,234,87,214,167,75,229,80,114,169,117,131,106,87,142,149,249,131,33,162,143,208,156,109]},"model":"legacy","prompt_hash":{"digest":[135,117,155,33,197,94,251,231,136,23,89,190,36,91,199,56,173,135,25,61,223,235,17,16,136,203,63,253,27,149,49,202]}}},"ts_ms":0}]}\n'
        b'{"hash":"8d47c372ef4abb4ad5e7c32d6095a85c15b5f13c155976b5ecad91087ece1722","nodes":[{"id":1,"parent_id":"root","kind":{"user_message":{"text":"old question","source":"prompt"}},"ts_ms":1},{"id":2,"parent_id":1,"kind":{"model_turn":{"assistant_text":"","reasoning_summary":"","tool_calls":[{"call_id":"check","name":"bash","args":{"command":"true","timeout_s":120,"cwd":null}}],"opaque_blobs":[],"usage":{"context":0,"capacity":0,"input":0,"cached":0,"output":0,"cost_microusd":null,"cost_estimated":false,"turn":0,"elapsed_s":0},"status":"completed"}},"ts_ms":1},{"id":3,"parent_id":2,"kind":{"tool_exec":{"call_id":"check","command":"","effective_cwd":"","exit_code":0,"timed_out":false,"cancelled":false,"head_tail_output":"ok\\n[meter last_in=0/? last_cached=0* file=0/8388608 total=0/0/0 cost=? turn=1 elapsed=0s result=exit:0]","total_bytes":0,"spill_path":null,"log_incomplete":false,"duration_ms":0,"next_shell":null}},"ts_ms":1}]}\n'
        b'{"hash":"d011b7e3407ba60564a279a634e75057be4c2cc7a3565d210d5fa531876bd6e9","nodes":[{"id":4,"parent_id":3,"kind":{"context_edit":{"prev_hash":{"digest":[15,225,169,194,240,45,166,190,42,45,101,102,23,71,10,36,149,82,64,131,202,230,225,121,179,19,110,76,95,51,108,63]},"snapshot_blob":{"digest":[247,56,164,250,218,33,111,174,140,32,178,185,73,173,195,98,252,21,39,237,241,110,110,249,107,192,237,208,198,28,176,254]}}},"ts_ms":2},{"id":5,"parent_id":4,"kind":{"user_message":{"text":"second","source":"prompt"}},"ts_ms":2},{"id":6,"parent_id":5,"kind":{"model_turn":{"assistant_text":"done","reasoning_summary":"","tool_calls":[],"opaque_blobs":[],"usage":{"context":0,"capacity":0,"input":0,"cached":0,"output":0,"cost_microusd":null,"cost_estimated":false,"turn":0,"elapsed_s":0},"status":"completed"}},"ts_ms":2}]}\n'
        b'{"hash":"8591be58a56d04a247189932f08f6149f9a029161def178bfce604fd0bc775a8","nodes":[{"id":7,"parent_id":6,"kind":{"user_message":{"text":"unpublished","source":"prompt"}},"ts_ms":3},{"id":8,"parent_id":7,"kind":{"model_turn":{"assistant_text":"hidden","reasoning_summary":"","tool_calls":[],"opaque_blobs":[],"usage":{"context":0,"capacity":0,"input":0,"cached":0,"output":0,"cost_microusd":null,"cost_estimated":false,"turn":0,"elapsed_s":0},"status":"completed"}},"ts_ms":3}]}\n'
        b'{"torn'
    ),
    'working/context.jsonl': (
        b'{"kind":"note","text":"frozen edit"}\n'
        b'{"kind":"user","text":"second"}\n'
        b'{"kind":"assistant","text":"done"}\n'
    ),
}


def invoke(env, *args, code=0, error=''):
    r = subprocess.run([exe, *args], env=env, cwd=project, stdin=subprocess.DEVNULL,
                       capture_output=True, text=True, timeout=12)
    assert r.returncode == code and error in r.stderr, (args, r.returncode, r.stderr[-800:])
    return r


def skip():
    for env in ({}, {'XDG_DATA_HOME': '/sys'}, {'XDG_DATA_HOME': '/tmp/data'}):
        for role in ('agent', 'advisor'):
            for prompt in [(), ('-p', 'x')]:
                r = invoke(env, role, *prompt, '--json-events', code=77)
                row, = r.stdout.splitlines()
                assert json.loads(row) == {'start_error': dict(schema=2, code='MissingCredential', message='Responses: no gateway request sent; run hanu setup, or export HANU_API_KEY with your API key and restart Hanu')}
            assert not (P('/tmp/data') / 'hanu').exists()
    print('PASS start_error/77 before data root', flush=True)
    usage = invoke({}, '--json-events', '--session-id', 'a/b', code=2, error='invalid session id')
    assert json.loads(usage.stdout)['start_error']['code'] == 'InvalidSession'
    missing = invoke({'XDG_DATA_HOME': '/tmp/data'}, '--resume', 'missing', '--json-events', code=1)
    assert json.loads(missing.stdout)['start_error']['code'] == 'SessionNotFound'


def diagnostics():
    env = dict(HANU_AA_API_KEY_ENV='1BAD', HANU_CONTEXT_BUDGET='bad')
    invoke(env, 'skill', 'list')
    assert 'SKIP' in invoke(env, 'probe', code=77).stdout
    for option in ('--api-key-env', '--base-url'):
        r = invoke({}, 'model', 'list', '--offline', option, 'A', option, 'B', code=2,
                   error=f"error: option '{option}' is given more than once")
        assert not r.stdout
    catalog = project / '.hanu/models.json'
    try:
        catalog.write_text(json.dumps({'version': 1, 'models': {'test': {'api': 'chat_completions'}}}))
        message = 'hanu: invalid models catalog .hanu/models.json: model "test": api chat_completions needs a profile'
        for args in (('model', 'list', '--offline'), ('probe',), ('config', 'get', 'model')):
            r = invoke({}, *args, code=1, error=message)
            assert not r.stdout and r.stderr == message + '\n'
        print(message, flush=True)
        catalog.write_text(json.dumps({'version': 1, 'models': {'test': {'efforts': ['low', 'max']}}}))
        r = invoke({}, 'agent', '--model', 'test', '-p', 'x', '--json-events', code=1, error='EffortRequired')
        assert json.loads(r.stdout)['start_error']['code'] == 'EffortRequired'
        assert 'low' in r.stderr and 'max' in r.stderr
    finally:
        catalog.unlink()
    print('PASS diagnostic scopes, duplicates and effort choices on stderr', flush=True)


def frozen():
    sid = 'frozen'
    sd = P('/tmp/data/hanu/sessions') / hashlib.sha256(bytes(project)).hexdigest() / sid
    for name, content in FROZEN.items():
        path = sd / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)
    env = dict(HOME='/tmp/home', XDG_DATA_HOME='/tmp/data', ARTIFICIAL_ANALYSIS_API_KEY='fixture-only-aa',
               WIRE_NAME='fixture-only', HANU_API_KEY_ENV='WIRE_NAME')
    resume = ('--resume', sid, '--json-events')

    def image():
        return {p.relative_to(sd): (p.stat().st_ino, p.stat().st_mtime_ns, p.read_bytes() if p.is_file() else None)
                for p in sd.rglob('*')}

    before = image()
    assert not invoke(env, 'session', 'log', sid, code=1, error='RecordHashMismatch').stdout
    assert image() == before
    mismatch = invoke(env, 'advisor', *resume, code=1, error='RoleMismatch')
    assert json.loads(mismatch.stdout)['start_error']['code'] == 'RoleMismatch'
    assert image() == before
    for args in (('--resume', sid), resume):
        rejected = invoke(env, *args, code=1, error=f'session {sid} cannot be resumed')
        assert 'written by an older version' in rejected.stderr and 'RecordHashMismatch' not in rejected.stderr
        if '--json-events' in args:
            failure = json.loads(rejected.stdout)['start_error']
            assert failure['code'] == 'RecordHashMismatch' and failure['message'] in rejected.stderr
        assert image() == before
    journal = sd / 'session.jsonl'
    journal.write_bytes(FROZEN['session.jsonl'].replace(b'8759a588', b'9759a588', 1))
    damaged = image()
    rejected = invoke(env, *resume, code=1, error='damaged')
    assert json.loads(rejected.stdout)['start_error']['code'] == 'RecordHashMismatch'
    assert image() == damaged
    invoke(env, 'session', 'rm', sid)
    print('PASS pre-model journal rejected without repairing the torn tail', flush=True)


def objects():
    """Exercise successful recovery and object commands on a session written by this binary."""
    def reply(body, i, conn):
        edit = '''echo '{"kind":"note","text":"kept"}' >> "$HANU_CONTEXT_FILE"'''
        item = [tool('check', edit), answer('done'), answer('hidden')][i - 1]
        return [complete(str(i), item)], False

    with Lab('objects', reply, mode='sse') as lab:
        lab.cli('--session-id', 'current', '-p', 'old question', '--json-events')
        resume = ('--resume', 'current', '--json-events')
        lab.cli(*resume, '-p', '/branch fork')
        sd = locate('current')
        meta = sd / 'meta.json'
        journal = sd / 'session.jsonl'
        published = meta.read_bytes()
        log = lab.cli('session', 'log', 'current')
        assert [next(iter(n['kind'])) for n in log] == ['session_init', 'context_edit', 'user_message',
                                                        'model_turn', 'tool_exec', 'model_turn']
        lab.cli(*resume, '-p', 'unpublished')
        meta.write_bytes(published)
        # Crash after the batch sync but before meta publication or its annotations.
        *prefix, turn_end, files = journal.read_bytes().splitlines(keepends=True)
        assert json.loads(turn_end)['turn_end']['head'] == 7
        assert json.loads(files)['turn_files']['head'] == 7
        assert len(prefix) == 6
        intact = b''.join(prefix)
        journal.write_bytes(intact + b'{"torn')
        first = lab.cli(*resume)[0]['start']
        assert first['role'] == 'agent' and first['branch'] == 'fork' and first['head'] == 5
        assert first['restored_edits'][0]['node'] == 1 and not first['auto_rerun']
        assert journal.read_bytes() == intact and lab.cli('session', 'log', 'current') == log
        recovered = json.loads(meta.read_bytes())
        assert recovered['unpublished'] == [7] and recovered['record_tip'] == 7
        assert recovered['branches'] == json.loads(published)['branches']

    env = dict(HOME='/tmp/home', XDG_DATA_HOME='/tmp/data')

    def at(cwd, *args, code=0, error=''):
        r = subprocess.run([exe, *args], env=env, cwd=cwd, stdin=subprocess.DEVNULL,
                           capture_output=True, text=True, timeout=12)
        assert r.returncode == code and error in r.stderr, (args, r.returncode, r.stderr[-800:])
        return r

    here = ('-C', str(project))
    rows = json.loads(at('/', *here, 'session', 'list', '-f', 'json').stdout)
    row, = [r for r in rows if r['id'] == 'current']
    assert (row['role'], row['model'], row['first_message']) == ('agent', 'fixture', 'old question'), row
    assert (row['launch_path'], row['head'], row['branch'], row['complete']) == (str(project), 5, 'fork', True), row
    assert json.loads(at('/', 'session', 'list', '-f', 'json').stdout) == []
    table = at('/', *here, 'session', 'list', '-c', 'id', '-c', 'model').stdout.splitlines()
    assert table[0].split() == ['ID', 'MODEL'] and ['current', 'fixture'] in [line.split() for line in table[1:]], table
    shown = json.loads(at(str(project), 'session', 'show', 'current', '-f', 'json').stdout)
    assert shown['running'] is False and shown['turns'] == 2, shown
    journal.write_bytes(intact + b'{"torn')
    export = json.loads(at('/', *here, 'session', 'export', 'current').stdout)
    assert (export['launch_path'], export['head'], export['last_answer'], export['complete']) == (str(project), 5, 'done', True)
    assert [c['exit_code'] for c in export['commands']] == [0] and export['incomplete'] == [{'line': len(prefix) + 1, 'reason': 'Truncated'}]
    assert [f['head'] for f in export['changed_files']] == [5]
    assert '## Commands' in at(str(project), 'session', 'export', 'current', '-f', 'md').stdout
    journal.write_bytes(intact)
    at('/', *here, 'config', 'set', '--project', 'theme', 'moon')
    items = {i['key']: i for i in json.loads(at('/', *here, 'config', 'show', '-f', 'json').stdout)}
    assert items['theme'] == {'key': 'theme', 'value': 'moon', 'source': 'project'}, items['theme']
    assert at('/', *here, 'config', 'get', 'theme').stdout == 'moon\n'
    assert at('/', 'config', 'get', 'theme').stdout != 'moon\n'
    at(str(project), 'config', 'set', '--project', 'base_url', 'http://x', code=2, error='user-only key')
    (project / '.hanu/config.json').unlink()
    at(str(project), 'session', 'rm', 'current')
    at(str(project), 'session', 'show', 'current', code=1, error="no session 'current'")
    at(str(project), 'log', 'current', code=2, error="Did you mean 'hanu session log'?")
    print('PASS -C first; session list/show/export/rm and config show/get/set on the recovered session', flush=True)


def unreadable():
    with Lab('unreadable', lambda b, i, c: ([complete(str(i), answer('ok'))], False)) as lab:
        for sid in ('good', 'older', 'damaged'):
            lab.cli('--session-id', sid, '-p', sid, '--json-events')
        old = locate('older') / 'meta.json'
        old.write_text(json.dumps(dict(json.loads(old.read_bytes()), legacy_field=True)))
        (locate('damaged') / 'meta.json').write_bytes(b'{')
        rows = {row['id']: row for row in json.loads(invoke(os.environ, 'session', 'list', '-f', 'json').stdout)}
        for sid, why in [('older', 'written by another version'), ('damaged', 'damaged')]:
            assert not rows[sid]['complete']
            for extra in ([], ['--fork']):
                for mode in ([], ['--json-events']):
                    r = invoke(os.environ, '--resume', sid, *extra, *mode, code=1, error=why)
                    assert 'InvalidMeta' not in r.stderr and sid in r.stderr
                    if mode:
                        assert why in json.loads(r.stdout)['start_error']['message']
        for extra in ([], ['--fork']):
            r = invoke(os.environ, '-c', *extra, '--json-events')
            assert 'skipped older: written by another version' in r.stderr and 'skipped damaged: damaged' in r.stderr, r
            start = json.loads(r.stdout.splitlines()[0])['start']
            assert (start['forked_from'] or start['session_id']) == 'good'
    print('PASS unreadable sessions: list, --resume, --fork and -c', flush=True)


def resume_environment():
    env = dict(os.environ, TMUX_PANE='%1', TERM='screen', SSH_CONNECTION='first')
    sid = json.loads(invoke(env, 'advisor', '-n', 'work', '--json-events').stdout.splitlines()[0])['start']['session_id']
    env.update(TMUX_PANE='%77', TERM='xterm', SSH_CONNECTION='second')
    for args in (('--resume', sid), ('-c',), ('advisor', '-c')):
        resumed = invoke(env, *args, '--json-events')
        assert json.loads(resumed.stdout.splitlines()[0])['start']['session_id'] == sid
    env['PATH'] += ':/changed'
    notice = 'Launch environment differs'
    for args in (('--resume', sid), ('-c',)):
        assert invoke(env, *args, '--json-events').stdout.count(notice) == (args[0] == '--resume')
    journal = locate(sid) / 'session.jsonl'
    for data in (b'', b'{"torn'):
        journal.write_bytes(data)
        failed = invoke(env, '--resume', sid, '--json-events', code=1)
        assert json.loads(failed.stdout)['start_error']['code'] == 'MissingSessionInit'
        assert journal.read_bytes() == data
    print('PASS resume across terminals, report a changed PATH and distinguish a missing session_init', flush=True)


def roles(mode):
    prompt = P('/tmp/home/.config/hanu/advisor.md')
    prompt.parent.mkdir(parents=True, exist_ok=True)
    prompt.write_text('EXTRA')
    with Lab('roles-' + mode, lambda b, i, c: ([complete('r' + str(i), answer('ok'))], False), mode=mode) as lab:
        def run(role, *args):
            first = lab.cli(*args, '--json-events')[0]['start']
            assert first['role'] == role and first['unknown_effects'] == [] and first['auto_rerun'] is False
            return first['session_id']

        def wire(sid, msg):
            conn, body = lab.wires[-1]
            assert (conn > 0) == (mode == 'ws') and users(body) == [msg], body
            instructions = body['instructions']
            root = lab.cli('session', 'log', sid)[0]['kind']['session_init']
            assert bytes(root['prompt_hash']['digest']) == hashlib.sha256(instructions.encode()).digest()
            return instructions

        sessions = P('/tmp/data/hanu/sessions')
        journals = set(sessions.glob('*/*/session.jsonl'))
        status = invoke(os.environ, 'status')
        assert 'fixture-only' not in status.stdout + status.stderr
        assert set(sessions.glob('*/*/session.jsonl')) == journals
        assert len(status.stdout.splitlines()) == 4
        credentials = prompt.with_name('credentials')
        record = dict(api='responses', base=lab.base_url, key=os.environ.pop('HANU_API_KEY'))
        credentials.write_text(json.dumps(dict(version=1, providers=dict(responses=record))))
        credentials.chmod(0o600)
        status = invoke(os.environ, 'status')
        assert 'Key: saved (Responses)' in status.stdout
        assert 'fixture-only' not in status.stdout + status.stderr
        with Terminal('empty-' + mode, ['agent']) as terminal:
            assert not lab.wires
        assert b'fixture-only' not in terminal.raw
        credentials.unlink()
        os.environ['HANU_API_KEY'] = record['key']
        assert not lab.wires and lab.gets == lab.posts == 0
        sid = run('agent', 'agent', '-p', 'x')
        agent = wire(sid, 'x')
        assert 'EXTRA' not in agent and 'Hanu Advisor' not in agent
        os.environ['ARTIFICIAL_ANALYSIS_API_KEY'] = 'fixture-only-aa'
        sid = run('advisor', 'advisor', '-p', 'first')
        instructions = wire(sid, 'first')
        assert 'You are Hanu Advisor.' in instructions and 'EXTRA\nHost: background tasks disabled.' in instructions
        del os.environ['ARTIFICIAL_ANALYSIS_API_KEY']
        assert run('advisor', '--resume', sid) == sid
        for control in ('/branch other', '/clear'):
            assert run('advisor', '--resume', sid, '-p', control) == sid
        assert len(lab.wires) == 2
        assert run('advisor', '--resume', sid, '-p', 'again') == sid
        assert wire(sid, 'again') == instructions
        prompt.write_text('<!-- hanu:replace -->\nCUSTOM')
        new = run('advisor', 'advisor', '-p', 'new')
        replacement = wire(new, 'new')
        assert 'You are Hanu Advisor.' not in replacement and 'CUSTOM\nHost: background tasks disabled.' in replacement
        assert run('advisor', '--resume', sid, '-p', 'updated') == sid
        assert lab.wires[-1][1]['instructions'] == replacement and len(lab.wires) == 5
        assert bytes(lab.cli('session', 'log', sid)[0]['kind']['session_init']['prompt_hash']['digest']) == hashlib.sha256(instructions.encode()).digest()
        assert json.loads((locate(sid) / 'meta.json').read_bytes())['env_hash_version'] == 2
    print('PASS', mode, 'PTY, role, instructions, prompt hashes and v2 resume', flush=True)


setup()
skip()
diagnostics()
frozen()
objects()
resume_environment()
unreadable()
for transport in ('sse', 'ws'):
    roles(transport)
