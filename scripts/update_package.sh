#!/usr/bin/env bash
set -euo pipefail

# 更新 build.gradle、settings.gradle 与 README.md 中的版本号、仓库标识和 SHA-256 校验和。
#
# 用法：
#   ./scripts/update_package.sh <version> <aar-sha256> <sources-sha256> [repo-slug]
#
# 示例：
#   ./scripts/update_package.sh 1.14.10 <64-hex-aar-sha256> <64-hex-sources-sha256> singbox-libbox/libbox-android

if [ "$#" -lt 3 ]; then
  echo "用法: $0 <version> <aar-sha256> <sources-sha256> [repo-slug]" >&2
  exit 1
fi

VERSION="${1#v}"
AAR_SHA256="$2"
SOURCES_SHA256="$3"
if [ "$SOURCES_SHA256" = "none" ]; then
  SOURCES_SHA256=""
fi
REPO_SLUG="${4:-singbox-libbox/libbox-android}"

if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
  echo "错误: 版本号格式非法: $1（示例: v1.14.10 或 1.14.10）" >&2
  exit 1
fi

if [[ ! "$AAR_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
  echo "错误: libbox.aar SHA-256 格式非法（应为 64 位小写十六进制）: $AAR_SHA256" >&2
  exit 1
fi

if [ -n "$SOURCES_SHA256" ] && [[ ! "$SOURCES_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
  echo "错误: libbox-sources.jar SHA-256 格式非法（应为 64 位小写十六进制、空字符串或 none）: $SOURCES_SHA256" >&2
  exit 1
fi

if [[ ! "$REPO_SLUG" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
  echo "错误: 仓库标识格式非法: $REPO_SLUG" >&2
  exit 1
fi

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO_OWNER="${REPO_SLUG%%/*}"
REPO_NAME="${REPO_SLUG##*/}"

REPO_ROOT="$REPO_ROOT" \
TARGET_VERSION="$VERSION" \
TARGET_AAR_SHA256="$AAR_SHA256" \
TARGET_SOURCES_SHA256="$SOURCES_SHA256" \
TARGET_REPO_SLUG="$REPO_SLUG" \
TARGET_REPO_OWNER="$REPO_OWNER" \
TARGET_REPO_NAME="$REPO_NAME" \
python3 - <<'PY'
import os
import re
from pathlib import Path

repo_root = Path(os.environ["REPO_ROOT"])
version = os.environ["TARGET_VERSION"]
aar_sha256 = os.environ["TARGET_AAR_SHA256"]
sources_sha256 = os.environ["TARGET_SOURCES_SHA256"]
repo_slug = os.environ["TARGET_REPO_SLUG"]
repo_owner = os.environ["TARGET_REPO_OWNER"]
repo_name = os.environ["TARGET_REPO_NAME"]


def replace_exact_once(content: str, pattern: str, replacement: str, label: str) -> str:
    new_content, count = re.subn(pattern, replacement, content, flags=re.MULTILINE)
    if count != 1:
        raise SystemExit(f"错误: 更新 {label} 失败（期望匹配 1 次，实际 {count} 次）")
    return new_content


# 1. Update settings.gradle
settings_path = repo_root / "settings.gradle"
settings_path.write_text(f"rootProject.name = '{repo_name}'\n", encoding="utf-8")

# 2. Update build.gradle
gradle_path = repo_root / "build.gradle"
gradle_content = gradle_path.read_text(encoding="utf-8")
gradle_content = replace_exact_once(
    gradle_content,
    r"^def repoSlug = '[^']*'$",
    f"def repoSlug = '{repo_slug}'",
    "build.gradle repoSlug",
)
gradle_content = replace_exact_once(
    gradle_content,
    r"^def artifactName = '[^']*'$",
    f"def artifactName = '{repo_name}'",
    "build.gradle artifactName",
)
gradle_content = replace_exact_once(
    gradle_content,
    r"^def aarSha256 = '[^']*'$",
    f"def aarSha256 = '{aar_sha256}'",
    "build.gradle aarSha256",
)
gradle_content = replace_exact_once(
    gradle_content,
    r"^def sourcesSha256 = '[^']*'$",
    f"def sourcesSha256 = '{sources_sha256}'",
    "build.gradle sourcesSha256",
)
gradle_content = replace_exact_once(
    gradle_content,
    r"^group = 'com\.github\.[^']*'$",
    f"group = 'com.github.{repo_owner}'",
    "build.gradle group",
)
gradle_content = replace_exact_once(
    gradle_content,
    r"^version = '[^']*'$",
    f"version = '{version}'",
    "build.gradle version",
)
gradle_path.write_text(gradle_content, encoding="utf-8")

# 3. Update README.md
readme_path = repo_root / "README.md"
if readme_path.is_file():
    readme_content = readme_path.read_text(encoding="utf-8")
    readme_content = re.sub(
        r"https://jitpack\.io/v/[^)]+\.svg",
        f"https://jitpack.io/v/{repo_slug}.svg",
        readme_content,
    )
    readme_content = re.sub(
        r"https://jitpack\.io/#[^)]+",
        f"https://jitpack.io/#{repo_slug}",
        readme_content,
    )
    readme_content = re.sub(
        r"https://github\.com/[^/]+/[^/]+/releases",
        f"https://github.com/{repo_slug}/releases",
        readme_content,
    )
    readme_content = re.sub(
        r"(?m)^- \*\*sing-box version\*\*: `v[^`]+`$",
        f"- **sing-box version**: `v{version}`",
        readme_content,
    )
    readme_content = re.sub(
        r"(?m)^- \*\*Maven / JitPack version\*\*: `[^`]+`$",
        f"- **Maven / JitPack version**: `{version}`",
        readme_content,
    )
    readme_content = re.sub(
        r'implementation\("com\.github\.[^"]+"\)',
        f'implementation("com.github.{repo_owner}:{repo_name}:{version}")',
        readme_content,
    )
    readme_content = re.sub(
        r"implementation 'com\.github\.[^']+'",
        f"implementation 'com.github.{repo_owner}:{repo_name}:{version}'",
        readme_content,
    )
    readme_content = re.sub(
        r"(gh workflow run release\.yml -f sing_box_tag=)v[^\s]+",
        rf"\g<1>v{version}",
        readme_content,
    )
    readme_content = re.sub(
        r"(\./scripts/build_android\.sh /path/to/sing-box )[^\s]+( /tmp/libbox-release)",
        rf"\g<1>{version}\g<2>",
        readme_content,
    )
    readme_path.write_text(readme_content, encoding="utf-8")
PY

echo "==> 已更新 settings.gradle、build.gradle 与 README.md (${VERSION}, ${REPO_SLUG})"
