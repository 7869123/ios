"""scripts/publish_previews.sh: staging and the guarded commit of review previews, against temporary Git repositories.

No simulator, sips or network: a stand-in `sips` writes JPEG-signed bytes, and `origin` is a local bare repository.
"""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_app_screenshots import names, write_set  # noqa: E402

SCRIPT = Path(__file__).resolve().parents[1] / "publish_previews.sh"
GIT = shutil.which("git")
BASH = shutil.which("bash")
BRANCH = "claude/preview-fixture"
FAKE_SIPS = """#!/usr/bin/env bash
# Stand-in for macOS sips: the input file named by the argument before --out becomes a JPEG-signed copy.
out="" input=""
while [ $# -gt 0 ]; do
  case "$1" in --out) out="$2"; shift 2;; -s) shift 3;; -Z) shift 2;; *) input="$1"; shift;; esac
done
case "$(basename "$input")" in ${FAKE_SIPS_FAIL:-none}.png) exit 0;; esac
{ printf '\\377\\330\\377\\340'; cat "$input"; } > "$out"
"""


def jpeg(text="x"):
    return b"\xff\xd8\xff\xe0" + text.encode()


@unittest.skipUnless(GIT and BASH, "git or bash not available")
class PublishPreviewTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        self.env = dict(os.environ, HOME=str(self.root), GIT_CONFIG_NOSYSTEM="1", TZ="UTC", PYTHON=sys.executable,
                        GIT_AUTHOR_NAME="Claude", GIT_AUTHOR_EMAIL="noreply@anthropic.com",
                        GIT_COMMITTER_NAME="Claude", GIT_COMMITTER_EMAIL="noreply@anthropic.com")
        for name in ("GITHUB_ACTIONS", "TOKEN", "GIT_AUTHOR_DATE", "GIT_COMMITTER_DATE"):
            self.env.pop(name, None)
        self.origin = self.root / "origin.git"
        self.dev = self.root / "dev"   # where "people" push to the branch
        self.ci = self.root / "ci"     # the publish job's checkout
        self.git("init", "-q", "--bare", str(self.origin), cwd=self.root)
        self.git("init", "-q", "-b", BRANCH, str(self.dev), cwd=self.root)
        self.git("remote", "add", "origin", str(self.origin), cwd=self.dev)
        self.source = self.commit({"Apps/App.swift": "// v1\n", "validation/ui-preview/SOURCE.txt": "run=100\nsha=0\nset=all\n"}, "App v1")
        self.git("push", "-q", "origin", BRANCH, cwd=self.dev)
        self.git("clone", "-q", str(self.origin), str(self.ci), cwd=self.root)
        self.git("checkout", "-q", "--detach", self.source, cwd=self.ci)
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        (bin_dir / "sips").write_text(FAKE_SIPS)
        (bin_dir / "sips").chmod(0o755)
        self.env["PATH"] = str(bin_dir) + os.pathsep + self.env["PATH"]

    def git(self, *args, cwd):
        return subprocess.run([GIT, *args], cwd=cwd, env=self.env, check=True, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True).stdout.strip()

    def commit(self, files, message, cwd=None):
        cwd = cwd or self.dev
        for name, content in files.items():
            path = cwd / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(content if isinstance(content, bytes) else content.encode())
            self.git("add", "--", name, cwd=cwd)
        self.git("commit", "-q", "-m", message, cwd=cwd)
        return self.git("rev-parse", "HEAD", cwd=cwd)

    def tip(self):
        return self.git("rev-parse", "refs/heads/" + BRANCH, cwd=self.origin)

    def show(self, path, ref=None):
        return self.git("show", "%s:%s" % (ref or self.tip(), path), cwd=self.origin)

    def run_script(self, *args, cwd=None, **env):
        merged = dict(self.env, TARGET_REF="refs/heads/" + BRANCH, TARGET_REF_TYPE="branch",
                      SOURCE_SHA=self.source, RUN_ID="200")
        merged.update(env)
        return subprocess.run([BASH, str(SCRIPT), *args], cwd=cwd or self.ci, env=merged, capture_output=True,
                              text=True, timeout=120)

    def stage(self, screenshot_set="new", run_id="200"):
        folder = self.root / ("stage-" + run_id)
        folder.mkdir()
        listed = names(screenshot_set)
        for name in listed:
            (folder / (name + ".jpg")).write_bytes(jpeg(name + run_id))
        (folder / "images.txt").write_text("".join("%s=in-app fixture\n" % name for name in listed))
        (folder / "meta.txt").write_text("run=%s\nsha=%s\nset=%s\n" % (run_id, self.source, screenshot_set))
        return folder

    # Staging (app job).

    def test_stage_converts_the_verified_set(self):
        shots = self.root / "shots"
        shots.mkdir()
        write_set(shots, "new")
        out = self.root / "staged"
        result = self.run_script("stage", str(shots), "new", str(out))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(sorted(p.stem for p in out.glob("*.jpg")), sorted(names("new")))
        self.assertEqual((out / "meta.txt").read_text(), "run=200\nsha=%s\nset=new\n" % self.source)
        self.assertEqual(len((out / "images.txt").read_text().splitlines()), 12)

    def test_stage_stops_on_an_invalid_screenshot_or_failed_conversion(self):
        shots = self.root / "shots"
        shots.mkdir()
        write_set(shots, "new")
        (shots / "iphone-portrait-settings-cards.png").write_bytes(b"\x89PNG\r\n\x1a\n")
        result = self.run_script("stage", str(shots), "new", str(self.root / "staged"))
        self.assertEqual(result.returncode, 1)
        self.assertIn("iphone-portrait-settings-cards: not a PNG file", result.stdout)
        write_set(shots, "new")
        result = self.run_script("stage", str(shots), "new", str(self.root / "staged2"),
                                 FAKE_SIPS_FAIL="iphone-portrait-settings-cards")
        self.assertEqual(result.returncode, 1)
        self.assertIn("could not convert iphone-portrait-settings-cards.png", result.stdout)

    # Publishing (publish-previews job).

    def test_unchanged_branch_gets_the_preview_commit(self):
        result = self.run_script("publish", str(self.stage()))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        tip = self.tip()
        self.assertEqual(self.git("rev-parse", tip + "^", cwd=self.origin), self.source)
        source = self.show("validation/ui-preview/SOURCE.txt")
        self.assertIn("run=200\nsha=%s\nset=new\n" % self.source, source)
        self.assertIn("previous_run=100", source)
        self.assertIn("previous_full_run=100", source)
        self.assertIn("iphone-portrait-screenshot-region=in-app fixture", source)
        self.assertNotIn("meta.txt", self.git("ls-tree", "-r", "--name-only", tip, cwd=self.origin))
        self.assertEqual(self.git("log", "-1", "--format=%an <%ae>", tip, cwd=self.origin),
                         "github-actions[bot] <41898283+github-actions[bot]@users.noreply.github.com>")

    def test_branch_moved_with_source_changes_is_not_published(self):
        moved = self.commit({"Apps/App.swift": "// v2\n"}, "App v2")
        self.git("push", "-q", "origin", BRANCH, cwd=self.dev)
        result = self.run_script("publish", str(self.stage()))
        self.assertEqual(result.returncode, 1)
        self.assertIn("with source changes since the screenshots were taken", result.stdout)
        self.assertIn("Apps/App.swift", result.stdout)
        self.assertEqual(self.tip(), moved)

    def test_branch_moved_with_only_docs_and_evidence_is_published_on_top(self):
        moved = self.commit({"STATUS.md": "notes\n", "validation/run/summary.txt": "ok\n"}, "Docs")
        self.git("push", "-q", "origin", BRANCH, cwd=self.dev)
        result = self.run_script("publish", str(self.stage()))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.git("rev-parse", self.tip() + "^", cwd=self.origin), moved)
        self.assertEqual(self.show("STATUS.md"), "notes")

    def test_concurrent_publishes_from_the_same_source_both_land(self):
        first = self.run_script("publish", str(self.stage("all", "201")), RUN_ID="201")
        self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
        after_first = self.tip()
        # The second job's checkout is still at the source commit; the branch now has the first preview commit.
        second = self.run_script("publish", str(self.stage("new", "202")), RUN_ID="202")
        self.assertEqual(second.returncode, 0, second.stdout + second.stderr)
        self.assertEqual(self.git("rev-parse", self.tip() + "^", cwd=self.origin), after_first)
        source = self.show("validation/ui-preview/SOURCE.txt")
        self.assertIn("previous_run=201", source)
        self.assertIn("previous_full_run=201", source)
        # "new" kept the first run's other pages.
        kept = subprocess.run([GIT, "show", self.tip() + ":validation/ui-preview/iphone-portrait.jpg"], cwd=self.origin,
                              env=self.env, check=True, stdout=subprocess.PIPE).stdout
        self.assertEqual(kept, jpeg("iphone-portrait201"))

    def test_rewritten_branch_is_not_published(self):
        self.git("checkout", "-q", "--orphan", "other", cwd=self.dev)
        rewritten = self.commit({"Apps/App.swift": "// other\n"}, "Unrelated")
        self.git("push", "-q", "-f", "origin", "other:" + BRANCH, cwd=self.dev)
        result = self.run_script("publish", str(self.stage()))
        self.assertEqual(result.returncode, 1)
        self.assertIn("does not contain", result.stdout)
        self.assertEqual(self.tip(), rewritten)

    def test_only_plain_branches_are_accepted(self):
        stage = self.stage()
        before = self.tip()
        for ref, ref_type in (("refs/tags/v1", "tag"), ("refs/pull/1/merge", "branch"),
                              ("refs/heads/bad..name", "branch"), ("refs/heads/has space", "branch"),
                              ("refs/heads/-option", "branch"), ("refs/heads/x;touch pwned", "branch"),
                              ("refs/heads/", "branch")):
            with self.subTest(ref=ref):
                result = self.run_script("publish", str(stage), TARGET_REF=ref, TARGET_REF_TYPE=ref_type)
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                self.assertIn("::error::", result.stdout)
        self.assertEqual(self.tip(), before)
        self.assertFalse((self.ci / "pwned").exists())

    def test_stage_from_another_commit_or_incomplete_stage_is_refused(self):
        stage = self.stage()
        result = self.run_script("publish", str(stage), SOURCE_SHA="0" * 40)
        self.assertEqual(result.returncode, 1)
        self.assertIn("staged previews are from", result.stdout)
        (stage / "iphone-portrait-settings-cards.jpg").write_bytes(b"not a jpeg")
        result = self.run_script("publish", str(stage))
        self.assertEqual(result.returncode, 1)
        self.assertIn("iphone-portrait-settings-cards.jpg is missing or not a JPEG", result.stdout)
        self.assertEqual(self.tip(), self.source)


if __name__ == "__main__":
    unittest.main()
