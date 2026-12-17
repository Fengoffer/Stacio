#!/usr/bin/env bash
#把本地工作分支同步到公开仓库（GitHub / Gitee）。
#
#用法：
# ./scripts/publish-snapshot.sh --dry-run #只看会做什么
# ./scripts/publish-snapshot.sh #执行
# ./scripts/publish-snapshot.sh --full #额外跑完整验证
#
#设计说明：
#发布线（release/snapshot-*）与工作分支历史不同源，用 cherry-pick
#会重复应用或冲突。真正的要求只有一条：发布线的**文件内容**必须与
#工作分支一致。所以这里直接同步树，而不是搬运提交。
#
#这保证：
# -发布线不会漏文件（比 cherry-pick可靠）
# -树一致性有强制校验，不一致就不推送
# -推送前必须通过边界检查与验证

set -euo pipefail
export GIT_NO_LAZY_FETCH=1 GIT_NO_REPLACE_OBJECTS=1

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

WORK_BRANCH="${STACIO_WORK_BRANCH:-codex/local-source-integration-20261016}"
RELEASE_BRANCH="${STACIO_RELEASE_BRANCH:-release/snapshot-0.15.3}"
DRY_RUN=0
RUN_FULL=0

for arg in "$@"; do
 case "$arg" in
 --dry-run) DRY_RUN=1 ;;
 --full) RUN_FULL=1 ;;
 *) echo "未知参数：$arg" >&2; exit 2 ;;
 esac
done

say() { printf '%s\n' "$*"; }
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

say "=== Stacio发布快照 ==="
say "工作分支：$WORK_BRANCH"
say "发布分支：$RELEASE_BRANCH"
say ""

# ----1.前置校验 ----
say "[1/5]前置校验"

CURRENT_BRANCH="$(git rev-parse --abbrev-ref HEAD)"
if [[ "$CURRENT_BRANCH" != "$WORK_BRANCH" ]]; then
 fail "当前在 ${CURRENT_BRANCH}，必须先切到 $WORK_BRANCH"
fi

[[ "$WORK_BRANCH" != "$RELEASE_BRANCH" ]] || fail "工作分支和发布分支必须独立"
WORK_COMMIT="$(git rev-parse HEAD)"
verify_work_source() {
 local changes
 changes="$(git status --porcelain=v1 --untracked-files=all)" || fail "无法读取工作区状态"
 [[ -z "$changes" ]] || fail "工作区有未提交改动，先提交再发布"
 [[ "$(git rev-parse --abbrev-ref HEAD)" == "$WORK_BRANCH" && "$(git rev-parse HEAD)" == "$WORK_COMMIT" ]] || \
  fail "工作分支或提交已变化，请重新验证"
 python3 scripts/verify-source-checkout.py --root "$ROOT_DIR" --expected-root "$HOME/Documents/Stacio" >/dev/null || \
  fail "源码目录或文件内容校验失败"
}
verify_work_source

python3 scripts/verify-public-repo-boundary.py --ref "$WORK_COMMIT" || fail "公开仓库边界检查未通过"

if [[ "$RUN_FULL" == "1" ]]; then
 say "运行完整验证（含全部测试）……"
 ./scripts/verify-all.sh --full || fail "验证未通过"
else
 say "运行快速验证……"
 ./scripts/verify-all.sh >/dev/null || fail "验证未通过"
fi
say " OK:工作区干净、边界通过、验证通过"

verify_work_source
RELEASE_REF="refs/heads/$RELEASE_BRANCH"
RELEASE_COMMIT="$(git rev-parse --verify "$RELEASE_REF^{commit}")" || \
 fail "发布分支 $RELEASE_BRANCH 不存在"
python3 scripts/verify-public-repo-boundary.py --ref "$RELEASE_COMMIT" --history || \
 fail "发布历史未通过公开仓库边界检查，请检查发布分支"
WORK_TREE="$(git rev-parse "$WORK_COMMIT^{tree}")"
RELEASE_TREE="$(git rev-parse "$RELEASE_COMMIT^{tree}")"

say ""
if [[ "$WORK_TREE" == "$RELEASE_TREE" ]]; then
 say "[2/5]发布线已与工作分支一致（树 ${WORK_TREE}），无需同步"
 SYNCED=0
else
 say "[2/5]需要同步"
 DIFF_COUNT="$(git diff --name-only "$RELEASE_COMMIT" "$WORK_COMMIT" | wc -l | tr -d ' ')"
 say "差异文件数：$DIFF_COUNT"
 WORKTREES="$(git worktree list --porcelain)" || fail "无法读取工作树列表"
 if grep -Fx "branch $RELEASE_REF" <<<"$WORKTREES" >/dev/null; then
  fail "发布分支正在其他工作树中使用"
 fi
 SYNCED=1
fi
say ""

if [[ "$DRY_RUN" == "1" ]]; then
 say "[3/5] [dry-run]将同步树并推送到 gitee与 origin"
 say ""
 say "=== dry-run结束，未做任何改动 ==="
 exit 0
fi

# 直接复用已校验的树，保留独立发布历史，不切换工作区或逐个复制文件。
if [[ "$SYNCED" == "1" ]]; then
 say "[3/5]同步树到发布分支"
 SUBJECT="$(git log -1 --format='%s' "$WORK_COMMIT")"
 SNAPSHOT="$(git commit-tree "$WORK_TREE" -p "$RELEASE_COMMIT" \
  -m "release: sync snapshot from $WORK_BRANCH" -m "同步内容：$SUBJECT")"
 git update-ref -m "release: sync snapshot" "$RELEASE_REF" "$SNAPSHOT" "$RELEASE_COMMIT" || \
  fail "发布分支已变化，已取消推送"
 RELEASE_COMMIT="$SNAPSHOT"
else
 say "[3/5]无需同步"
fi
say ""

say "[4/5]验证树一致性"
RELEASE_TREE_AFTER="$(git rev-parse "$RELEASE_COMMIT^{tree}")"
[[ "$RELEASE_TREE_AFTER" == "$WORK_TREE" ]] || fail "发布快照与工作分支文件树不一致，已取消推送"
[[ "$(git rev-parse "$RELEASE_REF")" == "$RELEASE_COMMIT" ]] || fail "发布分支已变化，已取消推送"
verify_work_source
say " OK:树一致（${RELEASE_TREE_AFTER}）"
say ""

# ----5.推送 ----
say "[5/5]推送到公开仓库"
PUSHED=0
for remote in gitee origin; do
 say "推送 $remote ……"
 if GIT_TERMINAL_PROMPT=0 git push "$remote" "$RELEASE_COMMIT:refs/heads/main"; then
 PUSHED=$((PUSHED +1))
 else
 say " WARN: ${remote} 推送失败，请检查远端后重新运行发布脚本"
 fi
done

say ""
say "当前分支：$(git rev-parse --abbrev-ref HEAD)"
if [[ "$PUSHED" -eq 2 ]]; then
 say "===完成：两个仓库都已同步 ==="
else
 say "===部分完成：$PUSHED/2 ==="
 exit 1
fi
