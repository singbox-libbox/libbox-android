#!/usr/bin/env bash
set -euo pipefail

# 使用官方 sing-box 仓库编译 Android 标准版 libbox.aar（minSdk 24，跳过 legacy 变体）
# 与 libbox-sources.jar，并生成 SHA-256 校验和。
#
# 用法：
#   ./scripts/build_android.sh <sing-box-repo-path> <version> [output-dir]
#
# 可选环境变量：
#   LIBBOX_PLATFORMS  指定单/多架构（例如 "android/arm64" 或 "android/arm64,android/arm"），
#                     留空时编译全 4 架构（arm64-v8a, armeabi-v7a, x86_64, x86）。
#
# 示例：
#   ./scripts/build_android.sh /path/to/sing-box 1.14.10 /tmp/libbox-release
#   LIBBOX_PLATFORMS=android/arm64 ./scripts/build_android.sh /path/to/sing-box 1.14.10 /tmp/libbox-release

if [ "$#" -lt 2 ]; then
  echo "用法: $0 <sing-box-repo-path> <version> [output-dir]" >&2
  exit 1
fi

if [ ! -d "$1" ]; then
  echo "错误: sing-box 仓库目录不存在: $1" >&2
  exit 1
fi

SING_BOX_REPO="$(cd "$1" && pwd)"
VERSION="${2#v}"
OUT_DIR_RAW="${3:-$(pwd)/dist}"

if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
  echo "错误: 版本号格式非法: $2（示例: v1.14.10 或 1.14.10）" >&2
  exit 1
fi

if [ ! -f "$SING_BOX_REPO/Makefile" ] || [ ! -f "$SING_BOX_REPO/go.mod" ]; then
  echo "错误: $SING_BOX_REPO 不是有效的 sing-box 仓库（缺少 Makefile 或 go.mod）" >&2
  exit 1
fi

# 校验 OpenJDK 17（sing-box build_libbox 强制要求 openjdk 17）
if [ -n "${JAVA_HOME:-}" ]; then
  JAVA_BIN="${JAVA_HOME}/bin/java"
else
  JAVA_BIN="java"
fi

if ! JAVA_VERSION_OUT="$("$JAVA_BIN" --version 2>&1)"; then
  echo "错误: 无法执行 Java (${JAVA_BIN})，请先安装并配置 OpenJDK 17。" >&2
  exit 1
fi
if [[ "$JAVA_VERSION_OUT" != *"openjdk 17"* ]]; then
  echo "错误: sing-box 要求 OpenJDK 17，当前检测到:" >&2
  echo "$JAVA_VERSION_OUT" >&2
  exit 1
fi

mkdir -p "$OUT_DIR_RAW"
OUT_DIR="$(cd "$OUT_DIR_RAW" && pwd)"

AAR_PATH="$OUT_DIR/libbox.aar"
SOURCES_PATH="$OUT_DIR/libbox-sources.jar"
AAR_SHA_PATH="${AAR_PATH}.sha256"
SOURCES_SHA_PATH="${SOURCES_PATH}.sha256"

if DESC_TAG="$(git -C "$SING_BOX_REPO" describe --tags 2>/dev/null)"; then
  if [ "$DESC_TAG" != "v${VERSION}" ]; then
    echo "警告: sing-box 当前 git describe 为 ${DESC_TAG}，与目标 v${VERSION} 不一致；Libbox.version() 将随 git tag 注入。" >&2
  fi
else
  echo "警告: 无法在 $SING_BOX_REPO 中执行 git describe --tags，Libbox.version() 可能退化为 unknown。" >&2
fi

MAIN_GO_PATH="$SING_BOX_REPO/cmd/internal/build_libbox/main.go"
BACKUP_MAIN_GO=""

restore_sing_box() {
  if [ -n "${BACKUP_MAIN_GO:-}" ] && [ -f "$BACKUP_MAIN_GO" ]; then
    cp "$BACKUP_MAIN_GO" "$MAIN_GO_PATH"
    rm -f "$BACKUP_MAIN_GO"
    BACKUP_MAIN_GO=""
  fi
}
trap restore_sing_box EXIT INT TERM

if [ -f "$MAIN_GO_PATH" ]; then
  BACKUP_MAIN_GO="$(mktemp)"
  cp "$MAIN_GO_PATH" "$BACKUP_MAIN_GO"
  MAIN_GO_PATH="$MAIN_GO_PATH" python3 - <<'PY'
import os
from pathlib import Path

main_go = Path(os.environ["MAIN_GO_PATH"])
content = main_go.read_text(encoding="utf-8")
marker = "func buildAndroidVariant(config AndroidBuildConfig, bindTarget string) {"
guard = '\tif strings.Contains(config.OutputName, "legacy") {\n\t\treturn\n\t}\n'

if marker in content and guard not in content:
    patched = content.replace(marker, f"{marker}\n{guard}", 1)
    main_go.write_text(patched, encoding="utf-8")
    print("==> 已临时跳过 libbox-legacy.aar 构建（构建结束后自动还原 main.go）")
else:
    print("==> 未检测到标准 buildAndroidVariant 签名，按原样执行 build_libbox 并在产出阶段仅保留 libbox.aar")
PY
fi

rm -f \
  "$SING_BOX_REPO/libbox.aar" \
  "$SING_BOX_REPO/libbox-sources.jar" \
  "$SING_BOX_REPO/libbox-legacy.aar" \
  "$SING_BOX_REPO/libbox-legacy-sources.jar" \
  "$AAR_PATH" \
  "$SOURCES_PATH" \
  "$AAR_SHA_PATH" \
  "$SOURCES_SHA_PATH"

echo "==> 开始编译 Android libbox.aar (v${VERSION})..."
(
  cd "$SING_BOX_REPO"
  # sing-box 的 FindMobile() 硬编码从 $(go env GOPATH)/bin 查找 gobind/gomobile
  unset GOBIN
  GOPATH_BIN="$(go env GOPATH)/bin"
  export PATH="$GOPATH_BIN:$PATH"

  echo "==> 安装 gomobile / gobind (make lib_install)..."
  make VERSION="${VERSION}" lib_install

  if [ -z "${LIBBOX_PLATFORMS:-}" ]; then
    echo "==> 编译全架构 Android libbox.aar (arm64-v8a / armeabi-v7a / x86_64 / x86)..."
    go run ./cmd/internal/build_libbox -target android
  else
    echo "==> 编译指定架构 Android libbox.aar (-platform ${LIBBOX_PLATFORMS})..."
    go run ./cmd/internal/build_libbox -target android -platform "$LIBBOX_PLATFORMS"
  fi
)

restore_sing_box

if [ ! -f "$SING_BOX_REPO/libbox.aar" ]; then
  echo "错误: 未找到编译产物 $SING_BOX_REPO/libbox.aar" >&2
  exit 1
fi
if [ ! -f "$SING_BOX_REPO/libbox-sources.jar" ]; then
  echo "错误: 未找到编译产物 $SING_BOX_REPO/libbox-sources.jar" >&2
  exit 1
fi

mv "$SING_BOX_REPO/libbox.aar" "$AAR_PATH"
mv "$SING_BOX_REPO/libbox-sources.jar" "$SOURCES_PATH"
rm -f "$SING_BOX_REPO/libbox-legacy.aar" "$SING_BOX_REPO/libbox-legacy-sources.jar"

echo "==> 校验产物结构并计算 SHA-256..."
AAR_PATH="$AAR_PATH" \
SOURCES_PATH="$SOURCES_PATH" \
AAR_SHA_PATH="$AAR_SHA_PATH" \
SOURCES_SHA_PATH="$SOURCES_SHA_PATH" \
LIBBOX_PLATFORMS="${LIBBOX_PLATFORMS:-}" \
python3 - <<'PY'
import hashlib
import os
import zipfile
from pathlib import Path

aar_path = Path(os.environ["AAR_PATH"])
sources_path = Path(os.environ["SOURCES_PATH"])
aar_sha_path = Path(os.environ["AAR_SHA_PATH"])
sources_sha_path = Path(os.environ["SOURCES_SHA_PATH"])
platforms_raw = os.environ.get("LIBBOX_PLATFORMS", "").strip()

arch_to_abi = {
    "arm64": "arm64-v8a",
    "arm": "armeabi-v7a",
    "amd64": "x86_64",
    "386": "x86",
}

if not platforms_raw or platforms_raw == "android":
    expected_abis = ["arm64-v8a", "armeabi-v7a", "x86_64", "x86"]
else:
    expected_abis = []
    for item in platforms_raw.split(","):
        token = item.strip()
        if not token:
            continue
        if token == "android":
            expected_abis = ["arm64-v8a", "armeabi-v7a", "x86_64", "x86"]
            break
        arch = token.removeprefix("android/")
        if arch not in arch_to_abi:
            raise SystemExit(f"错误: 不支持的 Android 平台标识: {token}")
        abi = arch_to_abi[arch]
        if abi not in expected_abis:
            expected_abis.append(abi)

with zipfile.ZipFile(aar_path, "r") as zf:
    infos = {info.filename: info for info in zf.infolist()}
    for required in ("classes.jar", "AndroidManifest.xml"):
        if required not in infos:
            raise SystemExit(f"错误: {aar_path.name} 缺少必需文件 {required}")
    for abi in expected_abis:
        so_entry = f"jni/{abi}/libbox.so"
        if so_entry not in infos or infos[so_entry].file_size <= 0:
            raise SystemExit(f"错误: {aar_path.name} 缺少或为空的 JNI 库: {so_entry}")

with zipfile.ZipFile(sources_path, "r") as zf:
    java_entries = [name for name in zf.namelist() if name.endswith(".java")]
    if not java_entries:
        raise SystemExit(f"错误: {sources_path.name} 未包含任何 .java 源码文件")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


aar_sha = sha256_file(aar_path)
sources_sha = sha256_file(sources_path)
aar_sha_path.write_text(f"{aar_sha}\n", encoding="utf-8")
sources_sha_path.write_text(f"{sources_sha}\n", encoding="utf-8")

print("==> 构建完成：")
print(f"    AAR: {aar_path} ({aar_path.stat().st_size} bytes)")
print(f"    AAR SHA-256: {aar_sha}")
print(f"    Sources JAR: {sources_path} ({sources_path.stat().st_size} bytes)")
print(f"    Sources SHA-256: {sources_sha}")
print(f"    Verified ABIs: {', '.join(expected_abis)}")
PY
