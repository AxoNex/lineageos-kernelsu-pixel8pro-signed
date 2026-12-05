#!/usr/bin/env bash
# ============================================================================
#  10-bootstrap-pages.sh —— 只用已有 Release 的 OTA 重建 GitHub Pages 内容
#
#  什么时候用：
#    - Release 是 immutable，改不了；而历史运行又没有 pages-content 归档；
#    - Pages 上的 updates.json 丢了 / 落后了，但 OTA 已经发好了不想重跑整条流水线。
#
#  做法：下载该 Release 的 OTA → 本地算 sha256/size、从 zip 里的
#        META-INF/com/android/metadata 取偏移与版本元数据 → 生成 updates.json。
#        全程不写 Release。
#
#  环境变量：GITHUB_REPOSITORY（必填）、TARGET_VERSION（可选，空=最新 Release）
#  产物：$PAGES_DIR/updates.json + index.html
# ============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

step "10: 从 Release 重建 Pages 内容"
resolve_paths
require_cmds gh python3 unzip

: "${GITHUB_REPOSITORY:?需要 GITHUB_REPOSITORY}"
GH_REPO_ARG=(--repo "$GITHUB_REPOSITORY")

TAG="${TARGET_VERSION:-}"
if [[ -z "$TAG" ]]; then
  TAG="$(gh release list "${GH_REPO_ARG[@]}" --limit 1 \
           --json tagName --jq '.[0].tagName // empty')"
fi
[[ -n "$TAG" ]] || { err "仓库没有任何 Release"; exit 1; }
info "目标 Release：$TAG"

# ---- 1. 找到并下载 OTA 资产 ------------------------------------------------
OTA_NAME="${TAG}-ota.zip"
if ! gh release download "$TAG" "${GH_REPO_ARG[@]}" \
       --pattern "$OTA_NAME" --dir "$DOWNLOAD_DIR" --clobber; then
  OTA_NAME="$(gh release view "$TAG" "${GH_REPO_ARG[@]}" \
                --json assets --jq '.assets[].name' 2>/dev/null \
              | grep -E -- '-ota\.zip$' | head -n1 || true)"
  [[ -n "$OTA_NAME" ]] || { err "Release $TAG 里找不到 *-ota.zip 资产"; exit 1; }
  warn "未找到 ${TAG}-ota.zip，改用资产：$OTA_NAME"
  gh release download "$TAG" "${GH_REPO_ARG[@]}" \
    --pattern "$OTA_NAME" --dir "$DOWNLOAD_DIR" --clobber
fi

OTA="$DOWNLOAD_DIR/$OTA_NAME"
[[ -f "$OTA" ]] || { err "下载后找不到 $OTA"; exit 1; }
info "已下载 $OTA_NAME（$(stat -c%s "$OTA") 字节），接下来算 sha256…"

# ---- 2. 从 zip 内的 metadata 取版本元数据 ----------------------------------
META="$TMP_DIR/bootstrap-metadata.txt"
unzip -p "$OTA" META-INF/com/android/metadata > "$META"
SDK="$(sed -n 's/^post-sdk-level=//p' "$META" | head -n1 || true)"
PATCH="$(sed -n 's/^post-security-patch-level=//p' "$META" | head -n1 || true)"
TS="$(sed -n 's/^post-timestamp=//p' "$META" | head -n1 || true)"
[[ -n "$TS" ]] || TS="$(date +%s)"
info "post-sdk-level=${SDK:-?} security_patch=${PATCH:-?} timestamp=${TS}"

# tag 形如 24.0-20261127-NIGHTLY-husky，倒数第二段是构建类型
TYPE_FIELD="$(printf '%s' "$TAG" | awk -F- '{print $(NF-1)}')"
TYPE_LOWER="$(printf '%s' "$TYPE_FIELD" | tr '[:upper:]' '[:lower:]')"
[[ -n "$TYPE_LOWER" ]] || TYPE_LOWER="nightly"

# ---- 3. 生成 updates.json ---------------------------------------------------
OTA_URL="https://github.com/${GITHUB_REPOSITORY}/releases/download/${TAG}/${OTA_NAME}"
mkdir -p "$PAGES_DIR"
ARGS=(--ota "$OTA" --url "$OTA_URL" --version "$TAG" --type "$TYPE_LOWER"
      --datetime "$TS" --out "$PAGES_DIR/updates.json")
[[ -n "$PATCH" ]] && ARGS+=(--os-patch-level "$PATCH")
[[ -n "$SDK" ]] && ARGS+=(--os-sdk-level "$SDK")
python3 "$TOOLKIT_ROOT/scripts/gen-updates-json.py" "${ARGS[@]}"

cat > "$PAGES_DIR/index.html" <<'HTML'
<!doctype html>
<meta charset="utf-8">
<title>LineageOS OTA 更新源</title>
<h1>OTA 更新源</h1>
<p>更新器地址：<code>updates.json</code>（LineageOS 24 裸数组格式）</p>
<p><a href="updates.json">查看 updates.json</a></p>
HTML

# ---- 4. 回显结果 -------------------------------------------------------------
python3 - "$PAGES_DIR/updates.json" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as f:
    build = json.load(f)[0]
item = build["files"][0]
print("version           =", build["version"])
print("type / datetime   =", build["type"], "/", build["datetime"])
print("file / size       =", item["filename"], "/", item["size"])
print("sha256            =", item["sha256"])
print("url               =", item["url"])
print("ota_property_files=", "有" if item.get("ota_property_files") else "无")
PY

rm -f "$OTA"
ok "10 完成"
