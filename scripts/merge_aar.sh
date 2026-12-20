#!/usr/bin/env bash
set -euo pipefail

# 合并多个单架构 libbox.aar 为全架构 libbox.aar，校验必需 ABI 与清单文件，并生成 SHA-256。
# 优先调用 sing-box 仓库内置的 cmd/internal/merge_aar；若目标 tag 无此工具（< v1.13.15）
# 或显式指定 --builtin-only，则使用内置 Python 合并器（语义与官方 merge_aar 一致）。
#
# 用法：
#   ./scripts/merge_aar.sh [--builtin-only] <sing-box-repo-path> <output-dir> <aar-1> [<aar-2> ...]
#
# 可选环境变量：
#   EXPECTED_ABIS  逗号分隔的期望 ABI 列表，默认 "arm64-v8a,armeabi-v7a,x86_64,x86"

BUILTIN_ONLY=false
if [ "${1:-}" = "--builtin-only" ]; then
  BUILTIN_ONLY=true
  shift
fi

if [ "$#" -lt 3 ]; then
  echo "用法: $0 [--builtin-only] <sing-box-repo-path> <output-dir> <aar-1> [<aar-2> ...]" >&2
  exit 1
fi

SING_BOX_REPO_RAW="$1"
OUT_DIR_RAW="$2"
shift 2

if [ ! -d "$SING_BOX_REPO_RAW" ]; then
  echo "错误: sing-box 仓库目录不存在: $SING_BOX_REPO_RAW" >&2
  exit 1
fi

SING_BOX_REPO="$(cd "$SING_BOX_REPO_RAW" && pwd)"
mkdir -p "$OUT_DIR_RAW"
OUT_DIR="$(cd "$OUT_DIR_RAW" && pwd)"

INPUT_AARS=()
for aar in "$@"; do
  if [ ! -f "$aar" ]; then
    echo "错误: 输入 AAR 不存在: $aar" >&2
    exit 1
  fi
  INPUT_AARS+=("$(cd "$(dirname "$aar")" && pwd)/$(basename "$aar")")
done

MERGED_AAR="$OUT_DIR/libbox.aar"
MERGED_SHA="${MERGED_AAR}.sha256"
rm -f "$MERGED_AAR" "$MERGED_SHA"

if [ "$BUILTIN_ONLY" = "false" ] && [ -f "$SING_BOX_REPO/cmd/internal/merge_aar/main.go" ]; then
  echo "==> 使用 sing-box 官方 cmd/internal/merge_aar 合并 ${#INPUT_AARS[@]} 个架构 AAR..."
  (
    cd "$SING_BOX_REPO"
    go run ./cmd/internal/merge_aar -output "$MERGED_AAR" "${INPUT_AARS[@]}"
  )
else
  echo "==> 使用内置 Python AAR 合并器合并 ${#INPUT_AARS[@]} 个架构 AAR..."
  MERGED_AAR="$MERGED_AAR" python3 - "${INPUT_AARS[@]}" <<'PY'
import hashlib
import os
import sys
import tempfile
import zipfile
from pathlib import Path

output_path = Path(os.environ["MERGED_AAR"]).resolve()
input_paths = [Path(p).resolve() for p in sys.argv[1:]]

reference_entries: dict[str, bytes] = {}
selected_entries: list[tuple[Path, zipfile.ZipInfo]] = []
selected_jni: set[str] = set()

for idx, input_path in enumerate(input_paths):
    seen_entries: set[str] = set()
    with zipfile.ZipFile(input_path, "r") as zf:
        for info in zf.infolist():
            name = info.filename
            if name.startswith("jni/"):
                if info.is_dir():
                    continue
                if name in selected_jni:
                    raise SystemExit(f"错误: 检测到重复的 AAR JNI 条目: {name}")
                selected_jni.add(name)
                selected_entries.append((input_path, info))
                continue

            digest = hashlib.sha256(zf.read(info)).digest()
            if idx == 0:
                reference_entries[name] = digest
                selected_entries.append((input_path, info))
            else:
                if name not in reference_entries:
                    raise SystemExit(f"错误: 检测到预期外的 AAR 条目: {name}")
                if reference_entries[name] != digest:
                    raise SystemExit(f"错误: 非 JNI 条目在不同架构间不一致: {name}")
            seen_entries.add(name)

    if idx > 0:
        for ref_name in reference_entries:
            if ref_name not in seen_entries:
                raise SystemExit(f"错误: 输入 AAR 缺少条目 {ref_name}: {input_path}")

output_path.parent.mkdir(parents=True, exist_ok=True)
fd, tmp_name = tempfile.mkstemp(prefix=".merge-aar-", suffix=".aar", dir=str(output_path.parent))
os.close(fd)
tmp_path = Path(tmp_name)

try:
    open_zips: dict[Path, zipfile.ZipFile] = {}
    try:
        with zipfile.ZipFile(tmp_path, "w") as out_zf:
            for src_path, info in selected_entries:
                if src_path not in open_zips:
                    open_zips[src_path] = zipfile.ZipFile(src_path, "r")
                data = open_zips[src_path].read(info)
                new_info = zipfile.ZipInfo(filename=info.filename, date_time=info.date_time)
                new_info.compress_type = info.compress_type
                new_info.external_attr = info.external_attr
                out_zf.writestr(new_info, data)
    finally:
        for zf in open_zips.values():
            zf.close()
    os.replace(tmp_path, output_path)
except Exception:
    if tmp_path.exists():
        tmp_path.unlink()
    raise
PY
fi

echo "==> 校验合并后的 libbox.aar 并生成 SHA-256..."
MERGED_AAR="$MERGED_AAR" \
MERGED_SHA="$MERGED_SHA" \
EXPECTED_ABIS="${EXPECTED_ABIS:-arm64-v8a,armeabi-v7a,x86_64,x86}" \
python3 - <<'PY'
import hashlib
import os
import zipfile
from pathlib import Path

aar_path = Path(os.environ["MERGED_AAR"])
sha_path = Path(os.environ["MERGED_SHA"])
expected_abis = [a.strip() for a in os.environ["EXPECTED_ABIS"].split(",") if a.strip()]

with zipfile.ZipFile(aar_path, "r") as zf:
    infos = {info.filename: info for info in zf.infolist()}
    for required in ("classes.jar", "AndroidManifest.xml"):
        if required not in infos:
            raise SystemExit(f"错误: 合并产物 {aar_path.name} 缺少必需文件 {required}")
    for abi in expected_abis:
        so_entry = f"jni/{abi}/libbox.so"
        if so_entry not in infos or infos[so_entry].file_size <= 0:
            raise SystemExit(f"错误: 合并产物 {aar_path.name} 缺少或为空的 JNI 库: {so_entry}")

h = hashlib.sha256()
with aar_path.open("rb") as f:
    for chunk in iter(lambda: f.read(65536), b""):
        h.update(chunk)
digest = h.hexdigest()
sha_path.write_text(f"{digest}\n", encoding="utf-8")

print("==> 合并完成：")
print(f"    产物: {aar_path} ({aar_path.stat().st_size} bytes)")
print(f"    SHA-256: {digest}")
print(f"    Verified ABIs: {', '.join(expected_abis)}")
PY
