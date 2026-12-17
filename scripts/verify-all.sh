#!/usr/bin/env bash
#本地一键验证：把分散的检查串成一条命令。
#
#用法：
# ./scripts/verify-all.sh #快速验证（约1-2分钟）
# ./scripts/verify-all.sh --full #含 Swift、Rust 和发布流程模拟测试，约10分钟
#
#为什么需要这个脚本：
# GitHub托管的 runner无法构建本仓库（需要 Xcode27/SDK26+），
#自托管 runner又受网络限制，所以构建验证放在本地。
#这个脚本把"该验什么"固化下来，不需要记一堆命令。
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

MODE="${1:-quick}"
FAILURES=0
CHECKS=0

pass() {
    CHECKS=$((CHECKS +1))
    printf " [PASS] %s\n" "$1"
}

fail() {
    CHECKS=$((CHECKS +1))
    FAILURES=$((FAILURES +1))
    printf " [FAIL] %s\n" "$1"
}

run_check() {
    local label="$1"
    shift
    if "$@" >/tmp/stacio-verify-step.log 2>&1; then
        pass "$label"
    else
        fail "$label"
        tail -20 /tmp/stacio-verify-step.log | sed "s/^/ /"
    fi
}

# XCTest can abort in XCTSwiftErrorObservation when V2 bridge cases share a
# process. Give each one a fresh runner, serially, and account for both groups.
verify_swift_tests() (
    export DYLD_LIBRARY_PATH="$ROOT_DIR/StacioCore/target/debug"
    local suite='StacioAppTests.V2CoreLoopBehaviorTests/'
    local filter="^${suite//./[.]}"
    local swift_tests=(swift test --build-system native --disable-automatic-resolution)
    local work
    work="$(mktemp -d)" || exit 1
    trap 'rm -rf "$work"' EXIT
    "${swift_tests[@]}" --skip "$filter" 2>&1 | tee "$work/main.log" || exit 1
    "${swift_tests[@]}" --skip-build list >"$work/tests" || exit 1
    "${swift_tests[@]}" --skip-build --parallel --num-workers 1 --filter "$filter" \
        --xunit-output "$work/isolated.xml" || exit 1
    python3 - "$work" "$suite" <<'PY'
from collections import Counter
from pathlib import Path
import re
import sys
import xml.etree.ElementTree as ET

work, suite = Path(sys.argv[1]), sys.argv[2]
tests = (work / "tests").read_text().splitlines()
expected = Counter(name for name in tests if name.startswith(suite))
cases = ET.parse(work / "isolated.xml").findall(".//testcase")
actual = Counter(case.attrib["classname"] + "/" + case.attrib["name"] for case in cases)
if not expected or expected != actual or any(child.tag in {"skipped", "failure", "error"} for case in cases for child in case):
    sys.exit("Isolated XCTest results do not cover the full V2 bridge suite")
log = (work / "main.log").read_text(errors="replace")
summary = re.findall(r"Executed (\d+) tests?, with (?:(\d+) tests? skipped and )?0 failures?", log)
if not summary or int(summary[-1][0]) + len(cases) != len(tests):
    sys.exit("XCTest case count differs from the discovered test list")
print(f"Executed {len(tests)} tests, with {int(summary[-1][1] or 0)} tests skipped and 0 failures ({len(cases)} isolated)")
PY
)

echo "=========================================="
echo " Stacio验证 ($MODE)"
echo "=========================================="
echo

echo "[1/6]公开仓库边界"
run_check "边界：无内部文档/截图/竞品分析" \
    python3 scripts/verify-public-repo-boundary.py
echo

echo "[2/6]资源清单一致性"
run_check "Package.swift与清单一致" \
    python3 scripts/bundle_resources.py --check-package-swift Package.swift
run_check "package-app.sh拷贝片段与清单一致" \
    python3 scripts/bundle_resources.py --check-package-block scripts/package-app.sh
echo

echo "[3/6]版本号"
run_check "版本可从 config/release.json读取" \
    ./scripts/print-version.sh
echo

echo "[4/6]脚本语法"
run_check "shell语法" \
    bash -c 'for s in scripts/*.sh Tests/Packaging/*.sh; do bash -n "$s" || exit 1; done'
run_check "python编译" \
    python3 -m py_compile scripts/bundle_resources.py scripts/verify-bundle-contents.py scripts/verify-public-repo-boundary.py
echo

echo "[5/6]打包流程"
run_check "Mach-O 最低系统版本及符号表" python3 Tests/Packaging/verify_macos_sdk_test.py
run_check "打包测试（含产物内容校验+符号一致性）" \
    bash Tests/Packaging/package_app_test.sh
run_check "磁盘映像流程模拟" bash Tests/Packaging/package_dmg_test.sh
echo

echo "[6/6]测试套件"
run_check "源码检出与隐藏改动" python3 Tests/Packaging/verify_source_checkout_test.py
run_check "公开快照与暂存区检查" python3 Tests/Packaging/verify_public_repo_boundary_test.py
run_check "发布快照文件树及重试" bash Tests/Packaging/publish_snapshot_test.sh
if [ "$MODE" = "--full" ]; then
    run_check "授权证书界面资源" bash Tests/Packaging/license_certificate_resources_test.sh
    run_check "发布检查模拟（开发者签名和临时签名）" bash Tests/Packaging/release_readiness_test.sh
    echo "运行完整 Swift测试（约6分钟）..."
    if verify_swift_tests >/tmp/stacio-verify-swift.log 2>&1; then
        SUMMARY=$(grep -oE "Executed [0-9]+ tests,.*" /tmp/stacio-verify-swift.log | tail -1)
        pass "Swift测试：$SUMMARY"
    else
        fail "Swift测试"
        grep -E "Test Case.*failed|error:|unexpected signal" /tmp/stacio-verify-swift.log | tail -10 | sed "s/^/ /"
        tail -8 /tmp/stacio-verify-swift.log | sed "s/^/ /"
    fi
    echo "运行 Rust测试..."
    if cargo test --manifest-path StacioCore/Cargo.toml --lib >/tmp/stacio-verify-rust.log 2>&1; then
        SUMMARY=$(grep -oE "test result: ok\. [0-9]+ passed.*" /tmp/stacio-verify-rust.log | tail -1)
        pass "Rust测试：$SUMMARY"
    elif grep -qE "failed to download|spurious network error|Timeout was reached" /tmp/stacio-verify-rust.log; then
        #依赖下载失败属于环境问题，不是代码失败
        printf " [SKIP] Rust测试：依赖下载失败（网络问题，非代码问题）\n"
        printf "首次运行需联网下载依赖，可稍后重试\n"
    else
        fail "Rust测试"
        tail -15 /tmp/stacio-verify-rust.log | sed "s/^/ /"
    fi
else
    echo "可用 --full 运行证书资源、发布检查模拟以及 Swift 和 Rust 全量测试"
fi
echo

echo "=========================================="
if [ "$FAILURES" -eq 0 ]; then
    echo "结果：全部通过（${CHECKS}项检查）"
    echo "=========================================="
    exit 0
else
    echo "结果：${FAILURES}项失败 /共 ${CHECKS}项"
    echo "=========================================="
    exit 1
fi
