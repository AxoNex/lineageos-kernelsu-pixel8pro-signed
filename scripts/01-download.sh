#!/usr/bin/env bash
# ============================================================================
#  01-download.sh —— 下载 avbroot、官方 OTA、blu_spark boot 镜像
#  产物：$DOWNLOAD_DIR/{avbroot, <ota>, <blu_spark_boot.img>}
#  追加 upstream.env: BOOT_IMG / BLUSPARK_FILENAME
# ============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

step "01: 下载 avbroot + 官方 OTA + blu_spark 内核"
resolve_paths
require_cmds curl unzip jq sha256sum

source "$WORK_DIR/upstream.env"

# ---- avbroot（缓存可复用）--------------------------------------------------
AVBROOT_BIN="$DOWNLOAD_DIR/avbroot"
if [[ ! -x "$AVBROOT_BIN" ]]; then
  info "下载 avbroot ${AVBROOT_VERSION}"
  curl -fsSL --retry 3 -o "$DOWNLOAD_DIR/avbroot.zip" "$AVBROOT_URL"
  echo "${AVBROOT_SHA256}  $DOWNLOAD_DIR/avbroot.zip" | sha256sum -c - >/dev/null
  unzip -qo "$DOWNLOAD_DIR/avbroot.zip" -d "$DOWNLOAD_DIR/avbroot-dist"
  BIN="$(find "$DOWNLOAD_DIR/avbroot-dist" -maxdepth 1 -type f -name 'avbroot' | head -1)"
  [[ -n "$BIN" ]] || { err "解压后未找到 avbroot 可执行文件"; exit 1; }
  mv "$BIN" "$AVBROOT_BIN"
  chmod +x "$AVBROOT_BIN"
  ok "avbroot ${AVBROOT_VERSION} 就绪"
else
  ok "avbroot 已缓存"
fi
export AVBROOT_BIN

# ---- 官方 OTA --------------------------------------------------------------
OTA_ZIP="$DOWNLOAD_DIR/$OTA_FILENAME"
if [[ ! -f "$OTA_ZIP" ]]; then
  info "下载官方 OTA: $OTA_FILENAME"
  curl -fsSL --retry 3 -o "$OTA_ZIP" "$OTA_URL"
else
  ok "OTA 已缓存"
fi
info "校验 OTA sha256..."
ACTUAL="$(sha256_of "$OTA_ZIP")"
if [[ "$ACTUAL" != "$OTA_SHA256" ]]; then
  err "OTA sha256 不匹配：期望 ${OTA_SHA256}，实际 ${ACTUAL}"
  rm -f "$OTA_ZIP"
  exit 1
fi
ok "OTA 校验通过（${OTA_SIZE} bytes）"

# ---- blu_spark boot --------------------------------------------------------
# 必须下载 00 已经检测并写入版本号的那个 release。不能重新查询 /latest：
# 两次 API 请求之间上游可能刚发新版，导致 Release 标签写的版本与实际内核不一致。
[[ -n "${KERNEL_TAG:-}" ]] || { err "KERNEL_TAG 缺失，00 检测结果不完整"; exit 1; }
info "查询 blu_spark release：${KERNEL_TAG}（${BLUSPARK_REPO}）"
CURL_AUTH=()
[[ -n "${GH_TOKEN:-}" ]] && CURL_AUTH=(-H "Authorization: Bearer ${GH_TOKEN}")
KERNEL_TAG_URL="$(jq -rn --arg v "$KERNEL_TAG" '$v | @uri')"
BS_JSON="$(curl -fsSL --retry 3 "${CURL_AUTH[@]}" \
  -H 'Accept: application/vnd.github+json' \
  "https://api.github.com/repos/${BLUSPARK_REPO}/releases/tags/${KERNEL_TAG_URL}")"
[[ -n "$BS_JSON" && "$BS_JSON" != "null" ]] || {
  err "无法读取 blu_spark release ${KERNEL_TAG}"
  exit 1
}

# 匹配 gs-los 且非 -next 的 .img 资产（短 hash 后缀每次发布会变）
BS_URL="$(echo "$BS_JSON" | jq -r '.assets[].browser_download_url' \
  | grep -E 'blu_spark_gs-los-v[0-9]+-[0-9a-f]+\.img$' \
  | grep -v -- '-next' | head -1)"
[[ -n "$BS_URL" && "$BS_URL" != "null" ]] || { err "未在 blu_spark release ${KERNEL_TAG} 中找到 gs-los boot 镜像"; exit 1; }
BS_FILENAME="$(basename "$BS_URL")"

# 00 与 01 必须使用同一个内核版本；不一致直接失败，避免标签写错。
if [[ "$BS_FILENAME" != *"v${KERNEL_VERSION}-"* ]]; then
  err "blu_spark 资产 ${BS_FILENAME} 与版本号 ${KERNEL_VERSION}（tag ${KERNEL_TAG}）不一致"
  exit 1
fi

# 优先使用 GitHub Release API 的 asset digest。缓存文件也必须重新校验，
# 防止同名缓存文件被替换或损坏。
BS_DIGEST="$(echo "$BS_JSON" | jq -r --arg url "$BS_URL" \
  '.assets[] | select(.browser_download_url == $url) | .digest // empty' | head -n1)"
BS_SHA256=""
if [[ "$BS_DIGEST" == sha256:* ]]; then
  BS_SHA256="${BS_DIGEST#sha256:}"
elif [[ -n "$BS_DIGEST" ]]; then
  warn "blu_spark asset digest 使用未知算法：${BS_DIGEST}"
fi

BOOT_IMG="$DOWNLOAD_DIR/$BS_FILENAME"
if [[ ! -f "$BOOT_IMG" ]]; then
  info "下载 blu_spark boot: $BS_FILENAME"
  curl -fsSL --retry 3 "${CURL_AUTH[@]}" -o "$BOOT_IMG" "$BS_URL"
else
  ok "blu_spark boot 已缓存"
fi

if [[ -n "$BS_SHA256" ]]; then
  ACTUAL_BOOT_SHA="$(sha256_of "$BOOT_IMG")"
  if [[ "$ACTUAL_BOOT_SHA" != "$BS_SHA256" ]]; then
    err "blu_spark boot sha256 不匹配："
    err "  期望 ${BS_SHA256}"
    err "  实际 ${ACTUAL_BOOT_SHA}"
    rm -f "$BOOT_IMG"
    exit 1
  fi
  ok "blu_spark boot sha256 校验通过"
else
  warn "GitHub API 未提供该内核资产的 sha256 digest，跳过摘要校验"
fi

cat >> "$WORK_DIR/upstream.env" <<EOF
BLUSPARK_FILENAME='${BS_FILENAME}'
BOOT_IMG='${BOOT_IMG}'
EOF
ok "01 完成"
