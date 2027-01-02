import json
import os
import select
import signal
import sys
import threading
import time
from wire import (case, discovered, failure, first_tool_request, handshake,
                  initialize, mark, read, reply, request, send)


def cancelled(i):
    msg = read()
    assert msg['method'] == 'notifications/cancelled' and 'id' not in msg
    assert msg['params']['requestId'] == i
    assert not sys.stdin.buffer.read()
    mark('cancelled')


if case.startswith('probe-'):
    request('server/discover', 1)
    if case == 'probe-silent':
        cancelled(1)
    elif case == 'probe-exit':
        sys.exit(7)
    elif case == 'probe-noisy':
        sys.stderr.write('x' * (256 * 1024) + '\nlast words\n')
        sys.exit(7)
    elif case == 'probe-killed':
        os.kill(os.getpid(), signal.SIGKILL)
    elif case == 'probe-stuck':
        os.close(1)
        time.sleep(60)
    elif case == 'probe-closed':
        os.close(0)
        send(reply(1, discovered))
    elif case == 'probe-both':
        initialize()
        cancelled(1)
    elif case == 'probe-invalid-init':
        send(failure(1, -32601))
        initialize()
        send(reply(2, dict(protocolVersion='2025-06-18', capabilities={'tools': {}})))
    elif case == 'probe-init':
        send(failure(1, -32601))
        initialize()
        assert not sys.stdin.buffer.read()
        mark('eof')
    elif case == 'probe-new':
        send(failure(1, -32022, supported=['2027-01-01', '2028-01-01']))
    elif case == 'probe-version':
        send(reply(1, dict(discovered, supportedVersions=['2024-11-05'])))
    elif case == 'probe-cap':
        send(reply(1, dict(discovered, capabilities={})))
    else:
        send(failure(1, -int(case[6:]), supported=['2025-11-25']))
    sys.exit()

if case == 'stderr':
    noise = b'x' * (256 * 1024)
    sys.stderr.buffer.write(noise)
    sys.stderr.buffer.flush()
    idx = first_tool_request('tools/call', name='echo', arguments={})
    response = json.dumps(reply(idx, dict(resultType='complete', content=[dict(type='text', text='ok')])))
    print(response[:20], end='', flush=True)
    sys.stderr.buffer.write(noise)
    sys.stderr.buffer.flush()
    print(response[20:], flush=True)
    sys.exit()

if case == 'stderr-flood':
    def flood():
        while not done.is_set():
            os.write(2, b'x' * 65536)

    done = threading.Event()
    noise = threading.Thread(target=flood)
    noise.start()
    idx = first_tool_request('tools/call', name='echo', arguments={})
    send(reply(idx, dict(resultType='complete', content=[dict(type='text', text='ok')])))
    assert not sys.stdin.buffer.read()
    done.set()
    noise.join()
    os.write(2, b'x' * (512 * 1024))
    mark('eof')
    sys.exit()

if case == 'stalled-write':
    handshake()
    time.sleep(10)
    sys.exit()
if case in ('dropped', 'rpc', 'cancel'):
    idx = first_tool_request('tools/call', name='echo', arguments={})
    mark('called')
    if case == 'rpc':
        send(failure(idx, -32602))
    if case == 'cancel':
        signal.signal(signal.SIGTERM, lambda *_: mark('term'))
        cancelled(idx)
        time.sleep(10)
    sys.exit()
idx = first_tool_request('tools/list')
tool = dict(name='abc', inputSchema={'type': 'object'})
if case in ('eof', 'eof-grandchild', 'ignore-eof'):
    if case == 'eof-grandchild':
        pid = os.fork()
        if pid == 0:
            time.sleep(10)
            os._exit(0)
        mark(pid)
    if case == 'ignore-eof':
        signal.signal(signal.SIGTERM, lambda *_: mark('term'))
    send(reply(idx, {'tools': []}))
    assert not sys.stdin.buffer.read()
    mark('eof')
    if case == 'ignore-eof':
        time.sleep(10)
elif case == 'invalid-utf8':
    sys.stdout.buffer.write(b'{"jsonrpc":"2.0","id":2,"result":{"tools":[],"x":"\xff"}}\n')
elif case == 'partial':
    print('{"jsonrpc":"2.0","id":2,"result":{"tools":[]}}', end='')
    sys.exit(127)  # A server exit is not an exec failure.
elif case == 'oversize':
    print('x' * (1024 * 1024 + 1), end='', flush=True)
    time.sleep(10)
elif case == 'flood':
    while True:
        send(dict(jsonrpc='2.0', method='notifications/note', params={'x': 'a' * 900000}))
elif case == 'missing':
    send(dict(jsonrpc='2.0', id=idx))
elif case == 'name':
    send(reply(idx, {'tools': [dict(tool, name='bad name'), tool], 'nextCursor': 'next'}))
    request('tools/list', idx + 1, cursor='next')
    send(reply(idx + 1, {'tools': [dict(tool, name='中文'), dict(tool, name='xyz')]}))
elif case == 'name-type':
    send(reply(idx, {'tools': [dict(tool, name=1)]}))
elif case == 'skipped-limit':
    send(reply(idx, {'tools': [dict(tool, name='bad name')], 'nextCursor': 'next'}))
    request('tools/list', idx + 1, cursor='next')
    send(reply(idx + 1, {'tools': [dict(tool, name=str(i)) for i in range(256)]}))
elif case == 'both':
    send(dict(failure(idx, 7), result={'tools': []}))
elif case == 'server-request':
    send(dict(jsonrpc='2.0', id='a', method='sampling/createMessage'))
elif case == 'batch':
    send([reply(idx, {'tools': []})])
elif case == 'schema':
    send(reply(idx, {'tools': [dict(tool, inputSchema={'type': 'array'})]}))
elif case == 'duplicate':
    send(reply(idx, {'tools': [tool], 'nextCursor': 'next'}))
    request('tools/list', idx + 1, cursor='next')
    send(reply(idx + 1, {'tools': [tool]}))
elif case == 'tools':
    send(reply(idx, {'tools': [dict(tool, name=str(i)) for i in range(257)]}))
elif case == 'pages':
    for i in range(32):
        if i:
            request('tools/list', idx+i, cursor=str(i))
        send(reply(idx+i, {'tools': [], 'nextCursor': str(i+1)}))
elif case == 'timeout':
    while True:
        send(dict(jsonrpc='2.0', method='notifications/progress'))
        if select.select([sys.stdin], [], [], 0.01)[0]:
            cancelled(idx)
            break
