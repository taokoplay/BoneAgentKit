#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# 普通开发只校验本地候选资料；签发检查还要求已推送的 annotated tag 精确指向 HEAD。
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --verify-release ) ]]; then
  echo "用法：bash Scripts/check-public-documentation.sh [--verify-release]" >&2
  exit 2
fi

forbidden=(
  "ParsingBook"
  "Evidence Grounder"
  "EvidenceGrounder"
  "角色 Parser"
  "数据库坐标"
  "GRDB"
  "手工字段保护"
  "业务 Task DB"
  "TaskDBManager"
  "AICharacterRecognitionTaskManager"
)

# 参数为提示、关键词和 git grep 选项；只把退出码 1 视为未命中，扫描失败不能放行。
check_absent() {
  local message="$1" token="$2" matches code
  shift 2
  if matches="$(git -C "$ROOT" grep -n -I -F -e "$token" "$@")"; then
    printf '%s：%s\n%s\n' "$message" "$token" "$matches" >&2
    status=1
  else
    code=$?
    if [[ $code -ne 1 ]]; then
      echo "文档扫描失败：$token (git grep $code)" >&2
      exit "$code"
    fi
  fi
}

status=0
for token in "${forbidden[@]}"; do
  check_absent '公开说明包含 Host 专有信息' "$token" -i -- '*.md' '*.txt' '*.json'
done

current_version="$(sed -n 's/.*public static let current = "\([^"]*\)".*/\1/p' \
  "$ROOT/Sources/BoneAgentKit/Compatibility/BoneAgentKitVersion.swift")"
if [[ -z "$current_version" ]]; then
  echo "无法读取 BoneAgentKitVersion.current" >&2
  status=1
fi

required_readme=(
  'https://github.com/taokoplay/BoneAgentKit.git'
  '.package(path: "../BoneAgentKit")'
  "exact: \"$current_version\""
  '`BoneAgentKit`'
  '`BoneAgentTools`'
  '`BoneAgentTesting`'
  '`BoneAgentLocalModels`'
  '`BoneAgentLlama`'
  'Documentation/INDEX.md'
  'AGPL-3.0-only'
)

for token in "${required_readme[@]}"; do
  if ! grep -Fq -- "$token" "$ROOT/README.md"; then
    echo "README 缺少必需内容：$token" >&2
    status=1
  fi
done

legacy_alpha9_names=(
  'BoneAgentKit('
  'BoneAgentLocalRuntime'
  'BoneAgentPersistence'
  'BoneInMemoryAgentPersistence'
  'BoneStoredRun'
  'BoneRunCheckpoint'
  'BoneAgentWorkflowStep'
  'BoneInferenceInvocationIdentity'
  'BoneInferenceDetailedStreaming'
  'BoneLlamaCompiledConstraintRuntime'
  'BoneLlamaCompiledGenerationControl'
  'BoneCapabilityVerificationIdentity'
  'BoneLlamaPromptEncoding'
  'BoneLlamaChatMLPromptEncoder'
  'BoneLlamaToolCalling'
  'BoneLlamaJSONToolCallingCodec'
  'BoneCrashTestHarness'
  'BoneLocalRuntimeAdapter'
)

for token in "${legacy_alpha9_names[@]}"; do
  check_absent '当前公开说明仍包含 Alpha.9 旧名称' "$token" -- \
      'README.md' 'Examples/*.md' 'Examples/**/*.md' 'Documentation/*.md' \
      ':!Documentation/Plans/**'
done

python3 - "$ROOT" "${1:-}" <<'PY' || status=1
import os
import re
import subprocess
import sys
from pathlib import Path
from urllib.parse import unquote

root = Path(sys.argv[1]).resolve()
# 一次读取索引中的真实路径，避免本机未跟踪文件掩盖下游缺失的文档、源码或资源。
indexed_files = set(subprocess.check_output(
    ["git", "-C", str(root), "ls-files", "-z"], text=True
).split("\0")) - {""}
# Git 只保存文件，指向目录的链接须有至少一个可交付的子文件。
indexed_dirs = {parent.as_posix() for name in indexed_files for parent in Path(name).parents}
tracked = sorted(name for name in indexed_files if name.endswith(".md"))
errors: list[str] = []
version_source = (root / "Sources/BoneAgentKit/Compatibility/BoneAgentKitVersion.swift").read_text()
version = re.search(r'public static let current = "([^"\n]+)"', version_source)
if version is None:
    errors.append("Version source missing current")
else:
    # 普通分支允许尚未签发的版本，标签必须有正式日期，并与运行时、远端提交三者一致。
    current = version.group(1)
    release = sys.argv[2] == "--verify-release"
    date_pattern = r"\d{4}-\d{2}-\d{2}" if release else r"(?:未发布|\d{4}-\d{2}-\d{2})"
    if not re.search(rf"^## \[{re.escape(current)}\] - {date_pattern}$", (root / "CHANGELOG.md").read_text(), re.M):
        errors.append(f"CHANGELOG 缺少 {current} 对应记录，签发检查不接受未发布状态")
    if release:
        if os.environ.get("GITHUB_REF_TYPE") == "tag" and os.environ.get("GITHUB_REF_NAME") != current:
            errors.append(f"触发 CI 的标签与运行时版本 {current} 不同")
        # 解引用后精确比较提交，不能把轻量标签或同名前缀当作发布证据。
        ref = f"refs/tags/{current}^{{}}"
        head = subprocess.check_output(["git", "-C", str(root), "rev-parse", "HEAD"], text=True).strip()
        remote = subprocess.run(["git", "-C", str(root), "ls-remote", "--tags", "origin", ref],
                                stdout=subprocess.PIPE, text=True)
        if remote.returncode or remote.stdout.strip() != f"{head}\t{ref}":
            errors.append(f"无法确认远端 annotated tag {current} 指向 HEAD {head}")
        if subprocess.call(["git", "-C", str(root), "diff", "--quiet", "HEAD", "--"]):
            errors.append("签发检查要求已跟踪文件与 HEAD 一致")
link_pattern = re.compile(r"(?<!!)\[[^\]]+\]\(([^)]+)\)")

for relative in tracked:
    path = root / relative
    text = path.read_text(encoding="utf-8")
    headings = []
    fenced = False
    for line_number, line in enumerate(text.splitlines(), 1):
        if line.startswith("```"):
            fenced = not fenced
            continue
        if fenced:
            continue
        match = re.match(r"^(#{1,6})\s+", line)
        if match:
            headings.append((line_number, len(match.group(1))))

    h1_count = sum(level == 1 for _, level in headings)
    if h1_count != 1:
        errors.append(f"{relative}: 需要且只能有一个一级标题，实际 {h1_count}")
    for (previous_line, previous), (line_number, current) in zip(headings, headings[1:]):
        if current > previous + 1:
            errors.append(
                f"{relative}:{line_number}: 标题从 H{previous} 跳到 H{current}"
            )

    for target in link_pattern.findall(text):
        target = target.strip().split()[0].strip("<>")
        if not target or target.startswith(("http://", "https://", "mailto:", "#")):
            continue
        file_part = unquote(target.split("#", 1)[0])
        if not file_part:
            continue
        destination = (path.parent / file_part).resolve()
        try:
            # 用仓库相对路径比对 Git 索引，不把本机绝对路径当作交付内容。
            repo_path = destination.relative_to(root).as_posix()
        except ValueError:
            errors.append(f"{relative}: 链接越出仓库：{target}")
            continue
        if not destination.exists():
            errors.append(f"{relative}: 相对链接目标不存在：{target}")
        elif repo_path not in indexed_files and repo_path not in indexed_dirs:
            errors.append(f"{relative}: 相对链接目标未纳入 Git：{target}")

if errors:
    print("\n".join(errors), file=sys.stderr)
    raise SystemExit(1)
PY

exit "$status"
