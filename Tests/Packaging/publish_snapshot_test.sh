#!/usr/bin/env bash
# Exercise real Git refspecs and retries, restricted to disposable local remotes.
set -euo pipefail
SOURCE="$(cd "$(dirname "$0")/../.." && pwd)"
FIXTURE="$(mktemp -d)"
trap 'rm -rf "$FIXTURE"' EXIT
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file
export HOME="$FIXTURE/home"
export STACIO_WORK_BRANCH=codex/test STACIO_RELEASE_BRANCH=release/test
mkdir -p "$HOME/Documents/Stacio"
cd "$HOME/Documents/Stacio"
git init -q -b "$STACIO_WORK_BRANCH"
git config user.email test@example.invalid
git config user.name Test
for remote in gitee origin; do
    git init -q --bare -b main "$FIXTURE/$remote.git"
    git remote add "$remote" "$FIXTURE/$remote.git"
done
mkdir scripts Stacio config
cp "$SOURCE"/scripts/{publish-snapshot.sh,verify-public-repo-boundary.py,verify-source-checkout.py} scripts/
cp "$SOURCE/config/public-repo-boundary.json" config/
printf '#!/bin/sh\nexit 0\n' > scripts/verify-all.sh
chmod +x scripts/verify-all.sh
echo old > obsolete
echo app > Stacio/app.swift
git add .
git commit -qm base
# An independent release history must stay independent even on a retry.
BASE="$(git commit-tree 'HEAD^{tree}' -m public)"
git branch "$STACIO_RELEASE_BRANCH" "$BASE"
git rm -q obsolete
mkdir .hidden
echo new > '.hidden/new file'
git add .hidden
git commit -qm change
WORK="$(git rev-parse HEAD)"

if HOME="$FIXTURE/other" bash scripts/publish-snapshot.sh --dry-run > "$FIXTURE/wrong-root.log" 2>&1; then
    echo "Accepted a separate clone with the same branch name" >&2
    exit 1
fi
grep -F 'Authoritative source' "$FIXTURE/wrong-root.log"
git update-index --assume-unchanged Stacio/app.swift
echo ignored > Stacio/app.swift
if bash scripts/publish-snapshot.sh --dry-run > "$FIXTURE/hidden.log" 2>&1; then
    echo "Accepted a hidden edit" >&2
    exit 1
fi
grep -F 'app.swift' "$FIXTURE/hidden.log"
echo app > Stacio/app.swift
git update-index --no-assume-unchanged Stacio/app.swift
git worktree add -q "$FIXTURE/other-checkout" "$STACIO_RELEASE_BRANCH"
if bash scripts/publish-snapshot.sh --dry-run > "$FIXTURE/occupied.log" 2>&1; then
    echo "Accepted a release branch in use by another worktree" >&2
    exit 1
fi
grep -F '发布分支正在其他工作树中使用' "$FIXTURE/occupied.log"
git worktree remove "$FIXTURE/other-checkout"
bash scripts/publish-snapshot.sh --dry-run
[[ "$(git rev-parse "$STACIO_RELEASE_BRANCH")" == "$BASE" ]]
[[ -z "$(git ls-remote gitee)" && -z "$(git ls-remote origin)" ]]

printf '#!/bin/sh\nexit 1\n' > "$FIXTURE/origin.git/hooks/pre-receive"
chmod +x "$FIXTURE/origin.git/hooks/pre-receive"
if bash scripts/publish-snapshot.sh > "$FIXTURE/partial.log" 2>&1; then
    echo "Expected a partial failure" >&2
    exit 1
fi
grep -F "1/2" "$FIXTURE/partial.log"
SNAPSHOT="$(git rev-parse "$STACIO_RELEASE_BRANCH")"
[[ "$(git rev-parse "$SNAPSHOT^")" == "$BASE" ]]
[[ "$(git rev-parse "$SNAPSHOT^{tree}")" == "$(git rev-parse "$WORK^{tree}")" ]]
[[ "$(git --git-dir="$FIXTURE/gitee.git" rev-parse main)" == "$SNAPSHOT" ]]
[[ -z "$(git ls-remote origin)" ]]
rm "$FIXTURE/origin.git/hooks/pre-receive"
bash scripts/publish-snapshot.sh
[[ "$(git rev-parse "$STACIO_RELEASE_BRANCH")" == "$SNAPSHOT" ]]
[[ "$(git rev-parse HEAD)" == "$WORK" && -z "$(git status --porcelain)" ]]
for remote in gitee origin; do
    [[ "$(git --git-dir="$FIXTURE/$remote.git" rev-parse main)" == "$SNAPSHOT" ]]
    [[ "$(git --git-dir="$FIXTURE/$remote.git" rev-list --count main)" == 2 ]]
done
