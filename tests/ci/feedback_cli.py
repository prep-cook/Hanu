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


def run_cmd(cwd, *args, env=None, check=True):
    res = subprocess.run(
        [fx.exe, *args],
        cwd=cwd,
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=20,
    )
    if check and res.returncode != 0:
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

        os.environ['HANU_API_KEY'] = 'fixture-only'
        os.environ['HANU_RUN_PURPOSE'] = 'rsi'

        pkey = hashlib.sha256(os.path.realpath(fx.project).encode()).hexdigest()
        data_root = root / 'XDG_DATA_HOME/hanu'

        # 1. Invalid --run-purpose and invalid HANU_RUN_PURPOSE are rejected cleanly.
        for bad_args in (
            ('--run-purpose', 'bogus'),
        ):
            r = run_cmd(fx.project, *bad_args, check=False)
            assert r.returncode == 2, (bad_args, r.returncode, r.stderr)

        bad_env = dict(os.environ, HANU_RUN_PURPOSE='bogus')
        r_bad_env = run_cmd(fx.project, '-p', 'hi', '--json-events', env=bad_env, check=False)
        assert r_bad_env.returncode != 0 and 'InvalidRunPurpose' in (r_bad_env.stdout + r_bad_env.stderr), (
            r_bad_env.returncode, r_bad_env.stdout, r_bad_env.stderr
        )

        # 2. Run a real turn with --run-purpose eval (overriding HANU_RUN_PURPOSE=rsi),
        #    verifying HANU_RUN_PURPOSE never leaks to Bash/env_delta, and capturing provenance + route.json + turn_end.
        def reply(body, i, conn):
            if i == 1:
                pkt = fx.complete('r1', fx.tool('c-env', 'printf "rp=%s" "${HANU_RUN_PURPOSE:-unset}"'))
            else:
                pkt = fx.complete('r2', fx.answer('all checks green'))
            pkt['response']['model'] = 'gpt-5.4-served'
            pkt['response']['system_fingerprint'] = 'fp_phase1_e2e'
            return [pkt], False

        with fx.Lab('fb-cli-e2e', reply, mode='sse') as lab:
            cfg_before = json.dumps({'base_url': lab.base_url, 'extra_headers': {'X-Audit': hdr_secret}})
            (user_cfg / 'config.json').write_text(cfg_before)
            events = lab.cli('-p', 'verify build', '--json-events', '--run-purpose', 'eval')
            sid = events[0]['start']['session_id']
            result = [e['result'] for e in events if 'result' in e][-1]
            assert result['stop_reason'] == 'done', result
            # Verify --run-purpose did not mutate config.json.
            assert (user_cfg / 'config.json').read_text() == cfg_before
            # Verify HANU_RUN_PURPOSE did not leak into child Bash env.
            (_, cont) = lab.wires[1]
            tool_out, = fx.outputs(cont)
            assert tool_out['output'].startswith('rp=unset\n'), tool_out['output']

            # Check session.jsonl for ModelTurn provenance + single turn_end annotation.
            sess_file = data_root / 'sessions' / pkey / sid / 'session.jsonl'
            records = [json.loads(line) for line in sess_file.read_text().splitlines() if line.strip()]
            model_turns = []
            tool_nid = None
            model_nid = None
            turn_ends = []
            for rec in records:
                if 'turn_end' in rec:
                    turn_ends.append(rec['turn_end'])
                for node in rec.get('nodes', []):
                    kind = node['kind']
                    if 'model_turn' in kind:
                        model_turns.append((node['id'], kind['model_turn']))
                        if model_nid is None:
                            model_nid = node['id']
                    elif 'tool_exec' in kind:
                        tool_nid = node['id']
            assert len(model_turns) == 2 and tool_nid is not None and model_nid is not None, (model_turns, tool_nid)
            assert len(turn_ends) == 1, turn_ends
            assert turn_ends[0]['origin'] == 'human' and turn_ends[0]['stop_reason'] == 'done', turn_ends[0]
            route_key = model_turns[0][1]['route_key']
            assert len(route_key) == 64
            for _, mt in model_turns:
                assert mt['route_key'] == route_key
                assert len(mt['effective_prompt_hash']) == 64
                assert mt['run_purpose'] == 'eval'
                assert mt['served_model'] == 'gpt-5.4-served'
                assert mt['system_fingerprint'] == 'fp_phase1_e2e'

            # Verify models/<route_key>/route.json permissions (0700/0600) and zero secret leakage.
            route_dir = data_root / 'models' / route_key
            route_file = route_dir / 'route.json'
            assert stat.S_IMODE((data_root / 'models').stat().st_mode) == 0o700
            assert stat.S_IMODE(route_dir.stat().st_mode) == 0o700
            assert stat.S_IMODE(route_file.stat().st_mode) == 0o600
            route_raw = route_file.read_text()
            assert 'fixture-only' not in route_raw and hdr_secret not in route_raw
            route_obj = json.loads(route_raw)
            assert route_obj['route_key'] == route_key
            assert route_obj['api'] == 'responses'
            assert route_obj['normalized_base_url'].startswith('http://127.0.0.1:')

            # 3. Run a second session via HANU_RUN_PURPOSE=rsi (env fallback, no flag).
            rsi_events = lab.cli('-p', 'rsi run', '--json-events')
            rsi_sid = rsi_events[0]['start']['session_id']
            rsi_file = data_root / 'sessions' / pkey / rsi_sid / 'session.jsonl'
            rsi_turns = [
                n['kind']['model_turn']
                for rec in (json.loads(ln) for ln in rsi_file.read_text().splitlines() if ln.strip())
                for n in rec.get('nodes', [])
                if 'model_turn' in n['kind']
            ]
            assert rsi_turns and all(mt['run_purpose'] == 'rsi' for mt in rsi_turns), rsi_turns

        # 4. CLI hanu feedback add / list / show / resolve / export + redaction + missing_evidence.
        leaky_note = f'leaked key=fixture-only hdr={hdr_secret}'
        add_ep = json.loads(run_cmd(
            fx.project, 'feedback', 'add', sid,
            '--rating', 'down', '--kind', 'prompt', '--acceptance', 'rejected',
            '--note', leaky_note, '-f', 'json',
        ).stdout)
        fb_id = add_ep['id']
        assert add_ep['saved'] is True and add_ep['binding'] == 'bound'
        assert add_ep['target'].startswith('episode:'), add_ep

        # Check feedback storage permissions (0700 dir, 0600 log).
        fb_dir = data_root / 'feedback'
        fb_log = fb_dir / f'{pkey}.jsonl'
        assert stat.S_IMODE(fb_dir.stat().st_mode) == 0o700
        assert stat.S_IMODE(fb_log.stat().st_mode) == 0o600

        # --acceptance rejected on non-task targets (tool_call / model_turn).
        bad_acc = run_cmd(
            fx.project, 'feedback', 'add', sid, '--node', str(tool_nid),
            '--rating', 'down', '--acceptance', 'rejected', check=False,
        )
        assert bad_acc.returncode == 2 and 'AcceptanceRequiresTaskTarget' in bad_acc.stderr, bad_acc.stderr

        add_tool = json.loads(run_cmd(
            fx.project, 'feedback', 'add', sid, '--node', str(tool_nid),
            '--rating', 'down', '--kind', 'hanu_bug', '-f', 'json',
        ).stdout)
        assert add_tool['target'] == f'tool_call:{tool_nid}', add_tool

        # Show surfaces target provenance and route metadata (works even from another project dir!).
        shown = json.loads(run_cmd(other_proj, 'feedback', 'show', fb_id, '-f', 'json').stdout)
        assert shown['id'] == fb_id and shown['binding'] == 'bound' and shown['open'] is True
        assert shown['served_model'] == 'gpt-5.4-served'
        assert shown['system_fingerprint'] == 'fp_phase1_e2e'
        assert shown['run_purpose'] == 'eval'
        assert shown['route_key'] == route_key
        assert shown['route']['route_key'] == route_key

        # List defaults to current project; --open filters resolutions.
        listed = json.loads(run_cmd(fx.project, 'feedback', 'list', '-f', 'json').stdout)
        assert {row['id'] for row in listed} == {fb_id, add_tool['id']}, listed
        all_table = run_cmd(fx.project, 'feedback', 'list', '--all').stdout.splitlines()
        assert all_table[0].split()[:2] == ['ID', 'PROJECT'], all_table
        assert any(row.split()[:2] == [fb_id, pkey] for row in all_table[1:]), all_table

        res1 = json.loads(run_cmd(
            fx.project, 'feedback', 'resolve', fb_id,
            '--status', 'promoted', '--proposal', 'prop-1', '--ref', 'sha-1', '--note', 'fixed', '-f', 'json',
        ).stdout)
        assert res1['open'] is False and res1['status'] == 'promoted', res1
        open_only = json.loads(run_cmd(fx.project, 'feedback', 'list', '--open', '-f', 'json').stdout)
        assert [row['id'] for row in open_only] == [add_tool['id']], open_only

        res2 = json.loads(run_cmd(
            fx.project, 'feedback', 'resolve', fb_id, '--status', 'reverted', '--note', 'regressed', '-f', 'json',
        ).stdout)
        assert res2['open'] is True and res2['status'] == 'reverted', res2
        shown2 = json.loads(run_cmd(fx.project, 'feedback', 'show', fb_id, '-f', 'json').stdout)
        assert shown2['rating'] == 'down' and shown2['acceptance'] == 'rejected'
        assert len(shown2['resolutions']) == 2 and shown2['open'] is True

        # Export (JSONL and Markdown) redacts active secrets and headers and emits export_meta.
        exp_jsonl = run_cmd(fx.project, 'feedback', 'export', '--project', '-f', 'jsonl').stdout
        assert 'fixture-only' not in exp_jsonl and hdr_secret not in exp_jsonl, exp_jsonl
        assert '[REDACTED]' in exp_jsonl
        exp_lines = [json.loads(ln) for ln in exp_jsonl.splitlines() if ln.strip()]
        assert exp_lines[0]['type'] == 'export_meta'
        assert exp_lines[0]['truncated'] is False and exp_lines[0]['included_records'] >= 2

        exp_md = run_cmd(fx.project, 'feedback', 'export', '--project', '-f', 'md').stdout
        assert exp_md.startswith('# Feedback Export\n')
        assert 'fixture-only' not in exp_md and hdr_secret not in exp_md

        # Deleting the session turns binding into missing_evidence on show.
        run_cmd(fx.project, 'session', 'rm', sid)
        shown_missing = json.loads(run_cmd(fx.project, 'feedback', 'show', fb_id, '-f', 'json').stdout)
        assert shown_missing['binding'] == 'missing_evidence', shown_missing

    print('PASS: CLI feedback add/list/show/resolve/export, --run-purpose, route.json, turn_end, redaction and missing_evidence', flush=True)


if __name__ == '__main__':
    main()
