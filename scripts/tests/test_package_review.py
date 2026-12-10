"""scripts/package_review.py against a temporary repository with unrelated local branches and tags."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import package_review  # noqa: E402

GIT = shutil.which("git")


@unittest.skipUnless(GIT, "git not available")
class PackageReviewTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        self.env = dict(os.environ, HOME=str(self.root), GIT_CONFIG_NOSYSTEM="1", TZ="UTC",
                        GIT_AUTHOR_NAME="Claude", GIT_AUTHOR_EMAIL="noreply@anthropic.com",
                        GIT_COMMITTER_NAME="Claude", GIT_COMMITTER_EMAIL="noreply@anthropic.com")
        self.repo = self.root / "repo"
        self.git("init", "-q", "-b", "main", str(self.repo), cwd=self.root)
        self.base = self.commit({".gitignore": "artifacts/\nreview/\n", "README.txt": "v1\n"}, "Base")
        # Unrelated local work that must not leave the machine with the review package.
        self.git("checkout", "-q", "-b", "private-experiment")
        self.unrelated = self.commit({"experiment.txt": "local only\n"}, "Experiment")
        self.git("tag", "old-tag")
        self.git("checkout", "-q", "main")
        self.head = self.commit({"README.txt": "v2\n"}, "Main work")
        self.patcher = unittest.mock.patch.dict(os.environ, self.env)
        self.patcher.start()
        self.addCleanup(self.patcher.stop)

    def git(self, *args, cwd=None):
        return subprocess.run([GIT, *args], cwd=cwd or self.repo, env=self.env, check=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True).stdout.strip()

    def commit(self, files, message):
        for name, content in files.items():
            (self.repo / name).write_text(content)
            self.git("add", "--", name)
        self.git("commit", "-q", "-m", message)
        return self.git("rev-parse", "HEAD")

    def package(self, **options):
        destination = self.repo / "review" / "snapshot.zip"
        result = package_review.build(self.repo, destination, **options)
        with zipfile.ZipFile(destination) as archive:
            manifest = json.loads(archive.read("REVIEW_MANIFEST.json"))
            bundle = self.root / "history.bundle"
            bundle.write_bytes(archive.read("AIUtility-history.bundle"))
            names = archive.namelist()
        return result, manifest, bundle, names

    def test_bundle_holds_only_the_snapshot_history(self):
        result, manifest, bundle, names = self.package()
        self.assertEqual(result["commit"], self.head)
        self.assertEqual(self.git("bundle", "list-heads", str(bundle)), self.head + " HEAD")
        clone = self.root / "clone"
        self.git("clone", "-q", str(bundle), str(clone), cwd=self.root)
        self.assertEqual(self.git("rev-parse", "HEAD", cwd=clone), self.head)
        self.assertEqual(self.git("rev-list", "--count", "HEAD", cwd=clone), "2")
        missing = subprocess.run([GIT, "cat-file", "-e", self.unrelated], cwd=clone, env=self.env)
        self.assertNotEqual(missing.returncode, 0, "unrelated local branch leaked into the bundle")
        self.assertEqual(self.git("tag", "--list", cwd=clone), "")
        self.assertNotIn("experiment.txt", names)
        self.assertEqual(manifest["history_refs"], {"HEAD": self.head})
        self.assertIsNone(manifest["base_commit"])

    def test_base_is_recorded_only_when_it_is_an_ancestor(self):
        _, manifest, _, _ = self.package(base=self.base)
        self.assertEqual(manifest["base_commit"], self.base)
        with self.assertRaises(ValueError):
            package_review.build(self.repo, self.repo / "review" / "x.zip", base=self.unrelated)
        with self.assertRaises(ValueError):
            package_review.build(self.repo, self.repo / "review" / "x.zip", base="no-such-ref")

    def test_verification_evidence_is_matched_to_the_commit(self):
        _, manifest, _, _ = self.package()
        self.assertFalse(manifest["verification"]["matches_packaged_commit"])
        self.assertIsNone(manifest["verification"]["report"])
        report = self.repo / "validation" / "github-actions"
        report.mkdir(parents=True)
        (report / "summary.json").write_text(json.dumps({"verified_success": {"commit": self.base}}))
        self.git("add", "validation")
        self.git("commit", "-q", "-m", "Old evidence")
        _, manifest, _, _ = self.package()
        self.assertEqual(manifest["verification"]["verified_commit"], self.base)
        self.assertFalse(manifest["verification"]["matches_packaged_commit"])
        self.assertIn("not evidence for this snapshot", manifest["verification"]["notice"])

    def test_dirty_tree_is_refused(self):
        (self.repo / "README.txt").write_text("uncommitted\n")
        with self.assertRaises(ValueError):
            package_review.build(self.repo, self.repo / "review" / "x.zip")


if __name__ == "__main__":
    unittest.main()
