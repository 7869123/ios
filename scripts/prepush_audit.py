"""Scan tracked files and reachable history without printing matched secret values.

  prepush_audit.py                 report findings in all reachable history (exit 1 on any finding)
  prepush_audit.py --base REF      also decide what blocks a push: findings in HEAD's tree or in any blob that a
                                   commit in REF..HEAD (not yet on origin) adds or changes, scanned under every path
                                   it is added at; findings only in already-pushed history are reported, not blocking.
A git failure (unknown base, unreadable object) is a scan failure and exits 2: it never counts as clean.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
REPO = ROOT


def git(*args):
    return subprocess.run(["git", *args], cwd=REPO, check=True, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE).stdout


RULES = {
    "github_token": rb"\b(?:gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{40,})\b",
    "provider_key": rb"\bsk-(?:proj-|ant-)?[A-Za-z0-9_-]{32,}\b",
    "private_key": rb"-----BEGIN (?:[A-Z ]+ )?PRIVATE KEY-----",
    "aws_key": rb"\b(?:AKIA|ASIA)[A-Z0-9]{16}\b",
    "credential_in_url": rb"https?://[^/\s:@]+:[^/@\s]+@",
    "personal_email": rb"\b[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+\b",
}


# Placeholder local identity, Claude co-authoring, the owner's GitHub noreply identity (requested 2026-12-02),
# and the CI bot that commits review previews.
ALLOWED_AUTHORS = {"aiutility@localhost", "noreply@anthropic.com",
                   "112194185+7869123@users.noreply.github.com",
                   "41898283+github-actions[bot]@users.noreply.github.com"}
# E-mail domains that are never personal: documentation examples and the identities above.
PUBLIC_EMAIL_DOMAINS = (b"example.com", b"example.org", b"anthropic.com", b"users.noreply.github.com", b"localhost")


def is_public_ci_tool_path(path, data, match):
    """A numeric tool version in a CI PATH is not an email address. No other rule is exempted."""
    if not (path.startswith("validation/") and path.endswith(".log")):
        return False
    value = match.group()
    if not re.fullmatch(rb"[0-9]+(?:\.[0-9]+)+", value.rsplit(b"@", 1)[-1]):
        return False
    start = data.rfind(b"\n", 0, match.start()) + 1
    prefix = data[start:match.start()]
    end = data.find(b"\n", match.end())
    line = data[start:end if end >= 0 else len(data)]
    return (line.lstrip().startswith((b"export PATH=", b"export PATH\\="))
            and b"/Users/runner/" in line and b"/" in value.rsplit(b"@", 1)[0]
            and data[match.end():match.end() + 4] == b"/bin")


def image_text(data):
    """For raster images, return only the metadata segments (JPEG APPn/COM before the scan data,
    PNG tEXt/iTXt/zTXt chunks) so compressed pixels cannot produce chance matches; None if not an image."""
    if data.startswith(b"\xff\xd8"):
        out, i = [], 2
        while i + 4 <= len(data) and data[i] == 0xFF:
            marker = data[i + 1]
            if marker == 0xDA:  # start of scan: pixel data follows
                break
            length = int.from_bytes(data[i + 2:i + 4], "big")
            if 0xE0 <= marker <= 0xEF or marker == 0xFE:
                out.append(data[i + 4:i + 2 + length])
            i += 2 + length
        return b"\n".join(out)
    if data.startswith(b"\x89PNG\r\n\x1a\n"):
        out, i = [], 8
        while i + 8 <= len(data):
            length = int.from_bytes(data[i:i + 4], "big")
            kind = data[i + 4:i + 8]
            if kind in (b"tEXt", b"iTXt", b"zTXt", b"eXIf"):
                out.append(data[i + 8:i + 8 + length])
            i += 12 + length
        return b"\n".join(out)
    if data[:4] == b"RIFF" and data[8:12] == b"WEBP" or data[:6] in (b"GIF87a", b"GIF89a"):
        return b""  # not parsed: only pixel data is expected in these repository assets
    return None


def secret_findings(path, data):
    """(rule, match, haystack) for every credential rule match in DATA stored at PATH, after the exact exemptions:
    documentation / allowed e-mail domains, the public CI tool path in validation logs, and e-mail addresses
    searched only in image metadata (never in compressed pixels). Used for blobs, paths and commit metadata."""
    image_meta = image_text(data)
    found = []
    for rule, pattern in RULES.items():
        haystack = image_meta if rule == "personal_email" and image_meta is not None else data
        for match in re.finditer(pattern, haystack):
            value = match.group()
            if rule == "personal_email" and value.rsplit(b"@", 1)[1].lower() in PUBLIC_EMAIL_DOMAINS:
                continue
            if rule == "personal_email" and is_public_ci_tool_path(path, haystack, match):
                continue
            found.append((rule, match, haystack))
    return found


def pushed_blobs(base):
    """Every (blob id, path) pair the push publishes: HEAD's tree plus each blob that a commit in BASE..HEAD not yet
    on origin adds or changes (merges against every parent), under each path it appears at. Unlike
    `rev-list --objects`, which names an object once, a blob re-added at another path is scanned under that path."""
    pairs = set()
    for line in git("ls-tree", "-r", "-z", "HEAD").split(b"\0"):
        if line:
            meta, _, path = line.partition(b"\t")
            mode, kind, oid = meta.split()
            if kind == b"blob":
                pairs.add((oid.decode(), path.decode("utf-8", errors="replace")))
    raw = git("log", "--raw", "--no-abbrev", "--no-renames", "-m", "--root", "-z", "--format=commit %H",
              f"{base}..HEAD", "--not", "--remotes=origin")
    tokens = raw.split(b"\0")
    index = 0
    while index < len(tokens):
        token = tokens[index].lstrip(b"\n")
        index += 1
        if not token.startswith(b":"):
            continue
        fields = token[1:].split()
        path = tokens[index] if index < len(tokens) else b""
        index += 1
        new_mode, new_oid, status = fields[1], fields[3], fields[4]
        if status.startswith(b"D") or new_mode == b"160000" or set(new_oid) == {ord("0")}:
            continue
        pairs.add((new_oid.decode(), path.decode("utf-8", errors="replace")))
    return pairs


def scan_failure(message):
    print(json.dumps({"scan_failed": message}, indent=2))
    return 2


def main(argv=None):
    global REPO
    parser = argparse.ArgumentParser()
    parser.add_argument("--base", help="upstream of the commits to push; enables the blocking decision")
    parser.add_argument("--repo", default=str(ROOT), help=argparse.SUPPRESS)
    args = parser.parse_args(argv)
    REPO = Path(args.repo)
    try:
        return audit(args.base)
    except (subprocess.CalledProcessError, OSError) as error:
        detail = error.stderr.decode(errors="replace").strip() if getattr(error, "stderr", None) else str(error)
        return scan_failure("git failed: " + detail.splitlines()[-1] if detail else "git failed")


def audit(base):
    if base is not None:
        try:
            git("rev-parse", "--verify", "--quiet", base + "^{commit}")
        except subprocess.CalledProcessError:
            return scan_failure("base %r is not a commit; nothing was checked" % base)
    rows = git("rev-list", "--objects", "--all").decode().splitlines()
    findings, large, local_paths = [], [], set()
    blob_count = 0
    max_bytes = 0
    for row in rows:
        oid, _, path = row.partition(" ")
        if git("cat-file", "-t", oid).strip() != b"blob":
            continue
        blob_count += 1
        data = git("cat-file", "blob", oid)
        max_bytes = max(max_bytes, len(data))
        if len(data) >= 5 * 1024 * 1024:
            large.append({"path": path, "bytes": len(data), "object": oid})
        if re.search(rb"[A-Z]:[/\\]Users[/\\]", data, re.I):
            local_paths.add(path)
        if path.endswith((".p12", ".pfx", ".mobileprovision", ".key", ".ipa", ".zip", ".bundle")) or Path(path).name.startswith(".env"):
            findings.append({"path": path, "rule": "sensitive_or_generated_file", "object": oid})
        for rule, match, haystack in secret_findings(path, data):
            findings.append({"path": path, "rule": rule, "object": oid,
                             "line": haystack[:match.start()].count(b"\n") + 1,
                             "fingerprint": hashlib.sha256(match.group()).hexdigest()[:12]})
    # Only commits not yet on any origin branch: pushed history cannot change, and a merge made on github.com
    # (GitHub's own noreply identity) or another agent's branch must not block every later push.
    author_emails = set(filter(None, git("log", "HEAD", "--not", "--remotes=origin", "--format=%ae%n%ce").decode().splitlines()))
    unexpected_authors = [hashlib.sha256(email.encode()).hexdigest()[:12]
                          for email in author_emails if email not in ALLOWED_AUTHORS]
    report = {
        "head": git("rev-parse", "HEAD").decode().strip(),
        "reachable_blobs_scanned": blob_count,
        "largest_blob_bytes": max_bytes,
        "sensitive_findings": findings,
        "large_objects": large,
        "unexpected_author_email_fingerprints": unexpected_authors,
        "local_environment_path_files": sorted(local_paths),
        "scope": "Tracked reachable Git history; pattern scan plus manual review, not a guarantee against every possible secret",
    }
    if base is None:
        print(json.dumps(report, ensure_ascii=False, indent=2))
        return 1 if findings or large or unexpected_authors else 0
    # Blocking decision: rescan every published (blob, path) pair under its own path, so an exemption that depends on
    # the path (validation logs, image metadata) cannot be inherited from another path the same blob has elsewhere.
    pushed = pushed_blobs(base)
    blocking, last = [], (None, b"")
    for oid, path in sorted(pushed):
        if last[0] != oid:
            last = (oid, git("cat-file", "blob", oid))
        data = last[1]
        if path.endswith((".p12", ".pfx", ".mobileprovision", ".key", ".ipa", ".zip", ".bundle")) or Path(path).name.startswith(".env"):
            blocking.append({"path": path, "rule": "sensitive_or_generated_file", "object": oid})
        for name, text in (("path", path.encode()), (path, data)):
            for rule, match, haystack in secret_findings(name, text):
                blocking.append({"path": path, "rule": rule + ("_in_path" if name == "path" else ""), "object": oid,
                                 "line": haystack[:match.start()].count(b"\n") + 1,
                                 "fingerprint": hashlib.sha256(match.group()).hexdigest()[:12]})
    pushed_objects = {oid for oid, _ in pushed}
    report["published_blob_paths_scanned"] = len(pushed)
    report["blocking_findings"] = blocking
    report["history_only_findings"] = [item for item in findings if item["object"] not in pushed_objects]
    print(json.dumps(report, ensure_ascii=False, indent=2))
    return 1 if blocking or large or unexpected_authors else 0


if __name__ == "__main__":
    sys.exit(main())
