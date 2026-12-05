#!/usr/bin/env bash
# Capture review screenshots of the home page and of each Media Tools page on an iPad mini simulator
# (primary) and an iPhone simulator (compatibility check). Uses the Debug simulator build produced
# by ci_app.sh. Media pages are opened with the DEBUG-only `-AIUtilityPage <page>` launch argument and
# dark shots use `-AIUtilityAppearance dark`.
#
# The expected device x page list is fixed up front (see manifest below), never derived from what
# happened to run: SCREENSHOT_SET=new expects only the newest pages, "all" expects every page
# (including the newest). After capturing, every expected image is checked (file present, valid PNG,
# non-zero size, orientation and aspect ratio of that device); the script exits 1 and lists the
# problems if anything is missing or wrong, so a partial set never looks complete.
#
#   scripts/app_screenshots.sh                    capture (macOS + Xcode simulators; SCREENSHOT_SET=all|new)
#   scripts/app_screenshots.sh --manifest SET     print the expected image names for SET, one per line
#   scripts/app_screenshots.sh --verify DIR SET   check DIR/<name>.png for every expected name of SET
set -u
root="$(cd "$(dirname "$0")/.." && pwd)"

# One line per expected image: "<name> <label> <orientation> <page> <scheme> <textsize>", '-' for empty.
# iPad mini: every page in both orientations; iPhone: portrait, plus the home page in landscape.
entry() {
  local label="$1" orient="$2" page="${3:--}" scheme="${4:--}" textsize="${5:--}" name
  name="$label-$orient"
  [ "$page" = "-" ] || name="$name-$page"
  [ "$scheme" = "-" ] || name="$name-$scheme"
  [ "$textsize" = "-" ] || name="$name-$textsize"
  printf '%s %s %s %s %s %s\n' "$name" "$label" "$orient" "$page" "$scheme" "$textsize"
}
both() {
  entry "$1" portrait "$2" "${3:--}"
  if [ "$1" = "ipad-mini" ]; then entry "$1" landscape "$2" "${3:--}"; fi
}
manifest() {
  local set="$1" label p
  for label in ipad-mini iphone; do
    # The pages added most recently (translation settings, provider page, provider cards, region OCR):
    # part of every set, and the whole of SCREENSHOT_SET=new.
    for p in settings-translation settings-provider settings-cards screenshot-region; do both "$label" "$p"; done
    [ "$set" = "new" ] && continue
    entry "$label" portrait -
    entry "$label" landscape -
    # Toolbox pages (media and network).
    for p in downloads stitch gif fingerprint search speed speed-sample speed-caict leak leak-sample; do both "$label" "$p"; done
    # Dark appearance (night wallpaper): home and two tool pages.
    for p in - downloads gif; do both "$label" "$p" dark; done
    # Largest accessibility text size (Dynamic Type): home chips, provider page, downloads. Portrait only.
    for p in - settings-provider downloads; do entry "$label" portrait "$p" - xxxl; done
  done
}
check_set() {
  case "$1" in all|new) ;; *) echo "screenshot set must be 'all' or 'new', got '$1'"; exit 2;; esac
}

# Checks DIR/<name>.png for every manifest line on stdin; writes DIR/verify.txt; exit 1 on any problem.
IFS= read -r -d '' VERIFY_PY <<'PY'
import os, struct, sys
from pathlib import Path

shots = Path(sys.argv[1])
# Long side / short side of each simulator's window: iPad mini 1133/744 pt = 1.52, iPhone 17 874/402 = 2.17.
RATIO = {"ipad-mini": (1.3, 1.75), "iphone": (1.7, 2.4)}
MIN_SHORT_SIDE = 300  # pixels; the real shots are 1488 (iPad mini @2x) and 1206 (iPhone @3x)
SIGNATURE = b"\x89PNG\r\n\x1a\n"


def check(path, label, orient):
    if not path.is_file():
        raw = path.with_name(path.stem + "-raw.png")
        extra = " (only the raw simctl framebuffer was saved, the in-app capture did not arrive)" if raw.is_file() else ""
        return "missing" + extra, ""
    data = path.read_bytes()
    if len(data) < 45 or data[:8] != SIGNATURE or data[12:16] != b"IHDR":
        return "not a PNG file (%d bytes)" % len(data), ""
    if b"IEND" not in data[-12:]:
        return "truncated PNG (no IEND chunk at the end)", ""
    width, height = struct.unpack(">II", data[16:24])
    dims = "%dx%d" % (width, height)
    if width == 0 or height == 0:
        return "empty image " + dims, dims
    if orient == "portrait" and not height > width:
        return "expected portrait (height > width), got " + dims, dims
    if orient == "landscape" and not width > height:
        return "expected landscape (width > height), got " + dims, dims
    short, long = min(width, height), max(width, height)
    if short < MIN_SHORT_SIDE:
        return "too small: %s (short side under %d px)" % (dims, MIN_SHORT_SIDE), dims
    low, high = RATIO.get(label, (1.0, 3.0))
    if not low <= long / short <= high:
        return "aspect ratio %.2f of %s outside %.2f-%.2f for %s" % (long / short, dims, low, high, label), dims
    return "", dims


entries = [line.split() for line in sys.stdin.read().splitlines() if line.strip()]
names = [fields[0] for fields in entries]
report, problems = [], []
if not entries:
    problems.append("(manifest) empty expected list")
duplicates = sorted({n for n in names if names.count(n) > 1})
if duplicates:
    problems.append("(manifest) duplicate names: " + ", ".join(duplicates))
for name, label, orient, *_ in entries:
    reason, dims = check(shots / (name + ".png"), label, orient)
    if reason:
        problems.append("%s: %s" % (name, reason))
        report.append("FAIL %s %s" % (name, reason))
    else:
        report.append("OK   %s %s" % (name, dims))
try:
    (shots / "verify.txt").write_text("\n".join(report + ["", "problems=%d of %d" % (len(problems), len(entries))]) + "\n")
except OSError as error:
    print("could not write verify.txt: %s" % error)
print("\n".join(report))
if problems:
    print("\n%d of %d expected screenshots missing or invalid:" % (len(problems), len(entries)))
    for problem in problems:
        print("  " + problem)
    if os.environ.get("GITHUB_ACTIONS") == "true":
        listed = "; ".join(problems[:20]) + (" ..." if len(problems) > 20 else "")
        print("::error::%d of %d expected screenshots missing or invalid: %s" % (len(problems), len(entries), listed))
    sys.exit(1)
print("\nall %d expected screenshots present and valid" % len(entries))
PY
verify() {
  local dir="$1" set="$2"
  [ -d "$dir" ] || { echo "screenshot folder not found: $dir"; return 1; }
  manifest "$set" | "${PYTHON:-python3}" -c "$VERIFY_PY" "$dir"
}

case "${1:-}" in
  --manifest) check_set "${2:-all}"; manifest "${2:-all}" | cut -d' ' -f1; exit 0;;
  --verify) [ $# -eq 3 ] || { echo "usage: $0 --verify DIR all|new"; exit 2; }; check_set "$3"; verify "$2" "$3"; exit $?;;
  "") ;;
  *) echo "unknown argument: $1"; exit 2;;
esac

set_name="${SCREENSHOT_SET:-all}"
check_set "$set_name"
out="$root/artifacts/app/screenshots"
mkdir -p "$out"
log="$out/screenshots.log"
: > "$log"
exec > >(tee -a "$log") 2>&1
# Never let images from an earlier local run count for this one.
find "$out" -maxdepth 1 -type f ! -name screenshots.log -delete
manifest "$set_name" > "$out/manifest.txt"
cut -d' ' -f1 "$out/manifest.txt" > "$out/expected.txt"
: > "$out/missing.txt"
echo "screenshot set: $set_name ($(wc -l < "$out/expected.txt" | tr -d ' ') expected images)"

# Pick a device type this runtime supports: the first pattern (in priority order) that matches wins,
# newest match within a pattern.
pick_type() {
  xcrun simctl list runtimes -j | python3 -c 'import json,sys,re
rid=sys.argv[1]; pats=[re.compile(p) for p in sys.argv[2:]]
rt=[r for r in json.load(sys.stdin)["runtimes"] if r["identifier"]==rid]
types=rt[0].get("supportedDeviceTypes",[]) if rt else []
for pat in pats:
    t=[d for d in types if pat.search(d["name"])]
    if t: print(t[-1]["identifier"]); break' "$runtime" "$@"
}
# Launch the app so it renders its own window (true interface orientation, no rotation guessing)
# and copy Documents/<name>.png out of the sandbox. Falls back to the raw simctl framebuffer, which
# is saved as <name>-raw.png for diagnosis only and does not count as the expected image.
capture() {
  local udid="$1" name="$2" orient="$3" page="$4" scheme="$5"
  local extra=()
  [ "$orient" = "landscape" ] && extra+=(-AIUtilityPreviewLandscape)
  [ -n "$page" ] && extra+=(-AIUtilityPage "$page")
  [ -n "$scheme" ] && extra+=(-AIUtilityAppearance "$scheme")
  xcrun simctl terminate "$udid" "$bundle" >/dev/null 2>&1 || true
  xcrun simctl launch "$udid" "$bundle" ${extra[@]+"${extra[@]}"} -AIUtilityCapture "$name"
  # The first launch after a slow simulator boot can take a while; poll for the in-app capture
  # instead of a fixed sleep (up to 60 s).
  local data="" waited=0
  while [ "$waited" -lt 60 ]; do
    data=$(xcrun simctl get_app_container "$udid" "$bundle" data 2>/dev/null || true)
    [ -n "$data" ] && [ -f "$data/Documents/$name.txt" ] && break
    sleep 3; waited=$((waited + 3))
  done
  echo "$name: waited ${waited}s for in-app capture"
  if [ -n "$data" ] && [ -f "$data/Documents/$name.png" ]; then
    cp "$data/Documents/$name.png" "$out/$name.png"
    cp "$data/Documents/$name.txt" "$out/$name.info.txt" 2>/dev/null || true
    echo "$name: in-app capture, $(cat "$out/$name.info.txt" 2>/dev/null)"
    echo "$name: $(sips -g pixelWidth -g pixelHeight "$out/$name.png" | awk '/pixel/{printf "%s=%s ", $1, $2}')"
  else
    xcrun simctl io "$udid" screenshot "$out/$name-raw.png" || true
    echo "$name" >> "$out/missing.txt"
    echo "$name: in-app capture missing; saved raw simctl framebuffer as $name-raw.png (not rotated, not used)"
  fi
}
content_size() {
  case "$1" in
    xxxl) echo accessibility-extra-extra-extra-large;;
    *) echo large;;
  esac
}
# Capture every manifest entry of one device. Anything not captured is reported by the final check.
shoot() {
  local label="$1" type="$2"
  [ -n "$type" ] || { echo "$label: no device type; all $label screenshots will be reported missing"; return 1; }
  echo "== $label ($type)"
  local udid
  udid=$(xcrun simctl create "review-$label" "$type" "$runtime") || return 1
  if ! { xcrun simctl boot "$udid" && xcrun simctl bootstatus "$udid" -b >/dev/null; }; then
    echo "$label: simulator boot failed; all $label screenshots will be reported missing"
    xcrun simctl delete "$udid" >/dev/null 2>&1 || true
    return 1
  fi
  xcrun simctl status_bar "$udid" override --time 9:41 --batteryState charged --batteryLevel 100 || true
  if ! xcrun simctl install "$udid" "$app"; then
    echo "$label: app install failed; all $label screenshots will be reported missing"
    xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
    xcrun simctl delete "$udid" >/dev/null 2>&1 || true
    return 1
  fi
  local entries=() line name lbl orient page scheme textsize size="" ok=0
  while IFS= read -r line; do entries+=("$line"); done < <(awk -v l="$label" '$2 == l' "$out/manifest.txt")
  for line in ${entries[@]+"${entries[@]}"}; do
    read -r name lbl orient page scheme textsize <<< "$line"
    [ "$page" = "-" ] && page=""
    [ "$scheme" = "-" ] && scheme=""
    [ "$textsize" = "-" ] && textsize=""
    if [ "$textsize" != "$size" ]; then
      if xcrun simctl ui "$udid" content_size "$(content_size "$textsize")"; then
        size="$textsize"
      else
        echo "$name: could not set the text size; reported missing"
        continue
      fi
    fi
    capture "$udid" "$name" "$orient" "$page" "$scheme"
  done
  [ -z "$size" ] || xcrun simctl ui "$udid" content_size large || true
  xcrun simctl shutdown "$udid" || true
  xcrun simctl delete "$udid" || true
}

failed=0
app=$(find "$root/artifacts/app-simulator-build/Build/Products" -path '*iphonesimulator*' -name 'AIUtility.app' -maxdepth 3 2>/dev/null | head -1)
runtime=""
if [ -z "$app" ]; then
  echo "simulator AIUtility.app not found"; failed=1
else
  bundle=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Info.plist")
  runtime=$(xcrun simctl list runtimes -j | python3 -c 'import json,sys
r=[x for x in json.load(sys.stdin)["runtimes"] if x.get("isAvailable") and x["platform"]=="iOS"]
r.sort(key=lambda x:[int(p) for p in x["version"].split(".")])
print(r[-1]["identifier"] if r else "")')
  echo "runtime: $runtime"
  [ -n "$runtime" ] || { echo "no available iOS runtime"; failed=1; }
fi
if [ -n "$runtime" ]; then
  # iPad mini 6 and iPad mini (A17 Pro) share the 744x1133 pt screen.
  shoot ipad-mini "$(pick_type 'iPad mini \(A17 Pro\)' 'iPad mini \(6th generation\)' '^iPad mini')" || failed=1
  shoot iphone "$(pick_type '^iPhone 17$' '^iPhone 16$' '^iPhone 15$' '^iPhone [0-9]+$')" || failed=1
fi
ls -la "$out"
if [ -s "$out/missing.txt" ]; then echo "in-app captures that did not arrive:"; cat "$out/missing.txt"; fi
# The final word: every expected image, device by device and page by page.
echo "== checking $(wc -l < "$out/expected.txt" | tr -d ' ') expected screenshots (set: $set_name)"
verify "$out" "$set_name" || failed=1
exit "$failed"
