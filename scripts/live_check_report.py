"""Check the LIVE-CHECK report of the manual `live_checks` workflow input.

  live_check_report.py REPORT [--summary FILE]

The Swift live checks append one `LIVE-CHECK <name>: <outcome>[ - detail]` line per check to REPORT. This script
compares the report with the fixed list of expected checks below and prints the coverage (how many expected checks
answered `ok`) and every check by outcome. Outcomes:
  ok                                   the real service answered in the expected format;
  unavailable / unreachable / refused  the service could not be used from this runner (reported, not a pass and
  / blocked / timeout                  not a failure: the runner's network is outside our control);
  FORMAT / malformed                   the answer arrived but did not parse -> failure.
Exit 1 when the report is missing or empty, an expected check has no line (the test did not run or stopped early),
a line does not parse, an outcome word is unknown, or any check reports a format problem. With --summary, a Markdown
table is appended to FILE (the workflow passes $GITHUB_STEP_SUMMARY).
Keep EXPECTED in sync with LiveSiteChecks.swift and LiveNetworkChecks.swift; scripts/tests/test_live_check_report.py
compares the two.
"""
import argparse
from pathlib import Path
import re
import sys

EXPECTED = [
    # Packages/AIUtilityMedia/Tests/AIUtilityMediaTests/LiveSiteChecks.swift
    "pixiv-illust", "pixiv-ugoira", "bilibili-view-code", "bilibili-popular", "x-embed", "soutubot",
    # Packages/AIUtilityNetwork/Tests/AIUtilityNetworkTests/LiveNetworkChecks.swift
    "trace-default", "trace-ipv4", "trace-ipv6", "ip.sb", "ip.sb-geo", "ipip",
    "speed-latency", "speed-download-1MB", "speed-upload-1MB", "speed-upload-100KB",
    "caict-location", "caict-nodes",
    "stun-stun.cloudflare.com", "stun-stun.l.google.com",
    "dns-whoami.ds.akahelp.net", "dns-whoami.ipv4.akahelp.net", "dns-whoami.ipv6.akahelp.net",
]
# A check that runs only when another one answered ok (the node list needs the location).
DEPENDS_ON = {"caict-nodes": "caict-location"}
OK = {"ok"}
NOT_AVAILABLE = {"unavailable", "unreachable", "refused", "blocked", "timeout"}
FORMAT_ERROR = {"format", "malformed"}
LINE = re.compile(r"^LIVE-CHECK (?P<name>\S+): (?P<outcome>[A-Za-z_-]+)(?: - (?P<detail>.*))?$")


def evaluate(text):
    """Returns (rows, problems, ok_count, expected_count); rows are (name, outcome class, detail)."""
    problems, results = [], {}
    lines = [line for line in text.splitlines() if line.strip()]
    if not lines:
        problems.append("no LIVE-CHECK lines (build or test runner failure, or no check ran)")
    for line in lines:
        match = LINE.match(line.strip())
        if not match:
            problems.append("unreadable report line: %s" % line.strip()[:120])
            continue
        name, word = match["name"], match["outcome"]
        kind = ("ok" if word.lower() in OK else "not available" if word.lower() in NOT_AVAILABLE
                else "format" if word.lower() in FORMAT_ERROR else "unknown")
        if name in results:
            problems.append("%s reported more than once" % name)
        results[name] = (kind, word, match["detail"] or "")
        if kind == "format":
            problems.append("%s: answer did not parse (%s)" % (name, match["detail"] or word))
        elif kind == "unknown":
            problems.append("%s: unknown outcome %r" % (name, word))
    rows = []
    for name in EXPECTED:
        if name in results:
            kind, word, detail = results[name]
            rows.append((name, kind, detail))
            continue
        parent = DEPENDS_ON.get(name)
        if parent and parent in results and results[parent][0] != "ok":
            rows.append((name, "not run", "needs %s, which was %s" % (parent, results[parent][1])))
        else:
            rows.append((name, "missing", "no report line"))
            problems.append("%s: expected check produced no report line" % name)
    for name in sorted(set(results) - set(EXPECTED)):
        kind, _, detail = results[name]
        rows.append((name, kind + " (not in the expected list)", detail))
        problems.append("%s: not in the expected list of live checks (update EXPECTED)" % name)
    ok_count = sum(1 for name in EXPECTED if name in results and results[name][0] == "ok")
    return rows, problems, ok_count, len(EXPECTED)


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("report")
    parser.add_argument("--summary")
    args = parser.parse_args(argv)
    try:
        text = Path(args.report).read_text(encoding="utf-8", errors="replace")
    except OSError as error:
        text = ""
        print("report not readable: %s" % type(error).__name__)
    rows, problems, ok_count, expected = evaluate(text)
    print("== LIVE-CHECK coverage: %d of %d expected checks ok" % (ok_count, expected))
    for kind in ("ok", "not available", "not run", "format", "unknown", "missing"):
        names = [row for row in rows if row[1] == kind]
        if names:
            print("-- %s (%d)" % (kind, len(names)))
            for name, _, detail in names:
                print("   %s%s" % (name, " - " + detail if detail else ""))
    for name, kind, detail in rows:
        if kind.endswith("(not in the expected list)"):
            print("-- unexpected: %s %s" % (name, detail))
    if args.summary:
        with open(args.summary, "a", encoding="utf-8") as summary:
            summary.write("### Live checks: %d of %d expected checks ok\n\n| Check | Result | Detail |\n|---|---|---|\n"
                          % (ok_count, expected))
            for name, kind, detail in rows:
                summary.write("| %s | %s | %s |\n" % (name, kind, detail.replace("|", "/")))
            summary.write("\n")
    if problems:
        print("\n%d problem(s):" % len(problems))
        for problem in problems:
            print("  " + problem)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
