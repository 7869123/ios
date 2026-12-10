"""scripts/live_check_report.py: coverage and failure rules of the live-check report, and its expected list kept in
sync with the Swift live checks."""
import contextlib
import io
from pathlib import Path
import re
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import live_check_report  # noqa: E402
from live_check_report import EXPECTED, evaluate  # noqa: E402


def report(outcomes):
    return "".join("LIVE-CHECK %s: %s\n" % (name, outcome) for name, outcome in outcomes.items())


def all_ok(**changes):
    outcomes = {name: "ok - fixture" for name in EXPECTED}
    outcomes.update(changes)
    return outcomes


class LiveCheckReportTests(unittest.TestCase):
    def test_everything_ok(self):
        rows, problems, ok, expected = evaluate(report(all_ok()))
        self.assertEqual(problems, [])
        self.assertEqual((ok, expected), (len(EXPECTED), len(EXPECTED)))

    def test_unavailable_is_reported_but_not_a_failure(self):
        outcomes = {name: "unavailable - network -1009" for name in EXPECTED if name != "caict-nodes"}
        rows, problems, ok, _ = evaluate(report(outcomes))
        self.assertEqual(problems, [])
        self.assertEqual(ok, 0)
        # The node list is not run when the location is unavailable.
        self.assertIn(("caict-nodes", "not run", "needs caict-location, which was unavailable"), rows)

    def test_empty_or_missing_report_fails(self):
        self.assertTrue(evaluate("")[1])
        with tempfile.TemporaryDirectory() as folder:
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(live_check_report.main([str(Path(folder) / "absent.txt")]), 1)

    def test_missing_check_fails(self):
        outcomes = all_ok()
        del outcomes["soutubot"]
        problems = evaluate(report(outcomes))[1]
        self.assertEqual(problems, ["soutubot: expected check produced no report line"])
        # caict-nodes is still required once the location answered ok.
        outcomes = all_ok()
        del outcomes["caict-nodes"]
        self.assertEqual(evaluate(report(outcomes))[1], ["caict-nodes: expected check produced no report line"])

    def test_format_unknown_duplicate_and_garbled_lines_fail(self):
        text = report(all_ok(**{"caict-nodes": "FORMAT - answer did not parse", "ipip": "maybe"}))
        text += "LIVE-CHECK ipip: ok - again\nnot a report line\nLIVE-CHECK extra-check: ok\n"
        problems = evaluate(text)[1]
        self.assertTrue(any(p.startswith("caict-nodes: answer did not parse") for p in problems), problems)
        self.assertIn("ipip reported more than once", problems)
        self.assertTrue(any(p.startswith("unreadable report line") for p in problems))
        self.assertTrue(any(p.startswith("extra-check: not in the expected list") for p in problems))

    def test_summary_table_is_written(self):
        with tempfile.TemporaryDirectory() as folder:
            path, summary = Path(folder) / "report.txt", Path(folder) / "summary.md"
            path.write_text(report(all_ok(**{"x-embed": "unavailable - login"})))
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(live_check_report.main([str(path), "--summary", str(summary)]), 0)
            text = summary.read_text()
            self.assertIn("%d of %d expected checks ok" % (len(EXPECTED) - 1, len(EXPECTED)), text)
            self.assertIn("| x-embed | not available | login |", text)


class ExpectedListTests(unittest.TestCase):
    """EXPECTED must name exactly the checks the Swift live tests report."""

    def test_expected_list_matches_the_swift_checks(self):
        site = (ROOT / "Packages/AIUtilityMedia/Tests/AIUtilityMediaTests/LiveSiteChecks.swift").read_text()
        network = (ROOT / "Packages/AIUtilityNetwork/Tests/AIUtilityNetworkTests/LiveNetworkChecks.swift").read_text()
        stun = (ROOT / "Packages/AIUtilityNetwork/Sources/AIUtilityNetwork/STUN.swift").read_text()
        dns = (ROOT / "Packages/AIUtilityNetwork/Sources/AIUtilityNetwork/DNSWhoami.swift").read_text()
        names = set(re.findall(r'check\("([^"\\]+)"\)', site + network))
        # cloudflareTraces loops over ("trace-...", url) pairs and calls check(name).
        names |= set(re.findall(r'\("(trace-[a-z0-9]+)",', network))
        self.assertIn('check("stun-\\(server.host)")', network)
        self.assertIn('check("dns-\\(name)")', network)
        servers = re.search(r"static let servers[^=]*=\s*\[(.*?)\n\s*\]", stun, re.S).group(1)
        names |= {"stun-" + host for host in re.findall(r'\("[^"]*",\s*"([^"]+)",\s*[0-9]+\)', servers)}
        names |= {"dns-" + name for name in re.findall(
            r'"([^"]+)"', re.search(r"static let names = \[(.*?)\]", dns).group(1))}
        self.assertEqual(sorted(names), sorted(EXPECTED))
        self.assertEqual(len(EXPECTED), len(set(EXPECTED)))


if __name__ == "__main__":
    unittest.main()
