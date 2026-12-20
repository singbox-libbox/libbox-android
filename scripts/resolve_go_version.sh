#!/usr/bin/env bash
set -euo pipefail

# 从已检出的 SagerNet/sing-box 仓库解析官方 Android 编译所需的 Go 版本。
# 优先读取 .github/workflows/build.yml 中 build_android_library / build_android / build
# Job 指定的 actions/setup-go go-version（因为 sing-box 的 go.mod 常保留低一个次版本的
# 下限，实际依赖如 tailscale 需要官方 CI 指定的更高 Go 版本）；缺失时回退到 go.mod。
#
# 用法：
#   ./scripts/resolve_go_version.sh <sing-box-repo-path>

if [ "$#" -lt 1 ]; then
  echo "用法: $0 <sing-box-repo-path>" >&2
  exit 1
fi

if [ ! -d "$1" ]; then
  echo "错误: sing-box 仓库目录不存在: $1" >&2
  exit 1
fi

SING_BOX_REPO="$(cd "$1" && pwd)"

SING_BOX_REPO="$SING_BOX_REPO" python3 - <<'PY'
import os
import re
from pathlib import Path

repo = Path(os.environ["SING_BOX_REPO"])
build_yml = repo / ".github" / "workflows" / "build.yml"
go_mod = repo / "go.mod"


def extract_job_go_version(text: str, target_jobs=("build_android_library", "build_android", "build")) -> str:
    job_blocks: dict[str, list[str]] = {}
    in_jobs = False
    current_job = None
    for raw_line in text.splitlines():
        if re.match(r"^jobs:\s*(?:#.*)?$", raw_line):
            in_jobs = True
            current_job = None
            continue
        if not in_jobs:
            continue
        if re.match(r"^\S", raw_line):
            break
        m_job = re.match(r"^  ([A-Za-z0-9_-]+):\s*(?:#.*)?$", raw_line)
        if m_job:
            current_job = m_job.group(1)
            job_blocks[current_job] = []
            continue
        if current_job is not None:
            job_blocks[current_job].append(raw_line)

    for job_name in target_jobs:
        lines = job_blocks.get(job_name) or []
        for idx, line in enumerate(lines):
            if "actions/setup-go" in line:
                for sub in lines[idx + 1 : idx + 12]:
                    if re.match(r"^\s*-\s+", sub):
                        break
                    m_ver = re.match(r"^\s*go-version:\s*['\"]?([^'\"#\s]+)['\"]?", sub)
                    if m_ver:
                        return m_ver.group(1).strip()
    return ""


if build_yml.is_file():
    resolved = extract_job_go_version(build_yml.read_text(encoding="utf-8"))
    if resolved:
        print(resolved)
        raise SystemExit(0)

if go_mod.is_file():
    go_mod_text = go_mod.read_text(encoding="utf-8")
    m = re.search(r"(?m)^toolchain\s+go([0-9]+\.[0-9]+(?:\.[0-9]+)?)", go_mod_text)
    if m:
        print(m.group(1))
        raise SystemExit(0)
    m = re.search(r"(?m)^go\s+([0-9]+\.[0-9]+(?:\.[0-9]+)?)", go_mod_text)
    if m:
        print(m.group(1))
        raise SystemExit(0)

print("stable")
PY
