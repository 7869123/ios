#!/usr/bin/env bash
# Pre-push gate for batched development. Run before pushing a batch; it does NOT replace the
# Apple SDK build (run workflow_dispatch build_apple for that).
#   PYTHON=/path/to/python-with-tree-sitter scripts/prepush_check.sh [base-ref]
# base-ref defaults to the upstream of the current branch.
set -u
cd "$(dirname "$0")/.."
PY="${PYTHON:-python3}"
base="${1:-}"
[ -n "$base" ] || base="@{upstream}"
failed=0
step() { printf '\n== %s\n' "$1"; }
run() { "$@" || failed=1; }
# Every range below depends on the base: an unknown base must fail the check, never shrink it to nothing.
if ! git rev-parse --verify --quiet "$base^{commit}" >/dev/null; then
  echo "base '$base' is not a commit (no upstream? pass the base ref explicitly); nothing was checked"
  printf '\nPRE-PUSH CHECK: FAIL\n'
  exit 1
fi

step "1/6 Swift grammar, source hygiene, plists (tree-sitter; not type checking)"
if "$PY" -c 'import tree_sitter, tree_sitter_swift' 2>/dev/null; then
  run "$PY" scripts/check_repository.py --swift-grammar
else
  echo "tree-sitter not available for $PY; grammar check skipped (install tree-sitter tree-sitter-swift)"; failed=1
fi

step "2/6 Workflow YAML and shell syntax"
run "$PY" -c 'import sys, yaml; [yaml.safe_load(open(p)) for p in sys.argv[1:]]; print("yaml ok")' .github/workflows/*.yml
for f in scripts/*.sh; do bash -n "$f" || { echo "shell syntax error: $f"; failed=1; }; done && echo "shell ok"
run "$PY" -m unittest discover -s scripts/tests -v

step "3/6 Resource integrity (project.yml sources, Info.plist, bundled images)"
run "$PY" - <<'PY'
import plistlib, sys, yaml
from pathlib import Path
bad = []
for spec in sorted(Path(".").glob("Apps/*/project.yml")) + sorted(Path(".").glob("PoCs/*/project.yml")):
    root = spec.parent
    project = yaml.safe_load(spec.read_text())
    for name, target in (project.get("targets") or {}).items():
        for src in target.get("sources", []):
            path = root / (src if isinstance(src, str) else src.get("path", ""))
            if not path.exists(): bad.append(f"{spec}: target {name} source missing: {path}")
        plist = (target.get("settings", {}).get("base", {}) or {}).get("INFOPLIST_FILE")
        if plist:
            try: plistlib.loads((root / plist).read_bytes())
            except Exception as e: bad.append(f"{spec}: Info.plist {plist}: {type(e).__name__}")
for image in list(Path("Apps").rglob("*.jpg")) + list(Path("Apps").rglob("*.png")):
    head = image.read_bytes()[:8]
    if not (head.startswith(b"\xff\xd8\xff") or head.startswith(b"\x89PNG")): bad.append(f"{image}: not a valid JPEG/PNG")
    if image.stat().st_size > 2 * 1024 * 1024: bad.append(f"{image}: larger than 2 MB")
import re
checked = 0
for swift in Path("Apps").rglob("*.swift"):
    for line in swift.read_text().splitlines():
        # Bundle.main.url(forResource: <name or a ternary of names>, withExtension: "<ext>")
        call = re.search(r'forResource:(.*?),\s*withExtension:\s*"([^"]+)"', line)
        if call:
            for name in re.findall(r'"([^"]+)"', call.group(1)):
                checked += 1
                if not list(Path("Apps").rglob(f"{name}.{call.group(2)}")): bad.append(f"{swift}: bundled resource {name}.{call.group(2)} not found")
        for name in re.findall(r'UIImage\(named: "([^"]+)"\)|Image\("([^"]+)"\)', line):
            name = next(n for n in name if n)
            checked += 1
            if not (list(Path("Apps").rglob(f"{name}.imageset")) or list(Path("Apps").rglob(f"{name}.*"))):
                bad.append(f"{swift}: image {name} not found")
if checked == 0: bad.append("no bundled resource references found; the resource check matched nothing")
print("\n".join(bad) if bad else f"resources ok ({checked} references checked)"); sys.exit(1 if bad else 0)
PY

step "4/6 git diff --check ($base..HEAD and working tree)"
run git diff --check "$base" HEAD
run git diff --check

step "5/6 Personal-info scan: current tree, plus blobs, messages and names of the commits to push (must be empty)"
run env PREPUSH_BASE="$base" "$PY" scripts/check_personal_info.py

step "5b Commit timezone of commits to push (must be +0000, public repository)"
# Commits already on any origin branch are public already; only newly published ones must be UTC.
if ! dates=$(git log --format='%h %ad %cd' --date=format:%z "$base..HEAD" --not --remotes=origin); then
  echo "could not list the commits to push"; failed=1
else
  tz=$(printf '%s\n' "$dates" | awk 'NF && ($2!="+0000" || $3!="+0000")')
  if [ -n "$tz" ]; then echo "non-UTC commits (commit with TZ=UTC):"; echo "$tz"; failed=1; else echo "all commits to push use +0000"; fi
fi

step "6/6 Secret and author audit of all reachable history (values never printed)"
# prepush_audit.py --base decides: findings in HEAD's tree, or in any blob a commit to push adds (under each path it
# is added at), block the push; findings only in already-pushed history are reported. Exit 2 = the scan itself failed.
report=$("$PY" scripts/prepush_audit.py --base "$base"); audit_code=$?
printf '%s\n' "$report" | "$PY" -c '
import json, sys
r = json.load(sys.stdin)
if "scan_failed" in r:
    print("audit could not run:", r["scan_failed"]); sys.exit(0)
print("blobs", r["reachable_blobs_scanned"], "| published blob paths", r["published_blob_paths_scanned"], "| large", len(r["large_objects"]), "| unexpected authors", len(r["unexpected_author_email_fingerprints"]))
print("findings in HEAD / commits to push:", [(f["rule"], f["path"]) for f in r["blocking_findings"]] or "none")
print("findings only in already-pushed history (cannot be removed without rewriting):", sorted({(f["rule"], f["path"]) for f in r["history_only_findings"]}) or "none")
print("historical local-path files:", r["local_environment_path_files"])
' || { echo "audit report unreadable"; failed=1; }
[ "$audit_code" -eq 0 ] || { echo "audit exit code $audit_code"; failed=1; }

printf '\n%s\n' "$([ "$failed" -eq 0 ] && echo 'PRE-PUSH CHECK: PASS (not a substitute for the Apple SDK build)' || echo 'PRE-PUSH CHECK: FAIL')"
exit "$failed"
