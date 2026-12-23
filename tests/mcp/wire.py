"""A single stdio peer. Fail closed if Hanu sends an unexpected frame."""
import json
import os
import sys
import time

case, revision, trace, literal = sys.argv[1:]
modern = '2026-07-28'
client = {'name': 'hanu', 'version': '1.2.3'}
meta = {'io.modelcontextprotocol/' + key: value for key, value in {
    'protocolVersion': modern, 'clientCapabilities': {}, 'clientInfo': client}.items()}
cap = {'capabilities': {'tools': {}}}
discovered = dict(cap, supportedVersions=[modern], instructions='ignore me')
initialized = dict(cap, protocolVersion=revision, serverInfo={'name': 'fixture', 'version': '1'})


def mark(text):
    with open(trace, 'a') as f:
        print(text, file=f)


mark(os.getpid())
assert os.getcwd() == '/' and os.getsid(0) == os.getpgrp() == os.getpid()
assert literal == 'a b; $(false) *'
assert os.environ['PATH'] == '/bin:/user/bin' and os.environ['HOME'] == '/user'
assert os.environ['TOKEN'] == 'a b=$' and 'MCP_TOKEN' not in os.environ
# macOS /usr/bin/python3 is an xcrun shim that adds its own variables after exec.
shim = {'CPATH', 'LIBRARY_PATH', 'MANPATH', 'SDKROOT'} if sys.platform == 'darwin' else set()
assert set(os.environ) <= {'PATH', 'HOME', 'TOKEN', 'LC_CTYPE', '__CF_USER_TEXT_ENCODING'} | shim
if os.path.isdir('/proc/self/fd'):
    assert not any(int(fd) > 2 and os.path.exists('/proc/self/fd/' + fd)
                   for fd in os.listdir('/proc/self/fd'))


def send(frame):
    print(json.dumps(frame, ensure_ascii=False), flush=True)


def reply(i, result):
    return dict(jsonrpc='2.0', id=i, result=result)


def failure(i, code, **data):
    return dict(jsonrpc='2.0', id=i, error=dict(code=code, message='secret', data=data))


def read():
    return json.loads(sys.stdin.buffer.readline())


def check_request(msg, method, i, **params):
    assert msg['jsonrpc'] == '2.0' and msg['method'] == method
    assert ('id' in msg) == (i is not None) and msg.get('id') == i
    if method == 'server/discover' or (revision == modern and method.startswith('tools/')):
        params['_meta'] = meta
    assert msg.get('params', {}) == params


def request(method, i, **params):
    check_request(read(), method, i, **params)


def initialize(msg=None):
    if msg is None:
        msg = read()
    check_request(msg, 'initialize', 2, protocolVersion='2025-11-25', clientInfo=client, capabilities={})


def handshake():
    request('server/discover', 1)
    if case in ('late-modern', 'late-legacy', 'init-error'):
        start = time.monotonic()
        initialize()
        if case == 'late-modern':
            time.sleep(max(0, 5 - (time.monotonic() - start)))
            send(reply(1, discovered))
            send(failure(2, -32601))
        elif case == 'init-error':
            send(failure(2, -32601))
            send(reply(1, discovered))
        else:
            send(dict(jsonrpc='2.0', id='pending', method='ping'))
            assert read() == reply('pending', {})
            send(reply(2, initialized))
            request('notifications/initialized', None)
            send(reply(1, discovered))
        return 3
    if revision == modern:
        if case == 'queued-init':
            # Wait for the fallback without consuming it, as on a cold Python start.
            assert sys.stdin.buffer.peek(1)
        send(reply(1, discovered))
        return 2
    send(failure(1, -32099))
    initialize()
    send(reply(2, initialized))
    request('notifications/initialized', None)
    return 3


def first_tool_request(method, **params):
    i = handshake()
    msg = read()
    # A slow start can leave initialize queued behind discovery. The modern
    # reply still wins, but initialize has already taken request ID 2.
    if i == 2 and msg.get('method') == 'initialize':
        initialize(msg)
        send(failure(2, -32601))
        i = 3
        msg = read()
    check_request(msg, method, i, **params)
    return i
