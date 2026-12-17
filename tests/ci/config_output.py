"""Compare command output as bytes, including column order and the final newline."""
from pathlib import Path
import subprocess
import sys
import tempfile

exe = Path(sys.argv[1]).resolve()
golden = Path(__file__).with_name('golden')
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    user = root / '.config/hanu'
    project = root / '.hanu'
    user.mkdir(parents=True)
    project.mkdir()
    (user / 'config.json').write_text('{"extra_headers":{"x-token":"fixture-secret"},"context_window":100,"retry":{"max_attempts":2}}')
    (project / 'config.json').write_text('{"model":"other","theme":"moon","background":{"archive_max":"512 MiB"}}')
    (project / 'models.json').write_text('{"version":1,"models":{"other":{"context_window":8000,"context_budget":0.5,"notes":"fixture"}}}')

    def check(name, *args):
        result = subprocess.run([exe, *args], cwd=root, env=dict(HOME=tmp, HANU_TRANSPORT='sse'),
                                capture_output=True, check=True, timeout=10)
        assert result.stdout == (golden / name).read_bytes(), (args, result.stdout)

    check('config-show.txt', 'config', 'show')
    check('model-list.json', 'model', 'list', '--offline', '-f', 'json')
    check('model-columns.json', 'model', 'list', '--offline', '-f', 'json', '-c', 'notes', '-c', 'id')
    check('model-columns.txt', 'model', 'list', '--offline', '-c', 'notes', '-c', 'id')
    check('model-show.json', 'model', 'show', 'other', '--offline', '-f', 'json')
    check('model-show.txt', 'model', 'show', 'other', '--offline')

    for value, source in [('fixture-live', 'env CUSTOM'), ('', 'none')]:
        result = subprocess.run([exe, '-C', root, 'status', '--api-key-env', 'CUSTOM'],
                                env=dict(HOME=tmp, CUSTOM=value), capture_output=True, timeout=10)
        assert result.returncode == 0 and not result.stderr
        assert b'fixture' not in result.stdout
        assert result.stdout == f'Model: other\nProvider: Responses\nEffort: medium\nKey: {source}\n'.encode()
        assert not (root / '.local').exists()

    for command in [('status',), ('probe',), ('-p', 'hello'), ('model', 'list')]:
        result = subprocess.run([exe, *command], cwd=root, env=dict(HOME=tmp, HANU_API_KEY='invalid fixture'),
                                capture_output=True, timeout=10)
        assert result.returncode != 0 and b'InvalidCredential' in result.stderr
        assert b'fixture' not in result.stdout + result.stderr
        assert not (root / '.local').exists()
