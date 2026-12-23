"""--image sends exact bytes, every replay repeats them, and a bad file stops before a session exists."""
import base64, hashlib, json, os, pathlib, stat, subprocess, sys
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from apis import GLM, final
from fixture import Lab, answer, complete, exe, locate, outputs, project, setup, tool, users, write_png
from messages import OPUS, stream


def run(*args, stdin=''):
    return subprocess.run([exe, *args], cwd=project, input=stdin, capture_output=True, text=True, timeout=60)


def main():
    setup()
    png, jpeg = project / 'shot.png', project / 'photo.txt'
    write_png(png)
    jpeg.write_bytes(b'\xff\xd8\xff\xe0 the type comes from these bytes')
    look = [dict(type='input_text', text='look')] + [
        dict(type='input_image', image_url=f'data:image/{kind};base64,' + base64.b64encode(path.read_bytes()).decode())
        for kind, path in (('png', png), ('jpeg', jpeg))]

    # The tool result continues the WS response alone. That socket drops, and SSE replays everything.
    def reply(body, i, conn):
        return [complete(str(i), tool('call', 'true') if i == 1 else answer('ok'))] if i != 2 else [], i == 2

    with Lab('images', reply, mode='auto', handshake=lambda n: (101, None) if n == 1 else (404, 'none')) as lab:
        with subprocess.Popen([exe, '--session-id', 'images', '-p', 'look', '--image', 'shot.png', '--image', jpeg,
                               '--json-events'], cwd=project, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as chat:
            next(row for row in chat.stdout if row.startswith('{"result"'))
            chat.communicate('{"user":"next"}\n', timeout=15)
        size = [('png', png.stat().st_size), ('jpeg', jpeg.stat().st_size)]
        png.rename(project / 'moved.png')
        lab.cli('--resume', 'images', '-p', 'again', '--json-events')
        first, live, fallback, second, resumed = [body for _, body in lab.wires]
        assert users(first) == users(fallback) == [look] and outputs(fallback) == outputs(live) == live['input']
        assert users(second) == [look, 'next'] and users(resumed) == [look, 'next', 'again']
        stored = lab.cli('session', 'log', 'images')[1]['kind']['user_message']['images']
        assert stored == [dict(type=kind, bytes=n) for kind, n in size], stored
        assert 'base64' not in (locate('images') / 'session.jsonl').read_text()
        print('PASS first send, WS continuation, SSE fallback, next turn and resume', flush=True)

    os.environ['HANU_EXTRA_HEADERS'] = '{"X-Test":"fixture-extra"}'
    apis = {GLM: dict(api='chat_completions', profile='glm'), OPUS: dict(api='messages')}
    (project / '.hanu/models.json').write_text(json.dumps(dict(version=1, models=apis)))
    data = [(kind, base64.b64encode((project / name).read_bytes()).decode()) for kind, name in (('png', 'moved.png'), ('jpeg', jpeg.name))]
    for api, model, reply, pictures in [
        ('chat', GLM, final(GLM),
         [dict(type='image_url', image_url=dict(url=f'data:image/{kind};base64,{text}')) for kind, text in data]),
        ('messages', OPUS, (stream('answer'), False),
         [dict(type='image', source=dict(type='base64', media_type='image/' + kind, data=text)) for kind, text in data]),
    ]:
        with Lab('images-' + api, lambda *_: reply, mode='sse') as lab:
            lab.cli('--model', model, '--session-id', api, '-p', 'look', '--image', 'moved.png', '--image', jpeg.name, '--json-events')
            lab.cli('--model', model, '--resume', api, '-p', 'again', '--json-events')
            sent, resumed = [[x['content'] for x in body['messages'] if x['role'] == 'user'] for _, body in lab.wires]
            look_there = [dict(type='text', text='look'), *pictures]
            assert sent == [look_there] and resumed[0] == look_there and len(resumed) == 2, (sent, resumed)
        print('PASS', api, 'sends and replays exact image bytes', flush=True)

    with Lab('images-refused', lambda b, i, c: ([complete(str(i), tool('call', 'true') if i == 1 else answer('ok'))], False), mode='sse') as lab:
        big = project / 'big.png'
        big.write_bytes((project / 'moved.png').read_bytes().ljust(10 * 1024 * 1024 + 1, b'\0'))
        (project / 'fake.png').write_text('not an image')
        with open(project / 'wide.png', 'wb') as wide:
            wide.truncate(9 * 1024 * 1024)
        os.mkfifo(project / 'pipe.png')
        for prompt, images, code, why in [
            ('x', ['missing.png'], 1, "image 'missing.png': FileNotFound"),
            ('x', ['fake.png'], 1, "image 'fake.png': not a PNG or JPEG file"),
            ('x', ['pipe.png'], 1, "image 'pipe.png': not a regular file"),
            ('x', ['fake.png', 'big.png'], 1, "image 'big.png': larger than 10 MiB"),
            ('x', ['wide.png', 'wide.png', 'missing.png'], 1, "image 'wide.png': larger than 16 MiB together"),
            ('/segment', [jpeg], 2, '--image needs a prompt, not a command'),
        ]:
            r = run('--session-id', 'big', '-p', prompt, *[a for image in images for a in ('--image', image)])
            assert r.returncode == code and why in r.stderr, r
        assert not lab.wires and not list(pathlib.Path('/tmp/data/hanu/sessions').glob('*/big'))
        big.write_bytes(big.read_bytes()[:-1])
        # Two copies would pass the total, so the request after the tool call must not add the file again.
        (project / 'link.png').symlink_to('big.png')
        r = run('--session-id', 'big', '-p', 'x', '--image', 'link.png')
        assert r.returncode == 0 and len(lab.wires) == 2, r
        r = run('--resume', 'big', '-p', 'y', '--image', 'big.png')
        assert r.returncode == 1 and 'rewind or drop an earlier image' in r.stderr and len(lab.wires) == 2, r
        blob = locate('big') / 'blobs' / hashlib.sha256(big.read_bytes()).hexdigest()
        blob.unlink()
        os.mknod(blob, stat.S_IFSOCK | 0o600)
        r = run('--resume', 'big', '-p', 'y')
        assert r.returncode == 1 and 'ImageUnavailable' in r.stderr and 'rewind before it' in r.stderr and len(lab.wires) == 2, r
        print('PASS bad files, a damaged blob, a command and both size limits stop before a request', flush=True)


if __name__ == '__main__':
    main()
