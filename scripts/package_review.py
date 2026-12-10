"""Package a clean committed snapshot plus the history of that one commit; exclude untracked data.

The snapshot commit is resolved once (HEAD) and used for the source files, the history bundle and the manifest.
The bundle holds only that commit and its ancestors under the single ref HEAD: other local branches, tags and
stashes are never included, and the bundle's refs are checked before the ZIP is written. The manifest names the
verification evidence and says whether it was recorded for this exact commit; nothing is assumed from older runs.
"""
import argparse
import datetime
import hashlib
import io
import json
from pathlib import Path
import subprocess
import zipfile

ROOT = Path(__file__).resolve().parents[1]
VERIFICATION_REPORT = "validation/github-actions/summary.json"


def git(repo, *arguments):
    return subprocess.run(["git", *arguments], cwd=repo, check=True, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE).stdout


def verification(repo, revision):
    """The verification report as stored in the snapshot commit, and whether it was recorded for that commit."""
    try:
        report = json.loads(git(repo, "show", f"{revision}:{VERIFICATION_REPORT}"))
    except (subprocess.CalledProcessError, ValueError):
        return {"report": None, "verified_commit": None, "matches_packaged_commit": False,
                "notice": "No verification report in this commit. Read STATUS.md; nothing here is verified."}
    verified = (report.get("verified_success") or {}).get("commit") if isinstance(report, dict) else None
    matches = bool(verified) and verified == revision
    notice = ("The report's verified run used this exact commit." if matches else
              "The report's verified run used a different commit; it is not evidence for this snapshot. "
              "Read STATUS.md for the runs that apply, and treat Apple SDK and device validation as incomplete "
              "unless a run for this commit says otherwise.")
    return {"report": VERIFICATION_REPORT, "verified_commit": verified, "matches_packaged_commit": matches,
            "notice": notice}


def build(repo, destination, base=None):
    repo = Path(repo).resolve()
    if git(repo, "status", "--porcelain").strip():
        raise ValueError("commit the working tree before creating a review snapshot")
    revision = git(repo, "rev-parse", "--verify", "HEAD^{commit}").decode().strip()
    base_commit = None
    if base:
        try:
            base_commit = git(repo, "rev-parse", "--verify", base + "^{commit}").decode().strip()
        except subprocess.CalledProcessError:
            raise ValueError(f"base {base} is not a commit") from None
        if subprocess.run(["git", "merge-base", "--is-ancestor", base_commit, revision], cwd=repo).returncode != 0:
            raise ValueError(f"base {base} is not an ancestor of the snapshot commit")
    destination.parent.mkdir(parents=True, exist_ok=True)
    history = repo / "artifacts" / "review-build" / (revision + ".bundle")
    history.parent.mkdir(parents=True, exist_ok=True)
    # Only HEAD: never --all, which would add every local branch, tag and their history.
    git(repo, "bundle", "create", str(history), "HEAD")
    git(repo, "bundle", "verify", str(history))
    heads = git(repo, "bundle", "list-heads", str(history)).decode().split()
    if heads != [revision, "HEAD"]:
        raise RuntimeError("history bundle refs are not exactly the snapshot commit: %s" % " ".join(heads))
    if git(repo, "rev-parse", "HEAD").decode().strip() != revision:
        raise RuntimeError("HEAD moved while packaging; nothing written")
    hashes = {}
    archive = zipfile.ZipFile(io.BytesIO(git(repo, "archive", "--format=zip", revision)))
    with archive, zipfile.ZipFile(destination, "w", zipfile.ZIP_DEFLATED) as output:
        for item in archive.infolist():
            if item.is_dir():
                continue
            data = archive.read(item)
            output.writestr(item.filename, data)
            hashes[item.filename] = hashlib.sha256(data).hexdigest()
        bundle_bytes = history.read_bytes()
        output.writestr("AIUtility-history.bundle", bundle_bytes)
        manifest = {
            "commit": revision,
            "base_commit": base_commit,
            "history_refs": {"HEAD": revision},
            "packaged_at_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
            "source_file_count": len(hashes),
            "file_sha256": hashes,
            "history_sha256": hashlib.sha256(bundle_bytes).hexdigest(),
            "verification": verification(repo, revision),
        }
        output.writestr("REVIEW_MANIFEST.json", json.dumps(manifest, ensure_ascii=False, indent=2) + "\n")
    with zipfile.ZipFile(destination) as check:
        if check.testzip() is not None:
            raise RuntimeError("ZIP integrity check failed")
    checksum = hashlib.sha256(destination.read_bytes()).hexdigest()
    destination.with_suffix(".zip.sha256").write_text(checksum + "  " + destination.name + "\n", encoding="ascii")
    return {"zip": str(destination), "commit": revision, "source_files": len(hashes),
            "bytes": destination.stat().st_size, "sha256": checksum}


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", default="review/AIUtility-round2-review.zip")
    parser.add_argument("--base", help="optional earlier commit the review compares against (recorded if it is an ancestor)")
    parser.add_argument("--repo", default=str(ROOT), help=argparse.SUPPRESS)
    args = parser.parse_args(argv)
    repo = Path(args.repo).resolve()
    destination = (repo / args.output).resolve()
    if not destination.is_relative_to(repo):
        parser.error("output must stay within the repository")
    try:
        result = build(repo, destination, args.base)
    except ValueError as error:
        parser.error(str(error))
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
