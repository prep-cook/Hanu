"""End-to-end Phase 1 CLI checks: --run-purpose, provenance, route.json, turn_end, and hanu feedback."""
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile

if not __debug__:
    raise SystemExit('feedback_cli.py requires Python assertions')

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'm3'))
import fixture as fx


def run_cmd(cwd, *args):
    res = subprocess.run([fx.exe, *args], cwd=cwd, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=20)
    if res.returncode != 0:
        raise AssertionError((args, res.returncode, res.stdout, res.stderr))
    return res


def main():
    if len(sys.argv) != 2:
        raise SystemExit('usage: feedback_cli.py HANU_BINARY')
    exe = os.path.realpath(sys.argv[1])
    with tempfile.TemporaryDirectory(prefix='hanu-fb-cli-') as tmp:
        root = Path(os.path.realpath(tmp))
        path = os.environ['PATH']
        os.environ.clear()
        os.environ.update(PATH=path, TERM='xterm-256color', LANG='en_US.UTF-8')
        for key in ('HOME', 'XDG_CONFIG_HOME', 'XDG_DATA_HOME', 'XDG_CACHE_HOME', 'XDG_STATE_HOME',
                    'XDG_RUNTIME_DIR', 'TMPDIR'):
            (root / key).mkdir(mode=0o700)
            os.environ[key] = str(root / key)

        user_cfg = root / 'XDG_CONFIG_HOME/hanu'
        user_cfg.mkdir(mode=0o700)
        hdr_secret = 'hdr-secret-phase1-e2e'
        (user_cfg / 'config.json').write_text('{}')

        fx.exe = exe
        fx.project, fx.records = root / 'project', root / 'records'
        (fx.project / '.hanu').mkdir(parents=True)
        fx.records.mkdir()
        other_proj = root / 'other-project'
        other_proj.mkdir()

        os.environ.update(HANU_API_KEY='fixture-only', HANU_RUN_PURPOSE='rsi')
        pkey = hashlib.sha256(os.path.realpath(fx.project).encode()).hexdigest()
        data_root = root / 'XDG_DATA_HOME/hanu'

        # 1. Real SSE turn with --run-purpose eval (overriding HANU_RUN_PURPOSE=rsi):
        #    HANU_RUN_PURPOSE never leaks into child Bash, config.json stays untouched,
        #    and session.jsonl + route.json capture provenance with 0700/0600 perms.
        def reply(body, i, conn):
            item = fx.tool('c-env', 'printf "rp=%s" "${HANU_RUN_PURPOSE:-unset}"') if i == 1 else fx.answer('all checks green')
            pkt = fx.complete(f'r{i}', item)
            pkt['response'].update(model='gpt-5.4-served', system_fingerprint='fp_phase1_e2e')
            return [pkt], False

        with fx.Lab('fb-cli-e2e', reply, mode='sse') as lab:
            cfg_before = json.dumps({'base_url': lab.base_url, 'extra_headers': {'X-Audit': hdr_secret}})
            (user_cfg / 'config.json').write_text(cfg_before)
            events = lab.cli('-p', 'verify build', '--json-events', '--run-purpose', 'eval')
            sid = events[0]['start']['session_id']
            assert [e['result'] for e in events if 'result' in e][-1]['stop_reason'] == 'done', events
            assert (user_cfg / 'config.json').read_text() == cfg_before
            tool_out, = fx.outputs(lab.wires[1][1])
            assert tool_out['output'].startswith('rp=unset\n'), tool_out['output']

            records = [json.loads(line) for line in (data_root / 'sessions' / pkey / sid / 'session.jsonl').read_text().splitlines() if line.strip()]
            model_turns, turn_ends, tool_nid = [], [], None
            for rec in records:
                if 'turn_end' in rec:
                    turn_ends.append(rec['turn_end'])
                for node in rec.get('nodes', []):
                    if 'model_turn' in node['kind']:
                        model_turns.append(node['kind']['model_turn'])
                    elif 'tool_exec' in node['kind']:
                        tool_nid = node['id']
            assert len(model_turns) == 2 and tool_nid is not None, (model_turns, tool_nid)
            assert len(turn_ends) == 1 and turn_ends[0]['origin'] == 'human' and turn_ends[0]['stop_reason'] == 'done', turn_ends
            route_key = model_turns[0]['route_key']
            assert len(route_key) == 64
            for mt in model_turns:
                assert mt['route_key'] == route_key and len(mt['effective_prompt_hash']) == 64
                assert mt['run_purpose'] == 'eval' and mt['served_model'] == 'gpt-5.4-served' and mt['system_fingerprint'] == 'fp_phase1_e2e'

            route_dir = data_root / 'models' / route_key
            route_file = route_dir / 'route.json'
            assert stat.S_IMODE((data_root / 'models').stat().st_mode) == 0o700
            assert stat.S_IMODE(route_dir.stat().st_mode) == 0o700
            assert stat.S_IMODE(route_file.stat().st_mode) == 0o600
            route_raw = route_file.read_text()
            assert 'fixture-only' not in route_raw and hdr_secret not in route_raw
            route_obj = json.loads(route_raw)
            assert route_obj['route_key'] == route_key and route_obj['api'] == 'responses'
            assert route_obj['normalized_base_url'].startswith('http://127.0.0.1:')

        # 2. CLI hanu feedback add / show / list / resolve / export + redaction + missing_evidence.
        leaky_note = f'leaked key=fixture-only hdr={hdr_secret}'
        add_ep = json.loads(run_cmd(
            fx.project, 'feedback', 'add', sid, '--rating', 'down', '--kind', 'prompt',
            '--acceptance', 'rejected', '--note', leaky_note, '-f', 'json',
        ).stdout)
        fb_id = add_ep['id']
        assert add_ep['saved'] is True and add_ep['binding'] == 'bound' and add_ep['target'].startswith('episode:'), add_ep

        fb_dir = data_root / 'feedback'
        assert stat.S_IMODE(fb_dir.stat().st_mode) == 0o700
        assert stat.S_IMODE((fb_dir / f'{pkey}.jsonl').stat().st_mode) == 0o600

        add_tool = json.loads(run_cmd(
            fx.project, 'feedback', 'add', sid, '--node', str(tool_nid), '--rating', 'down', '--kind', 'hanu_bug', '-f', 'json',
        ).stdout)
        assert add_tool['target'] == f'tool_call:{tool_nid}', add_tool

        shown = json.loads(run_cmd(other_proj, 'feedback', 'show', fb_id, '-f', 'json').stdout)
        assert shown['id'] == fb_id and shown['binding'] == 'bound' and shown['open'] is True
        assert shown['served_model'] == 'gpt-5.4-served' and shown['system_fingerprint'] == 'fp_phase1_e2e'
        assert shown['run_purpose'] == 'eval' and shown['route_key'] == route_key and shown['route']['route_key'] == route_key

        listed = json.loads(run_cmd(fx.project, 'feedback', 'list', '-f', 'json').stdout)
        assert {row['id'] for row in listed} == {fb_id, add_tool['id']}, listed
        all_table = run_cmd(fx.project, 'feedback', 'list', '--all').stdout.splitlines()
        assert all_table[0].split()[:2] == ['ID', 'PROJECT'] and any(row.split()[:2] == [fb_id, pkey] for row in all_table[1:]), all_table

        res1 = json.loads(run_cmd(
            fx.project, 'feedback', 'resolve', fb_id,
            '--status', 'promoted', '--proposal', 'prop-1', '--ref', 'sha-1', '--note', 'fixed', '-f', 'json',
        ).stdout)
        assert res1['open'] is False and res1['status'] == 'promoted', res1
        open_only = json.loads(run_cmd(fx.project, 'feedback', 'list', '--open', '-f', 'json').stdout)
        assert [row['id'] for row in open_only] == [add_tool['id']], open_only

        exp_jsonl = run_cmd(fx.project, 'feedback', 'export', '--project', '-f', 'jsonl').stdout
        assert 'fixture-only' not in exp_jsonl and hdr_secret not in exp_jsonl and '[REDACTED]' in exp_jsonl, exp_jsonl
        exp_lines = [json.loads(ln) for ln in exp_jsonl.splitlines() if ln.strip()]
        assert exp_lines[0]['type'] == 'export_meta' and exp_lines[0]['truncated'] is False and exp_lines[0]['included_records'] >= 2

        # Reading or even checking a credentials file with these permissions warns on stderr.
        saved = root / 'HOME/.config/hanu/credentials'
        saved.parent.mkdir(mode=0o700, parents=True)
        saved.write_text('{broken')
        saved.chmod(0o644)
        for key in ({'HANU_API_KEY': 'fixture-only'}, {}):
            env = {k: v for k, v in os.environ.items() if k != 'HANU_API_KEY'} | key
            for args in (['feedback', 'export', '--project'], ['feedback', 'export', '--project', '--include-implicit'],
                         ['feedback', 'mine', '--project'], ['model', 'memory', 'rebuild', route_key]):
                quiet = subprocess.run([fx.exe, *args], cwd=fx.project, env=env, stdin=subprocess.DEVNULL,
                                       capture_output=True, text=True, timeout=20)
                assert quiet.returncode == 0 and 'credentials' not in quiet.stderr, (args, quiet)
        saved.unlink()

        # Without readable settings the redactor cannot know the secret header, so export stops.
        catalog = user_cfg / 'models.json'
        catalog.write_text('{broken')
        for broken in ({}, {'HANU_TUI': 'invalid'}):
            for args in (['feedback', 'export', '--project'], ['feedback', 'mine', '--project']):
                refused = subprocess.run([fx.exe, *args], cwd=fx.project, env=os.environ | broken, stdin=subprocess.DEVNULL,
                                         capture_output=True, text=True, timeout=20)
                assert refused.returncode != 0 and refused.stdout == '' and hdr_secret not in refused.stderr, (args, refused)
            catalog.unlink(missing_ok=True)
        assert 'HANU_TUI' in refused.stderr, refused

        run_cmd(fx.project, 'session', 'rm', sid)
        shown_missing = json.loads(run_cmd(fx.project, 'feedback', 'show', fb_id, '-f', 'json').stdout)
        assert shown_missing['binding'] == 'missing_evidence', shown_missing

    print('PASS: CLI feedback add/list/show/resolve/export, --run-purpose, route.json, turn_end, redaction and missing_evidence', flush=True)


if __name__ == '__main__':
    main()
