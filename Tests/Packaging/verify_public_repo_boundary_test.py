"""Release checks must inspect the selected Git snapshot without printing secrets."""
from pathlib import Path
import json
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/verify-public-repo-boundary.py"
CONFIG = ROOT / "config/public-repo-boundary.json"
PLACEHOLDER = "ghp_" + "X" * 36


class PublicBoundaryTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.git("init", "-q")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.invalid")
        self.source = self.root / "sample.txt"
        self.source.write_text("initial\n")
        self.git("add", ".")
        self.git("commit", "-qm", "base")

    def git(self, *args):
        subprocess.run(["git", *args], cwd=self.root, check=True, capture_output=True)

    def check(self, *args, blocked):
        result = subprocess.run(["python3", str(SCRIPT), "--config", str(CONFIG), *args],
                                cwd=self.root, capture_output=True, text=True)
        self.assertNotIn(PLACEHOLDER, result.stdout + result.stderr)
        self.assertEqual(result.returncode, int(blocked), result.stdout + result.stderr)

    def test_forbidden_unicode_path_at_each_stage(self):
        private = self.root / "官网/截图\n草稿.png"
        private.parent.mkdir()
        private.write_bytes(b"test")
        self.git("add", ".")
        self.check("--staged", blocked=True)
        self.git("commit", "-qm", "private fixture")
        self.check(blocked=True)
        self.git("rm", "-q", str(private))
        self.git("commit", "-qm", "remove fixture")
        self.check(blocked=False)
        self.check("--history", blocked=True)

    def test_staged_secret_without_working_copy_match(self):
        self.source.write_text(PLACEHOLDER)
        self.git("add", ".")
        self.source.write_text("local clean copy\n")
        self.check("--staged", blocked=True)
        self.check(blocked=False)

    def test_ref_secret_is_checked_even_when_head_is_clean(self):
        self.source.write_text(PLACEHOLDER)
        self.git("commit", "-qam", "fixture")
        self.source.write_text("clean\n")
        self.git("commit", "-qam", "clean")
        self.check("--ref", "HEAD^", blocked=True)
        self.check("--ref", "HEAD", blocked=False)
        self.check("--history", blocked=True)
        self.check("--history", "--skip-secrets", blocked=False)

    def test_path_introduced_only_in_merge_commit(self):
        self.git("branch", "side")
        self.source.write_text("edit\n")
        self.git("commit", "-qam", "edit")
        self.git("branch", "edited")
        self.git("switch", "-q", "side")
        (self.root / "other").touch()
        self.git("add", ".")
        self.git("commit", "-qm", "other")
        self.git("merge", "--no-commit", "--no-ff", "edited")
        (self.root / "AGENTS.md").touch()
        self.git("add", ".")
        self.git("commit", "-qm", "merge")
        self.check("--history", "--skip-secrets", blocked=True)

    def test_hook_checks_the_full_pushed_history_only_for_public_remotes(self):
        (self.root / "scripts").mkdir()
        (self.root / "config").mkdir()
        shutil.copy(SCRIPT, self.root / "scripts")
        shutil.copy(CONFIG, self.root / "config")
        config = json.loads(CONFIG.read_text())
        hook = ROOT / "scripts/pre-push-public-repo-guard.sh"
        def pushed(url, blocked):
            sha = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=self.root, text=True).strip()
            result = subprocess.run(["bash", str(hook), "test", url], cwd=self.root, text=True,
                                    input=f"HEAD {sha} refs/heads/main {'0' * len(sha)}\n",
                                    capture_output=True)
            self.assertNotIn(PLACEHOLDER, result.stdout + result.stderr)
            self.assertEqual(result.returncode, int(blocked), result.stdout + result.stderr)
        pushed(config["publicRepositories"][0], False)
        self.source.write_text(PLACEHOLDER)
        self.git("commit", "-qam", "fixture")
        self.source.write_text("clean\n")
        self.git("commit", "-qam", "removed")
        for remote in config["publicRepositories"]:
            pushed(remote, True)
        pushed("git@github.com:Fengoffer/Stacio.git", True)
        pushed("ssh://git@gitee.com/fengoffer/Stacio", True)
        for remote in config["privateRepositories"]:
            pushed(remote, False)

    def test_missing_ref_does_not_silently_pass(self):
        self.check("--ref", "missing-revision", "--secrets-only", blocked=True)

    def test_secret_allowlist_is_scoped_to_named_file(self):
        allowed = self.root / "Tests/StacioAppTests/SecureSessionTransferTests.swift"
        allowed.parent.mkdir(parents=True)
        allowed.write_text(PLACEHOLDER)
        self.git("add", ".")
        self.check("--staged", blocked=False)
        allowed.with_suffix(".swift.backup").write_text(PLACEHOLDER)
        self.git("add", ".")
        self.check("--staged", blocked=True)


if __name__ == "__main__":
    unittest.main()
