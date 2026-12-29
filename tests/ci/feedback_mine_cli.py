"""End-to-end Phase 2 CLI checks: hanu feedback mine and export --include-implicit."""
import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import threading
import time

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
        'model-null': {'api': 'responses', 'price': {'input': 1, 'output': 1}},
        'model-stable': {'api': 'responses', 'price': {'input': 1, 'output': 1}},
    },
}


def project_key(path):
    return hashlib.sha256(os.path.realpath(path).encode()).hexdigest()


def make_env(base_env, data_home):
    env = dict(base_env)
    env['XDG_DATA_HOME'] = str(data_home)
    return env


def run_cmd(cwd, *args, env=None, input_text=None, check=True, timeout=20):
    res = subprocess.run(
        [fx.exe, *args],
        cwd=cwd,
        env=env,
        input=input_text,
        stdin=None if input_text is not None else subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    if check and res.returncode != 0:
        raise AssertionError((args, res.returncode, res.stdout[-1500:], res.stderr[-1500:]))
    return res


def run_events(cwd, *args, env=None, input_text=None, code=0, timeout=20):
    res = run_cmd(cwd, *args, env=env, input_text=input_text, check=False, timeout=timeout)
    if res.returncode != code:
        raise AssertionError((args, res.returncode, code, res.stdout[-1500:], res.stderr[-1500:]))
    return [json.loads(line) for line in res.stdout.splitlines() if line.strip()]


def make_packet(resp_id, *items, usage=None, served_model=None, fingerprint=None):
    pkt = fx.complete(resp_id, *items)
    if usage is not None:
        pkt['response']['usage'] = usage
    if served_model is not None:
        pkt['response']['model'] = served_model
    if fingerprint is not None:
        pkt['response']['system_fingerprint'] = fingerprint
    return pkt


def make_usage(inp, out, cached=0):
    return {
        'input_tokens': inp,
        'input_tokens_details': {'cached_tokens': cached},
        'output_tokens': out,
    }


def batch_hash(nodes):
    raw = json.dumps(nodes, separators=(',', ':'), ensure_ascii=False).encode()
    return hashlib.sha256(raw).hexdigest()


def parse_export_jsonl(text):
    lines = [json.loads(line) for line in text.splitlines() if line.strip()]
    assert lines and lines[0].get('type') == 'export_meta', lines[:2]
    meta = lines[0]
    explicit = []
    episodes = []
    drifts = []
    for row in lines[1:]:
        kind = row.get('type')
        if kind == 'episode':
            episodes.append(row)
        elif kind == 'drift_summary':
            drifts.append(row)
        else:
            assert 'payload' in row, row
            explicit.append(row)
    return meta, explicit, episodes, drifts


def assert_no_leaks(text, secrets):
    for secret in secrets:
        assert secret not in text, (secret, text[:1200])


def read_journal_turns(sess_dir):
    turns = []
    tools = []
    for line in (sess_dir / 'session.jsonl').read_text().splitlines():
        if not line.strip():
            continue
        rec = json.loads(line)
        for node in rec.get('nodes', []):
            kind = node['kind']
            if 'model_turn' in kind:
                turns.append((node['id'], kind['model_turn']))
            elif 'tool_exec' in kind:
                tools.append((node['id'], kind['tool_exec']))
    return turns, tools


def configure_user_files(user_cfg, base_url):
    (user_cfg / 'config.json').write_text(json.dumps({
        'base_url': base_url,
        'transport': 'sse',
        'retry': {'max_attempts': 1, 'initial_delay_ms': 0, 'max_delay_ms': 1000, 'jitter': False},
        'extra_headers': {'X-Audit': HDR_SECRET},
    }))
    (user_cfg / 'models.json').write_text(json.dumps(MODELS_CATALOG))


def test_cli_option_bounds(root, base_env):
    proj = root / 'proj-bounds'
    proj.mkdir()
    data = root / 'data-bounds'
    data.mkdir(mode=0o700)
    env = make_env(base_env, data)
    pkey = project_key(proj)

    # Option scope & conflict rejections must exit 2.
    for bad_args in (
        ('feedback', 'list', '--model', 'model-a'),
        ('model', 'list', '--model', 'model-a'),
        ('feedback', 'mine', '--include-implicit'),
        ('feedback', 'list', '--include-implicit'),
        ('feedback', 'mine', '--open'),
        ('feedback', 'mine', '--project', '--all'),
        ('feedback', 'export', '--project', '--all'),
        ('feedback', 'mine', '-f', 'md'),
        ('feedback', 'export', '--include-implicit', '-f', 'table'),
        ('feedback', 'mine', '-c', 'no_such_column'),
    ):
        res = run_cmd(proj, *bad_args, env=env, check=False)
        assert res.returncode == 2, (bad_args, res.returncode, res.stdout, res.stderr)

    # Help text parity (<= 80 columns, mentions new flags).
    mine_help = run_cmd(proj, 'feedback', 'mine', '--help', env=env).stdout
    for token in ('--project', '--all', '--since', '--model'):
        assert token in mine_help, (token, mine_help)
    assert all(len(line) <= 80 for line in mine_help.splitlines()), mine_help

    exp_help = run_cmd(proj, 'feedback', 'export', '--help', env=env).stdout
    assert '--include-implicit' in exp_help, exp_help
    assert all(len(line) <= 80 for line in exp_help.splitlines()), exp_help

    # Empty data root succeeds cleanly for mine and implicit export.
    empty_rep = json.loads(run_cmd(proj, 'feedback', 'mine', '--project', '-f', 'json', env=env).stdout)
    assert empty_rep['v'] == 1 and empty_rep['signal_algo_version'] == 1, empty_rep
    assert empty_rep['scope'] in ('project', pkey), empty_rep
    assert empty_rep['included_segments'] == 0 and empty_rep['omitted_segments'] == 0, empty_rep
    assert empty_rep['truncated'] is False and empty_rep['episodes'] == [], empty_rep
    assert empty_rep['everyday']['outcome']['episodes'] == 0, empty_rep

    empty_table = run_cmd(proj, 'feedback', 'mine', '--project', '-f', 'table', env=env).stdout
    assert 'MODEL' in empty_table and 'EPISODES' in empty_table, empty_table

    empty_jsonl = run_cmd(proj, 'feedback', 'export', '--project', '--include-implicit', '-f', 'jsonl', env=env).stdout
    meta, explicit, episodes, drifts = parse_export_jsonl(empty_jsonl)
    assert meta['include_implicit'] is True and meta['signal_algo_version'] == 1, meta
    assert meta['included_records'] == 0 and meta['truncated'] is False, meta
    assert not explicit and not episodes and not drifts

    empty_md = run_cmd(proj, 'feedback', 'export', '--project', '--include-implicit', '-f', 'md', env=env).stdout
    assert empty_md.startswith('# Feedback Export\n'), empty_md
    assert '- Include implicit: true\n' in empty_md and '## Implicit Episodes\n' in empty_md, empty_md


def test_purposes_and_drift(root, user_cfg, base_env):
    proj = root / 'proj-drift'
    proj.mkdir()
    data = root / 'data-drift'
    data.mkdir(mode=0o700)
    env = make_env(base_env, data)
    pkey = project_key(proj)

    plan = {
        'norm-1': ('model-a-v1', 'fp-A', make_usage(100, 50, 20)),
        'norm-2': ('model-a-v2', 'fp-B', make_usage(100, 50, 20)),
        'norm-3': ('model-a-v1', 'fp-A', make_usage(100, 50, 20)),
        'eval-1': ('model-a-eval', 'fp-EVAL-ONLY', make_usage(400, 100, 0)),
        'rsi-1': ('model-a-rsi', 'fp-RSI-ONLY', make_usage(300, 100, 0)),
        'null-1': ('model-null-s', None, make_usage(50, 10, 0)),
        'null-2': ('model-null-s', None, make_usage(50, 10, 0)),
        'stable-1': ('model-stable-s', 'fp-S', make_usage(40, 10, 0)),
        'stable-2': ('model-stable-s', None, make_usage(40, 10, 0)),
        'stable-3': ('model-stable-s', 'fp-S', make_usage(40, 10, 0)),
    }

    def reply(body, i, conn):
        prompt = fx.users(body)[-1]
        served, fp, usage = plan[prompt]
        pkt = make_packet(f'r-{i}', fx.answer(f'ok {prompt}'), usage=usage, served_model=served, fingerprint=fp)
        return [pkt], False

    with fx.Lab('mine-drift', reply, mode='sse') as lab:
        configure_user_files(user_cfg, lab.base_url)

        # Normal A -> B -> A oscillation on model-a (3 sequential turns in one session).
        run_events(proj, '--session-id', 'drift-a', '--model', 'model-a', '--run-purpose', 'normal', '-p', 'norm-1', '--json-events', env=env)
        run_events(proj, '--resume', 'drift-a', '--model', 'model-a', '--run-purpose', 'normal', '-p', 'norm-2', '--json-events', env=env)
        run_events(proj, '--resume', 'drift-a', '--model', 'model-a', '--run-purpose', 'normal', '-p', 'norm-3', '--json-events', env=env)

        # eval and rsi runs on model-a (must be excluded from everyday & drift).
        run_events(proj, '--session-id', 'eval-a', '--model', 'model-a', '--run-purpose', 'eval', '-p', 'eval-1', '--json-events', env=env)
        run_events(proj, '--session-id', 'rsi-a', '--model', 'model-a', '--run-purpose', 'rsi', '-p', 'rsi-1', '--json-events', env=env)

        # Null-only fingerprints on model-null (must never trigger drift).
        run_events(proj, '--session-id', 'null-s', '--model', 'model-null', '--run-purpose', 'normal', '-p', 'null-1', '--json-events', env=env)
        run_events(proj, '--resume', 'null-s', '--model', 'model-null', '--run-purpose', 'normal', '-p', 'null-2', '--json-events', env=env)

        # A -> null -> A on model-stable (missing fingerprint never creates transition or drift).
        run_events(proj, '--session-id', 'stable-s', '--model', 'model-stable', '--run-purpose', 'normal', '-p', 'stable-1', '--json-events', env=env)
        run_events(proj, '--resume', 'stable-s', '--model', 'model-stable', '--run-purpose', 'normal', '-p', 'stable-2', '--json-events', env=env)
        run_events(proj, '--resume', 'stable-s', '--model', 'model-stable', '--run-purpose', 'normal', '-p', 'stable-3', '--json-events', env=env)

    turns_a, _ = read_journal_turns(data / 'hanu/sessions' / pkey / 'drift-a')
    rk_a = turns_a[0][1]['route_key']
    turns_null, _ = read_journal_turns(data / 'hanu/sessions' / pkey / 'null-s')
    rk_null = turns_null[0][1]['route_key']
    turns_stable, _ = read_journal_turns(data / 'hanu/sessions' / pkey / 'stable-s')
    rk_stable = turns_stable[0][1]['route_key']

    rep = json.loads(run_cmd(proj, 'feedback', 'mine', '--project', '-f', 'json', env=env).stdout)
    assert rep['v'] == 1 and rep['signal_algo_version'] == 1, rep
    assert rep['params']['algo_version'] == 1, rep['params']
    assert rep['scope'] == pkey and rep['skipped_corrupt'] == 0, rep

    # Everyday includes ONLY the 8 normal human episodes (3 model-a + 2 model-null + 3 model-stable).
    assert rep['everyday']['outcome']['episodes'] == 8, rep['everyday']
    assert rep['everyday']['outcome']['verified_pass'] == 0, rep['everyday']['outcome']
    assert rep['everyday']['outcome']['verified_fail'] == 0, rep['everyday']['outcome']
    assert rep['everyday']['outcome']['verified_unknown'] == 8, rep['everyday']['outcome']
    assert rep['everyday']['outcome']['acceptance_unknown'] == 8, rep['everyday']['outcome']
    assert rep['everyday']['friction']['low_friction_episodes'] == 8, rep['everyday']['friction']
    # Cost: model-a 3*150=450, model-null 2*60=120, model-stable 3*50=150 -> 720 (excludes eval 500 & rsi 400).
    assert rep['everyday']['cost']['responses_total'] == 8, rep['everyday']['cost']
    assert rep['everyday']['cost']['known_cost_microusd'] == 720, rep['everyday']['cost']

    # Exclusions & excluded_strata report eval and rsi separately.
    assert rep['exclusions']['eval_episodes'] == 1, rep['exclusions']
    assert rep['exclusions']['rsi_episodes'] == 1, rep['exclusions']
    assert all(row['run_purpose'] not in ('eval', 'rsi') for row in rep['strata']), rep['strata']
    excl_by_purpose = {row['run_purpose']: row for row in rep['excluded_strata']}
    assert set(excl_by_purpose) == {'eval', 'rsi'}, rep['excluded_strata']
    assert excl_by_purpose['eval']['outcome']['episodes'] == 1
    assert excl_by_purpose['eval']['cost']['known_cost_microusd'] == 500
    assert excl_by_purpose['rsi']['outcome']['episodes'] == 1
    assert excl_by_purpose['rsi']['cost']['known_cost_microusd'] == 400

    # Per-route drift assertions.
    drift_by_rk = {d['route_key']: d for d in rep['drift']}
    assert set(drift_by_rk) == {rk_a, rk_null, rk_stable}, drift_by_rk

    da = drift_by_rk[rk_a]
    assert da['total_responses'] == 3, da
    assert da['observed_fingerprint_count'] == 3 and da['missing_fingerprint_count'] == 0, da
    assert {fc['fingerprint']: fc['count'] for fc in da['distinct_fingerprints']} == {'fp-A': 2, 'fp-B': 1}, da
    assert [(t['from'], t['to']) for t in da['transitions']] == [('fp-A', 'fp-B'), ('fp-B', 'fp-A')], da
    assert da['oscillation_detected'] is True, da
    assert da['drift_hint'] is True and da['drift_hint_count'] == 1, da
    assert 'fp-EVAL-ONLY' not in json.dumps(rep['drift']) and 'fp-RSI-ONLY' not in json.dumps(rep['drift'])

    dn = drift_by_rk[rk_null]
    assert dn['total_responses'] == 2 and dn['observed_fingerprint_count'] == 0, dn
    assert dn['missing_fingerprint_count'] == 2 and dn['distinct_fingerprints'] == [], dn
    assert dn['transitions'] == [] and dn['oscillation_detected'] is False, dn
    assert dn['drift_hint'] is False and dn['drift_hint_count'] == 0, dn

    ds = drift_by_rk[rk_stable]
    assert ds['total_responses'] == 3 and ds['observed_fingerprint_count'] == 2, ds
    assert ds['missing_fingerprint_count'] == 1 and ds['transitions'] == [], ds
    assert ds['oscillation_detected'] is False and ds['drift_hint'] is False and ds['drift_hint_count'] == 0, ds

    # Stratum row drift_hint matches route drift.
    strata_by_rk = {row['route_key']: row for row in rep['strata']}
    assert strata_by_rk[rk_a]['drift_hint'] is True
    assert strata_by_rk[rk_null]['drift_hint'] is False
    assert strata_by_rk[rk_stable]['drift_hint'] is False

    # --model filter works by model ID and by exact 64-hex route_key.
    for filt in ('model-a', rk_a):
        frep = json.loads(run_cmd(proj, 'feedback', 'mine', '--project', '--model', filt, '-f', 'json', env=env).stdout)
        assert frep['model_filter'] == filt, frep
        assert frep['everyday']['outcome']['episodes'] == 3, frep['everyday']
        assert frep['everyday']['cost']['known_cost_microusd'] == 450, frep['everyday']['cost']
        assert len(frep['strata']) == 1 and frep['strata'][0]['route_key'] == rk_a, frep['strata']
        assert len(frep['drift']) == 1 and frep['drift'][0]['route_key'] == rk_a, frep['drift']
        assert frep['exclusions']['eval_episodes'] == 1 and frep['exclusions']['rsi_episodes'] == 1, frep['exclusions']


def test_fork_dedup(root, user_cfg, base_env):
    proj = root / 'proj-fork'
    proj.mkdir()
    data = root / 'data-fork'
    data.mkdir(mode=0o700)
    env = make_env(base_env, data)

    plan = {
        'src-task': ('fp-1', make_usage(100, 50, 0)),
        'fork1-suffix': ('fp-2', make_usage(200, 40, 0)),
        'fork2-suffix': ('fp-1', make_usage(300, 60, 0)),
    }

    def reply(body, i, conn):
        prompt = fx.users(body)[-1]
        fp, usage = plan[prompt]
        return [make_packet(f'f-{i}', fx.answer(f'done {prompt}'), usage=usage, served_model='model-a-s', fingerprint=fp)], False

    with fx.Lab('mine-fork', reply, mode='sse') as lab:
        configure_user_files(user_cfg, lab.base_url)
        run_events(proj, '--session-id', 'z-src', '--model', 'model-a', '-p', 'src-task', '--json-events', env=env)
        run_events(proj, '--resume', 'z-src', '--fork', '--session-id', 'm-fork1', '--model', 'model-a', '-p', 'fork1-suffix', '--json-events', env=env)
        run_events(proj, '--resume', 'm-fork1', '--fork', '--session-id', 'a-fork2', '--model', 'model-a', '-p', 'fork2-suffix', '--json-events', env=env)

    rep = json.loads(run_cmd(proj, 'feedback', 'mine', '--project', '-f', 'json', env=env).stdout)
    assert rep['included_segments'] == 3 and rep['skipped_corrupt'] == 0, rep
    assert len(rep['episodes']) == 3, rep['episodes']
    assert rep['exclusions']['deduped_fork_episodes'] == 3, rep['exclusions']
    assert rep['everyday']['outcome']['episodes'] == 3, rep['everyday']
    assert rep['everyday']['cost']['responses_total'] == 3, rep['everyday']['cost']
    assert rep['everyday']['cost']['known_input_tokens'] == 600, rep['everyday']['cost']
    assert rep['everyday']['cost']['known_output_tokens'] == 150, rep['everyday']['cost']
    assert rep['everyday']['cost']['known_cost_microusd'] == 750, rep['everyday']['cost']
    assert len(rep['drift']) == 1, rep['drift']
    assert rep['drift'][0]['total_responses'] == 3, rep['drift'][0]
    assert rep['drift'][0]['oscillation_detected'] is True and rep['drift'][0]['drift_hint_count'] == 1, rep['drift'][0]


def test_rewind_branch(root, user_cfg, base_env):
    proj = root / 'proj-branch'
    proj.mkdir()
    data = root / 'data-branch'
    data.mkdir(mode=0o700)
    env = make_env(base_env, data)

    plan = {
        'shared-pre': make_usage(100, 20, 0),
        'branch-one': make_usage(200, 40, 0),
        'branch-two': make_usage(300, 60, 0),
    }

    def reply(body, i, conn):
        prompt = fx.users(body)[-1]
        return [make_packet(f'b-{i}', fx.answer(f'ans {prompt}'), usage=plan[prompt], served_model='model-a-s', fingerprint='fp-br')], False

    with fx.Lab('mine-branch', reply, mode='sse') as lab:
        configure_user_files(user_cfg, lab.base_url)
        ev1 = run_events(proj, '--session-id', 'br-sess', '--model', 'model-a', '-p', 'shared-pre', '--json-events', env=env)
        head1 = [e['result']['head'] for e in ev1 if 'result' in e][-1]
        run_events(proj, '--resume', 'br-sess', '--model', 'model-a', '-p', 'branch-one', '--json-events', env=env)
        # Rewind to head1 and diverge on a second branch via headless JSONL control input.
        run_events(
            proj, '--resume', 'br-sess', '--model', 'model-a', '--json-events',
            env=env,
            input_text=f'{{"control":"/rewind {head1}"}}\n{{"user":"branch-two"}}\n',
        )

    rep = json.loads(run_cmd(proj, 'feedback', 'mine', '--project', '-f', 'json', env=env).stdout)
    assert rep['included_segments'] == 1 and rep['skipped_corrupt'] == 0, rep
    assert len(rep['episodes']) == 3, rep['episodes']
    assert rep['everyday']['outcome']['episodes'] == 3, rep['everyday']
    assert rep['everyday']['friction']['off_lineage_episodes'] == 1, rep['everyday']['friction']
    assert rep['everyday']['cost']['responses_total'] == 3, rep['everyday']['cost']
    assert rep['everyday']['cost']['known_input_tokens'] == 600, rep['everyday']['cost']
    assert rep['everyday']['cost']['known_output_tokens'] == 120, rep['everyday']['cost']
    assert rep['everyday']['cost']['known_cost_microusd'] == 720, rep['everyday']['cost']

    shared = [e for e in rep['episodes'] if e['id']['start_node'] == 1 and e['id']['end_node'] == head1]
    assert len(shared) == 1 and shared[0]['derived']['off_lineage'] is False, shared
    off = [e for e in rep['episodes'] if e['derived']['off_lineage']]
    on = [e for e in rep['episodes'] if not e['derived']['off_lineage']]
    assert len(off) == 1 and off[0]['derived']['low_friction_episode'] is False, off
    assert len(on) == 2 and all(e['derived']['low_friction_episode'] is True for e in on), on


def test_mixed_model(root, user_cfg, base_env):
    proj = root / 'proj-mixed'
    proj.mkdir()
    data = root / 'data-mixed'
    data.mkdir(mode=0o700)
    env = make_env(base_env, data)
    pkey = project_key(proj)

    def reply(body, i, conn):
        if fx.users(body)[-1] == 'seed-b':
            return [make_packet(f'm-{i}', fx.answer('seed'), usage=make_usage(10, 5, 0), served_model='model-b-served', fingerprint='fp-b0')], False
        if not fx.outputs(body):
            return [make_packet(f'm-{i}', fx.tool('c-mix', 'echo step1'), usage=make_usage(100, 50, 0), served_model='model-a-served', fingerprint='fp-a1')], False
        return [make_packet(f'm-{i}', fx.answer('mixed done'), usage=make_usage(200, 100, 0), served_model='model-a-served', fingerprint='fp-a1')], False

    with fx.Lab('mine-mixed', reply, mode='sse') as lab:
        configure_user_files(user_cfg, lab.base_url)
        # Seed real models/<rk_b>/route.json via hanu, then remove the seed session.
        run_events(proj, '--session-id', 'seed-b', '--model', 'model-b', '-p', 'seed-b', '--json-events', env=env)
        turns_b, _ = read_journal_turns(data / 'hanu/sessions' / pkey / 'seed-b')
        rk_b = turns_b[0][1]['route_key']
        run_cmd(proj, 'session', 'rm', 'seed-b', env=env)

        # Create real 2-turn tool+answer episode on model-a, then rewrite turn 2 to model-b with valid checksum.
        run_events(proj, '--session-id', 'mixed-sess', '--model', 'model-a', '-p', 'mixed task', '--json-events', env=env)

    sess_dir = data / 'hanu/sessions' / pkey / 'mixed-sess'
    turns_a, _ = read_journal_turns(sess_dir)
    assert len(turns_a) == 2, turns_a
    rk_a = turns_a[0][1]['route_key']
    assert rk_a != rk_b

    jpath = sess_dir / 'session.jsonl'
    raw_lines = jpath.read_text().splitlines()
    rewritten = []
    turn_idx = 0
    for line in raw_lines:
        rec = json.loads(line)
        changed = False
        for node in rec.get('nodes', []):
            if 'model_turn' in node['kind']:
                turn_idx += 1
                if turn_idx == 2:
                    mt = node['kind']['model_turn']
                    mt['model'] = 'model-b'
                    mt['route_key'] = rk_b
                    mt['served_model'] = 'model-b-served'
                    mt['system_fingerprint'] = 'fp-b1'
                    mt['usage']['cost_microusd'] = 600
                    changed = True
        if changed:
            rec['hash'] = batch_hash(rec['nodes'])
            rewritten.append(json.dumps(rec, separators=(',', ':'), ensure_ascii=False))
        else:
            rewritten.append(line)
    jpath.write_text('\n'.join(rewritten) + '\n')
    assert json.loads(run_cmd(proj, 'session', 'show', 'mixed-sess', '-f', 'json', env=env).stdout)['complete'] is True

    # Attach explicit acceptance to the mixed-model episode.
    run_cmd(proj, 'feedback', 'add', 'mixed-sess', '--rating', 'up', '--acceptance', 'accepted', '-f', 'json', env=env)

    rep = json.loads(run_cmd(proj, 'feedback', 'mine', '--project', '-f', 'json', env=env).stdout)
    assert rep['skipped_corrupt'] == 0 and len(rep['episodes']) == 1, rep
    ep = rep['episodes'][0]
    assert ep['mixed_models'] is True and ep['model'] is None and ep['route_key'] is None, ep
    assert ep['outcome']['acceptance'] == 'accepted' and ep['outcome']['verification'] == 'unknown', ep['outcome']

    assert len(rep['strata']) == 3, rep['strata']
    mixed_rows = [r for r in rep['strata'] if r['mixed_models']]
    a_rows = [r for r in rep['strata'] if not r['mixed_models'] and r['route_key'] == rk_a]
    b_rows = [r for r in rep['strata'] if not r['mixed_models'] and r['route_key'] == rk_b]
    assert len(mixed_rows) == 1 and len(a_rows) == 1 and len(b_rows) == 1, rep['strata']

    # Episode outcome stays in mixed stratum; per-response spend attributed to A and B separately.
    assert mixed_rows[0]['model'] == 'mixed' and mixed_rows[0]['route_key'] == 'mixed'
    assert mixed_rows[0]['outcome']['episodes'] == 1 and mixed_rows[0]['outcome']['accepted'] == 1
    assert mixed_rows[0]['cost']['responses_total'] == 0 and mixed_rows[0]['cost']['known_cost_microusd'] == 0

    assert a_rows[0]['outcome']['episodes'] == 0 and a_rows[0]['outcome']['accepted'] == 0
    assert a_rows[0]['cost']['responses_total'] == 1 and a_rows[0]['cost']['known_input_tokens'] == 100
    assert a_rows[0]['cost']['known_cost_microusd'] == 150

    assert b_rows[0]['outcome']['episodes'] == 0 and b_rows[0]['outcome']['accepted'] == 0
    assert b_rows[0]['cost']['responses_total'] == 1 and b_rows[0]['cost']['known_input_tokens'] == 200
    assert b_rows[0]['cost']['known_cost_microusd'] == 600

    # Filtering --model model-b excludes mixed outcome while keeping model-b per-response spend.
    frep = json.loads(run_cmd(proj, 'feedback', 'mine', '--project', '--model', 'model-b', '-f', 'json', env=env).stdout)
    assert frep['episodes'] == [] and frep['exclusions']['mixed_model_episodes_excluded'] == 1, frep
    assert frep['everyday']['outcome']['episodes'] == 0 and frep['everyday']['outcome']['accepted'] == 0, frep['everyday']
    assert frep['everyday']['cost']['responses_total'] == 1 and frep['everyday']['cost']['known_cost_microusd'] == 600, frep['everyday']
    assert len(frep['strata']) == 1 and frep['strata'][0]['route_key'] == rk_b, frep['strata']


def test_legacy_and_corrupt(root, user_cfg, base_env):
    proj = root / 'proj-legacy'
    proj.mkdir()
    data = root / 'data-legacy'
    data.mkdir(mode=0o700)
    env = make_env(base_env, data)
    pkey = project_key(proj)

    def reply(body, i, conn):
        return [make_packet(f'l-{i}', fx.answer(f'ok {i}'), usage=make_usage(80, 20, 0), served_model='model-a-s', fingerprint='fp-leg')], False

    with fx.Lab('mine-legacy', reply, mode='sse') as lab:
        configure_user_files(user_cfg, lab.base_url)
        run_events(proj, '--session-id', 'good-sess', '--model', 'model-a', '-p', 'clean work', '--json-events', env=env)
        run_events(proj, '--session-id', 'legacy-sess', '--model', 'model-a', '-p', 'legacy one', '--json-events', env=env)
        run_events(proj, '--resume', 'legacy-sess', '--model', 'model-a', '-p', 'legacy two', '--json-events', env=env)

    # Convert legacy-sess to missing turn_end + legacy ModelTurn (no route_key/run_purpose),
    # verify checksums, then inject one corrupt interior line + one torn EOF tail.
    jpath = data / 'hanu/sessions' / pkey / 'legacy-sess' / 'session.jsonl'
    clean_legacy = []
    for line in jpath.read_text().splitlines():
        rec = json.loads(line)
        if 'turn_end' in rec:
            continue
        changed = False
        for node in rec.get('nodes', []):
            if 'model_turn' in node['kind']:
                mt = node['kind']['model_turn']
                for k in ('route_key', 'effective_prompt_hash', 'run_purpose', 'served_model', 'system_fingerprint'):
                    if k in mt:
                        del mt[k]
                        changed = True
        if changed:
            rec['hash'] = batch_hash(rec['nodes'])
            clean_legacy.append(json.dumps(rec, separators=(',', ':'), ensure_ascii=False))
        else:
            clean_legacy.append(line)
    jpath.write_text('\n'.join(clean_legacy) + '\n')
    assert json.loads(run_cmd(proj, 'session', 'show', 'legacy-sess', '-f', 'json', env=env).stdout)['complete'] is True

    corrupt_line = '{"hash":"0000000000000000000000000000000000000000000000000000000000000000","nodes":[]}'
    torn_tail = '{"hash":"torn_eof_partial_line'
    jpath.write_text('\n'.join(clean_legacy + [corrupt_line]) + '\n' + torn_tail)

    rep = json.loads(run_cmd(proj, 'feedback', 'mine', '--project', '-f', 'json', env=env).stdout)
    assert rep['included_segments'] == 2, rep
    assert rep['skipped_corrupt'] == 1, rep
    assert rep['legacy_coverage']['missing_turn_end_episodes'] == 2, rep['legacy_coverage']
    assert rep['legacy_coverage']['unknown_run_purpose_episodes'] == 2, rep['legacy_coverage']
    assert rep['legacy_coverage']['missing_route_key_turns'] == 2, rep['legacy_coverage']

    # Only good-sess enters everyday; legacy unknown-purpose episodes stay labeled in strata.
    assert rep['everyday']['outcome']['episodes'] == 1, rep['everyday']
    assert rep['everyday']['outcome']['verified_unknown'] == 1, rep['everyday']['outcome']
    assert rep['everyday']['outcome']['acceptance_unknown'] == 1, rep['everyday']['outcome']
    assert rep['everyday']['friction']['low_friction_episodes'] == 1, rep['everyday']['friction']

    purposes = {row['run_purpose'] for row in rep['strata']}
    assert purposes == {'normal', 'unknown'}, rep['strata']

    by_sess = {}
    for ep in rep['episodes']:
        by_sess.setdefault(ep['id']['session_id'], []).append(ep)

    good_ep, = by_sess['good-sess']
    assert good_ep['boundary'] == 'recorded' and good_ep['id']['cutoff'] is None
    assert good_ep['derived']['low_friction_episode'] is True
    assert good_ep['outcome']['verification'] == 'unknown' and good_ep['outcome']['acceptance'] == 'unknown'

    leg_eps = sorted(by_sess['legacy-sess'], key=lambda e: e['id']['start_node'])
    assert len(leg_eps) == 2, leg_eps
    assert leg_eps[0]['boundary'] == 'inferred' and leg_eps[0]['id']['cutoff'] is None, leg_eps[0]
    assert leg_eps[0]['derived']['low_friction_episode'] is False
    assert leg_eps[0]['outcome']['verification'] == 'unknown' and leg_eps[0]['outcome']['acceptance'] == 'unknown'

    assert leg_eps[1]['boundary'] == 'open' and leg_eps[1]['id']['cutoff'] is not None, leg_eps[1]
    assert leg_eps[1]['derived']['low_friction_episode'] is False
    assert leg_eps[1]['outcome']['verification'] == 'unknown' and leg_eps[1]['outcome']['acceptance'] == 'unknown'


def test_live_locked_session(root, user_cfg, base_env):
    proj = root / 'proj-live'
    proj.mkdir()
    data = root / 'data-live'
    data.mkdir(mode=0o700)
    env = make_env(base_env, data)

    ready_file = proj / 'tool-ready'
    release_file = proj / 'tool-release'

    def reply(body, i, conn):
        last_user = fx.users(body)[-1]
        if last_user == 'hold-lock' and not fx.outputs(body):
            cmd = (
                f'touch {shlex.quote(str(ready_file))}; '
                f'while [ ! -f {shlex.quote(str(release_file))} ]; do sleep 0.02; done; '
                f'echo released'
            )
            return [make_packet(f'lv-{i}', fx.tool('hold-c1', cmd), usage=make_usage(60, 20, 0), served_model='model-a-s', fingerprint='fp-live')], False
        return [make_packet(f'lv-{i}', fx.answer(f'done {last_user}'), usage=make_usage(50, 10, 0), served_model='model-a-s', fingerprint='fp-live')], False

    with fx.Lab('mine-live', reply, mode='sse') as lab:
        configure_user_files(user_cfg, lab.base_url)
        turn1_done = threading.Event()
        tool_started = threading.Event()
        rows = []

        with subprocess.Popen(
            [fx.exe, '--session-id', 'live-sess', '--model', 'model-a', '--json-events'],
            cwd=proj,
            env=env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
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

                # Confirm session.jsonl is genuinely locked by the running child.
                shown = json.loads(run_cmd(proj, 'session', 'show', 'live-sess', '-f', 'json', env=env).stdout)
                assert shown['running'] is True, shown

                # Lock-free mine and implicit export MUST succeed with zero lock contention.
                rep = json.loads(run_cmd(proj, 'feedback', 'mine', '--project', '-f', 'json', env=env, timeout=15).stdout)
                assert rep['included_segments'] == 1 and len(rep['episodes']) >= 1, rep
                assert any(e['id']['session_id'] == 'live-sess' and e['boundary'] == 'recorded' for e in rep['episodes']), rep['episodes']

                exp = run_cmd(proj, 'feedback', 'export', '--project', '--include-implicit', '-f', 'jsonl', env=env, timeout=15).stdout
                meta, _, ep_lines, _ = parse_export_jsonl(exp)
                assert meta['include_implicit'] is True and len(ep_lines) >= 1, (meta, ep_lines)
                assert any(r['episode']['id']['session_id'] == 'live-sess' for r in ep_lines), ep_lines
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
            assert not reader.is_alive()
            assert rc == 0, (rc, child.stderr.read())


def test_feedback_join_export_redaction_and_cli_views(root, user_cfg, base_env):
    proj_main = root / 'proj-main'
    proj_main.mkdir()
    proj_other = root / 'proj-other'
    proj_other.mkdir()
    data = root / 'data-join'
    data.mkdir(mode=0o700)
    env = make_env(base_env, data)
    pkey_main = project_key(proj_main)
    pkey_other = project_key(proj_other)

    def reply(body, i, conn):
        prompt = fx.users(body)[-1]
        if prompt == 'build-widget' and not fx.outputs(body):
            return [make_packet(
                f'j-{i}',
                fx.tool('c-widget', 'echo widget-ok'),
                usage=make_usage(100, 40, 10),
                served_model=f'served-{PRIV_ENV_SECRET}',
                fingerprint='fp-main-1',
            )], False
        if prompt == 'build-widget':
            return [make_packet(
                f'j-{i}',
                fx.answer('widget built'),
                usage=make_usage(120, 30, 10),
                served_model=f'served-{PRIV_ENV_SECRET}',
                fingerprint='fp-main-2',
            )], False
        if prompt == 'tool-complaint' and not fx.outputs(body):
            return [make_packet(
                f'j-{i}',
                fx.tool('c-noisy', 'echo noisy'),
                usage=make_usage(60, 20, 0),
                served_model='model-a-s',
                fingerprint='fp-main-2',
            )], False
        if prompt == 'other-proj':
            return [make_packet(
                f'j-{i}',
                fx.answer('other ok'),
                usage=make_usage(50, 25, 0),
                served_model='model-b-s',
                fingerprint='fp-other-1',
            )], False
        return [make_packet(
            f'j-{i}',
            fx.answer(f'done {prompt}'),
            usage=make_usage(80, 20, 0),
            served_model='model-a-s',
            fingerprint='fp-main-2',
        )], False

    with fx.Lab('mine-join', reply, mode='sse') as lab:
        configure_user_files(user_cfg, lab.base_url)
        run_events(proj_main, '--session-id', 'fb-sess', '--model', 'model-a', '-p', 'build-widget', '--json-events', env=env)
        run_events(proj_main, '--session-id', 'plain-sess', '--model', 'model-a', '-p', 'plain-ok', '--json-events', env=env)
        run_events(proj_main, '--session-id', 'down-sess', '--model', 'model-a', '-p', 'down-only', '--json-events', env=env)
        run_events(proj_main, '--session-id', 'tool-sess', '--model', 'model-a', '-p', 'tool-complaint', '--json-events', env=env)
        run_events(proj_other, '--session-id', 'other-sess', '--model', 'model-b', '-p', 'other-proj', '--json-events', env=env)

    fb_sess_dir = data / 'hanu/sessions' / pkey_main / 'fb-sess'
    tool_sess_dir = data / 'hanu/sessions' / pkey_main / 'tool-sess'
    _, fb_tools = read_journal_turns(fb_sess_dir)
    _, only_tools = read_journal_turns(tool_sess_dir)
    fb_tool_nid = fb_tools[0][0]
    only_tool_nid = only_tools[0][0]

    # Conflicting --acceptance accepted vs rejected + leaky secrets in note + child tool complaint.
    fb_acc = json.loads(run_cmd(
        proj_main, 'feedback', 'add', 'fb-sess',
        '--rating', 'up', '--acceptance', 'accepted', '--note', 'works fine', '-f', 'json',
        env=env,
    ).stdout)
    leaky_note = f'leaked {API_SECRET} {HDR_SECRET} {PRIV_ENV_NAME}={PRIV_ENV_SECRET} {WORKER_SECRET}'
    fb_rej = json.loads(run_cmd(
        proj_main, 'feedback', 'add', 'fb-sess',
        '--rating', 'down', '--kind', 'prompt', '--acceptance', 'rejected', '--note', leaky_note, '-f', 'json',
        env=env,
    ).stdout)
    run_cmd(
        proj_main, 'feedback', 'add', 'fb-sess', '--node', str(fb_tool_nid),
        '--rating', 'down', '--kind', 'hanu_bug', '--note', 'noisy output', '-f', 'json',
        env=env,
    )

    # Ordinary thumbs-up on plain-sess must never invent verification=pass or acceptance=accepted.
    run_cmd(proj_main, 'feedback', 'add', 'plain-sess', '--rating', 'up', '--note', 'nice', '-f', 'json', env=env)

    # Ordinary thumbs-down (no --acceptance) on down-sess must never flip verification or acceptance.
    run_cmd(proj_main, 'feedback', 'add', 'down-sess', '--rating', 'down', '--note', 'meh', '-f', 'json', env=env)

    # Child tool complaint on tool-sess must never flip verification=fail or acceptance=rejected.
    run_cmd(
        proj_main, 'feedback', 'add', 'tool-sess', '--node', str(only_tool_nid),
        '--rating', 'down', '--kind', 'hanu_bug', '--note', 'tool flake', '-f', 'json',
        env=env,
    )

    # Place unreadable blobs/ directory and canary credentials file to verify neither is opened.
    blobs_dir = fb_sess_dir / 'blobs'
    blobs_dir.mkdir(mode=0o700, exist_ok=True)
    (blobs_dir / 'canary').write_text(BLOB_CANARY)
    os.chmod(blobs_dir, 0o000)
    (data / 'hanu/credentials').write_text(CRED_CANARY)
    os.chmod(data / 'hanu/credentials', 0o600)

    secrets = (API_SECRET, HDR_SECRET, PRIV_ENV_NAME, PRIV_ENV_SECRET, WORKER_SECRET, BLOB_CANARY, CRED_CANARY)
    try:
        # 1. hanu feedback mine --project -f json
        mine_raw = run_cmd(proj_main, 'feedback', 'mine', '--project', '-f', 'json', env=env).stdout
        assert_no_leaks(mine_raw, secrets)
        assert '[REDACTED]' in mine_raw, mine_raw
        rep = json.loads(mine_raw)
        assert rep['scope'] == pkey_main and rep['skipped_corrupt'] == 0, rep
        assert len(rep['episodes']) == 4, rep['episodes']
        assert all(e['id']['project_key'] == pkey_main for e in rep['episodes'])

        ep_by_sid = {e['id']['session_id']: e for e in rep['episodes']}

        fb_ep = ep_by_sid['fb-sess']
        assert fb_ep['outcome']['verification'] == 'unknown', fb_ep['outcome']
        assert fb_ep['outcome']['acceptance'] == 'mixed', fb_ep['outcome']
        evs = fb_ep['outcome']['acceptance_evidence']
        assert len(evs) == 2, evs
        assert {ev['fb_id'] for ev in evs} == {fb_acc['id'], fb_rej['id']}, evs
        assert {ev['value'] for ev in evs} == {'accepted', 'rejected'}, evs
        assert all(ev['source'] == 'human' for ev in evs), evs
        assert fb_ep['outcome']['ratings']['up'] == 1 and fb_ep['outcome']['ratings']['down'] == 1, fb_ep['outcome']
        assert fb_ep['outcome']['ratings']['child_down'] == 1, fb_ep['outcome']
        assert fb_ep['derived']['low_friction_episode'] is False, fb_ep['derived']

        plain_ep = ep_by_sid['plain-sess']
        assert plain_ep['outcome']['verification'] == 'unknown' and plain_ep['outcome']['acceptance'] == 'unknown', plain_ep['outcome']
        assert plain_ep['outcome']['ratings']['up'] == 1 and plain_ep['derived']['low_friction_episode'] is True, plain_ep

        down_ep = ep_by_sid['down-sess']
        assert down_ep['outcome']['verification'] == 'unknown' and down_ep['outcome']['acceptance'] == 'unknown', down_ep['outcome']
        assert down_ep['outcome']['ratings']['down'] == 1 and down_ep['derived']['low_friction_episode'] is False, down_ep

        tool_ep = ep_by_sid['tool-sess']
        assert tool_ep['outcome']['verification'] == 'unknown' and tool_ep['outcome']['acceptance'] == 'unknown', tool_ep['outcome']
        assert tool_ep['outcome']['ratings']['child_down'] == 1 and tool_ep['derived']['low_friction_episode'] is False, tool_ep

        # 2. hanu feedback mine --all -f json includes proj_other too
        all_rep = json.loads(run_cmd(proj_main, 'feedback', 'mine', '--all', '-f', 'json', env=env).stdout)
        assert all_rep['scope'] == 'all', all_rep
        all_pkeys = {e['id']['project_key'] for e in all_rep['episodes']}
        assert all_pkeys == {pkey_main, pkey_other}, all_pkeys

        # --all identifies each stratum by project_key unless -c overrides the defaults.
        all_table = run_cmd(proj_main, 'feedback', 'mine', '--all', env=env).stdout.splitlines()
        assert ' '.join(all_table[0].split()).startswith('MODEL PROJECT KEY EFFORT '), all_table
        assert {row.split()[1] for row in all_table[1:]} == all_pkeys, all_table
        selected = run_cmd(proj_main, 'feedback', 'mine', '--all', '-c', 'model', env=env).stdout
        assert selected.splitlines()[0] == 'MODEL', selected

        # 3. hanu feedback mine --project --since 1h -f json
        since_rep = json.loads(run_cmd(proj_main, 'feedback', 'mine', '--project', '--since', '1h', '-f', 'json', env=env).stdout)
        assert since_rep['since_ms'] is not None and len(since_rep['episodes']) == 4, since_rep

        # 4. hanu feedback mine --project -f table
        table_out = run_cmd(proj_main, 'feedback', 'mine', '--project', '-f', 'table', env=env).stdout
        assert_no_leaks(table_out, secrets)
        header = table_out.splitlines()[0]
        assert 'PROJECT KEY' not in header, table_out
        for col in ('MODEL', 'EPISODES', 'ACCEPTED', 'REJECTED', 'DRIFT HINT'):
            assert col in header, (col, table_out)
        assert 'model-a' in table_out, table_out

        # 5. hanu feedback mine --project -f json -c ...
        col_rows = json.loads(run_cmd(
            proj_main, 'feedback', 'mine', '--project', '-f', 'json',
            '-c', 'model', '-c', 'episodes', '-c', 'acceptance_mixed', '-c', 'fb_up', '-c', 'fb_down', '-c', 'drift_hint',
            env=env,
        ).stdout)
        assert isinstance(col_rows, list) and len(col_rows) == 1, col_rows
        assert set(col_rows[0]) == {'model', 'episodes', 'acceptance_mixed', 'fb_up', 'fb_down', 'drift_hint'}, col_rows[0]
        assert col_rows[0]['model'] == 'model-a' and col_rows[0]['episodes'] == 4, col_rows[0]
        assert col_rows[0]['acceptance_mixed'] == 1 and col_rows[0]['fb_up'] == 2, col_rows[0]
        assert col_rows[0]['fb_down'] in (2, 4) and col_rows[0]['drift_hint'] is True, col_rows[0]

        # 6. hanu feedback export --project --include-implicit -f jsonl
        exp_jsonl = run_cmd(proj_main, 'feedback', 'export', '--project', '--include-implicit', '-f', 'jsonl', env=env).stdout
        assert_no_leaks(exp_jsonl, secrets)
        assert '[REDACTED]' in exp_jsonl, exp_jsonl
        meta, explicit, episodes, drifts = parse_export_jsonl(exp_jsonl)
        assert meta['include_implicit'] is True and meta['signal_algo_version'] == 1, meta
        assert meta['truncated'] is False and meta['omitted_segments'] == 0 and meta['omitted_records'] == 0, meta
        assert meta['coverage_start_ms'] is not None and meta['coverage_end_ms'] is not None, meta
        assert meta['coverage_start_ms'] <= meta['coverage_end_ms'], meta
        assert meta['included_explicit_records'] == len(explicit) == 6, (meta, len(explicit))
        assert len(episodes) == 4 and len(drifts) == 1, (len(episodes), len(drifts))
        assert meta['included_implicit_records'] == len(episodes) + len(drifts), meta
        assert meta['included_records'] == len(explicit) + len(episodes) + len(drifts), meta
        assert all(ep['v'] == 1 and ep['signal_algo_version'] == 1 for ep in episodes)
        assert drifts[0]['drift']['drift_hint'] is True and drifts[0]['drift']['drift_hint_count'] == 1, drifts[0]

        # 7. hanu feedback export --project --include-implicit -f md
        exp_md = run_cmd(proj_main, 'feedback', 'export', '--project', '--include-implicit', '-f', 'md', env=env).stdout
        assert_no_leaks(exp_md, secrets)
        assert '[REDACTED]' in exp_md, exp_md
        assert exp_md.startswith('# Feedback Export\n'), exp_md
        for marker in ('- Include implicit: true\n', '## Records\n', '## Implicit Episodes\n', '## Fingerprint Drift\n'):
            assert marker in exp_md, (marker, exp_md)

        # 8. hanu feedback export --all --include-implicit -f jsonl includes both projects
        exp_all = run_cmd(proj_main, 'feedback', 'export', '--all', '--include-implicit', '-f', 'jsonl', env=env).stdout
        all_meta, _, all_eps, _ = parse_export_jsonl(exp_all)
        assert all_meta['scope'] == 'all', all_meta
        assert {e['episode']['id']['project_key'] for e in all_eps} == {pkey_main, pkey_other}, all_eps

        # 9. Phase 1 explicit-only export (no --include-implicit) excludes implicit records
        exp_plain = run_cmd(proj_main, 'feedback', 'export', '--project', '-f', 'jsonl', env=env).stdout
        _, plain_explicit, plain_eps, plain_drifts = parse_export_jsonl(exp_plain)
        assert len(plain_explicit) == 6 and not plain_eps and not plain_drifts
    finally:
        os.chmod(blobs_dir, 0o700)


def test_truncation_metadata(root, user_cfg, base_env):
    proj = root / 'proj-trunc'
    proj.mkdir()
    data = root / 'data-trunc'
    data.mkdir(mode=0o700)
    env = make_env(base_env, data)
    pkey = project_key(proj)

    def reply(body, i, conn):
        return [make_packet(f't-{i}', fx.answer('ok'), usage=make_usage(10, 5, 0), served_model='model-a-s', fingerprint='fp-t')], False

    with fx.Lab('mine-trunc', reply, mode='sse') as lab:
        configure_user_files(user_cfg, lab.base_url)
        run_events(proj, '--session-id', 'sid-000', '--model', 'model-a', '-p', 'seed', '--json-events', env=env)

    # Clone 202 independent sessions with monotonically increasing mtime so >200 segment cap triggers cleanly.
    sess_root = data / 'hanu/sessions' / pkey
    seed_dir = sess_root / 'sid-000'
    base_sec = int(time.time()) - 1000
    os.utime(seed_dir / 'session.jsonl', (base_sec, base_sec))
    for i in range(1, 203):
        dst = sess_root / f'sid-{i:03d}'
        dst.mkdir(mode=0o700)
        shutil.copy2(seed_dir / 'session.jsonl', dst / 'session.jsonl')
        shutil.copy2(seed_dir / 'meta.json', dst / 'meta.json')
        ts = base_sec + i
        os.utime(dst / 'session.jsonl', (ts, ts))

    # Add 1 explicit feedback record on the newest session so combined bundle has 201 rendered segments + 3 omitted by cap.
    run_cmd(proj, 'feedback', 'add', 'sid-202', '--rating', 'up', '--note', 'newest', '-f', 'json', env=env)

    rep = json.loads(run_cmd(proj, 'feedback', 'mine', '--project', '-f', 'json', env=env).stdout)
    assert rep['truncated'] is True, rep
    assert rep['included_segments'] == 200 and rep['omitted_segments'] == 3, rep
    assert rep['coverage_start_ms'] is not None and rep['coverage_end_ms'] is not None, rep

    exp_jsonl = run_cmd(proj, 'feedback', 'export', '--project', '--include-implicit', '-f', 'jsonl', env=env).stdout
    meta, explicit, episodes, _ = parse_export_jsonl(exp_jsonl)
    assert meta['truncated'] is True, meta
    assert meta['included_segments'] == 200, meta
    assert meta['omitted_segments'] == 4 and meta['omitted_records'] == 1, meta
    assert meta['included_explicit_records'] == len(explicit) == 1, meta
    assert len(episodes) == 199, len(episodes)
    assert meta['coverage_start_ms'] is not None and meta['coverage_end_ms'] is not None, meta

    exp_md = run_cmd(proj, 'feedback', 'export', '--project', '--include-implicit', '-f', 'md', env=env).stdout
    assert '- Truncated: true\n' in exp_md and '- Omitted segments: 4\n' in exp_md and '- Omitted records: 1\n' in exp_md, exp_md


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

        os.environ['HANU_API_KEY'] = API_SECRET
        os.environ['HANU_AA_API_KEY_ENV'] = PRIV_ENV_NAME
        os.environ[PRIV_ENV_NAME] = PRIV_ENV_SECRET
        os.environ['HANU_WORKER_KEY'] = WORKER_SECRET

        user_cfg = root / 'XDG_CONFIG_HOME/hanu'
        user_cfg.mkdir(mode=0o700)
        (user_cfg / 'config.json').write_text('{}')
        (user_cfg / 'models.json').write_text(json.dumps(MODELS_CATALOG))

        fx.exe = exe
        fx.project = root / 'scratch-project'
        fx.records = root / 'records'
        (fx.project / '.hanu').mkdir(parents=True)
        fx.records.mkdir()

        base_env = dict(os.environ)

        test_cli_option_bounds(root, base_env)
        test_purposes_and_drift(root, user_cfg, base_env)
        test_fork_dedup(root, user_cfg, base_env)
        test_rewind_branch(root, user_cfg, base_env)
        test_mixed_model(root, user_cfg, base_env)
        test_legacy_and_corrupt(root, user_cfg, base_env)
        test_live_locked_session(root, user_cfg, base_env)
        test_feedback_join_export_redaction_and_cli_views(root, user_cfg, base_env)
        test_truncation_metadata(root, user_cfg, base_env)

    print('PASS: CLI feedback mine, implicit bundle export, fork/branch/mixed/legacy/corrupt/live-lock/drift/redaction/truncation E2E', flush=True)


if __name__ == '__main__':
    main()
