"""End-to-end Phase 2 CLI checks: hanu feedback mine and export --include-implicit."""
import hashlib
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import threading

if not __debug__:
    raise SystemExit('feedback_mine_cli.py requires Python assertions')

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'm3'))
import fixture as fx

API_SECRET = 'fixture-only'
HDR_SECRET = 'hdr-secret-phase2-e2e'
PRIV_ENV_NAME = 'PHASE2_PRIV_ENV'
PRIV_ENV_SECRET = 'priv-secret-phase2-e2e'
WORKER_SECRET = 'worker-secret-phase2-e2e'
BLOB_CANARY = 'CANARY_BLOB_DO_NOT_OPEN'
CRED_CANARY = 'CANARY_CREDENTIALS_DO_NOT_OPEN'

MODELS_CATALOG = {
    'version': 1,
    'models': {
        'model-a': {'api': 'responses', 'price': {'input': 1, 'output': 1}},
        'model-b': {'api': 'responses', 'price': {'input': 2, 'output': 2}},
    },
}


def project_key(path):
    return hashlib.sha256(os.path.realpath(path).encode()).hexdigest()


def run_cmd(cwd, *args, env=None, timeout=20):
    res = subprocess.run(
        [fx.exe, *args], cwd=cwd, env=env, stdin=subprocess.DEVNULL,
        capture_output=True, text=True, timeout=timeout,
    )
    if res.returncode != 0:
        raise AssertionError((args, res.returncode, res.stdout[-1500:], res.stderr[-1500:]))
    return res


def run_events(cwd, *args, env=None):
    return [json.loads(line) for line in run_cmd(cwd, *args, env=env).stdout.splitlines() if line.strip()]


def make_packet(resp_id, *items, usage, served_model, fingerprint):
    pkt = fx.complete(resp_id, *items)
    inp, out, cached = usage
    pkt['response'].update(
        model=served_model,
        system_fingerprint=fingerprint,
        usage={'input_tokens': inp, 'input_tokens_details': {'cached_tokens': cached}, 'output_tokens': out},
    )
    return pkt


def parse_export_jsonl(text):
    lines = [json.loads(line) for line in text.splitlines() if line.strip()]
    assert lines and lines[0].get('type') == 'export_meta', lines[:2]
    explicit, episodes, drifts = [], [], []
    for row in lines[1:]:
        kind = row.get('type')
        if kind == 'episode':
            episodes.append(row)
        elif kind == 'drift_summary':
            drifts.append(row)
        else:
            assert 'payload' in row, row
            explicit.append(row)
    return lines[0], explicit, episodes, drifts


def assert_no_leaks(text, secrets):
    for secret in secrets:
        assert secret not in text, (secret, text[:1200])


def read_journal_turns(sess_dir):
    turns, tools = [], []
    for line in (sess_dir / 'session.jsonl').read_text().splitlines():
        for node in (json.loads(line).get('nodes', []) if line.strip() else ()):
            if 'model_turn' in node['kind']:
                turns.append((node['id'], node['kind']['model_turn']))
            elif 'tool_exec' in node['kind']:
                tools.append((node['id'], node['kind']['tool_exec']))
    return turns, tools


def configure_user_files(user_cfg, base_url):
    (user_cfg / 'config.json').write_text(json.dumps({
        'base_url': base_url, 'transport': 'sse',
        'retry': {'max_attempts': 1, 'initial_delay_ms': 0, 'max_delay_ms': 1000, 'jitter': False},
        'extra_headers': {'X-Audit': HDR_SECRET},
    }))
    (user_cfg / 'models.json').write_text(json.dumps(MODELS_CATALOG))


def test_live_locked_session(root, user_cfg, base_env):
    proj, data = root / 'proj-live', root / 'data-live'
    proj.mkdir()
    data.mkdir(mode=0o700)
    env = dict(base_env, XDG_DATA_HOME=str(data))
    ready_file, release_file = proj / 'tool-ready', proj / 'tool-release'

    def reply(body, i, conn):
        last_user = fx.users(body)[-1]
        if last_user == 'hold-lock' and not fx.outputs(body):
            cmd = f'touch {shlex.quote(str(ready_file))}; while [ ! -f {shlex.quote(str(release_file))} ]; do sleep 0.02; done; echo released'
            return [make_packet(f'lv-{i}', fx.tool('hold-c1', cmd), usage=(60, 20, 0), served_model='model-a-s', fingerprint='fp-live')], False
        return [make_packet(f'lv-{i}', fx.answer(f'done {last_user}'), usage=(50, 10, 0), served_model='model-a-s', fingerprint='fp-live')], False

    with fx.Lab('mine-live', reply, mode='sse') as lab:
        configure_user_files(user_cfg, lab.base_url)
        turn1_done, tool_started, rows = threading.Event(), threading.Event(), []
        with subprocess.Popen(
            [fx.exe, '--session-id', 'live-sess', '--model', 'model-a', '--json-events'],
            cwd=proj, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        ) as child:
            def collect():
                for line in child.stdout:
                    row = json.loads(line)
                    rows.append(row)
                    if row.get('result', {}).get('turn') == 1:
                        turn1_done.set()
                    if row.get('tool_started') == 'hold-c1':
                        tool_started.set()

            reader = threading.Thread(target=collect)
            reader.start()
            try:
                child.stdin.write('{"user":"first-done"}\n')
                child.stdin.flush()
                assert turn1_done.wait(timeout=15), rows
                child.stdin.write('{"user":"hold-lock"}\n')
                child.stdin.flush()
                assert tool_started.wait(timeout=15), rows
                fx.wait(ready_file.exists, 'live session tool running', timeout=15)

                assert json.loads(run_cmd(proj, 'session', 'show', 'live-sess', '-f', 'json', env=env).stdout)['running'] is True

                # Lock-free mine and implicit export succeed with zero flock contention.
                rep = json.loads(run_cmd(proj, 'feedback', 'mine', '--project', '-f', 'json', env=env, timeout=15).stdout)
                assert rep['included_segments'] == 1 and any(e['id']['session_id'] == 'live-sess' and e['boundary'] == 'recorded' for e in rep['episodes']), rep

                exp = run_cmd(proj, 'feedback', 'export', '--project', '--include-implicit', '-f', 'jsonl', env=env, timeout=15).stdout
                meta, _, ep_lines, _ = parse_export_jsonl(exp)
                assert meta['include_implicit'] is True and any(r['episode']['id']['session_id'] == 'live-sess' for r in ep_lines), (meta, ep_lines)
            finally:
                release_file.write_text('go')
                try:
                    child.stdin.close()
                except OSError:
                    pass
                try:
                    rc = child.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait(timeout=3)
                    rc = -1
                reader.join(timeout=3)
            assert not reader.is_alive() and rc == 0, (rc, child.stderr.read())


def test_mine_export_drift_fork_and_redaction(root, user_cfg, base_env):
    proj_main, proj_other, data = root / 'proj-main', root / 'proj-other', root / 'data-e2e'
    proj_main.mkdir()
    proj_other.mkdir()
    data.mkdir(mode=0o700)
    env = dict(base_env, XDG_DATA_HOME=str(data))
    pkey_main, pkey_other = project_key(proj_main), project_key(proj_other)

    # Empty data root succeeds cleanly before any sessions exist.
    empty_rep = json.loads(run_cmd(proj_main, 'feedback', 'mine', '--project', '-f', 'json', env=env).stdout)
    assert empty_rep['v'] == 1 and empty_rep['included_segments'] == 0 and empty_rep['episodes'] == [], empty_rep

    def reply(body, i, conn):
        prompt = fx.users(body)[-1]
        if prompt == 'build-widget' and not fx.outputs(body):
            return [make_packet(f'e-{i}', fx.tool('c-widget', 'echo widget-ok'), usage=(100, 40, 10),
                                served_model=f'served-{PRIV_ENV_SECRET}', fingerprint='fp-A')], False
        if prompt == 'build-widget':
            return [make_packet(f'e-{i}', fx.answer('widget built'), usage=(120, 30, 10),
                                served_model=f'served-{PRIV_ENV_SECRET}', fingerprint='fp-B')], False
        if prompt == 'fork-suffix':
            return [make_packet(f'e-{i}', fx.answer('fork done'), usage=(80, 20, 0), served_model='model-a-s', fingerprint='fp-A')], False
        if prompt == 'eval-1':
            return [make_packet(f'e-{i}', fx.answer('eval ok'), usage=(400, 100, 0), served_model='model-a-eval', fingerprint='fp-EVAL-ONLY')], False
        assert prompt == 'other-proj', prompt
        return [make_packet(f'e-{i}', fx.answer('other ok'), usage=(50, 25, 0), served_model='model-b-s', fingerprint='fp-other-1')], False

    with fx.Lab('mine-e2e', reply, mode='sse') as lab:
        configure_user_files(user_cfg, lab.base_url)
        run_events(proj_main, '--session-id', 'z-main', '--model', 'model-a', '--run-purpose', 'normal', '-p', 'build-widget', '--json-events', env=env)
        run_events(proj_main, '--resume', 'z-main', '--fork', '--session-id', 'a-fork', '--model', 'model-a', '--run-purpose', 'normal', '-p', 'fork-suffix', '--json-events', env=env)
        run_events(proj_main, '--session-id', 'eval-sess', '--model', 'model-a', '--run-purpose', 'eval', '-p', 'eval-1', '--json-events', env=env)
        run_events(proj_other, '--session-id', 'other-sess', '--model', 'model-b', '--run-purpose', 'normal', '-p', 'other-proj', '--json-events', env=env)

    main_dir = data / 'hanu/sessions' / pkey_main / 'z-main'
    main_turns, main_tools = read_journal_turns(main_dir)
    rk_a, tool_nid = main_turns[0][1]['route_key'], main_tools[0][0]

    # Conflicting acceptance + leaky secrets in note + child tool complaint on z-main.
    fb_acc = json.loads(run_cmd(proj_main, 'feedback', 'add', 'z-main', '--rating', 'up', '--acceptance', 'accepted', '--note', 'works fine', '-f', 'json', env=env).stdout)
    leaky_note = f'leaked {API_SECRET} {HDR_SECRET} {PRIV_ENV_NAME}={PRIV_ENV_SECRET} {WORKER_SECRET}'
    fb_rej = json.loads(run_cmd(proj_main, 'feedback', 'add', 'z-main', '--rating', 'down', '--kind', 'prompt', '--acceptance', 'rejected', '--note', leaky_note, '-f', 'json', env=env).stdout)
    run_cmd(proj_main, 'feedback', 'add', 'z-main', '--node', str(tool_nid), '--rating', 'down', '--kind', 'hanu_bug', '--note', 'noisy output', '-f', 'json', env=env)

    # Unreadable blobs/ and canary credentials must never be opened.
    blobs_dir = main_dir / 'blobs'
    blobs_dir.mkdir(mode=0o700, exist_ok=True)
    (blobs_dir / 'canary').write_text(BLOB_CANARY)
    os.chmod(blobs_dir, 0o000)
    (data / 'hanu/credentials').write_text(CRED_CANARY)
    os.chmod(data / 'hanu/credentials', 0o600)

    secrets = (API_SECRET, HDR_SECRET, PRIV_ENV_NAME, PRIV_ENV_SECRET, WORKER_SECRET, BLOB_CANARY, CRED_CANARY)
    try:
        # 1. mine --project -f json: eval exclusion, 1-level fork dedup, A->B->A drift, mixed acceptance, redaction.
        mine_raw = run_cmd(proj_main, 'feedback', 'mine', '--project', '-f', 'json', env=env).stdout
        assert_no_leaks(mine_raw, secrets)
        assert '[REDACTED]' in mine_raw, mine_raw
        rep = json.loads(mine_raw)
        assert rep['v'] == 1 and rep['signal_algo_version'] == 1 and rep['scope'] == pkey_main and rep['skipped_corrupt'] == 0, rep
        assert rep['included_segments'] == 3 and len(rep['episodes']) == 3 and all(e['id']['project_key'] == pkey_main for e in rep['episodes']), rep
        assert rep['everyday']['outcome']['episodes'] == 2 and rep['everyday']['outcome']['acceptance_mixed'] == 1, rep['everyday']
        assert rep['everyday']['friction']['low_friction_episodes'] == 1, rep['everyday']['friction']
        assert rep['everyday']['cost']['responses_total'] == 3 and rep['everyday']['cost']['known_cost_microusd'] == 390, rep['everyday']['cost']
        assert rep['exclusions']['eval_episodes'] == 1 and rep['exclusions']['deduped_fork_episodes'] == 1, rep['exclusions']
        assert len(rep['excluded_strata']) == 1 and rep['excluded_strata'][0]['run_purpose'] == 'eval' and rep['excluded_strata'][0]['cost']['known_cost_microusd'] == 500
        assert all(row['run_purpose'] != 'eval' for row in rep['strata']), rep['strata']

        ep_by_sid = {e['id']['session_id']: e for e in rep['episodes']}
        main_ep = ep_by_sid['z-main']
        assert main_ep['outcome']['verification'] == 'unknown' and main_ep['outcome']['acceptance'] == 'mixed', main_ep['outcome']
        evs = main_ep['outcome']['acceptance_evidence']
        assert len(evs) == 2 and {ev['fb_id'] for ev in evs} == {fb_acc['id'], fb_rej['id']} and {ev['value'] for ev in evs} == {'accepted', 'rejected'}, evs
        assert main_ep['outcome']['ratings']['up'] == 1 and main_ep['outcome']['ratings']['down'] == 1 and main_ep['outcome']['ratings']['child_down'] == 1
        assert main_ep['derived']['low_friction_episode'] is False and ep_by_sid['a-fork']['derived']['low_friction_episode'] is True

        assert len(rep['drift']) == 1, rep['drift']
        da = rep['drift'][0]
        assert da['route_key'] == rk_a and da['total_responses'] == 3 and da['observed_fingerprint_count'] == 3 and da['missing_fingerprint_count'] == 0, da
        assert {fc['fingerprint']: fc['count'] for fc in da['distinct_fingerprints']} == {'fp-A': 2, 'fp-B': 1}, da
        assert [(t['from'], t['to']) for t in da['transitions']] == [('fp-A', 'fp-B'), ('fp-B', 'fp-A')], da
        assert da['oscillation_detected'] is True and da['drift_hint'] is True and da['drift_hint_count'] == 1, da
        assert 'fp-EVAL-ONLY' not in json.dumps(rep['drift']) and rep['strata'][0]['drift_hint'] is True

        # 2. --model filters by model ID and exact 64-hex route_key (excluding model-b in proj_other).
        for filt in ('model-a', rk_a):
            frep = json.loads(run_cmd(proj_main, 'feedback', 'mine', '--all', '--model', filt, '-f', 'json', env=env).stdout)
            assert frep['model_filter'] == filt and frep['everyday']['outcome']['episodes'] == 2, frep
            assert frep['everyday']['cost']['known_cost_microusd'] == 390 and frep['exclusions']['eval_episodes'] == 1, frep
            assert len(frep['strata']) == 1 and frep['strata'][0]['route_key'] == rk_a and len(frep['drift']) == 1

        # 3. --all, --since, -f table, and -f json -c ... views.
        all_rep = json.loads(run_cmd(proj_main, 'feedback', 'mine', '--all', '-f', 'json', env=env).stdout)
        all_pkeys = {e['id']['project_key'] for e in all_rep['episodes']}
        assert all_rep['scope'] == 'all' and all_pkeys == {pkey_main, pkey_other}, all_rep
        all_table = run_cmd(proj_main, 'feedback', 'mine', '--all', env=env).stdout.splitlines()
        assert ' '.join(all_table[0].split()).startswith('MODEL PROJECT KEY EFFORT ') and {r.split()[1] for r in all_table[1:]} == all_pkeys, all_table
        assert run_cmd(proj_main, 'feedback', 'mine', '--all', '-c', 'model', env=env).stdout.splitlines()[0] == 'MODEL'

        since_rep = json.loads(run_cmd(proj_main, 'feedback', 'mine', '--project', '--since', '1h', '-f', 'json', env=env).stdout)
        assert since_rep['since_ms'] is not None and len(since_rep['episodes']) == 3, since_rep

        table_out = run_cmd(proj_main, 'feedback', 'mine', '--project', '-f', 'table', env=env).stdout
        assert_no_leaks(table_out, secrets)
        header = table_out.splitlines()[0]
        assert 'PROJECT KEY' not in header and 'model-a' in table_out
        assert all(col in header for col in ('MODEL', 'EPISODES', 'ACCEPTED', 'REJECTED', 'DRIFT HINT')), table_out

        col_rows = json.loads(run_cmd(
            proj_main, 'feedback', 'mine', '--project', '-f', 'json',
            '-c', 'model', '-c', 'episodes', '-c', 'acceptance_mixed', '-c', 'fb_up', '-c', 'fb_down', '-c', 'drift_hint', env=env,
        ).stdout)
        assert col_rows == [{'model': 'model-a', 'episodes': 2, 'acceptance_mixed': 1, 'fb_up': 1, 'fb_down': 1, 'drift_hint': True}], col_rows

        # 4. export --include-implicit (jsonl, md, --all) and plain explicit-only export + redaction.
        exp_jsonl = run_cmd(proj_main, 'feedback', 'export', '--project', '--include-implicit', '-f', 'jsonl', env=env).stdout
        assert_no_leaks(exp_jsonl, secrets)
        assert '[REDACTED]' in exp_jsonl
        meta, explicit, episodes, drifts = parse_export_jsonl(exp_jsonl)
        assert meta['include_implicit'] is True and meta['signal_algo_version'] == 1 and meta['truncated'] is False, meta
        assert meta['omitted_segments'] == 0 and meta['omitted_records'] == 0 and meta['coverage_start_ms'] <= meta['coverage_end_ms'], meta
        assert meta['included_explicit_records'] == len(explicit) == 3 and len(episodes) == 3 and len(drifts) == 1, meta
        assert meta['included_implicit_records'] == 4 and meta['included_records'] == 7, meta
        assert drifts[0]['drift']['drift_hint'] is True and 'fp-EVAL-ONLY' not in json.dumps(drifts), drifts

        exp_md = run_cmd(proj_main, 'feedback', 'export', '--project', '--include-implicit', '-f', 'md', env=env).stdout
        assert_no_leaks(exp_md, secrets)
        assert '[REDACTED]' in exp_md and exp_md.startswith('# Feedback Export\n')
        assert all(m in exp_md for m in ('- Include implicit: true\n', '## Records\n', '## Implicit Episodes\n', '## Fingerprint Drift\n')), exp_md

        exp_all = run_cmd(proj_main, 'feedback', 'export', '--all', '--include-implicit', '-f', 'jsonl', env=env).stdout
        all_meta, _, all_eps, _ = parse_export_jsonl(exp_all)
        assert all_meta['scope'] == 'all' and {e['episode']['id']['project_key'] for e in all_eps} == {pkey_main, pkey_other}

        exp_plain = run_cmd(proj_main, 'feedback', 'export', '--project', '-f', 'jsonl', env=env).stdout
        _, plain_explicit, plain_eps, plain_drifts = parse_export_jsonl(exp_plain)
        assert len(plain_explicit) == 3 and not plain_eps and not plain_drifts
    finally:
        os.chmod(blobs_dir, 0o700)


def main():
    if len(sys.argv) != 2:
        raise SystemExit('usage: feedback_mine_cli.py HANU_BINARY')
    exe = os.path.realpath(sys.argv[1])
    with tempfile.TemporaryDirectory(prefix='hanu-fb-mine-') as tmp:
        root = Path(os.path.realpath(tmp))
        path = os.environ['PATH']
        os.environ.clear()
        os.environ.update(PATH=path, TERM='xterm-256color', LANG='en_US.UTF-8')
        for key in ('HOME', 'XDG_CONFIG_HOME', 'XDG_DATA_HOME', 'XDG_CACHE_HOME', 'XDG_STATE_HOME',
                    'XDG_RUNTIME_DIR', 'TMPDIR'):
            (root / key).mkdir(mode=0o700)
            os.environ[key] = str(root / key)

        os.environ.update(HANU_API_KEY=API_SECRET, HANU_AA_API_KEY_ENV=PRIV_ENV_NAME,
                          HANU_WORKER_KEY=WORKER_SECRET, **{PRIV_ENV_NAME: PRIV_ENV_SECRET})
        user_cfg = root / 'XDG_CONFIG_HOME/hanu'
        user_cfg.mkdir(mode=0o700)
        (user_cfg / 'config.json').write_text('{}')
        (user_cfg / 'models.json').write_text(json.dumps(MODELS_CATALOG))

        fx.exe = exe
        fx.project, fx.records = root / 'scratch-project', root / 'records'
        (fx.project / '.hanu').mkdir(parents=True)
        fx.records.mkdir()
        base_env = dict(os.environ)

        test_live_locked_session(root, user_cfg, base_env)
        test_mine_export_drift_fork_and_redaction(root, user_cfg, base_env)

    print('PASS: CLI feedback mine, implicit bundle export, live-lock, fork dedup, eval exclusion, drift and redaction E2E', flush=True)


if __name__ == '__main__':
    main()
