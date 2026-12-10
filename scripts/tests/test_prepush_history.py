"""check_personal_info.py, prepush_audit.py and prepush_check.sh against real temporary Git repositories.

Every fixture value is fake and assembled at run time, so this file itself stays clean for the scanners.
"""
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib

SCRIPTS = Path(__file__).resolve().parents[1]
GIT = shutil.which("git")
BASH = shutil.which("bash")


def phone():
    return "139" + "00000000"


def provider_key():
    return "sk-" + "test-" + "a" * 40


def home_path():
    return "/" + "home/" + "example.person/notes"


def private_email():
    return "person" + "@" + "private.invalid"


def png_with_text(text):
    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))
    header = struct.pack(">IIBBBBB", 1, 1, 8, 0, 0, 0, 0)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"tEXt", b"Comment\0" + text.encode())
            + chunk(b"IDAT", zlib.compress(b"\0\0")) + chunk(b"IEND", b""))


@unittest.skipUnless(GIT, "git not available")
class HistoryScanTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        self.env = dict(os.environ, HOME=str(self.root), GIT_CONFIG_NOSYSTEM="1", TZ="UTC",
                        GIT_AUTHOR_NAME="Claude", GIT_AUTHOR_EMAIL="noreply@anthropic.com",
                        GIT_COMMITTER_NAME="Claude", GIT_COMMITTER_EMAIL="noreply@anthropic.com")
        self.env.pop("GITHUB_ACTIONS", None)
        self.env.pop("PREPUSH_BASE", None)
        origin = self.root / "origin.git"
        self.work = self.root / "work"
        self.git("init", "-q", "--bare", str(origin), cwd=self.root)
        self.git("init", "-q", "-b", "main", str(self.work), cwd=self.root)
        self.git("remote", "add", "origin", str(origin))
        self.commit({"README.txt": "fixture\n"}, "Initial fixture")
        self.git("push", "-q", "origin", "main")
        self.git("branch", "-q", "--set-upstream-to=origin/main")

    def git(self, *args, cwd=None, env=None):
        return subprocess.run([GIT, *args], cwd=cwd or self.work, env=env or self.env, check=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE).stdout

    def commit(self, files, message, remove=(), env=None):
        for name, content in files.items():
            path = self.work / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(content if isinstance(content, bytes) else content.encode())
            self.git("add", "--", name)
        for name in remove:
            self.git("rm", "-q", "--", name)
        self.git("commit", "-q", "--allow-empty", "-m", message, env=env)

    def personal_info(self, base="origin/main"):
        env = dict(self.env, PREPUSH_BASE=base)
        return subprocess.run([sys.executable, str(SCRIPTS / "check_personal_info.py")], cwd=self.work, env=env,
                              capture_output=True, text=True, timeout=120)

    def audit(self, base="origin/main"):
        result = subprocess.run([sys.executable, str(SCRIPTS / "prepush_audit.py"), "--repo", str(self.work),
                                 "--base", base], cwd=self.work, env=self.env, capture_output=True, text=True,
                                timeout=120)
        return result.returncode, json.loads(result.stdout)

    def test_clean_push_passes(self):
        self.commit({"docs/notes.txt": "nothing personal\n"}, "Add notes\n\nCo-Authored-By: Claude <noreply@anthropic.com>")
        result = self.personal_info()
        self.assertEqual(result.returncode, 0, result.stdout)
        code, report = self.audit()
        self.assertEqual(code, 0, report)
        self.assertEqual(report["blocking_findings"], [])

    def test_intermediate_commit_is_scanned_even_after_removal(self):
        self.commit({"notes.txt": "call " + phone() + "\n"}, "Add notes")
        self.commit({}, "Remove notes", remove=["notes.txt"])
        result = self.personal_info()
        self.assertEqual(result.returncode, 1)
        self.assertIn("notes.txt:1: phone pattern in a commit to push", result.stdout)
        self.assertNotIn(phone(), result.stdout)

    def test_credential_in_intermediate_blob_blocks_the_audit(self):
        self.commit({"config.txt": "key=" + provider_key() + "\n"}, "Add config")
        self.commit({}, "Remove config", remove=["config.txt"])
        code, report = self.audit()
        self.assertEqual(code, 1)
        self.assertEqual([(f["rule"], f["path"]) for f in report["blocking_findings"]], [("provider_key", "config.txt")])
        self.assertNotIn(provider_key(), json.dumps(report))

    def test_commit_message_gets_credential_and_personal_rules(self):
        self.commit({}, "Fix\n\ntoken " + provider_key() + "\ncontact " + private_email() + "\nfrom " + home_path())
        result = self.personal_info()
        self.assertEqual(result.returncode, 1)
        for rule in ("provider_key", "personal_email", "user_path"):
            self.assertIn("message line", result.stdout)
            self.assertIn(rule + " pattern", result.stdout)
        self.assertNotIn(provider_key(), result.stdout)
        self.assertNotIn(private_email(), result.stdout)

    def test_author_metadata_is_checked(self):
        env = dict(self.env, GIT_AUTHOR_NAME="Example Person", GIT_AUTHOR_EMAIL=private_email())
        self.commit({}, "Change", env=env)
        result = self.personal_info()
        self.assertEqual(result.returncode, 1)
        self.assertIn("author or committer name is not an allowed identity", result.stdout)
        self.assertIn("author or committer e-mail is not an allowed identity", result.stdout)
        self.assertNotIn(private_email(), result.stdout)

    def test_allowed_identities_pass(self):
        for name, email in (("Claude", "112194185+7869123@users.noreply.github.com"),
                            ("AIUtility Development", "aiutility" + "@localhost"),
                            ("github-actions[bot]", "41898283+github-actions[bot]@users.noreply.github.com")):
            env = dict(self.env, GIT_AUTHOR_NAME=name, GIT_AUTHOR_EMAIL=email, GIT_COMMITTER_NAME=name,
                       GIT_COMMITTER_EMAIL=email)
            self.commit({}, "Change by " + name, env=env)
        result = self.personal_info()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.audit()[0], 0)

    def test_paths_are_scanned(self):
        self.commit({"contacts/" + phone() + ".txt": "x\n"}, "Add file")
        result = self.personal_info()
        self.assertEqual(result.returncode, 1)
        self.assertIn("phone pattern in a path to push", result.stdout)

    def test_validation_logs_and_image_metadata_are_no_longer_skipped(self):
        self.commit({"validation/run/build.log": "cwd " + home_path() + "\n",
                     "Apps/shot.png": png_with_text("taken at " + home_path())}, "Add evidence")
        result = self.personal_info()
        self.assertEqual(result.returncode, 1)
        self.assertIn("validation/run/build.log:1: user_path pattern in a commit to push", result.stdout)
        self.assertIn("Apps/shot.png:1: user_path pattern in a commit to push", result.stdout)
        # The public runner path stays exempt, and plain image pixels are not searched.
        self.commit({"validation/run/build.log": "cwd /" + "Users/runner/work\n",
                     "Apps/shot.png": png_with_text("fixture")}, "Clean evidence")
        self.git("push", "-q", "origin", "main")
        self.commit({"validation/run/other.log": "cwd /" + "Users/runner/work\n"}, "More evidence")
        result = self.personal_info()
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_already_pushed_history_is_reported_but_not_blocking(self):
        self.commit({"old.txt": "key=" + provider_key() + "\n"}, "Old")
        self.commit({}, "Remove old", remove=["old.txt"])
        self.git("push", "-q", "origin", "main")
        self.commit({"new.txt": "clean\n"}, "New")
        code, report = self.audit()
        self.assertEqual(code, 0, report)
        self.assertEqual(report["blocking_findings"], [])
        self.assertEqual([(f["rule"], f["path"]) for f in report["history_only_findings"]], [("provider_key", "old.txt")])
        self.assertEqual(self.personal_info().returncode, 0)

    def test_path_exemption_is_not_inherited_by_the_same_blob_elsewhere(self):
        # A public CI tool path is exempt in validation logs only. The identical blob added at another path in a
        # commit to push must be judged under that path.
        text = "export PATH=/opt/tool" + "@" + "3.4.0/bin:/" + "Users/runner/bin\n"
        self.commit({"validation/run/archive.log": text}, "Evidence")
        self.git("push", "-q", "origin", "main")
        self.assertEqual(self.audit()[0], 0)
        self.commit({"docs/archive.txt": text}, "Copy")
        code, report = self.audit()
        self.assertEqual(code, 1)
        self.assertEqual([(f["rule"], f["path"]) for f in report["blocking_findings"]], [("personal_email", "docs/archive.txt")])

    def test_unknown_base_is_a_scan_failure(self):
        result = self.personal_info(base="origin/no-such-branch")
        self.assertEqual(result.returncode, 2)
        self.assertIn("scan failed", result.stdout)
        code, report = self.audit(base="origin/no-such-branch")
        self.assertEqual(code, 2)
        self.assertIn("scan_failed", report)


@unittest.skipUnless(GIT and BASH, "git or bash not available")
class PrepushCheckTests(unittest.TestCase):
    def test_unknown_base_fails_before_any_check(self):
        result = subprocess.run([BASH, str(SCRIPTS / "prepush_check.sh"), "refs/heads/no-such-base-for-test"],
                                capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 1)
        self.assertIn("is not a commit", result.stdout)
        self.assertIn("PRE-PUSH CHECK: FAIL", result.stdout)


if __name__ == "__main__":
    unittest.main()
