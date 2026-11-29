#!/usr/bin/env python3
"""Clone or refresh the untracked thirdparty/ trees from repos.manifest.json.

Existing checkouts are left in place when their HEAD already matches the pin.
A dirty worktree is never reset.
"""

import argparse
import json
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / "repos.manifest.json"


def git(repo, *args, check=True):
    result = subprocess.run(
        ["git", "-C", str(repo), *args],
        text=True,
        capture_output=True,
    )
    if check and result.returncode != 0:
        sys.stderr.write(result.stderr or result.stdout)
        raise SystemExit(f"git {' '.join(args)} failed in {repo}")
    return result


def head(repo):
    result = git(repo, "rev-parse", "HEAD")
    return result.stdout.strip()


def dirty(repo):
    result = git(repo, "status", "--porcelain")
    return bool(result.stdout.strip())


def fetch_pin(repo, entry):
    cmd = ["fetch", f"--depth={entry.get('depth', 1)}"]
    if entry.get("filter"):
        cmd.append(f"--filter={entry['filter']}")
    cmd.extend(["origin", entry["commit"]])
    git(repo, *cmd)


def apply_sparse(repo, paths):
    git(repo, "sparse-checkout", "set", "--cone", *paths)


def clone_new(path, entry):
    path.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["git", "init", "-q", str(path)], check=True)
    git(path, "remote", "add", "origin", entry["url"])
    if entry.get("sparse"):
        git(path, "sparse-checkout", "init", "--cone")
        apply_sparse(path, entry["sparse"])
    fetch_pin(path, entry)
    git(path, "checkout", "--detach", entry["commit"])
    if entry.get("lfs"):
        if shutil.which("git-lfs"):
            git(path, "lfs", "install", "--local")
            git(path, "lfs", "pull")
        else:
            print(f"  warning: {path} uses Git LFS and git-lfs is not installed")


def sync_one(entry):
    path = ROOT / entry["path"]
    commit = entry["commit"]
    if not path.exists():
        print(f"clone {entry['path']}")
        clone_new(path, entry)
        return
    if not (path / ".git").exists():
        raise SystemExit(f"{path} exists and is not a git checkout")
    current = head(path)
    if current == commit:
        note = ", dirty worktree left as-is" if dirty(path) else ""
        print(f"ok    {entry['path']}{note}")
        return
    if dirty(path):
        raise SystemExit(
            f"{path} is dirty and HEAD {current} is not the pin {commit}"
        )
    print(f"fetch {entry['path']}")
    fetch_pin(path, entry)
    if entry.get("sparse"):
        apply_sparse(path, entry["sparse"])
    git(path, "checkout", "--detach", commit)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "path",
        nargs="?",
        help="sync only this thirdparty/ path (as listed in the manifest)",
    )
    args = parser.parse_args()
    data = json.loads(MANIFEST.read_text())
    entries = data["repos"]
    if args.path:
        entries = [e for e in entries if e["path"] == args.path]
        if not entries:
            raise SystemExit(f"{args.path} is not in {MANIFEST.name}")
    for entry in entries:
        sync_one(entry)


if __name__ == "__main__":
    main()
