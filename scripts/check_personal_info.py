"""Personal-info and credential scan of what a push publishes, without printing matched values.

Without PREPUSH_BASE: the tracked files of the working tree. With PREPUSH_BASE=<upstream>: also every blob that a
commit in PREPUSH_BASE..HEAD (not yet on origin) adds or changes, under each path it is added at, those paths
themselves, and each such commit's message, author and committer (name and e-mail). The same rules apply to all of
them: the personal-info PATTERNS below and the credential RULES of prepush_audit.py. Images are scanned in their
metadata (PNG text chunks, JPEG APPn/COM), never in pixel data. A git failure is a scan failure (exit 2), not a pass.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from prepush_audit import ALLOWED_AUTHORS, image_text, pushed_blobs, secret_findings  # noqa: E402
import prepush_audit  # noqa: E402

PATTERNS = {
    # Windows (also JSON-escaped "C:\\\\Users"), macOS and Linux home folders, with or without a trailing slash.
    "user_path": re.compile(r"[A-Za-z]:(?:\\\\|[/\\])Users(?:\\\\|[/\\])|/Users/[A-Za-z0-9._-]+|/home/[A-Za-z][A-Za-z0-9._-]*(?=/|$|[\s\"'`)\]>,;:])", re.I),
    "location": re.compile(r"Asia/[A-Z][a-z]+|America/[A-Z][a-z]+"),
    "phone": re.compile(r"(?<![0-9])1[3-9][0-9]{9}(?![0-9])"),
    # Apple development team ID and a SauceNAO key (40 hex digits) written next to their setting names.
    "team_id": re.compile(r"DEVELOPMENT_TEAM\s*[:=]\s*[\"']?[A-Z0-9]{10}\b"),
    "search_key": re.compile(r"(?i)(?:api_key|saucenao[_ ]?key)\s*[:=]\s*[\"']?[0-9a-f]{40}\b"),
}
# Evidence artifacts named <kind>-<run_id>-<run_attempt> by swift.yml (the App IPA has the attempt since C07).
ARTIFACT_NAME = re.compile(r"(?:core-linux-evidence|apple-evidence|app-evidence|poc-evidence|app-screenshots|diagnostics"
                           r"|PoC-unsigned-ipa|AIUtility-unsigned-ipa)-[0-9]+-[0-9]+")
ARTIFACT_URL = re.compile(
    r"(https://github\.com/7869123/ios/actions/runs/[0-9]+/artifacts/)[0-9]+(?=$|[\s)\]>,\"'])")
PUBLIC_RUNNER_PATH = re.compile(r"/(?:Users|home)/runner(?=/|$|[\s\"'`])")
# Names allowed on commits to push (AGENTS.md section 6); a missing user.name falls back to the account name.
ALLOWED_NAMES = {"Claude", "AIUtility Development", "github-actions[bot]"}


def artifact_metadata(value, path=()):
    if isinstance(value, dict):
        result = {key: artifact_metadata(item, path + (key,)) for key, item in value.items()}
        if len(path) >= 2 and path[-2] == "artifacts" and isinstance(path[-1], int):
            if ARTIFACT_NAME.fullmatch(str(value.get("name", ""))) and type(value.get("id")) is int:
                result["id"] = "CI_ARTIFACT_ID"
        return result
    if isinstance(value, list):
        return [artifact_metadata(item, path + (index,)) for index, item in enumerate(value)]
    return value


def scan_text(path, text):
    # Only structured validation artifact records get the numeric-ID exception.
    # Malformed JSON, other fields, and other files retain the original checks.
    if path.startswith("validation/") and path.endswith(".json"):
        try:
            text = json.dumps(artifact_metadata(json.loads(text)), ensure_ascii=False, indent=2)
        except (ValueError, TypeError):
            pass
    findings = []
    for number, line in enumerate(text.splitlines(), 1):
        public_paths = PUBLIC_RUNNER_PATH.sub("CI_RUNNER", line)
        for name, pattern in PATTERNS.items():
            candidate = ARTIFACT_URL.sub(r"\1CI_ARTIFACT_ID", public_paths) if name == "phone" else public_paths
            if pattern.search(candidate):
                findings.append((number, name))
    return findings


def scan_data(path, data):
    """(line, rule) findings of every applicable rule in the bytes DATA stored at PATH. Raster images are reduced to
    their metadata text; other binary data (NUL bytes) is skipped."""
    meta = image_text(data)
    if meta is not None:
        data = meta
    elif b"\0" in data:
        return []
    findings = scan_text(path, data.decode("utf-8", errors="replace"))
    for rule, match, haystack in secret_findings(path, data):
        findings.append((haystack[:match.start()].count(b"\n") + 1, rule))
    return findings


def scan_metadata(label, text):
    """Rules for a commit message, a path or an identity: personal-info PATTERNS and credential RULES."""
    findings = scan_text(label, text)
    for rule, match, haystack in secret_findings(label, text.encode()):
        findings.append((haystack[:match.start()].count(b"\n") + 1, rule))
    return findings


def scan_objects(pairs):
    """Blobs (and their paths) published by the commits being pushed, so an intermediate commit cannot publish what a
    later commit removes. PAIRS are (blob id, path) from prepush_audit.pushed_blobs."""
    findings = []
    for oid, name in sorted(pairs):
        for _, kind in scan_metadata("path", name):
            findings.append(f"{name}: {kind} pattern in a path to push (value withheld)")
        data = subprocess.run(["git", "cat-file", "blob", oid], check=True, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE).stdout
        for number, kind in scan_data(name, data):
            findings.append(f"{name}:{number}: {kind} pattern in a commit to push (value withheld)")
    return findings


def scan_commits(base):
    """Message, author and committer of each commit in BASE..HEAD that is not on origin yet."""
    findings = []
    log = subprocess.run(["git", "log", "--format=%H%x00%an%x00%ae%x00%cn%x00%ce%x00%B%x1e", f"{base}..HEAD",
                          "--not", "--remotes=origin"], check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE).stdout
    for record in filter(None, (r.strip(b"\n") for r in log.split(b"\x1e"))):
        fields = record.decode("utf-8", errors="replace").split("\0")
        sha, author, author_email, committer, committer_email, message = (fields + [""] * 6)[:6]
        if author not in ALLOWED_NAMES or committer not in ALLOWED_NAMES:
            findings.append(f"commit {sha[:8]}: author or committer name is not an allowed identity (value withheld)")
        if author_email not in ALLOWED_AUTHORS or committer_email not in ALLOWED_AUTHORS:
            findings.append(f"commit {sha[:8]}: author or committer e-mail is not an allowed identity (value withheld)")
        for label, text in (("name", author), ("name", committer)):
            for _, kind in scan_metadata(label, text):
                findings.append(f"commit {sha[:8]} {label}: {kind} pattern (value withheld)")
        for number, kind in scan_metadata("COMMIT_MESSAGE", message):
            findings.append(f"commit {sha[:8]} message line {number}: {kind} pattern (value withheld)")
    return findings


def scan_tree():
    paths = subprocess.run(["git", "ls-files", "-z"], check=True, stdout=subprocess.PIPE).stdout.decode().split("\0")
    findings = []
    for name in filter(None, paths):
        for _, kind in scan_metadata("path", name):
            findings.append(f"{name}: {kind} pattern in a tracked path (value withheld)")
        file = Path(name)
        if not file.is_file():  # deleted in the working tree, or a submodule
            continue
        for line, kind in scan_data(name, file.read_bytes()):
            findings.append(f"{name}:{line}: {kind} pattern (value withheld)")
    return findings


def main():
    findings = []
    base = os.environ.get("PREPUSH_BASE")
    prepush_audit.REPO = Path.cwd()
    try:
        if base:
            if subprocess.run(["git", "rev-parse", "--verify", "--quiet", base + "^{commit}"],
                              stdout=subprocess.DEVNULL).returncode != 0:
                print(f"scan failed: base {base!r} is not a commit; nothing was checked")
                return 2
            findings += scan_objects(pushed_blobs(base))
            findings += scan_commits(base)
        findings += scan_tree()
    except (subprocess.CalledProcessError, OSError) as error:
        print(f"scan failed: {type(error).__name__}; the result is not a pass")
        return 2
    print("\n".join(findings) if findings else "no personal path / location / phone / credential patterns")
    return int(bool(findings))


if __name__ == "__main__":
    raise SystemExit(main())
