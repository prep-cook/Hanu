"""Fork a live TUI without taking its journal lock or disturbing its WS link."""
import json, os, pathlib, subprocess, sys
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, complete, exe, locate, project, setup, tool, users, wait


def main():
    setup()

    def reply(body, i, conn):
        if body['input'][-1].get('content') == 'ARCHIVE':
            return [complete('archive', tool('spill', 'seq 10000'))], False
        if body['input'][-1].get('content') == 'ACTIVE':
            return [complete('active', tool('hold', 'touch running; while [ ! -f release ]; do sleep .05; done'))], False
        return [complete('r' + str(i), answer('done'))], False

    with Lab('fork', reply) as lab, Terminal('fork', ('--session-id', 'live')) as term:
        term.submit('FIRST')
        source = locate('live')
        original = lab.snapshot(source, 'before')
        first_conn, first = lab.wires[-1]
        assert first['prompt_cache_key'] == 'live'
        start = lab.cli('--resume', 'live', '--fork', '-n', 'experiment', '--session-id', 'copy',
                        '-p', 'SEPARATE', '--json-events')[0]['start']
        assert start['resumed'] and start['forked_from'] == 'live' and start['session_id'] == 'copy', start
        assert start['head'] == original[0]['head']
        copy = locate('copy')
        assert (copy / 'name').read_text().strip() == 'experiment'
        assert json.loads((copy / 'meta.json').read_text())['fork'] == {'session': 'live', 'head': start['head']}
        fork = lab.wires[-1][1]
        assert users(fork) == ['FIRST', 'SEPARATE'] and fork['prompt_cache_key'] == 'copy'
        assert 'previous_response_id' not in fork
        assert lab.snapshot(source, 'after') == original
        assert os.waitpid(term.pid, os.WNOHANG) == (0, 0)
        term.submit('NEXT')
        conn, last = lab.wires[-1]
        assert conn == first_conn and last['previous_response_id'] == 'r1', last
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
