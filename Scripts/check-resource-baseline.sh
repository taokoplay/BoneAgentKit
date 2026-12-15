#!/usr/bin/env bash
# 用法：bash Scripts/check-resource-baseline.sh；仅本地合成数据，不读取凭据或访问网络。
# macOS / Xcode SwiftPM 基线；每项使用新的 XCTest 进程，RSS 包含运行器、夹具与断言。
set -euo pipefail
cd "$(dirname "$0")/.."
exec python3 - <<'PY'
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

# 固定磁盘保护线：启动至少 8 GiB，构建和测量期间任一卷低于 3 GiB 立即停止。
GIB = 1024 ** 3
ROOT = Path.cwd()
REPORT = Path(tempfile.mkdtemp(prefix="bone-resource-baseline-"))
WORK = REPORT / "payload"
LOCK = ROOT / ".build" / "resource-baseline.lock"
ACTIVE = None


def free_bytes(path):
    """输入目录；用 df 返回所在卷的可用字节数，失败时拒绝开跑。"""
    output = subprocess.check_output(["df", "-k", str(path)], text=True)
    return int(output.strip().splitlines()[-1].split()[3]) * 1024


def guard_space(minimum):
    """输入最低余量；检查构建卷和临时卷，空间不足抛错并交由 finally 清理。"""
    for path in (ROOT, REPORT):
        available = free_bytes(path)
        if available < minimum:
            raise RuntimeError(f"disk guard: {path}: {available} bytes free < {minimum}")


def stop_active():
    """无输入；仅终止本脚本创建的进程组，避免影响其他工作。"""
    if ACTIVE is not None and ACTIVE.poll() is None:
        os.killpg(ACTIVE.pid, signal.SIGKILL)
        ACTIVE.wait()


def run(label, command, measured=False):
    """输入标签与命令；监控磁盘、保留日志并返回进程指标，非零退出立即传播。"""
    global ACTIVE
    guard_space(3 * GIB)
    log = REPORT / f"{label}.log"
    environment = os.environ.copy()
    environment["BONE_RESOURCE_BASELINE"] = "1"
    environment["BONE_BASELINE_WORKDIR"] = str(WORK)
    started = time.monotonic()
    print(f"running {label}; log={log}", flush=True)
    with log.open("w") as output:
        ACTIVE = subprocess.Popen(["/usr/bin/time", "-l", *command], cwd=ROOT, env=environment,
                                  stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            while ACTIVE.poll() is None:
                guard_space(3 * GIB)
                # 运行保护而非性能断言：挂起超过 20 分钟退出 124，日志明确标记。
                if time.monotonic() - started > 1200:
                    stop_active()
                    raise TimeoutError(f"{label}: operational watchdog exceeded 1200s")
                time.sleep(0.25)
        except BaseException:
            stop_active()
            raise
    status = ACTIVE.returncode
    text = log.read_text()
    if status != 0:
        print(text[-12000:], file=sys.stderr)
        raise SystemExit(status if status > 0 else 128 - status)
    result = {"case": label, "exit_code": status, "process_wall_seconds": time.monotonic() - started}
    if measured:
        metrics = [json.loads(line.split("BASELINE_METRIC ", 1)[1]) for line in text.splitlines() if "BASELINE_METRIC " in line]
        rss = re.search(r"(\d+)\s+maximum resident set size", text)
        if len(metrics) != 1 or metrics[0]["case"] != label or rss is None:
            raise RuntimeError(f"{label}: missing metrics or RSS; see {log}")
        if "Executed 1 test" not in text or "0 failures" not in text:
            raise RuntimeError(f"{label}: expected one passing XCTest; see {log}")
        result.update(metrics[0])
        result["peak_rss_bytes"] = int(rss.group(1))
        print(json.dumps(result, sort_keys=True), flush=True)
    return result


try:
    if sys.platform != "darwin":
        raise RuntimeError("This baseline requires macOS /usr/bin/time -l (RSS unit: bytes)")
    guard_space(8 * GIB)
    LOCK.parent.mkdir(exist_ok=True)
    try:
        LOCK.mkdir()
    except FileExistsError:
        raise RuntimeError(f"baseline already owns build lock: {LOCK}")
    try:
        WORK.mkdir()
        # 单次构建后直接运行测试二进制；禁止自动依赖解析，进程测量不包含构建。
        run("build", ["swift", "build", "--build-tests", "--disable-automatic-resolution", "--jobs", "4"])
        # 本机 SwiftPM 的 Xcode 后端按 target 生成 bundle；兼容 native 合并运行器。
        combined = ROOT / ".build" / "debug" / "BoneAgentKitPackageTests.xctest"
        cases = [
            ("file-resource", "BoneAgentToolsTests.FileResourceBaselineTests/testSynthetic100MiBImportAndPaging"),
            ("agent-session", "BoneAgentKitTests.AgentSessionBaselineTests/testLongSessionsAndStartedCancellation"),
        ]
        results = []
        for label, selector in cases:
            target = selector.split(".", 1)[0]
            bundle = ROOT / ".build" / "debug" / f"{target}.xctest"
            if not bundle.is_dir():
                if not combined.is_dir():
                    raise RuntimeError(f"missing XCTest products: {bundle}, {combined}")
                bundle = combined
            command = ["xcrun", "xctest", "-XCTest", selector, str(bundle)]
            results.append(run(label, command, measured=True))
        (REPORT / "summary.json").write_text(json.dumps({"results": results}, indent=2) + "\n")
        print(f"baseline passed; summary={REPORT / 'summary.json'}", flush=True)
    finally:
        stop_active()
        shutil.rmtree(WORK, ignore_errors=True)
        LOCK.rmdir()
except TimeoutError as error:
    print(str(error), file=sys.stderr)
    sys.exit(124)
except (RuntimeError, OSError, subprocess.SubprocessError) as error:
    print(str(error), file=sys.stderr)
    sys.exit(1)
PY
