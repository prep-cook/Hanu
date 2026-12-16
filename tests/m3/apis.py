"""Responses and Chat through the real CLI, including interactive Advisor and cross-API replay."""
import hashlib, json, pathlib, subprocess, sys
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Reject, Terminal, answer, complete, exe, locate, project, setup, tool


DEEP, GLM = 'deepseek-flash', 'glm-5.4'
PROFILES = {DEEP: 'deepseek', 'deepseek-v4-pro': 'deepseek', GLM: 'glm', 'glm-5.3': 'glm'}
PRIVATE = 'private-thinking-'
ARGS = ['-p', 'go', '--json-events']


def chunk(delta, finish=None, profile=None):
    packet = dict(id='id', choices=[dict(index=0, delta=delta, finish_reason=finish)])
    if profile:
        usage = dict(prompt_tokens=10, completion_tokens=7)
        if profile == 'deepseek':
            usage.update(prompt_cache_hit_tokens=3, prompt_cache_miss_tokens=7)
        else:
            usage.update(prompt_tokens_details=dict(cached_tokens=3))
        packet.update(usage=usage)
    return packet


def final(profile, text='ok'):
    return [chunk(dict(content=text, reasoning_content=PRIVATE + text), 'stop', profile), '[DONE]'], False


def calls(profile, arguments):
    # Split each JSON string, completing the last call first.
    starts = [dict(index=i, id=f'call{i}', type='function', function=dict(name='bash', arguments=a[:5]))
              for i, a in enumerate(arguments)]
    ends = [dict(index=i, function=dict(arguments=a[5:])) for i, a in enumerate(arguments)]
    return [chunk(dict(reasoning_content=PRIVATE + 'calls', content=None, tool_calls=starts)),
            chunk(dict(tool_calls=ends[::-1]), 'tool_calls', profile)]


def check(body, model, effort='high'):
    assert body['model'] == model and body['reasoning_effort'] == effort
    fields = {'model', 'messages', 'tools', 'stream', 'thinking', 'reasoning_effort'}
    if PROFILES[model] == 'deepseek':
        assert set(body) == fields | {'stream_options'} and body['stream_options'] == {'include_usage': True}
        assert body['thinking'] == {'type': 'enabled'}
    else:
        assert set(body) == fields | {'tool_stream'} and body['tool_stream'] is True
        assert body['thinking'] == {'type': 'enabled', 'clear_thinking': False}
    messages = body['messages']
    assert 'hanu task watch' not in messages[0]['content']
    return messages


def run(*args, code=0):
    proc = subprocess.run([exe, *args], cwd=project, text=True, capture_output=True, timeout=10)
    assert proc.returncode == code, (proc.returncode, proc.stderr)
    return proc.stdout + proc.stderr


def events(hist, name):
    return [n['kind'][name] for n in hist if name in n['kind']]


def check_private(lab, sd):
    # The peer sees private fields; client output and handoffs must not contain them.
    for line in pathlib.Path(lab.log.name).read_text().splitlines():
        record = json.loads(line)
        if 'argv' in record:
            assert PRIVATE not in record['stdout'] + record['stderr']
    for path in (sd / 'handoff').glob('*'):
        assert PRIVATE not in path.read_text()


def probe():
    def reply(body, i, conn):
        model = ['deepseek-v4-pro', 'glm-5.3'][i - 1]
        assert check(body, model, 'max')[-1] == dict(role='user', content='Reply OK.')
        return final(PROFILES[model]) if i == 1 else Reject(429, {'error': {'message': PRIVATE}})

    with Lab('probe', reply, mode='auto') as lab:
        listing = run('model', 'list', '--offline')
        assert 'PROFILE' in listing and 'chat_completions' in listing
        model, = lab.cli('model', 'show', GLM, '--offline', '-f', 'json')[0]['models']
        assert model['profile'] == 'glm' and model['field_sources']['profile'] == 'project'
        for i, model in enumerate(['deepseek-v4-pro', 'glm-5.3']):
            args = ['probe', '--model', model, '--effort', 'max']
            out = run(*args, code=i)
            assert 'api=chat_completions' in out and PRIVATE not in out
            assert ('sse PASS' in out and 'input=10 cached=3 output=7' in out) if not i else 'HTTP 429' in out
            assert run(*args, '--transport', 'ws', code=1).strip() == 'error: InvalidConfig'
        assert lab.gets == 0 and lab.posts == 2
    with Lab('fallback-probe', lambda *_: ([complete('ok', answer('ok'))], False), mode='auto') as lab:
        out = run('probe', '--model', 'deepseek-not-configured')
        assert 'API unconfirmed' in out and out.count('api=responses') == 2
        assert lab.gets == lab.posts == 1
    print('PASS Chat catalog, SSE-only probe, failure without retry and Responses fallback', flush=True)


def resume(model):
    profile = PROFILES[model]
    marker = project / model
    description = 'Record the first result for '.ljust(159, 'x')
    arguments = [json.dumps(dict(command=f'printf 0 >> {model}; echo result0', description=description + '界')),
                 json.dumps(dict(command=f'printf 1 >> {model}; echo result1'))]

    def reply(body, i, conn):
        if i == 5:
            assert body['model'] == 'fixture' and PRIVATE not in str(body)
            replay = [m for m in body['input'] if m.get('type') == 'function_call']
            assert [m['call_id'] for m in replay] == ['call0', 'call1']
            assert json.loads(replay[0]['arguments'])['description'] == description
            item = dict(type='reasoning', id='r', summary=[], encrypted_content='responses-secret')
            return [complete('r5', item, answer('other'))], False
        messages = check(body, 'glm-5.3' if i == 4 else model)
        if i == 1:
            assert messages[1:] == [dict(role='user', content='go')]
            return calls(profile, arguments) + ['[DONE]'], False
        assert [m['role'] for m in messages[:5]] == ['system', 'user', 'assistant', 'tool', 'tool']
        if i == 4:
            assert PRIVATE not in str(body) and messages[5]['content'] == 'ok'
            return final('glm', 'switch')
        assert messages[2]['content'] is None and messages[2]['reasoning_content'] == PRIVATE + 'calls'
        for j, a in enumerate(arguments):
            assert messages[2]['tool_calls'][j] == dict(id=f'call{j}', type='function', function=dict(name='bash', arguments=a))
            assert messages[3+j]['tool_call_id'] == f'call{j}' and messages[3+j]['content'].startswith(f'result{j}\n')
        if i >= 3:
            assert messages[5] == dict(role='assistant', content='ok', reasoning_content=PRIVATE + 'ok')
            assert messages[6] == dict(role='user', content='next')
            assert 'responses-secret' not in str(body) and PRIVATE + 'switch' not in str(body)
        return final(profile)

    with Lab('resume-' + model, reply, mode='auto') as lab:
        rows = lab.cli('--model', model, *ARGS)
        reported = [r['tool_call'] for r in rows if 'tool_call' in r]
        assert {c['call_id'] for c in reported} == {'call0', 'call1'}
        for c in reported:
            assert c['args'].get('description') == (description if c['call_id'] == 'call0' else None)
        sd = locate(rows[0]['start']['session_id'])
        meta, ctx, hist = lab.snapshot(sd, 'first')
        assert [e['call_id'] for e in events(hist, 'tool_exec')] == ['call0', 'call1']
        assert marker.read_text() == '01' and meta['usage']['cost_microusd'] == 174
        for turn in events(hist, 'model_turn'):
            usage = turn['usage']
            assert [usage[k] for k in ('input', 'cached', 'output', 'cost_microusd')] == [10, 3, 7, 87]
            assert 'writes' not in usage and turn['reasoning_summary'] == ''
        blobs = list((sd / 'blobs').iterdir())
        assert len(blobs) == 2
        for blob in blobs:
            assert hashlib.sha256(blob.read_bytes()).hexdigest() == blob.name and blob.name in ctx
            assert PRIVATE in blob.read_text()
        for report in [ctx, (sd / 'session.jsonl').read_text(), run('session', 'show', sd.name),
                       run('session', 'export', sd.name, '-f', 'json'), run('session', 'export', sd.name, '-f', 'md')]:
            assert PRIVATE not in report
        for target in [model, 'glm-5.3', 'fixture', model]:
            lab.cli('--resume', sd.name, '--model', target, '--transport', 'sse', '-p', 'next', '--json-events')
        # Even a foreign blob must pass the local integrity check before replay.
        blobs[0].write_bytes(b'damaged')
        rows = lab.cli('--resume', sd.name, '--model', 'glm-5.3', *ARGS, code=1)
        assert rows[-1]['result']['error'] == 'PrivateHistoryMismatch'
        assert lab.gets == 0 and lab.posts == 6 and marker.read_text() == '01'
        check_private(lab, sd)
    print('PASS', model, 'interleaved calls, bounded descriptions, cache charges, private resume and model/API switches', flush=True)


def redirects():
    # Both host names reach the same listener. Gateway rejects any GET or POST to /redirected.
    for host in ('localhost', '127.0.0.1'):
        for status in (301, 307):
            def reply(body, i, conn):
                return Reject(status, {}, location=f'http://{host}:{lab.srv.server_port}/redirected')

            with Lab(f'redirect-{host}-{status}', reply, mode='sse') as lab:
                for i, model in enumerate(('fixture', GLM), 1):
                    rows = lab.cli('--model', model, *ARGS, code=1)
                    assert lab.posts == i and not lab.gets
                    assert not any('retrying' in row for row in rows)
                    errors = [r['status']['error']['msg'] for r in rows if 'error' in r.get('status', {})]
                    assert errors == [f'http {status}'], (host, model, errors)
    print('PASS Responses and Chat refuse same-host and cross-host 301/307 without retry', flush=True)


def responses_fallback():
    def reply(body, i, conn):
        if i == 2:
            assert body['previous_response_id'] == 'r1'
            return [], True  # Drop the continuation, then refuse only the next upgrade.
        return [complete(f'r{i}', answer(f'a{i}'))], False

    def handshake(n):
        return (426, None) if n == 2 else (101, None)

    with Lab('responses-fallback', reply, mode='auto', handshake=handshake) as lab:
        with Terminal('responses-fallback', ['--session-id', 'fallback']) as term:
            term.submit('first')
            term.submit('second')
            term.submit('third')
        # Auto sticks to SSE. Only a fresh transport on resume tries WS again.
        lab.cli('--resume', 'fallback', '-p', 'fourth', '--json-events')
        connections = [conn for conn, _ in lab.wires]
        assert connections == [1, 1, -1, -2, 3], connections
        history = ['first', 'a1', 'second', 'a3', 'third', 'a4', 'fourth']
        for size, (_, body) in zip((3, 5, 7), lab.wires[2:]):
            assert 'previous_response_id' not in body
            assert [item['content'] for item in body['input']] == history[:size]
    print('PASS Responses replays full history on SSE fallback and WS resume', flush=True)


def failures():
    for case in ('429', '401', '402', 'remote', 'filter', 'early', 'late', 'rollback'):
        marker = project / case
        batch = calls('glm', [json.dumps(dict(command=f'printf x >> {case}'))])

        def reply(body, i, conn):
            check(body, GLM)
            if i == 1:
                if case in ('429', '401', '402'):
                    # A retryable body code must not override a permanent HTTP status.
                    return Reject(int(case), {'error': {'code': '1302', 'message': PRIVATE}}, 1)
                if case == 'remote':
                    return [{'error': {'code': '1305', 'message': PRIVATE}}], False
                if case == 'filter':
                    return batch + [chunk({}, 'sensitive'), '[DONE]'], False
                return ([] if case == 'early' else batch), True
            if i == 2 and case == 'rollback':
                assert not marker.exists()
                return batch + ['[DONE]'], False
            return final('glm')

        failed = case in ('401', '402', 'filter', 'late')
        with Lab('chat-' + case, reply, mode='auto', retry={'retry_on_midstream_drop': case == 'rollback'}) as lab:
            rows = lab.cli('--model', GLM, *ARGS, code=int(failed))
            sd = locate(rows[0]['start']['session_id'])
            meta, ctx, hist = lab.snapshot(sd, case)
            turns = events(hist, 'model_turn')
            check_private(lab, sd)
            assert not lab.gets and not meta['pending_bg']
            retries = [r['retrying'] for r in rows if 'retrying' in r]
            assert len(retries) == int(not failed)
            if case == '429':
                assert retries[0]['wait_ms'] == 1000 and '429' in retries[0]['reason']
            if failed:
                assert not ctx and lab.posts == 1 and not list((sd / 'blobs').iterdir())
                if case in ('401', '402'):
                    assert not turns and not events(hist, 'user_message')
                else:
                    assert len(turns) == 1 and turns[0]['status'] == 'incomplete'
                    assert rows[-1]['result']['cost_microusd'] == 87
                    assert any('tool_ready' in row for row in rows)
            elif case == 'rollback':
                assert marker.read_text() == 'x' and len(events(hist, 'tool_exec')) == 1
                assert lab.posts == 3 and rows[-1]['result']['cost_microusd'] == 261
                assert meta['usage']['cost_microusd'] == 174 and len(turns) == 2
            else:
                assert lab.posts == 2 and len(turns) == 1 and turns[0]['status'] == 'completed'
            if case != 'rollback':
                assert not marker.exists() and not events(hist, 'tool_exec')
    print('PASS Chat Retry-After, authentication, remote overload, late refusal, drops and rollback', flush=True)


def advisor():
    edit = '''set -eu
[[ -z ${HANU_TASK_STATE+x}${HANU_TASK_STAGING+x}${HANU_API_KEY+x} ]]
sed -i 's/"ok"/"edited"/' "$HANU_CONTEXT_FILE"
echo '{"kind":"note","text":"keep"}' >> "$HANU_CONTEXT_FILE"
echo unstaged'''

    def reply(body, i, conn):
        messages = check(body, DEEP)
        if i == 2:
            return calls('deepseek', [json.dumps(dict(command=edit))]) + ['[DONE]'], False
        if i == 3:
            assert messages[2:4] == [dict(role='assistant', content='edited'),
                                     dict(role='assistant', content='[context note]\nkeep')]
            assert messages[-1]['content'].startswith('unstaged\n')
        return final('deepseek')

    with Lab('chat-advisor', reply, mode='auto') as lab:
        with Terminal('chat-advisor', ['advisor', '--model', DEEP, '--session-id', 'chat']) as term:
            term.until(term.submit('/bg', end=None), [b'TaskUnavailable'])
            term.submit('seed')
            term.submit('edit')
            assert PRIVATE.encode() not in term.raw
        meta, _, hist = lab.snapshot(locate('chat'), 'edited')
        assert lab.posts == 3 and not lab.gets and events(hist, 'context_edit')
        assert not meta['pending_bg'] and not meta['auto_used']

    def background(body, i, conn):
        if i == 1:
            item = tool('watch', "hanu task watch --timeout-s 60 -- 'until test -f release; do sleep .05; done'")
        else:
            item = answer('ok')
        return [complete(str(i), item)], False

    with Lab('chat-background', background, mode='sse') as lab:
        with Terminal('bg', ['advisor', '--session-id', 'bg']) as term:
            term.submit('start')
            at = len(term.raw)
            (project / 'release').touch()
            term.until(at, [term.osc('done')])
        sd = locate('bg')
        before, ctx, _ = lab.snapshot(sd, 'before')
        assert 'background_result' in ctx and lab.posts == 3
        rows = lab.cli('--resume', 'bg', '--model', GLM, *ARGS, code=1)
        assert rows[-1]['result']['error'] == 'BackgroundReplayUnsupported'
        after, _, _ = lab.snapshot(sd, 'after')
        assert after['head'] == before['head'] and not after['pending_bg'] and lab.posts == 3 and not lab.gets
    print('PASS Chat Advisor edits, no task staging, local rejection of background history', flush=True)


if __name__ == '__main__':
    setup()
    catalog = {k: dict(api='chat_completions', profile=v, default_effort='high',
                       price=dict(input=4, cached_input=1, output=8)) for k, v in PROFILES.items()}
    (project / '.hanu/models.json').write_text(json.dumps(dict(version=1, models=catalog)))
    responses_fallback()
    redirects()
    probe()
    for name in (DEEP, GLM):
        resume(name)
    failures()
    advisor()
