"""Fork a live TUI without taking its journal lock or disturbing its WS link."""
import json, os, pathlib, subprocess, sys, tempfile
from unittest.mock import patch
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from settings import see
from fixture import Lab, Terminal, answer, complete, exe, locate, project, setup, tool, users, wait


def background_fork():
    def reply(body, i, conn):
        if i == 1:
            cmd = """hanu task watch --timeout-s 60 -- 'touch bg-live; until test -f bg-release; do sleep .05; done; head -c 2097152 /dev/zero'"""
            return [complete('watch', tool('watch', cmd))], False
        return [complete(str(i), answer('done'))], False

    # Only the Docker runner supplies a small private /dev/shm. Never fill
    # the host's shared mount when running under namespace.sh.
    shm = pathlib.Path('/dev/shm')
    docker = pathlib.Path('/case/hanu').is_file() and shm.is_mount()
    with tempfile.TemporaryDirectory(dir=shm if docker else '/tmp') as data, \
            patch.dict(os.environ, XDG_DATA_HOME=data), Lab('bg-fork', reply) as lab:
        with Terminal('bg-fork', ['advisor', '--session-id', 'source']) as term:
            term.submit('launch')
            wait((project / 'bg-live').exists, 'live background process')
            source, = pathlib.Path(data).glob('hanu/sessions/*/source')
            args = ['--resume', 'source', '--fork', '--json-events', '--session-id', 'clone']
            failed, = lab.cli(*args, code=1)
            assert 'unsettled effects' in failed['start_error']['message']
            assert not (source.parent / 'clone').exists()
            at = len(term.raw)
            (project / 'bg-release').touch()
            term.until(at, [term.osc('done')])
            result, = [n['kind']['background_result'] for n in lab.cli('session', 'log', 'source')
                       if 'background_result' in n['kind']]
            archive = source / result['archive']
            assert archive.stat().st_size == 2097152
            term.submit('/branch side 0', end='idle')
            meta = json.loads((source / 'meta.json').read_bytes())
            assert meta['branch'] == 'side' and meta['head'] == 'root'
        orphan = archive.with_name('99-' + 'a' * 64 + '.log')
        orphan.touch(mode=0o600)
        original = (source / 'meta.json').read_bytes()
        if docker:
            fs = os.statvfs(data)
            available = fs.f_bavail * fs.f_frsize
            assert 2**21 < available <= 64 * 2**20, available
            with tempfile.TemporaryFile(dir=data) as fill:
                os.posix_fallocate(fill.fileno(), 0, available - 512 * 1024)
                failed, = lab.cli(*args, code=1)
                assert failed['start_error']['code'] == 'NoSpaceLeft', failed
                assert not (source.parent / 'clone').exists()
        start = lab.cli(*args)[0]['start']
        assert start['forked_from'] == 'source' and not start['unknown_bg']
        clone = source.parent / 'clone' / result['archive']
        assert archive.stat().st_nlink == clone.stat().st_nlink == 1 and not archive.samefile(clone)
        assert archive.read_bytes() == clone.read_bytes() == bytes(2097152)
        assert (source / 'meta.json').read_bytes() == original and orphan.exists()
        with clone.open('r+b') as out:
            out.write(b'X')
        assert archive.read_bytes() == bytes(2097152)
        lab.cli('--resume', 'source', '--json-events')
        assert archive.exists() and not orphan.exists()
        assert len(lab.wires) == 3
    print('PASS pending fork refused, private off-branch archive, exclusive orphan cleanup', flush=True)


def main():
    setup()
    background_fork()

    def reply(body, i, conn):
        if body['input'][-1].get('content') == 'ARCHIVE':
            return [complete('archive', tool('spill', 'seq 10000'))], False
        if body['input'][-1].get('content') == 'ACTIVE':
            return [complete('active', tool('hold', 'touch running; while [ ! -f release ]; do sleep .05; done'))], False
        return [complete('r' + str(i), answer('done'))], False

    catalog = pathlib.Path(os.environ['XDG_CONFIG_HOME']) / 'hanu/models.json'
    catalog.write_text(json.dumps({'version': 1, 'models': {
        'fixture': {'api': 'responses', 'default_effort': 'low'},
        'variant': {'api': 'responses', 'default_effort': 'high'},
    }}))
    with Lab('fork', reply) as lab, Terminal('fork', ('--session-id', 'live')) as term:
        term.submit('/model', None)
        see(term, 'Enter save default')
        os.write(term.fd, b'\x1b[Fs')
        see(term, 'Applied to this session only.')
        term.submit('FIRST')
        source = locate('live')
        original = lab.snapshot(source, 'before')
        first_conn, first = lab.wires[-1]
        assert first['prompt_cache_key'] == 'live'
        assert (first['model'], first['reasoning']['effort']) == ('variant', 'high')
        start = lab.cli('--resume', 'live', '--fork', '-n', 'experiment', '--session-id', 'copy',
                        '-p', 'SEPARATE', '--json-events')[0]['start']
        assert start['resumed'] and start['forked_from'] == 'live' and start['session_id'] == 'copy', start
        assert start['head'] == original[0]['head']
        copy = locate('copy')
        assert (copy / 'name').read_text().strip() == 'experiment'
        assert json.loads((copy / 'meta.json').read_text())['fork'] == {'session': 'live'}
        fork = lab.wires[-1][1]
        assert users(fork) == ['FIRST', 'SEPARATE'] and fork['prompt_cache_key'] == 'copy'
        assert 'previous_response_id' not in fork
        assert (start['model'], start['effort']) == ('variant', 'high')
        assert (fork['model'], fork['reasoning']['effort']) == ('variant', 'high')
        assert lab.snapshot(source, 'after') == original
        assert os.waitpid(term.pid, os.WNOHANG) == (0, 0)
        term.submit('NEXT')
        conn, last = lab.wires[-1]
        assert conn == first_conn and last['previous_response_id'] == 'r1', last
        assert (last['model'], last['reasoning']['effort']) == ('variant', 'high')
        assert users(last) == ['NEXT'] and last['prompt_cache_key'] == 'live'
        assert 'SEPARATE' not in (source / 'session.jsonl').read_text()
        assert 'NEXT' not in (copy / 'session.jsonl').read_text()
        # -c can select the running session, and a later resume is not a fork.
        again = lab.cli('-c', '--fork', '--json-events')[0]['start']
        assert again['forked_from'] == 'live' and again['session_id'] not in ('live', 'copy'), again
        assert lab.cli('--resume', 'copy', '--json-events')[0]['start']['forked_from'] is None
        master, slave = os.openpty()
        try:
            failed = subprocess.run([exe, '--resume', 'live', '--fork', '--session-id', 'bad-theme',
                                     '--theme', 'absent'], cwd=project, stdin=slave, stdout=slave,
                                    stderr=subprocess.PIPE, timeout=5)
            assert failed.returncode == 1 and b'InvalidTheme' in failed.stderr, failed.stderr
            assert not (source.parent / 'bad-theme').exists(), 'failed launch left a fork'
            assert b'bad-theme' in failed.stderr, failed.stderr
        finally:
            os.close(slave)
            os.close(master)
        at = term.submit('ACTIVE', end='working')
        wait((project / 'running').exists, 'bash running')
        failure, = lab.cli('--resume', 'live', '--fork', '--session-id', 'blocked', '--json-events', code=1)
        assert failure['start_error']['message'] == 'cannot fork session live into blocked: source has unsettled effects; settle or /ack-effects in the source first'
        assert not (source.parent / 'blocked').exists()
        (project / 'release').touch()
        term.until(at, [term.osc('done')])

        lab.cli('--session-id', 'archived', '-p', 'ARCHIVE', '--json-events')
        archive, = (locate('archived') / 'artifacts').glob('*.log')
        archive.write_bytes(b'short')
        args = ['--resume', 'archived', '--fork', '--session-id', 'broken']
        failure, = lab.cli(*args, '--json-events', code=1)
        error = failure['start_error']
        assert error['code'] == 'ArchiveSizeMismatch', error
        assert 'archived' in error['message'] and archive.name in error['message'], error
        plain = subprocess.run([exe, *args], cwd=project, stdin=subprocess.DEVNULL,
                               capture_output=True, text=True, timeout=5)
        assert plain.returncode == 1 and not plain.stdout, plain
        assert [line for line in plain.stderr.splitlines() if archive.name in line] == ['error: ' + error['message']]
        assert not (source.parent / 'broken').exists()

        (project / '.git').mkdir()
        (project / 'other').mkdir()
        (project / 'other/.git').write_text('gitdir: ../.git/worktrees/other')
        failure, = lab.cli('-C', 'other', '--resume', 'live', '--fork', '--json-events', code=2)
        assert failure['start_error']['code'] == 'CrossWorktree'
        assert 'hanu session export live -f md' in failure['start_error']['message']
        print('live fork: independent history and cache key; TUI continues on the same WS link', flush=True)


if __name__ == '__main__':
    main()
