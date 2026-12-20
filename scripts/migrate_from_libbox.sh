#!/usr/bin/env bash
set -euo pipefail

# 从 singbox-android/libbox 迁移所有已发布的 GitHub Releases 到 singbox-libbox/libbox-android。
# 支持从旧仓 Git 树（1.11.15~1.13.21）与 GitHub Releases（1.14.0+）提取 libbox.aar
# 及 libbox-sources.jar，校验 ZIP 结构与 SHA-256，按语义版本升序写入元数据、提交 main、
# 创建 Draft Release 并上传资产、打 Tag 再公开 Release（避免 JitPack 404 竞态）。

: "${GH_TOKEN:?GH_TOKEN is required}"

SOURCE_REPO="${SOURCE_REPO:-singbox-android/libbox}"
TARGET_REPO="${TARGET_REPO:-${GITHUB_REPOSITORY:-singbox-libbox/libbox-android}}"
ONLY_VERSIONS="${ONLY_VERSIONS:-}"
OVERWRITE="${OVERWRITE:-false}"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

REPO_OWNER="${TARGET_REPO%%/*}"
REPO_NAME="${TARGET_REPO##*/}"
TMP_BASE="${RUNNER_TEMP:-/tmp}/libbox-migrate"
SOURCE_GIT="${TMP_BASE}/source-libbox.git"
RELEASES_JSON="${TMP_BASE}/source-releases.json"
MIGRATED_SIZES_FILE="${TMP_BASE}/migrated-sizes.tsv"

cleanup_all() {
  rm -f "${REPO_ROOT}/libbox.aar" "${REPO_ROOT}/libbox-sources.jar"
  rm -rf "${TMP_BASE}"
}
trap cleanup_all EXIT INT TERM

rm -rf "${TMP_BASE}"
mkdir -p "${TMP_BASE}"
: > "${MIGRATED_SIZES_FILE}"

echo "==> 准备目标仓库分支 main (${TARGET_REPO})..."
git checkout -B main origin/main
git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"

echo "==> 克隆源仓库裸库: https://github.com/${SOURCE_REPO}.git ..."
GIT_LFS_SKIP_SMUDGE=1 git clone --bare "https://github.com/${SOURCE_REPO}.git" "${SOURCE_GIT}"

echo "==> 查询源仓库已发布 Releases..."
gh api --paginate "repos/${SOURCE_REPO}/releases" > "${RELEASES_JSON}"

PLAN_OUTPUT="$(
  RELEASES_JSON="${RELEASES_JSON}" ONLY_VERSIONS="${ONLY_VERSIONS}" python3 - <<'PY'
import json
import os
import re
from pathlib import Path

raw = Path(os.environ["RELEASES_JSON"]).read_text(encoding="utf-8")
# gh api --paginate outputs concatenated JSON arrays when paginated
decoder = json.JSONDecoder()
pos = 0
releases = []
n = len(raw)
while pos < n:
    while pos < n and raw[pos].isspace():
        pos += 1
    if pos >= n:
        break
    chunk, pos = decoder.raw_decode(raw, pos)
    if isinstance(chunk, list):
        releases.extend(chunk)
    else:
        releases.append(chunk)

versions = []
seen = set()
for rel in releases:
    if rel.get("draft"):
        continue
    tag = (rel.get("tag_name") or "").strip().lstrip("v")
    if not re.match(r"^\d+\.\d+\.\d+$", tag):
        raise SystemExit(f"错误: 发现非法版本号 tag: {rel.get('tag_name')!r}")
    if tag not in seen:
        seen.add(tag)
        versions.append(tag)

if not versions:
    raise SystemExit("错误: 源仓库未找到任何已发布 Release")

versions.sort(key=lambda v: tuple(int(p) for p in v.split(".")))
highest = versions[-1]

only_raw = os.environ.get("ONLY_VERSIONS", "").strip()
if only_raw:
    wanted = {t.strip().lstrip("v") for t in re.split(r"[\s,]+", only_raw) if t.strip()}
    missing = sorted(wanted - set(versions))
    if missing:
        raise SystemExit(f"错误: ONLY_VERSIONS 中包含源仓库不存在的版本: {', '.join(missing)}")
    selected = [v for v in versions if v in wanted]
else:
    selected = versions

print(f"HIGHEST={highest}")
print(f"COUNT={len(selected)}")
for v in selected:
    print(f"VER={v}")
PY
)"

HIGHEST_VERSION=""
VERSIONS=()
while IFS= read -r line; do
  case "$line" in
    HIGHEST=*) HIGHEST_VERSION="${line#HIGHEST=}" ;;
    VER=*) VERSIONS+=("${line#VER=}") ;;
  esac
done <<< "${PLAN_OUTPUT}"

TOTAL="${#VERSIONS[@]}"
echo "==> 共计划迁移 ${TOTAL} 个版本（源仓库最高版本: ${HIGHEST_VERSION}）"

MIGRATED_COUNT=0
SKIPPED_COUNT=0
SUMMARY_ROWS=()

for i in "${!VERSIONS[@]}"; do
  IDX=$((i + 1))
  V="${VERSIONS[$i]}"
  echo ""
  echo "================================================================"
  echo "[${IDX}/${TOTAL}] 处理版本 ${V}"
  echo "================================================================"

  RELEASE_STATE="$(
    gh release view "${V}" --repo "${TARGET_REPO}" --json isDraft,assets 2>/dev/null \
      | python3 -c '
import json, sys
raw = sys.stdin.read().strip()
if not raw:
    print("missing")
    raise SystemExit(0)
d = json.loads(raw)
is_draft = bool(d.get("isDraft"))
has_aar = any(a.get("name") == "libbox.aar" for a in (d.get("assets") or []))
if is_draft:
    print("draft")
elif has_aar:
    print("published_ok")
else:
    print("published_incomplete")
' || echo "missing"
  )"

  TAG_REMOTE_EXISTS=false
  if git ls-remote --exit-code --tags origin "refs/tags/${V}" >/dev/null 2>&1; then
    TAG_REMOTE_EXISTS=true
  fi

  if [ "${OVERWRITE}" != "true" ] && [ "${RELEASE_STATE}" = "published_ok" ] && [ "${TAG_REMOTE_EXISTS}" = "true" ]; then
    echo "  [SKIP] ${V} 已完整迁移（tag 与 Release 资产均存在）"
    SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
    SUMMARY_ROWS+=("| \`${V}\` | skipped | - | - |")
    continue
  fi

  if [ "${RELEASE_STATE}" = "draft" ]; then
    echo "  清理残留的 Draft Release ${V}..."
    gh release delete "${V}" --repo "${TARGET_REPO}" --yes
    RELEASE_STATE="missing"
  fi

  WORK_DIR="${TMP_BASE}/work-${V}"
  rm -rf "${WORK_DIR}"
  mkdir -p "${WORK_DIR}"

  AAR_ORIGIN=""
  if git -C "${SOURCE_GIT}" cat-file -e "${V}:libbox.aar" 2>/dev/null; then
    BLOB_SIZE="$(git -C "${SOURCE_GIT}" cat-file -s "${V}:libbox.aar")"
    if [ "${BLOB_SIZE}" -gt 1024 ]; then
      git -C "${SOURCE_GIT}" cat-file blob "${V}:libbox.aar" > "${WORK_DIR}/libbox.aar"
      AAR_ORIGIN="git-tree"
    fi
  fi

  if [ -z "${AAR_ORIGIN}" ]; then
    gh release download "${V}" --repo "${SOURCE_REPO}" -p "libbox.aar" -D "${WORK_DIR}" --clobber
    AAR_ORIGIN="github-release"
  fi

  SOURCES_ORIGIN="none"
  if git -C "${SOURCE_GIT}" cat-file -e "${V}:libbox-sources.jar" 2>/dev/null; then
    SRC_SIZE="$(git -C "${SOURCE_GIT}" cat-file -s "${V}:libbox-sources.jar")"
    if [ "${SRC_SIZE}" -gt 0 ]; then
      git -C "${SOURCE_GIT}" cat-file blob "${V}:libbox-sources.jar" > "${WORK_DIR}/libbox-sources.jar"
      SOURCES_ORIGIN="git-tree"
    fi
  fi
  if [ "${SOURCES_ORIGIN}" = "none" ]; then
    if gh release download "${V}" --repo "${SOURCE_REPO}" -p "libbox-sources.jar" -D "${WORK_DIR}" --clobber >/dev/null 2>&1; then
      SOURCES_ORIGIN="github-release"
    fi
  fi

  META_ENV="$(
    WORK_DIR="${WORK_DIR}" VERSION="${V}" python3 - <<'PY'
import hashlib
import os
import zipfile
from pathlib import Path

work_dir = Path(os.environ["WORK_DIR"])
version = os.environ["VERSION"]
aar_path = work_dir / "libbox.aar"
sources_path = work_dir / "libbox-sources.jar"

if not aar_path.is_file():
    raise SystemExit(f"错误: {version} 缺少 libbox.aar")

with zipfile.ZipFile(aar_path, "r") as zf:
    infos = {info.filename: info for info in zf.infolist()}
    for required in ("classes.jar", "AndroidManifest.xml"):
        if required not in infos:
            raise SystemExit(f"错误: {version} libbox.aar 缺少必需文件 {required}")
    abis = sorted(
        name.split("/")[1]
        for name, info in infos.items()
        if name.startswith("jni/") and name.endswith("/libbox.so") and info.file_size > 0
    )
    if not abis:
        raise SystemExit(f"错误: {version} libbox.aar 未包含任何非空 jni/*/libbox.so")

def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()

aar_sha = sha256_file(aar_path)
aar_size = aar_path.stat().st_size
(work_dir / "libbox.aar.sha256").write_text(f"{aar_sha}\n", encoding="utf-8")

sources_sha = ""
if sources_path.is_file():
    with zipfile.ZipFile(sources_path, "r") as zf:
        java_entries = [name for name in zf.namelist() if name.endswith(".java")]
        if not java_entries:
            raise SystemExit(f"错误: {version} libbox-sources.jar 未包含任何 .java 文件")
    sources_sha = sha256_file(sources_path)
    (work_dir / "libbox-sources.jar.sha256").write_text(f"{sources_sha}\n", encoding="utf-8")
elif version != "1.11.15":
    raise SystemExit(f"错误: {version} 预期应包含 libbox-sources.jar 但未找到")

print(f"AAR_SHA256={aar_sha}")
print(f"AAR_SIZE={aar_size}")
print(f"SOURCES_SHA256={sources_sha}")
print(f"ABIS_CSV={','.join(abis)}")
PY
  )"

  AAR_SHA256=""
  AAR_SIZE=""
  SOURCES_SHA256=""
  ABIS_CSV=""
  while IFS= read -r line; do
    case "$line" in
      AAR_SHA256=*) AAR_SHA256="${line#AAR_SHA256=}" ;;
      AAR_SIZE=*) AAR_SIZE="${line#AAR_SIZE=}" ;;
      SOURCES_SHA256=*) SOURCES_SHA256="${line#SOURCES_SHA256=}" ;;
      ABIS_CSV=*) ABIS_CSV="${line#ABIS_CSV=}" ;;
    esac
  done <<< "${META_ENV}"

  echo "  来源: aar=${AAR_ORIGIN} (${AAR_SIZE} bytes), sources=${SOURCES_ORIGIN}, ABIs=${ABIS_CSV}"
  ./scripts/update_package.sh "${V}" "${AAR_SHA256}" "${SOURCES_SHA256:-none}" "${TARGET_REPO}"

  if [ "${IDX}" -eq 1 ] || [ "${IDX}" -eq "${TOTAL}" ] || [ "${V}" = "1.11.15" ] || [ "${V}" = "${HIGHEST_VERSION}" ]; then
    echo "  运行本地 Gradle publishToMavenLocal 冒烟校验 (${V})..."
    LOCAL_M2="${TMP_BASE}/m2-verify-${V}"
    rm -rf "${LOCAL_M2}"
    cp "${WORK_DIR}/libbox.aar" "${REPO_ROOT}/libbox.aar"
    if [ -n "${SOURCES_SHA256}" ]; then
      cp "${WORK_DIR}/libbox-sources.jar" "${REPO_ROOT}/libbox-sources.jar"
    else
      rm -f "${REPO_ROOT}/libbox-sources.jar"
    fi
    ./gradlew publishToMavenLocal "-Dmaven.repo.local=${LOCAL_M2}" --no-daemon
    PUB_DIR="${LOCAL_M2}/com/github/${REPO_OWNER}/${REPO_NAME}/${V}"
    for f in "${REPO_NAME}-${V}.aar" "${REPO_NAME}-${V}.pom"; do
      if [ ! -f "${PUB_DIR}/${f}" ]; then
        echo "::error::Missing Maven artifact after publishToMavenLocal: ${PUB_DIR}/${f}"
        exit 1
      fi
    done
    if [ -n "${SOURCES_SHA256}" ] && [ ! -f "${PUB_DIR}/${REPO_NAME}-${V}-sources.jar" ]; then
      echo "::error::Missing sources JAR after publishToMavenLocal: ${PUB_DIR}/${REPO_NAME}-${V}-sources.jar"
      exit 1
    fi
    rm -f "${REPO_ROOT}/libbox.aar" "${REPO_ROOT}/libbox-sources.jar"
    rm -rf "${LOCAL_M2}"
  fi

  git add build.gradle settings.gradle README.md
  if ! git diff --cached --quiet; then
    git commit -m "chore(release): Libbox ${V}"
    git push origin HEAD:main
  fi
  TARGET_SHA="$(git rev-parse HEAD)"

  ABIS_FORMATTED="$(printf '%s' "${ABIS_CSV}" | sed 's/,/`, `/g')"
  NOTES_PATH="${WORK_DIR}/RELEASE_NOTES.md"
  if [ -n "${SOURCES_SHA256}" ]; then
    CHECKSUM_LINES="- \`libbox.aar\`: \`${AAR_SHA256}\`
- \`libbox-sources.jar\`: \`${SOURCES_SHA256}\`"
  else
    CHECKSUM_LINES="- \`libbox.aar\`: \`${AAR_SHA256}\`"
  fi

  cat > "${NOTES_PATH}" <<EOF
Prebuilt Android \`libbox.aar\` for [SagerNet/sing-box v${V}](https://github.com/SagerNet/sing-box/releases/tag/v${V}), migrated from [${SOURCE_REPO} ${V}](https://github.com/${SOURCE_REPO}/releases/tag/${V}).

### Supported ABIs
- \`${ABIS_FORMATTED}\`

### Gradle / JitPack
\`\`\`kotlin
dependencies {
    implementation("com.github.${REPO_OWNER}:${REPO_NAME}:${V}")
}
\`\`\`

\`\`\`groovy
dependencies {
    implementation 'com.github.${REPO_OWNER}:${REPO_NAME}:${V}'
}
\`\`\`

### Asset Checksums (SHA-256)
${CHECKSUM_LINES}
EOF

  ASSETS=(
    "${WORK_DIR}/libbox.aar"
    "${WORK_DIR}/libbox.aar.sha256"
  )
  if [ -n "${SOURCES_SHA256}" ]; then
    ASSETS+=(
      "${WORK_DIR}/libbox-sources.jar"
      "${WORK_DIR}/libbox-sources.jar.sha256"
    )
  fi

  LATEST_FLAG="--latest=false"
  if [ "${V}" = "${HIGHEST_VERSION}" ]; then
    LATEST_FLAG="--latest"
  fi

  if [ "${RELEASE_STATE}" = "published_ok" ] || [ "${RELEASE_STATE}" = "published_incomplete" ]; then
    gh release upload "${V}" "${ASSETS[@]}" --repo "${TARGET_REPO}" --clobber
    REMOTE_SIZE="$(gh release view "${V}" --repo "${TARGET_REPO}" --json assets --jq '.assets[] | select(.name == "libbox.aar") | .size')"
    if [ "${REMOTE_SIZE}" != "${AAR_SIZE}" ]; then
      echo "::error::Uploaded libbox.aar size mismatch for ${V}: GitHub=${REMOTE_SIZE}, local=${AAR_SIZE}"
      exit 1
    fi
    git tag -f -a "${V}" -m "Libbox ${V}" "${TARGET_SHA}"
    git push origin "refs/tags/${V}" --force
    gh release edit "${V}" --repo "${TARGET_REPO}" \
      --draft=false \
      "${LATEST_FLAG}" \
      --target "${TARGET_SHA}" \
      --title "Libbox ${V}" \
      --notes-file "${NOTES_PATH}"
  else
    gh release create "${V}" "${ASSETS[@]}" --repo "${TARGET_REPO}" \
      --draft \
      --target "${TARGET_SHA}" \
      --title "Libbox ${V}" \
      --notes-file "${NOTES_PATH}"
    REMOTE_SIZE="$(gh release view "${V}" --repo "${TARGET_REPO}" --json assets --jq '.assets[] | select(.name == "libbox.aar") | .size')"
    if [ "${REMOTE_SIZE}" != "${AAR_SIZE}" ]; then
      echo "::error::Uploaded draft libbox.aar size mismatch for ${V}: GitHub=${REMOTE_SIZE}, local=${AAR_SIZE}"
      exit 1
    fi
    if [ "${OVERWRITE}" = "true" ]; then
      git tag -f -a "${V}" -m "Libbox ${V}" "${TARGET_SHA}"
      git push origin "refs/tags/${V}" --force
    else
      git tag -a "${V}" -m "Libbox ${V}" "${TARGET_SHA}"
      git push origin "refs/tags/${V}"
    fi
    gh release edit "${V}" --repo "${TARGET_REPO}" \
      --draft=false \
      "${LATEST_FLAG}" \
      --target "${TARGET_SHA}"
  fi

  printf '%s\t%s\n' "${V}" "${AAR_SIZE}" >> "${MIGRATED_SIZES_FILE}"
  MIGRATED_COUNT=$((MIGRATED_COUNT + 1))
  SUMMARY_ROWS+=("| \`${V}\` | migrated | \`${AAR_SIZE}\` | \`${ABIS_CSV}\` |")

  rm -rf "${WORK_DIR}"
  sleep 2
done

rm -rf "${SOURCE_GIT}"

echo ""
echo "==> 触发并校验 JitPack 构建（1.11.15 与 ${HIGHEST_VERSION}）..."
verify_jitpack_version() {
  local ver="$1"
  local expected_size
  expected_size="$(awk -F'\t' -v v="${ver}" '$1 == v {print $2}' "${MIGRATED_SIZES_FILE}" | tail -n 1)"
  if [ -z "${expected_size}" ]; then
    echo "  跳过 JitPack 校验 ${ver}（本次未迁移该版本）"
    return 0
  fi

  local jitpack_base="https://jitpack.io/com/github/${REPO_OWNER}/${REPO_NAME}/${ver}"
  local jitpack_api="https://jitpack.io/api/builds/com.github.${REPO_OWNER}/${REPO_NAME}/${ver}"
  local jitpack_aar="${jitpack_base}/${REPO_NAME}-${ver}.aar"

  echo "  触发 JitPack 惰性构建: ${jitpack_base}/"
  curl -fsSL --max-time 60 "${jitpack_base}/" >/dev/null 2>&1 || true

  local status=""
  for attempt in $(seq 1 45); do
    local body
    body="$(curl -fsSL --max-time 60 "${jitpack_api}" 2>/dev/null || true)"
    status="$(printf '%s' "${body}" | python3 -c 'import json, sys; data = sys.stdin.read().strip(); print(json.loads(data).get("status", "") if data.startswith("{") else "")' 2>/dev/null || true)"
    if [ "${status}" = "ok" ]; then
      break
    elif [ "${status}" = "error" ]; then
      echo "::error::JitPack build failed for ${ver}. Log: ${jitpack_base}/build.log"
      exit 1
    fi
    echo "  JitPack ${ver} status (${attempt}/45): ${status:-unknown}; waiting 20s..."
    sleep 20
  done

  if [ "${status}" != "ok" ]; then
    echo "::error::Timed out waiting for JitPack build ${ver} (${jitpack_api})"
    exit 1
  fi

  local remote_len
  remote_len="$(curl -fsSLI --max-time 90 "${jitpack_aar}" | awk 'BEGIN{IGNORECASE=1} /^content-length:/ {gsub(/\r/, "", $2); val=$2} END{print val}')"
  if [ "${remote_len}" != "${expected_size}" ]; then
    echo "::error::JitPack artifact size mismatch for ${ver}: JitPack=${remote_len}, expected=${expected_size}"
    exit 1
  fi
  echo "  [OK] JitPack ${ver} verified (${remote_len} bytes)"
}

verify_jitpack_version "1.11.15"
verify_jitpack_version "${HIGHEST_VERSION}"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "## Release Migration Summary (\`${SOURCE_REPO}\` -> \`${TARGET_REPO}\`)"
    echo ""
    echo "- Total selected: \`${TOTAL}\`"
    echo "- Migrated: \`${MIGRATED_COUNT}\`"
    echo "- Skipped: \`${SKIPPED_COUNT}\`"
    echo "- Latest release: \`${HIGHEST_VERSION}\`"
    echo ""
    echo "| Version | Result | AAR Size (bytes) | ABIs |"
    echo "| --- | --- | --- | --- |"
    for row in "${SUMMARY_ROWS[@]}"; do
      echo "${row}"
    done
  } >> "${GITHUB_STEP_SUMMARY}"
fi

echo "==> 迁移全部完成！Migrated=${MIGRATED_COUNT}, Skipped=${SKIPPED_COUNT}"
