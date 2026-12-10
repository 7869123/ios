#!/usr/bin/env bash
# Pre-device diagnostics on a macOS runner (workflow input `diagnostics`). Every case runs in its own
# `swift test --filter` process with a time limit; a case that does not finish gets a `sample` of the stuck test
# processes of its own process tree (top of their call stacks) before that tree, and only that tree, is stopped.
# Results are the "DIAG" lines. A diagnostic outcome (a DIAG value, or an issue the test records) never fails the
# step. What does fail it, after every case has run and the summary is printed: a build error, or a case that did
# not produce a result. Each case gets one status in results.tsv and the summary:
#   RAN        the test ran to completion (exit 0, or a recorded issue = a diagnostic outcome) and, for diag* cases,
#              wrote its DIAG lines;
#   TIMEOUT    still running at its time limit (sampled, then stopped);
#   CRASHED    ended by a signal, or exited non-zero without a pass/fail line for the test;
#   NOT_RUN    the test did not run: skipped, or no test matched the filter (exit 0, no pass/fail line);
#   NO_RESULT  the test ran but a diag* case wrote no DIAG line.
set -u
root="$(cd "$(dirname "$0")/.." && pwd)"
# Status of one finished case from its exit code, log and DIAG report (see the header).
case_status() {
  local filter="$1" code="$2" timed_out="$3" log="$4" report="$5"
  if [ "$timed_out" -eq 1 ]; then echo TIMEOUT; return; fi
  if [ "$code" -ge 128 ]; then echo CRASHED; return; fi
  if grep -Eq "Test ${filter}\(.*\) skipped|Test Case .*${filter}.* skipped" "$log"; then echo NOT_RUN; return; fi
  if ! grep -Eq "Test ${filter}\(.*\) (passed|failed)|Test Case .*${filter}.* (passed|failed)" "$log"; then
    # No pass/fail line: nothing matched the filter (exit 0), or the test process died without a result.
    if [ "$code" -eq 0 ]; then echo NOT_RUN; else echo CRASHED; fi
    return
  fi
  case "$filter" in diag*) [ -s "$report" ] || { echo NO_RESULT; return; };; esac
  echo RAN
}
# For tests: scripts/ci_diagnostics.sh --case-status FILTER EXIT_CODE TIMED_OUT LOG REPORT
if [ "${1:-}" = "--case-status" ]; then shift; case_status "$@"; exit 0; fi

out="$root/artifacts/diagnostics"
mkdir -p "$out"
summary="$out/summary.txt"
results="$out/results.tsv"
: > "$summary"
printf 'case\tstatus\texit\tseconds\n' > "$results"
# shellcheck source=scripts/process_tree.sh
. "$root/scripts/process_tree.sh"
export AIUTILITY_DIAGNOSTICS=1

{ sw_vers; xcodebuild -version; sysctl -n machdep.cpu.brand_string hw.memsize; } > "$out/environment.log" 2>&1
cat "$out/environment.log"

build_failed=0
for pkg in AIUtilityAppleServices AIUtilityMedia; do
  swift build --build-tests --package-path "$root/Packages/$pkg" > "$out/build-$pkg.log" 2>&1 || { echo "BUILD FAILED: $pkg"; tail -40 "$out/build-$pkg.log"; build_failed=1; }
done
[ "$build_failed" -eq 0 ] || exit 1

run_case() {
  local pkg="$1" filter="$2" limit="$3"; shift 3
  local log="$out/$filter.log"
  local report="$out/$filter.diag"; : > "$report"
  env AIUTILITY_DIAG_REPORT="$report" "$@" swift test --skip-build --package-path "$root/Packages/$pkg" --filter "$filter" > "$log" 2>&1 &
  local pid=$! waited=0 timed_out=0 helper helpers
  while kill -0 "$pid" 2>/dev/null && [ "$waited" -lt "$limit" ]; do sleep 2; waited=$((waited + 2)); done
  if kill -0 "$pid" 2>/dev/null; then
    timed_out=1
    echo "DIAG $filter: STILL RUNNING after ${limit}s; sampling" >> "$log"
    # Only the test processes of this case's own tree (never another job's processes with the same name).
    helpers=""
    for helper in $(tree_pids "$pid"); do
      case "$(ps -o comm= -p "$helper" 2>/dev/null)" in *swiftpm-testing-helper*|*xctest*) helpers="$helpers $helper";; esac
    done
    for helper in ${helpers:-$pid}; do
      sample "$helper" 5 -file "$out/$filter-sample-$helper.txt" > /dev/null 2>&1 || true
      # The deepest frames of the busiest threads show what the process waits on.
      { echo "--- sample of pid $helper (first 80 lines of the call graph)"; sed -n '/Call graph:/,/Total number in stack/p' "$out/$filter-sample-$helper.txt" | head -80; } >> "$log"
    done
    stop_tree "$pid" 3
  fi
  wait "$pid" 2>/dev/null; local code=$?
  local status
  status=$(case_status "$filter" "$code" "$timed_out" "$log" "$report")
  printf '%s\t%s\t%s\t%s\n' "$filter" "$status" "$code" "$waited" >> "$results"
  echo "== $filter: $status (exit $code, ${waited}s)" | tee -a "$summary"
  cat "$report" | tee -a "$summary"
  grep -h "DIAG\|✘\|recorded an issue\|passed after\|skipped" "$log" | tee -a "$summary"
}

# Vision language matrix (one process each, so a stall shows exactly which combination stalls).
for filter in diagVision1English diagVision2EnglishJapanese diagVision3EnglishChinese diagVision4EnglishKorean \
              diagVision5AllFour diagVision6AllFourNoDetection diagVision7OldDefaultThree \
              diagVision8TallImageScaled diagVision9OrientedImageRegion; do
  run_case AIUtilityAppleServices "$filter" 150
done
# The opt-in four-language test and the Keychain test, both normally skipped in CI.
run_case AIUtilityAppleServices visionAcceptsEverySupportedLanguageForAutomaticSource 150 AIUTILITY_VISION_LANGUAGE_TESTS=1
run_case AIUtilityAppleServices keychainReplacesSingleProviderRecordAtomically 120 AIUTILITY_KEYCHAIN_TESTS=1
# Local media tools.
for filter in diagPNGTextChunkIsDetectedAndStripped diagHEICStripAndReencode diagGIFPeakMemoryAtTheUILimits; do
  run_case AIUtilityMedia "$filter" 360
done

echo; echo "==== summary"; cat "$summary"
echo; echo "==== case status"; column -t -s "$(printf '\t')" "$results" 2>/dev/null || cat "$results"
incomplete=$(awk -F '\t' 'NR > 1 && $2 != "RAN" {printf "%s %s; ", $1, $2}' "$results")
if [ -n "$incomplete" ]; then
  # Not a diagnostic outcome: these cases produced no result, so the run is reported as failed.
  echo "::error::diagnostic cases without a result (timeout, crash, not run or no DIAG line): ${incomplete% }"
  exit 2
fi
echo "all $(($(wc -l < "$results") - 1)) diagnostic cases ran and reported"
exit 0
