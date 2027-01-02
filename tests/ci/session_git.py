"""Session launches and read-only commands against real Git worktrees."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

exe = Path(sys.argv.pop(1)).resolve()


class SessionGit(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.env = dict(HOME=str(self.root), XDG_DATA_HOME=str(self.root / 'data'),
                        PATH=os.environ['PATH'], HANU_API_KEY='fixture-only')
        self.repo = self.root / 'main tree'
        self.git('init', '-q', '-b', 'topic/one', self.repo)
        self.git('-C', self.repo, '-c', 'user.name=Test', '-c', 'user.email=test@example.org',
                 'commit', '-q', '--allow-empty', '-m', 'initial')

    def git(self, *args):
        subprocess.run(['git', *args], env=self.env, cwd=self.root, check=True)

    def cli(self, cwd, *args):
        return subprocess.check_output([exe, '-C', cwd, *args], env=self.env, cwd=self.root,
                                       stdin=subprocess.DEVNULL, text=True, timeout=10)

    def launch(self, cwd, sid, *args):
        self.cli(cwd, '--json-events', *(args or ('--session-id', sid)))
        meta, = (self.root / 'data/hanu/sessions').glob(f'*/{sid}/meta.json')
        return json.loads(meta.read_bytes())

    def check_git(self, row, branch='', tree=''):
        self.assertEqual(row['git_branch'], branch)
        self.assertEqual(row['git_worktree'], str(tree))
        self.assertEqual(row['git_common_dir'], str(self.repo / '.git') if tree else '')

    def test_worktrees(self):
        sub = self.repo / 'sub'
        sub.mkdir()
        other = self.root / 'other'
        self.git('-C', self.repo, 'worktree', 'add', '-q', '-b', 'two', other)
        self.check_git(self.launch(sub, 'one'), 'topic/one', self.repo)
        self.check_git(self.launch(other, 'two'), 'two', other)

    def test_resume(self):
        self.launch(self.repo, 'one')
        self.git('-C', self.repo, 'switch', '-q', '-c', 'two')
        resumed = self.launch(self.repo, 'one', '--resume', 'one')
        self.assertEqual(resumed['branch'], 'main')
        self.check_git(resumed, 'two', self.repo)

    def test_resume_wrong_project(self):
        self.launch(self.repo, 'one')
        hint = (f'no session one in this project ({self.root}); --resume takes an ID or a unique name, '
                "and 'hanu session list' shows IDs and names; sessions are stored per project, "
                'so resume from the directory the session ran in')
        for flags in [[], ['--json-events']]:
            with self.subTest(flags=flags):
                result = subprocess.run([exe, '--resume', 'one', *flags], env=self.env, cwd=self.root,
                                        stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, 1)
                if flags:
                    error = json.loads(result.stdout)['start_error']
                    self.assertEqual(error['code'], 'SessionNotFound')
                    self.assertEqual(error['message'], hint)
                else:
                    self.assertEqual(result.stderr, f'hanu: {hint}\n')

    def test_run_error_names_session(self):
        stdin = os.open(self.root, os.O_RDONLY)
        self.addCleanup(os.close, stdin)
        result = subprocess.run([exe, '--session-id', 'one', '--json-events'], env=self.env, cwd=self.repo,
                                stdin=stdin, capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 1)
        self.assertIn('warning: session one: IsDir\n', result.stderr)

    def test_unborn(self):
        self.repo = self.root / 'fresh'
        self.git('init', '-q', '-b', 'topic/new', self.repo)
        self.check_git(self.launch(self.repo, 'fresh'), 'topic/new', self.repo)

    def test_tag_clash(self):
        self.git('-C', self.repo, 'switch', '-q', '-c', 'main')
        self.git('-C', self.repo, 'tag', 'main')
        self.check_git(self.launch(self.repo, 'one'), 'main', self.repo)

    def test_heads_prefix(self):
        self.git('-C', self.repo, 'switch', '-q', '-c', 'heads/topic')
        self.check_git(self.launch(self.repo, 'one'), 'heads/topic', self.repo)

    def test_detached(self):
        self.launch(self.repo, 'one', '--session-id', 'one', '-n', 'work')
        self.git('-C', self.repo, 'switch', '-q', '--detach')
        self.check_git(self.launch(self.repo, 'one', '-c'), '', self.repo)

    def test_no_worktree(self):
        bare = self.root / 'bare'
        self.git('init', '-q', '--bare', '-b', 'topic/bare', bare)
        self.check_git(self.launch(bare, 'bare'), 'topic/bare')

    def test_non_repo(self):
        self.check_git(self.launch(self.root, 'outside'))

    def test_columns(self):
        self.launch(self.repo, 'one')
        self.git('-C', self.repo, 'switch', '-q', '-c', 'two')
        self.assertEqual(self.cli(self.repo, 'session', 'list', '-c', 'git_branch').splitlines(),
                         ['GIT BRANCH', 'topic/one'])
        self.check_git(json.loads(self.cli(self.repo, 'session', 'show', 'one', '-f', 'json')),
                       'topic/one', self.repo)
        self.launch(self.repo, 'one', '--resume', 'one')
        self.assertEqual(json.loads(self.cli(self.repo, 'session', 'list', '-c', 'git_branch', '-f', 'json')),
                         [{'git_branch': 'two'}])

    def test_export(self):
        self.launch(self.repo, 'one')
        self.check_git(json.loads(self.cli(self.repo, 'session', 'export', 'one', '-f', 'json')),
                       'topic/one', self.repo)


if __name__ == '__main__':
    unittest.main()
