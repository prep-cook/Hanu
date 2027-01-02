"""Exercise the stdio CLI directly and through the model's only tool, Bash."""
import hashlib
import json
import os
import pathlib
import pty
import select
import shutil
import signal
import socket
import subprocess
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, answer, complete, exe, outputs, project, records, setup, tool


schema = {'type': 'object', 'properties': {'text': {'type': 'string'}}}
media = [{'type': kind, 'data': 'YWJj', 'mimeType': kind + '/test'} for kind in ('image', 'audio')]
media += [{'type': 'resource', 'resource': {'uri': 'file:///ignored', 'text': 'not printed'}},
          {'type': 'resource_link', 'name': 'link', 'uri': 'file:///ignored'}]
log = records / 'server'
handoff = str(records / 'handoff')
literal = 'a b; $HOME * $(false)'


def serve():
    with log.open('a', buffering=1) as events:
        print('spawn', file=events)
        assert os.getcwd() == '/' and sys.argv[2:] == [literal, '']
        assert os.environ['TOKEN'] == 'binding-value'
        assert os.environ['PATH'] and os.environ['HOME']
        assert not {'MCP_TEST', 'HANU_API_KEY', 'UNRELATED', 'XDG_DATA_HOME'} & os.environ.keys()
        print('private-stderr', file=sys.stderr, flush=True)
        if 'BROKEN' in os.environ:
            sys.exit('\x1b[2Jcannot start with ' + os.environ['TOKEN'])
        for line in sys.stdin:
            req = json.loads(line)
            method, params = req['method'], req['params']
            print(method, file=events)
            response = {'jsonrpc': '2.0', 'id': req['id']}
            if method == 'server/discover':
                result = {'supportedVersions': ['2026-07-28'], 'capabilities': {'tools': {}}}
            elif method == 'tools/list':
                result = {'tools': [{'name': name, 'description': 'Echo text', 'inputSchema': schema}
                                    for name in ['echo', '--help']]}
            elif method == 'tools/call':
                name = params['name']
                if name == 'wait':
                    # Give the test the read end before it signals Hanu. The pipe
                    # retains the cancellation even if shutdown kills this server.
                    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as peer:
                        peer.connect(handoff)
                        socket.send_fds(peer, [str(req['id']).encode()], [sys.stdin.fileno()])
                    signal.pause()
                    return
                if name == 'drop':
                    break
                if name == 'rpc':
                    response['error'] = {'code': -32001, 'message': 'private-message', 'data': 'private-data'}
                text = params['arguments'].get('text', name)
                content = [{'type': 'text', 'text': text}]
                if name == 'mixed':
                    content += media + [{'type': 'text', 'text': 'last'}]
                result = {'resultType': 'complete', 'content': [] if name == 'structured' else content,
                          'structuredContent': [1, True, None]}
                if name == 'fail':
                    result['isError'] = True
            else:
                continue  # A late modern handshake can cross initialize.
            if 'error' not in response:
                response['result'] = result
            print(json.dumps(response), flush=True)
        if 'LOUD' in os.environ:
            sys.stderr.write('x' * (4 * 1024 * 1024))
            sys.stderr.flush()
            print('finished', file=events)


if sys.argv[1:] and sys.argv[1] == 'serve':
    serve()
    sys.exit()

setup()
os.environ.update(MCP_TEST='binding-value', UNRELATED='unrelated')
config = pathlib.Path(os.environ['XDG_CONFIG_HOME']) / 'hanu/config.json'
local = project / '.hanu/config.json'
server = {'transport': 'stdio', 'command': sys.executable, 'args': [__file__, 'serve', literal, ''],
          'env': {'TOKEN': 'MCP_TEST'}}
servers = {'fixture42': server}


def cli(*args, code=0):
    env = os.environ.copy()
    del env['HANU_API_KEY']
    res = subprocess.run([exe, '-C', project, 'mcp', *args], env=env, capture_output=True, text=True, timeout=90)
    assert res.returncode == code, (args, res.returncode, res.stderr)
    assert 'private-' not in res.stderr and 'binding-value' not in res.stdout + res.stderr
    return res


assert cli('ls').stdout.split() == ['SERVER', 'TOOL', 'STATUS']
assert cli('ls', '-f', 'json').stdout == '[]\n'
config.parent.mkdir(exist_ok=True)
config.write_text(json.dumps({'mcp_servers': servers, 'context_budget': 'unrelated'}))
local.write_text('{"mcp_servers":{}}')
for args in [('ls',), ('show', 'fixture42', 'echo'), ('call', 'fixture42', 'echo', '{}')]:
    assert cli(*args, code=1).stderr == 'hanu: .hanu/config.json does not work: mcp_servers is a user-only key; correct it\n'
local.write_text('{"mcp_servers":null}')
for bad in ['[]', '{}{}', '{', '{"x":1,"x":2}', ' ' * 65536 + '{}']:
    assert not cli('call', 'fixture42', 'echo', bad, code=2).stdout
assert not log.exists()
config.write_text(json.dumps({'mcp_servers': {**servers, 'absent': dict(server, env={'TOKEN': 'MCP_MISSING'})}}))
partial = cli('ls', '-f', 'json', code=1)
missing = 'error: absent: MissingEnvironment: MCP_MISSING is unset or empty\n'
assert partial.stderr == missing, partial.stderr
assert cli('show', 'absent', 'echo', code=1).stderr == missing
os.environ['MCP_MISSING'] = ''
assert cli('call', 'absent', 'echo', '{}', code=1).stderr == missing
del os.environ['MCP_MISSING']
assert json.loads(partial.stdout) == [dict(server='absent', tool=None, status='unavailable'),
                                     dict(server='fixture42', tool='--help', status='live'),
                                     dict(server='fixture42', tool='echo', status='live')]
assert log.read_text().splitlines().count('spawn') == 1
assert 'Echo text' in cli('show', 'fixture42', 'echo').stdout
projected = cli('show', 'fixture42', '--format', 'json', '-c', 'input_schema', '--column', 'tool', '--', '--help')
assert list(json.loads(projected.stdout).items()) == [('input_schema', schema), ('tool', '--help')]
assert cli('call', 'fixture42', '--', '--help', '{}').stdout == '--help\n'
call = ('call', 'fixture42')
body = json.dumps({'text': 'first\nsecond\x1b\n'})
assert cli(*call, 'mixed', body, '-f', 'table').stdout == (
    'first\nsecond\\x1b\n[image]\n[audio]\n[resource]\n[resource_link]\nlast\n')
projection = cli(*call, 'mixed', body, '-f', 'json', '-c', 'structured_content', '-c', 'tool')
assert list(json.loads(projection.stdout).items()) == [('structured_content', [1, True, None]), ('tool', 'mixed')]
assert cli(*call, 'structured', '{}').stdout == '[structured only: use -f json]\n'
assert cli(*call, 'fail', '{}', code=1).stdout == 'fail\n'
assert cli(*call, 'fail', '{}', '-c', 'is_error', code=1).stdout == 'is_error  yes\n'
row = json.loads(cli(*call, 'mixed', body, '-f', 'json').stdout)
assert row['content'][1:-1] == media and row['content'][0]['text'] == json.loads(body)['text']
assert row['structured_content'] == [1, True, None] and row['is_error'] is False
err = cli(*call, 'rpc', '{}', code=1).stderr
assert all(word in err for word in ('fixture42', 'tools/call', '-32001'))
log.write_text('')
assert 'effects unknown' in cli(*call, 'drop', '{}', code=1).stderr
assert log.read_text().splitlines().count('tools/call') == 1
# Only a terminal shows the stderr of a server that fails before the handshake.
broken = dict(server, env={'TOKEN': 'MCP_TEST', 'BROKEN': 'MCP_TEST'})
config.write_text(json.dumps({'mcp_servers': dict(servers, broken=broken)}))
summary = 'error: broken: server/discover: EndOfStream; the server exited with code 1\n'
assert cli('call', 'broken', 'echo', '{}', code=1).stderr == summary
for name, code, text in (('broken', 1, summary + '  stderr: private-stderr\n  stderr: \\x1b[2Jcannot start with [redacted]\n'),
                         ('fixture42', 0, '')):
    leader, follower = pty.openpty()
    with open(leader, 'rb', buffering=0) as screen:
        res = subprocess.run([exe, 'mcp', 'call', name, 'echo', '{}'], cwd=project, stdout=subprocess.PIPE, stderr=follower, timeout=90)
        shown = os.read(leader, 65536).decode().replace('\r\n', '\n') if select.select([screen], [], [], 0)[0] else ''
    os.close(follower)
    assert (res.returncode, shown) == (code, text), (res.returncode, shown)
# A healthy server can write a lot after stdin closes and still end by itself.
loud = dict(server, env={'TOKEN': 'MCP_TEST', 'LOUD': 'MCP_TEST'})
config.write_text(json.dumps({'mcp_servers': dict(servers, loud=loud)}))
assert cli('call', 'loud', 'echo', '{}').stdout == 'echo\n' and log.read_text().splitlines()[-1] == 'finished'
config.write_text(json.dumps({'mcp_servers': servers}))
with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as receiver:
    receiver.bind(handoff)
    receiver.settimeout(60)
    command = [exe, 'mcp', *call, 'wait', '{}']
    for sig in (signal.SIGINT, signal.SIGTERM):
        with subprocess.Popen(command, cwd=project, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            request_id, (fd,), _, _ = socket.recv_fds(receiver, 64, 1)
            with os.fdopen(fd) as messages:
                proc.send_signal(sig)
                stdout, stderr = proc.communicate(timeout=30)
                assert proc.returncode == 130 and not stdout and b'effects unknown' in stderr
                notice = json.load(messages)
                assert notice['method'] == 'notifications/cancelled'
                assert notice['params']['requestId'] == int(request_id)


def reply(body, i, conn):
    if i in (1, 6):
        item = answer('ready')
    elif i == 2:
        item = tool('list', 'hanu mcp ls')
    else:
        receipt = outputs(body)[-1]
        text = receipt['output']
        assert '[meter ' in text and 'result=exit:0' in text, text
        if i == 3:
            assert receipt['call_id'] == 'list' and 'fixture42' in text and 'echo' in text
            item = tool('show', 'hanu mcp show fixture42 echo')
        elif i == 4:
            assert receipt['call_id'] == 'show' and 'Echo text' in text and 'input_schema' in text
            item = tool('invoke', "hanu mcp call fixture42 echo '{\"text\":\"ok\"}'")
        else:
            assert i == 5 and receipt['call_id'] == 'invoke' and 'ok' in text.splitlines()
            assert log.read_text().splitlines().count('tools/call') == 1
            item = answer('echo complete')
    return [complete(str(i), item)], False


log.write_text('')
with Lab('mcp', reply, mode='sse', retry={'enabled': False}) as lab:
    rows = lab.cli('--json-events', '-p', 'before')
    sid = rows[0]['start']['session_id']
    config.write_text(json.dumps({'base_url': lab.base_url, 'mcp_servers': servers}))
    run = subprocess.run([exe, '--resume', sid, '-p', 'use echo'], cwd=project, capture_output=True, text=True, timeout=180)
    assert run.returncode == 0 and run.stdout == 'echo complete\n', run.stderr
    config.write_text(json.dumps({'base_url': lab.base_url}))
    lab.cli('--resume', sid, '--json-events', '-p', 'after')
    assert len(lab.wires) == 6
    first = lab.wires[0][1]
    line = 'If you need Hanu subcommands (MCP tools, skills, models, sessions, config, or feedback), run hanu --help in Bash.'
    assert first['instructions'].splitlines().count(line) == 1 and 'fixture42' not in first['instructions']
    assert [entry['name'] for entry in first['tools']] == ['bash']
    for _, body in lab.wires:
        assert body['instructions'] == first['instructions'] and body['tools'] == first['tools']
    init = lab.cli('session', 'log', sid)[0]['kind']['session_init']
    assert bytes(init['prompt_hash']['digest']) == hashlib.sha256(first['instructions'].encode()).digest()
    assert log.read_text().splitlines().count('tools/call') == 1

# The same binary under another name, outside PATH. Bash finds it as `hanu`, also after an update replaces the file.
renamed = pathlib.Path('/tmp/renamed/hanu-binary')
renamed.parent.mkdir()
shutil.copy(exe, renamed)
found = [
    f'hanu mcp ls && cp {renamed} {renamed}.new && mv {renamed}.new {renamed}',
    'timeout 60 hanu mcp ls',
]


def outside(body, i, conn):
    if i > 1:
        text = outputs(body)[-1]['output']
        assert 'result=exit:0' in text and 'fixture42' in text, text
    return [complete(str(i), tool(str(i), found[i - 1]) if i <= 2 else answer('found'))], False


with Lab('renamed', outside, mode='sse', retry={'enabled': False}) as lab:
    config.write_text(json.dumps({'base_url': lab.base_url, 'mcp_servers': servers}))
    path = [d for d in os.environ['PATH'].split(':') if not os.path.exists(d + '/hanu')]
    run = subprocess.run([renamed, '--json-events', '-p', 'find'], cwd=project, stdin=subprocess.DEVNULL, capture_output=True,
                         text=True, timeout=180, env={**os.environ, 'PATH': ':'.join(path)})
    assert run.returncode == 0 and len(lab.wires) == 3, run.stderr
    sid = json.loads(run.stdout.splitlines()[0])['start']['session_id']
    session, = pathlib.Path('/tmp/data/hanu/sessions').glob(f'*/{sid}')
    assert os.readlink(session / 'bin/hanu') == str(renamed)
    assert str(session / 'bin') not in (session / 'session.jsonl').read_text()
print('PASS: MCP stdio through Bash, stable resume instructions and a renamed binary')
