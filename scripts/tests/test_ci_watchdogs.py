"""Watchdog helpers of the macOS CI scripts: process-tree stopping (scripts/process_tree.sh) and the per-case status
of scripts/ci_diagnostics.sh. No Swift toolchain needed."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import unittest

SCRIPTS = Path(__file__).resolve().parents[1]
BASH = shutil.which("bash")
PGREP = shutil.which("pgrep")


def alive(pid):
    """True while PID runs (a zombie, already dead but not reaped, counts as stopped)."""
    try:
        state = Path("/proc/%d/stat" % pid).read_text().rsplit(")", 1)[1].split()[0]
    except (OSError, IndexError):
        return False
    return state != "Z"


def descendants(pid):
    found = []
    for child in subprocess.run([PGREP, "-P", str(pid)], capture_output=True, text=True).stdout.split():
        found.append(int(child))
        found += descendants(int(child))
    return found


@unittest.skipUnless(BASH and PGREP and Path("/proc/self/stat").exists(), "needs bash, pgrep and /proc")
class StopTreeTests(unittest.TestCase):
    def start(self, script):
        process = subprocess.Popen([BASH, "-c", script])
        self.addCleanup(lambda: (process.poll() is None and process.kill(), process.wait()))
        deadline = time.time() + 10
        while time.time() < deadline and len(descendants(process.pid)) < 2:
            time.sleep(0.1)
        tree = descendants(process.pid)
        self.assertGreaterEqual(len(tree), 2, "fixture tree did not start")
        for pid in tree:
            self.addCleanup(lambda pid=pid: alive(pid) and os.kill(pid, 9))
        return process, tree

    def stop(self, pid, grace=2):
        return subprocess.run([BASH, "-c", '. "$0"; stop_tree "$1" "$2"', str(SCRIPTS / "process_tree.sh"),
                               str(pid), str(grace)], timeout=60)

    def test_only_the_given_tree_is_stopped(self):
        # Two trees whose processes have the same names, as two parallel test runs on one machine would.
        target, target_tree = self.start("sleep 300 & (sleep 300; true) & wait")
        other, other_tree = self.start("sleep 300 & (sleep 300; true) & wait")
        self.assertEqual(self.stop(target.pid).returncode, 0)
        target.wait(timeout=10)
        time.sleep(0.2)
        self.assertFalse([pid for pid in target_tree if alive(pid)], "part of the stopped tree survived")
        self.assertIsNone(other.poll(), "the other tree's root was stopped")
        self.assertTrue(all(alive(pid) for pid in other_tree), "the other tree's processes were stopped")

    def test_processes_that_ignore_term_are_killed_after_the_grace_period(self):
        target, tree = self.start("trap '' TERM; sleep 300 & (trap '' TERM; sleep 300) & wait")
        started = time.time()
        self.stop(target.pid, grace=2)
        target.wait(timeout=10)
        time.sleep(0.2)
        self.assertFalse([pid for pid in tree if alive(pid)])
        self.assertGreaterEqual(time.time() - started, 1.5)

    def test_missing_process_is_a_no_op(self):
        process = subprocess.Popen([BASH, "-c", "exit 0"])
        process.wait()
        self.assertEqual(self.stop(process.pid).returncode, 0)


@unittest.skipUnless(BASH, "bash not available")
class DiagnosticCaseStatusTests(unittest.TestCase):
    def setUp(self):
        self.folder = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.folder)

    def status(self, name, code, log, report="", timed_out=0):
        (self.folder / "case.log").write_text(log)
        (self.folder / "case.diag").write_text(report)
        result = subprocess.run([BASH, str(SCRIPTS / "ci_diagnostics.sh"), "--case-status", name, str(code),
                                 str(timed_out), str(self.folder / "case.log"), str(self.folder / "case.diag")],
                                capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()

    def test_statuses(self):
        passed = "✔ Test diagVision1English() passed after 1.2 seconds.\n"
        failed = ("✘ Test diagVision1English() recorded an issue at DiagnosticTests.swift:80:5\n"
                  "✘ Test diagVision1English() failed after 1.2 seconds with 1 issue.\n")
        self.assertEqual(self.status("diagVision1English", 0, passed, "DIAG 1-en: ok\n"), "RAN")
        # A recorded issue is a diagnostic outcome, not an infrastructure failure.
        self.assertEqual(self.status("diagVision1English", 1, failed, "DIAG 1-en: slow\n"), "RAN")
        self.assertEqual(self.status("diagVision1English", 0, passed, ""), "NO_RESULT")
        self.assertEqual(self.status("diagVision1English", 143, "", "", timed_out=1), "TIMEOUT")
        self.assertEqual(self.status("diagVision1English", 139, passed, "DIAG x\n"), "CRASHED")
        self.assertEqual(self.status("diagVision1English", 1, "error: Exited with unexpected signal code 11\n"), "CRASHED")
        self.assertEqual(self.status("diagVision1English", 0, "➜ Test diagVision1English() skipped.\n"), "NOT_RUN")
        self.assertEqual(self.status("diagVision1English", 0, "Test run with 0 tests passed after 0.001 seconds.\n"), "NOT_RUN")
        # Cases that are not diag* need no DIAG line, only a pass/fail line of their own test.
        self.assertEqual(self.status("keychainReplacesSingleProviderRecordAtomically", 0,
                                     "✔ Test keychainReplacesSingleProviderRecordAtomically() passed after 0.1 seconds.\n"), "RAN")
        self.assertEqual(self.status("keychainReplacesSingleProviderRecordAtomically", 0,
                                     "✔ Test otherTest() passed after 0.1 seconds.\n"), "NOT_RUN")


if __name__ == "__main__":
    unittest.main()
