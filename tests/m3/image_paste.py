"""A pasted image path goes out as the file's exact bytes; any other paste stays text."""
import base64, os, pathlib, sys
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, complete, project, setup, wait, write_png


def shows(t, *texts):
    for text in texts:
        wait(lambda: t.pump(.02) or text in '\n'.join(t.screen.lines()), text)


def paste(t, text, keys=b''):
    os.write(t.fd, b'\x1b[200~' + text.encode() + b'\x1b[201~' + keys)


def last(lab):
    return [item['content'] for item in lab.wires[-1][1]['input'] if item.get('role') == 'user'][-1]


def message(text, *files):
    return [dict(type='input_text', text=text)] + [
        dict(type='input_image', image_url=f'data:image/{kind};base64,' + base64.b64encode(data).decode()) for kind, data in files]


def paths():
    shot, photo, note = project / 'my shot.png', project / 'photo.txt', project / 'note.png'
    write_png(shot)
    photo.write_bytes(b'\xff\xd8\xff\xe0 the type comes from these bytes')
    note.write_text('text')
    png, jpeg = ('png', shot.read_bytes()), ('jpeg', photo.read_bytes())
    reply = lambda body, i, conn: ([complete(str(i), answer(f'SAW {i}'))], False)
    with Lab('paste-image', reply) as lab:
        with Terminal('paste-image', ('--session-id', 'pictures')) as t:
            paste(t, str(note), b' is text\r')
            shows(t, 'SAW 1')
            assert last(lab) == f'{note} is text'
            paste(t, f'see {shot}', b'\r')
            shows(t, 'SAW 2')
            assert last(lab) == f'see {shot}'
            paste(t, f"'{shot}' file://{photo} \n")
            shows(t, '[Image #1] [Image #2]')
            shot.unlink()  # a temporary screenshot can go once it is in the draft
            os.write(t.fd, b' why?\r')
            shows(t, 'SAW 3', 'Image #1 · PNG · 1 KB', 'Image #2 · JPEG · 1 KB')
            assert last(lab) == message('[Image #1] [Image #2] why?', png, jpeg)
        with Terminal('resume-image', ('--resume', 'pictures')) as t:
            shows(t, '❯ [Image #1] [Image #2] why?', 'Image #1 · PNG · 1 KB', 'Image #2 · JPEG · 1 KB')
            os.write(t.fd, b'\x1b[A')
            shows(t, '❯ why?')
            os.write(t.fd, b'\r')
            shows(t, 'SAW 4')
            assert last(lab) == 'why?' and message('[Image #1] [Image #2] why?', png, jpeg) in [
                item.get('content') for item in lab.wires[-1][1]['input']]
    print('PASS image_paste: exact bytes, text, resume and recall', flush=True)


def clipboard():
    tools = project / 'tools'
    tools.mkdir()
    write_png(tools / 'clip.png')
    fake = tools / 'wl-paste'
    fake.write_text(f'#!/bin/sh\ncd {tools}\n[ ! -e hang ] || exec sleep 60\nexec cat clip.png\n')
    fake.chmod(0o755)
    (project / 'wl-paste').write_text('#!/bin/sh\n')  # never the one in the current directory
    (project / 'wl-paste').chmod(0o755)
    os.environ['PATH'] = f'.:{tools}:{os.environ["PATH"]}'
    with Lab('clipboard', lambda body, i, conn: ([complete(str(i), answer('SEEN'))], False)) as lab, Terminal('clipboard') as t:
        os.write(t.fd, b'look \x16')
        shows(t, 'look [Image #1]')
        os.write(t.fd, b'\r')
        shows(t, 'SEEN')
        assert last(lab) == message('look [Image #1]', ('png', (tools / 'clip.png').read_bytes()))
        (tools / 'hang').touch()
        os.write(t.fd, b'\x16typed\r')
        shows(t, 'Reading image', '❯ typed')
        shows(t, 'Clipboard did not respond')
        (tools / 'hang').unlink()
        (tools / 'clip.png').write_text('')
        os.write(t.fd, b'\x16')
        shows(t, 'No picture in the clipboard', '❯ typed')
        paste(t, ' pasted')
        shows(t, '❯ typed pasted')
        os.write(t.fd, b'\x03')
    print('PASS image_paste: Ctrl+V', flush=True)


if __name__ == '__main__':
    setup()
    paths()
    clipboard()
