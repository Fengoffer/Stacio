#!/usr/bin/env python3
"""Verify the authoritative, committed app source and record its provenance."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys

SOURCE_PATHS = [
    "Package.swift", "Package.resolved", "Stacio", "StacioCore", "StacioAdapters",
    "StacioAgentBridge", "StacioCLI", "StacioExecutable", "Vendor", "Tests",
    "scripts", "config", "packaging", "logo/icon-legacy.icns",
    "package.json", "package-lock.json",
]


# A directory named target or .build inside a copied asset tree is still input.
def is_build_cache(path):
    return (
        path == Path("StacioCore/target")
        or (path.name == "target" and path.parts[:2] == ("StacioCore", "Vendor"))
        or (path.name == "__pycache__" and path.parts[0] in {"scripts", "Tests"})
    )


def walk_error(error):
    raise error


def git(root, *args):
    return subprocess.check_output(["git", "-C", str(root), *args], stderr=subprocess.PIPE)


def provenance(root, expected_root=None):
    root = root.resolve()
    top = Path(os.fsdecode(git(root, "rev-parse", "--show-toplevel")).strip()).resolve()
    common = Path(os.fsdecode(git(root, "rev-parse", "--path-format=absolute", "--git-common-dir")).strip()).resolve()
    if root != top or common != root / ".git" or not (root / ".git").is_dir():
        raise ValueError("Packaging requires the primary checkout; hidden/linked worktrees are recovery sources only.")
    if expected_root is not None and root != expected_root.expanduser().resolve():
        raise ValueError(f"Authoritative source is {expected_root.expanduser().resolve()}, not {root}.")
    commit = git(root, "rev-parse", "HEAD").decode().strip()
    branch = os.fsdecode(git(root, "rev-parse", "--abbrev-ref", "HEAD")).strip()
    changes = git(root, "status", "--porcelain=v1", "-z", "--untracked-files=all", "--", *SOURCE_PATHS)
    if changes:
        raise ValueError("App source has uncommitted or untracked changes. Review and commit the integrated source before packaging.")
    # Read the committed tree rather than trusting the index stat cache or its
    # assume-unchanged / skip-worktree flags. Preserve the v1 manifest hash.
    entries = {}
    for record in git(root, "ls-tree", "-rz", commit, "--", *SOURCE_PATHS).split(b"\0"):
        if record:
            metadata, name = record.split(b"\t", 1)
            entries[name] = metadata.split()
    tracked = {os.fsdecode(p) for p in entries}
    for source in SOURCE_PATHS:
        path = root / source
        if not path.is_dir() or path.is_symlink():
            if (path.exists() or path.is_symlink()) and source not in tracked:
                raise ValueError(f"Unversioned build input: {source}")
            continue
        for directory, children, names in os.walk(path, onerror=walk_error):
            parent = Path(directory).relative_to(root)
            for child in children[:]:
                relative = parent / child
                if (root / relative).is_symlink():
                    names.append(child)
                    children.remove(child)
                elif is_build_cache(relative):
                    children.remove(child)
            for name in names:
                relative = (parent / name).as_posix()
                if name != ".DS_Store" and relative not in tracked:
                    raise ValueError(f"Unversioned build input (including ignored files): {relative}")
    algorithm = git(root, "rev-parse", "--show-object-format").decode().strip()
    digest = hashlib.sha256()
    for name in sorted(entries):
        path = root / os.fsdecode(name)
        mode = path.lstat().st_mode
        if stat.S_ISLNK(mode):
            git_mode = b"120000"
            target = os.readlink(path)
            # The link itself may be tracked while its contents only exist on
            # this machine. Require a portable link to a verified file.
            try:
                destination = path.resolve(strict=True).relative_to(root)
            except (OSError, ValueError, RuntimeError) as error:
                raise ValueError(f"Invalid build input link: {path}") from error
            if os.path.isabs(target) or destination.as_posix() not in tracked:
                raise ValueError(f"Build input link must point to a committed source file: {path}")
            content = os.fsencode(target)
        elif stat.S_ISREG(mode):
            git_mode = b"100755" if mode & stat.S_IXUSR else b"100644"
            content = path.read_bytes()
        else:
            raise ValueError(f"Unsupported build input: {path}")
        blob = hashlib.new(algorithm, f"blob {len(content)}\0".encode())
        blob.update(content)
        if entries[name] != [git_mode, b"blob", blob.hexdigest().encode()]:
            raise ValueError(f"Build input differs from the committed content or mode: {path}")
        digest.update(name + b"\0" + hashlib.sha256(content).digest())
    if git(root, "rev-parse", "HEAD").decode().strip() != commit:
        raise ValueError("Source commit changed while checking the checkout.")
    return {
        "schemaVersion": 1,
        "sourceRoot": str(root),
        "commit": commit,
        "branch": branch,
        "sourceFileCount": len(entries),
        "sourceSHA256": digest.hexdigest(),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, required=True)
    parser.add_argument("--expected-root", type=Path)
    parser.add_argument("--check-manifest", type=Path)
    args = parser.parse_args()
    try:
        result = provenance(args.root, args.expected_root)
        if args.check_manifest and json.loads(args.check_manifest.read_text()) != result:
            raise ValueError("Source changed during packaging; rebuild from a single reviewed commit.")
        print(json.dumps(result, ensure_ascii=False, sort_keys=True, indent=2))
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        print(f"Source checkout verification failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
