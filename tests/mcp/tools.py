import os
from wire import case, revision, modern, first_tool_request, send, read, reply, failure, request

notify = dict(jsonrpc='2.0', method='notifications/progress', params={})
tool = dict(name='a.B-_0', description='你好', inputSchema=dict(type='object', properties={}))
if case in ('list', 'queued-init'):
    idx = first_tool_request('tools/list')
    send(notify)
    send(reply(400, {}))
    send(failure(str(idx), -32021))
    ping = dict(jsonrpc='2.0', id='abc', method='ping')
    if revision == modern:
        send(ping)
        assert read() == reply('abc', {})
    else:
        other = dict(jsonrpc='2.0', id=32, method='sampling/createMessage')
        if revision == '2025-03-26':
            send([notify, ping, other])
            pong, unsupported = read()
        else:
            send(ping)
            pong = read()
            send(other)
            unsupported = read()
        assert pong == reply('abc', {})
        assert unsupported['id'] == 32 and unsupported['error']['code'] == -32601
    send(reply(idx, {'tools': [tool], 'nextCursor': ''}))
    request('tools/list', idx + 1, cursor='')
    send(failure(idx, -32601))
    send(reply(idx + 1, {'tools': [], 'nextCursor': 'a\nb'}))
    request('tools/list', idx + 2, cursor='a\nb')
    last = reply(idx + 2, {'tools': [dict(tool, name='A.B-_0')], 'nextCursor': None})
    os.close(0)
    send([last] if revision == '2025-03-26' else last)
elif case in ('late-modern', 'late-legacy', 'init-error'):
    idx = first_tool_request('tools/list')
    send(reply(idx, {'tools': []}))
else:
    idx = first_tool_request('tools/call', name='-test', arguments={'n': 123456789012345678901, 's': '\n'})
    blocks = [dict(type='text', text='line 1\nline 2'),
              dict(type='image', data='AA==', mimeType='image/png'),
              dict(type='audio', data='YWI=', mimeType='audio/wav'),
              dict(type='resource', resource=dict(uri='file:///private', text='a')),
              dict(type='resource', resource=dict(uri='x:1', blob='AQID'))]
    result = dict(content=blocks)
    if revision != '2025-03-26' or case == 'link':
        blocks.append(dict(type='resource_link', name='r', uri='https://example.org'))
    if revision != '2025-03-26' or case == 'object':
        result.update(isError=True, structuredContent={'ok': False})
    if revision == modern:
        result.update(resultType='complete', structuredContent=[42, None])
    if case == 'scalar':
        result['structuredContent'] = False
    if case == 'null':
        result.update(content=[], structuredContent=None)
    if case in ('input_required', 'unknown'):
        result['resultType'] = case
    if case == 'missing':
        del result['resultType']
    if case == 'bad64':
        blocks[-2]['resource']['blob'] = '!!!!!'
    if case == 'bad-block':
        blocks[0]['text'] = 12
    if case == 'bad-flag':
        result['isError'] = 1
    send(reply(idx, result))
