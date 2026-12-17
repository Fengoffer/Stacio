#!/usr/bin/env python3
"""守住公开仓库边界：竞品分析、内部文档、内部截图、后台与官网源码不得进入公开仓库。

用法：
  # 检查当前 HEAD 的树（默认）
  python3 scripts/verify-public-repo-boundary.py

  # 检查指定提交/分支
  python3 scripts/verify-public-repo-boundary.py --ref origin/main

  # 检查暂存区（提交前）
  python3 scripts/verify-public-repo-boundary.py --staged

  # 扫描全部历史（用于判断是否需要重写历史，较慢）
  python3 scripts/verify-public-repo-boundary.py --history

  # 只扫密钥特征，不看路径
  python3 scripts/verify-public-repo-boundary.py --secrets-only

退出码：0 未越界；1 发现越界或密钥特征。
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from pathlib import Path

DEFAULT_CONFIG = Path("config/public-repo-boundary.json")


def git(*args: str, allow_no_match: bool = False) -> str:
    result = subprocess.run(
        ["git", *args], capture_output=True, check=False
    )
    if result.returncode != 0 and not (allow_no_match and result.returncode == 1 and not result.stderr):
        raise SystemExit(f"git {' '.join(args)} 失败：{os.fsdecode(result.stderr).strip()}")
    return os.fsdecode(result.stdout)


def load_config(path: Path) -> dict:
    with path.open("r", encoding="utf-8") as stream:
        config = json.load(stream)
    if config.get("schemaVersion") != 1:
        raise SystemExit("不支持的配置版本")
    return config


def exception_allowed(path: str, exceptions: list[dict]) -> str | None:
    for entry in exceptions:
        prefix = entry.get("path", "")
        if prefix and path.startswith(prefix):
            return entry.get("reason", "")
    return None


def path_violations(paths: list[str], config: dict) -> list[tuple[str, str]]:
    """返回 (违规路径, 命中的禁用前缀) 列表。"""
    forbidden = config.get("forbiddenPaths", [])
    exceptions = config.get("allowedExceptions", [])
    hits: list[tuple[str, str]] = []
    for path in paths:
        if exception_allowed(path, exceptions):
            continue
        for prefix in forbidden:
            if path == prefix.rstrip("/") or path.startswith(prefix):
                hits.append((path, prefix))
                break
    return hits


def git_paths(*args: str) -> list[str]:
    # Git quotes non-ASCII names in line-oriented output, including forbidden
    # directory prefixes. NUL separators preserve literal tabs and newlines too.
    return [path for path in git(*args).split("\0") if path]


def secret_violations(ref: str, config: dict, staged: bool, history: bool) -> list[str]:
    patterns = config.get("secretPatterns", [])
    if not patterns:
        return []
    allowlist = [entry["path"] for entry in config.get("secretAllowlist", []) if entry.get("path")]
    # Print only matching paths. Do not send the matched credentials to CI logs.
    args = ["grep", "-I", "-l", "-z", "-E"]
    for pattern in patterns:
        args.extend(["-e", pattern])
    revisions = git("rev-list", ref).splitlines() if history else ["--cached" if staged else ref]
    hits = set()
    for start in range(0, len(revisions), 32):
        matches = git(*args, *revisions[start:start + 32], "--", ".", allow_no_match=True)
        for match in matches.split("\0"):
            if not match:
                continue
            path = match if staged else match.partition(":")[2]
            if not any(path == entry or (entry.endswith("/") and path.startswith(entry)) for entry in allowlist):
                hits.add(path)
    return sorted(hits)


def report(title: str, items: list[str]) -> None:
    print(f"{title}：{len(items)} 项")
    for item in items[:50]:
        print(f"  - {item}")
    if len(items) > 50:
        print(f"  …… 另有 {len(items) - 50} 项未显示")


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", type=Path, default=DEFAULT_CONFIG)
    parser.add_argument("--ref", default="HEAD", help="要检查的提交或分支（默认 HEAD）")
    parser.add_argument("--staged", action="store_true", help="检查暂存区")
    parser.add_argument("--history", action="store_true", help="扫描全部历史（较慢）")
    parser.add_argument("--secrets-only", action="store_true", help="只扫描密钥特征")
    parser.add_argument("--skip-secrets", action="store_true", help="跳过密钥扫描")
    args = parser.parse_args(argv)

    if args.history and args.staged:
        parser.error("--history 与 --staged 不能同时使用")
    config = load_config(args.config)
    ref = "" if args.staged else git("rev-parse", "--verify", "--end-of-options", args.ref + "^{commit}").strip()
    label = "暂存区" if args.staged else args.ref
    failed = False

    if not args.secrets_only:
        if args.history:
            # 只扫指定引用的历史：本仓库对 GitHub 是 partial clone，
            # --all / --branches 可能触发联网补对象而失败。
            paths = sorted(set(git_paths("log", "--root", "-m", "--no-renames", "--name-only", "-z", "--pretty=format:", ref)))
            hits = path_violations(paths, config)
            if hits:
                failed = True
                print("=== 历史中的越界路径 ===")
                report("唯一路径", [f"{path}  (命中: {prefix})" for path, prefix in hits])
                print("\n注意：只要这些路径出现在历史中，推送整段历史就会把它们带上去。")
        else:
            paths = (git_paths("diff", "--cached", "--name-only", "-z", "--diff-filter=ACMRT")
                     if args.staged else git_paths("ls-tree", "-r", "-z", "--name-only", ref))
            hits = path_violations(paths, config)
            if hits:
                failed = True
                print(f"=== {label} 中越界 {len(hits)} 项 ===")
                for path, prefix in hits[:50]:
                    print(f"  - {path}  (命中: {prefix})")
            else:
                print(f"OK: {label} 未发现越界路径（检查 {len(paths)} 个文件）")

    if not args.skip_secrets and not (args.history and failed):
        secrets = secret_violations(ref, config, args.staged, args.history)
        if secrets:
            failed = True
            print(f"=== 疑似密钥特征 {len(secrets)} 项 ===")
            for path in secrets[:20]:
                print(f"  - {path}")
        else:
            scope = "及其历史" if args.history else ""
            print(f"OK: {label}{scope} 未发现密钥特征")

    if failed:
        print("\n拒绝推送：内容超出公开仓库边界。请先移出这些文件或修正 .gitignore。")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
