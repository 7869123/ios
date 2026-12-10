#!/usr/bin/env bash
# Review previews for workflow_dispatch publish_previews, in two steps that run in different jobs:
#
#   scripts/publish_previews.sh stage SHOTS SET STAGE
#       (app job, read-only, macOS) Check every expected screenshot of SET in SHOTS again, convert the whole set to
#       JPEG (sips, long side 1200, quality 70) in STAGE, and record meta.txt (run, sha, set) and images.txt
#       (one "<name>=in-app <info>" line per image). Nothing in the repository is touched.
#       Env: RUN_ID, SOURCE_SHA (the commit the screenshots were taken from).
#
#   scripts/publish_previews.sh publish STAGE
#       (publish-previews job, the only one with contents: write) Commit the staged set to validation/ui-preview on
#       the dispatching branch, only while that branch still matches the screenshots' source:
#       - the target must be a branch (refs/heads/<valid name>), never a tag or pull-request ref;
#       - before every push attempt the branch tip is fetched; if it moved since SOURCE_SHA, the move may contain only
#         Markdown files or validation/ (other preview or evidence commits); any other change, or a rewritten branch,
#         stops the publish: previews of older code are never committed onto newer code;
#       - the commit is rebuilt on the current tip each attempt (so a concurrent preview publish is kept, and
#         SOURCE.txt's previous_run refers to it), and pushed without force.
#       Env: TARGET_REF, TARGET_REF_TYPE, SOURCE_SHA, RUN_ID, TOKEN (optional; GitHub token for fetch and push).
set -euo pipefail
scripts="$(cd "$(dirname "$0")" && pwd)"
preview=validation/ui-preview

fail() { echo "::error::$*"; exit 1; }

check_set() { case "$1" in all|new) ;; *) echo "::error::screenshot set must be 'all' or 'new', got '$1'"; exit 2;; esac; }

stage() {
  local shots="$1" set="$2" out="$3" names expected_count converted=0 n info
  check_set "$set"
  [ -n "${SOURCE_SHA:-}" ] && [ -n "${RUN_ID:-}" ] || fail "RUN_ID and SOURCE_SHA must be set"
  # The full expected-list check (same as the capture step): any missing or bad image stops here.
  bash "$scripts/app_screenshots.sh" --verify "$shots" "$set"
  names=$(bash "$scripts/app_screenshots.sh" --manifest "$set")
  expected_count=$(printf '%s\n' "$names" | grep -c .)
  rm -rf "$out"
  mkdir -p "$out"
  : > "$out/images.txt"
  for n in $names; do
    sips -s format jpeg -s formatOptions 70 -Z 1200 "$shots/$n.png" --out "$out/$n.jpg" >/dev/null \
      || fail "could not convert $n.png to JPEG; nothing staged"
    [ -s "$out/$n.jpg" ] || fail "could not convert $n.png to JPEG; nothing staged"
    info=$(head -n 1 "$shots/$n.info.txt" 2>/dev/null || true)
    echo "$n=in-app${info:+ $info}" >> "$out/images.txt"
    converted=$((converted + 1))
  done
  [ "$converted" -eq "$expected_count" ] || fail "converted $converted of $expected_count previews; nothing staged"
  printf 'run=%s\nsha=%s\nset=%s\n' "$RUN_ID" "$SOURCE_SHA" "$set" > "$out/meta.txt"
  echo "staged $converted previews (set: $set)"
}

# Sets BRANCH to the target branch name, or exits 2 if the target is not a plain branch.
target_branch() {
  local ref="${TARGET_REF:-}" type="${TARGET_REF_TYPE:-}"
  [ "$type" = "branch" ] || { echo "::error::previews are published to branches only; this run is on a ${type:-unknown} ref"; exit 2; }
  case "$ref" in refs/heads/?*) ;; *) echo "::error::target ref '$ref' is not refs/heads/<branch>"; exit 2;; esac
  BRANCH="${ref#refs/heads/}"
  case "$BRANCH" in -*) echo "::error::target branch name '$BRANCH' is not allowed"; exit 2;; esac
  if ! printf '%s' "$BRANCH" | grep -Eq '^[A-Za-z0-9._/-]+$' || ! git check-ref-format --branch "$BRANCH" >/dev/null 2>&1; then
    echo "::error::target branch name '$BRANCH' is not allowed"; exit 2
  fi
}

meta() { grep -m1 "^$1=" "$2" | cut -d= -f2- || true; }

is_jpeg() { [ -s "$1" ] && [ "$(head -c 3 "$1" | od -An -tx1 | tr -d ' \n')" = "ffd8ff" ]; }

# Writes validation/ui-preview from the staged set, on top of whatever the current checkout holds.
apply_stage() {
  local stage="$1" set="$2" names="$3" source="$SOURCE_FILE" previous_run full_run n
  {
    printf 'run=%s\nsha=%s\nset=%s\n' "$RUN_ID" "$SOURCE_SHA" "$set"
    if [ "$set" = "new" ]; then
      echo "note=only the pages below are from this run; other images are from earlier runs"
      if [ -f "$preview/SOURCE.txt" ]; then
        previous_run=$(meta run "$preview/SOURCE.txt")
        if grep -qx 'set=all' "$preview/SOURCE.txt"; then
          full_run="$previous_run"
        else
          full_run=$(meta previous_full_run "$preview/SOURCE.txt")
        fi
        echo "previous_run=${previous_run:-unknown}"
        echo "previous_full_run=${full_run:-unknown}"
      fi
    fi
    cat "$stage/images.txt"
  } > "$source"
  # "all" replaces the whole folder; "new" replaces only its own pages and SOURCE.txt.
  if [ "$set" = "all" ]; then rm -rf "$preview"; fi
  mkdir -p "$preview"
  for n in $names; do cp "$stage/$n.jpg" "$preview/$n.jpg"; done
  cp "$source" "$preview/SOURCE.txt"
}

publish() {
  local stage="$1" branch set names expected_count n auth remote changed outside attempt
  local auth_args=()
  target_branch
  branch="$BRANCH"
  [ -n "${SOURCE_SHA:-}" ] && [ -n "${RUN_ID:-}" ] || fail "RUN_ID and SOURCE_SHA must be set"
  [ -f "$stage/meta.txt" ] && [ -f "$stage/images.txt" ] || fail "no staged previews in $stage"
  set=$(meta set "$stage/meta.txt")
  check_set "$set"
  [ "$(meta sha "$stage/meta.txt")" = "$SOURCE_SHA" ] || fail "staged previews are from $(meta sha "$stage/meta.txt"), not from $SOURCE_SHA"
  [ "$(meta run "$stage/meta.txt")" = "$RUN_ID" ] || fail "staged previews are from run $(meta run "$stage/meta.txt"), not from run $RUN_ID"
  names=$(bash "$scripts/app_screenshots.sh" --manifest "$set")
  expected_count=$(printf '%s\n' "$names" | grep -c .)
  [ "$(grep -c . "$stage/images.txt")" -eq "$expected_count" ] || fail "staged list does not have the $expected_count expected images"
  for n in $names; do
    is_jpeg "$stage/$n.jpg" || fail "staged preview $n.jpg is missing or not a JPEG; nothing committed"
    grep -q "^$n=" "$stage/images.txt" || fail "staged list has no line for $n"
  done
  if [ -n "${TOKEN:-}" ]; then
    auth=$(printf 'x-access-token:%s' "$TOKEN" | base64 | tr -d '\n')
    [ "${GITHUB_ACTIONS:-}" != "true" ] || echo "::add-mask::$auth"
    auth_args=(-c "http.https://github.com/.extraheader=AUTHORIZATION: basic $auth")
  fi
  SOURCE_FILE=$(mktemp)
  trap 'rm -f "$SOURCE_FILE"' EXIT
  # The CI bot identity (allowed by prepush_audit.py); exported so no inherited GIT_AUTHOR_* value can override it.
  export GIT_AUTHOR_NAME="github-actions[bot]" GIT_COMMITTER_NAME="github-actions[bot]"
  export GIT_AUTHOR_EMAIL="41898283+github-actions[bot]@users.noreply.github.com"
  export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL" TZ=UTC
  for attempt in 1 2 3; do
    git ${auth_args[@]+"${auth_args[@]}"} fetch -q origin "refs/heads/$branch" || fail "could not fetch $branch"
    remote=$(git rev-parse FETCH_HEAD)
    if [ "$remote" != "$SOURCE_SHA" ]; then
      git merge-base --is-ancestor "$SOURCE_SHA" "$remote" \
        || fail "$branch is now at $remote, which does not contain $SOURCE_SHA (rewritten?); previews not committed"
      changed=$(git diff --name-only "$SOURCE_SHA" "$remote")
      outside=$(printf '%s\n' "$changed" | grep -v -E '^validation/|\.md$' | grep . || true)
      if [ -n "$outside" ]; then
        echo "files changed on $branch since $SOURCE_SHA:"; printf '%s\n' "$outside" | sed 's/^/  /' | head -20
        fail "$branch moved to $remote with source changes since the screenshots were taken ($SOURCE_SHA); previews not committed, re-run publish_previews on the new head"
      fi
      echo "$branch moved to $remote with only Markdown or validation/ changes; publishing on top of it"
    fi
    git checkout -q -f --detach "$remote"
    apply_stage "$stage" "$set" "$names"
    git add -A "$preview"
    if git diff --cached --quiet; then echo "previews unchanged; nothing to commit"; return 0; fi
    git commit -q -m "Update UI review previews from run $RUN_ID"
    if git ${auth_args[@]+"${auth_args[@]}"} push -q origin "HEAD:refs/heads/$branch"; then
      echo "published $expected_count previews (set: $set) to $branch as $(git rev-parse HEAD) (attempt $attempt)"
      return 0
    fi
    echo "push attempt $attempt rejected; the branch moved, checking it again"
  done
  fail "could not push previews after 3 attempts"
}

case "${1:-}" in
  stage) [ $# -eq 4 ] || { echo "usage: $0 stage SHOTS all|new STAGE"; exit 2; }; stage "$2" "$3" "$4";;
  publish) [ $# -eq 2 ] || { echo "usage: $0 publish STAGE"; exit 2; }; publish "$2";;
  *) echo "usage: $0 stage SHOTS all|new STAGE | publish STAGE"; exit 2;;
esac
