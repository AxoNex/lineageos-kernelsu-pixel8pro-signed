#!/usr/bin/env bash
# ============================================================================
#  06-release.sh —— 发布到 GitHub Releases（线刷包 + OTA + 信任根公钥）
#
#  发布策略（保证「资产不全就不产生 tag/release」）：
#    1. 发布前预检：必需资产必须存在、大小正常、OTA 结构完整；不合格直接
#       exit 1 —— 此时不会创建任何 release/tag。
#    2. 先建 **草稿** release：草稿阶段 GitHub 不会创建 git tag。
#    3. 上传全部资产（草稿上传失败会中断，草稿保持草稿，tag 仍不存在）。
#    4. 资产齐全后才 --draft=false 发布，此时才真正创建 tag。
#  已发布的 release 受 immutable 保护；如果本地新构建的资产与已发布资产
#  不一致，这里会直接失败，绝不能继续让 Pages 指向错误的资产。
#
#  注意：GitHub Pages 的 updates.json 不进 Release（由 workflow 的
#  upload-artifact / upload-pages-artifact 处理），本脚本只负责 Releases 资产。
# ============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

step "06: 发布 GitHub Releases"
resolve_paths
require_cmd gh
source "$WORK_DIR/upstream.env"

# 发布说明里要写构建时间戳；缺失说明上游步骤没跑完，直接拒绝发布
# （宁可这次不发，也不要发一个说明与实包对不上的 release）。
if [[ -z "${BUILD_TIMESTAMP:-}" || ! "$BUILD_TIMESTAMP" =~ ^[0-9]+$ ]]; then
  err "BUILD_TIMESTAMP 缺失或不是整数（当前值：${BUILD_TIMESTAMP:-<空>}），拒绝发布"
  exit 1
fi
TS_HUMAN="${BUILD_DATE_HUMAN:-}"
[[ -n "$TS_HUMAN" ]] || TS_HUMAN="$(date -u -d "@${BUILD_TIMESTAMP}" '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null || echo unknown)"
TS_ISO="$(date -u -d "@${BUILD_TIMESTAMP}" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo unknown)"

AVB_PKMD="$KEYS_DIR/avb_pkmd.bin"
GH_REPO_ARG=()
[[ -n "${GITHUB_REPOSITORY:-}" ]] && GH_REPO_ARG=(--repo "$GITHUB_REPOSITORY")

# tag 落点：固定到本次运行所用的 commit，避免默认分支在构建期间变动导致 tag
# 指向一个「没参与这次构建」的提交。本地运行时（无 GITHUB_SHA）沿用默认行为。
TARGET_ARG=()
[[ -n "${GITHUB_SHA:-}" ]] && TARGET_ARG=(--target "$GITHUB_SHA")

# 证书指纹清单（由 04 生成）：方便随时比对设备上实际信任的 otacerts
EXTRA_ASSETS=()
[[ -f "$OUT_DIR/otacert-fingerprints.txt" ]] && EXTRA_ASSETS+=("$OUT_DIR/otacert-fingerprints.txt")
# 机器可读的构建时间戳：10-bootstrap-pages.sh 会优先读取它，避免解析 Release 说明。
EXTRA_ASSETS+=("$OUT_DIR/build-timestamp.txt")

file_size() { stat -c%s "$1" 2>/dev/null || stat -f%z "$1" 2>/dev/null || wc -c <"$1"; }

# ---- 1. 发布前预检：任何必需资产不合格都不创建 release ----------------------
info "发布前预检"
PREFLIGHT_FAIL=0
for f in "$PATCHED_OTA" "$FASTBOOT_ZIP" "$AVB_PKMD"; do
  if [[ ! -f "$f" ]]; then
    err "缺少必需资产: $f"
    PREFLIGHT_FAIL=1
    continue
  fi
  sz="$(file_size "$f" || echo 0)"
  if [[ "${sz:-0}" -lt 1024 ]]; then
    err "资产疑似生成失败（${sz} 字节）: $f"
    PREFLIGHT_FAIL=1
    continue
  fi
  ok "  $(basename "$f")  ${sz} 字节"
done

if [[ ! -s "$OUT_DIR/build-timestamp.txt" ]]; then
  err "缺少机器可读的构建时间戳: $OUT_DIR/build-timestamp.txt"
  PREFLIGHT_FAIL=1
fi

# OTA 结构完整性：必须是可读 zip 且含 payload.bin
if [[ -f "$PATCHED_OTA" ]] && ! python3 -c 'import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as z:
    names = z.namelist()
sys.exit(0 if any(n.endswith("payload.bin") for n in names) else 1)' "$PATCHED_OTA" 2>/dev/null; then
  err "OTA 结构异常（无法读取 zip 或缺少 payload.bin）: $PATCHED_OTA"
  PREFLIGHT_FAIL=1
fi

if [[ "$PREFLIGHT_FAIL" -ne 0 ]]; then
  err "预检未通过：不创建 Release / tag"
  exit 1
fi
ok "预检通过（全部资产就绪）"

# ---- 2. 查询是否已存在 release（gh release list 能列出草稿）----------------
REL_STATE=""
REL_LIST="$(gh release list "${GH_REPO_ARG[@]}" --limit 100 \
              --json tagName,isDraft 2>/dev/null || true)"
REL_STATE="$(printf '%s' "$REL_LIST" | python3 -c 'import json, sys
tag = sys.argv[1]
try:
    rows = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for r in rows if isinstance(rows, list) else []:
    if r.get("tagName") == tag:
        print("draft" if r.get("isDraft") else "published")
        break' "$UPSTREAM_VERSION" 2>/dev/null || true)"

# ---- 3. 不存在则先建草稿（草稿不产生 tag）----------------------------------
if [[ -z "$REL_STATE" ]]; then
  info "创建草稿 Release ${UPSTREAM_VERSION}（此阶段不会产生 tag）"
  gh release create "$UPSTREAM_VERSION" \
    --draft \
    --title "$UPSTREAM_VERSION" \
    --notes "自签名 LineageOS 构建（blu_spark 内核 + 自定义更新源）

OTA 更新源: ${UPDATER_BASE_URL}
内核版本: ${KERNEL_VERSION:-unknown}
构建时间戳: ${BUILD_TIMESTAMP}
构建时间: ${TS_HUMAN}（${TS_ISO}）
信任根公钥: avb_pkmd.bin（首次回锁 bootloader 前 flash 到 avb_custom_key 分区）
源码提交: ${GITHUB_REPOSITORY:-本地运行}@${GITHUB_SHA:-unknown}
" \
    "${TARGET_ARG[@]}" \
    "${GH_REPO_ARG[@]}"
  REL_STATE="draft"
fi

# ---- 4. 计算待上传资产 / 校验已发布资产 ------------------------------------
REQUIRED=("$PATCHED_OTA" "$FASTBOOT_ZIP" "$AVB_PKMD#avb_pkmd.bin")
for f in "${EXTRA_ASSETS[@]}"; do REQUIRED+=("$f"); done

UPLOAD=()
if [[ "$REL_STATE" == "draft" ]]; then
  # 草稿：无法通过 gh release view 查到资产，直接全量上传（--clobber 覆盖）
  UPLOAD=("${REQUIRED[@]}")
else
  # 已发布 Release：必须逐个核对资产名、大小和摘要。本仓库已启用 immutable release，
  # 如果本次构建产物与已发布资产不同，说明 00 的“已发布”保护失效或有人
  # 强行重建了同一 tag。此时必须失败，否则 09 会把新 updates.json 部署到
  # Pages，而设备下载到的仍是旧资产。
  RELEASE_JSON=""
  if [[ -n "${GITHUB_REPOSITORY:-}" ]]; then
    RELEASE_JSON="$(gh api "repos/${GITHUB_REPOSITORY}/releases/tags/${UPSTREAM_VERSION}" 2>/dev/null || true)"
  else
    RELEASE_JSON="$(gh release view "$UPSTREAM_VERSION" "${GH_REPO_ARG[@]}" \
                      --json assets 2>/dev/null || true)"
  fi
  [[ -n "$RELEASE_JSON" ]] || { err "无法读取已发布 Release ${UPSTREAM_VERSION} 的资产列表"; exit 1; }

  ASSET_ROWS="$(printf '%s' "$RELEASE_JSON" | python3 -c '
import json, sys
d = json.load(sys.stdin)
for a in d.get("assets") or []:
    print("{}\t{}\t{}".format(a.get("name", ""), a.get("size", 0), a.get("digest") or ""))
' 2>/dev/null || true)"
  [[ -n "$ASSET_ROWS" ]] || { err "Release ${UPSTREAM_VERSION} 的资产列表为空或解析失败"; exit 1; }

  for f in "${REQUIRED[@]}"; do
    local_file="${f%%#*}"
    asset_name="$(basename "$local_file")"
    row="$(printf '%s\n' "$ASSET_ROWS" | awk -F '\t' -v n="$asset_name" '$1 == n { print; exit }')"
    if [[ -z "$row" ]]; then
      err "已发布 Release ${UPSTREAM_VERSION} 缺少资产: ${asset_name}"
      err "已发布 Release 不可原地替换；请使用新的 rebuild_revision 重新发布。"
      exit 1
    fi

    remote_size="$(printf '%s' "$row" | cut -f2)"
    remote_digest="$(printf '%s' "$row" | cut -f3)"
    local_size="$(file_size "$local_file")"
    if [[ "$remote_size" != "$local_size" ]]; then
      err "已发布资产 ${asset_name} 大小不一致：Release=${remote_size}，本次构建=${local_size}"
      exit 1
    fi

    if [[ "$remote_digest" == sha256:* ]]; then
      local_sha="$(sha256_of "$local_file")"
      if [[ "$local_sha" != "${remote_digest#sha256:}" ]]; then
        err "已发布资产 ${asset_name} 摘要不一致：Release=${remote_digest}，本次构建=sha256:${local_sha}"
        exit 1
      fi
    else
      warn "Release 资产 ${asset_name} 没有 sha256 digest，仅校验了大小"
    fi
  done
fi

# ---- 5. 上传 ----------------------------------------------------------------
if [[ ${#UPLOAD[@]} -gt 0 ]]; then
  # 能走到上传分支的只有草稿 Release；已发布 Release 的资产已在上面逐项校验，
  # 不会在 UPLOAD 里。这里再拦截一次，避免向 immutable release 写资产。
  if [[ "$REL_STATE" != "draft" ]]; then
    err "内部错误：已发布 Release 不应再上传资产（${UPSTREAM_VERSION}）"
    exit 1
  fi
  info "上传 ${#UPLOAD[@]} 个资产"
  # 草稿：上传失败必须中断，否则会把残缺 release 发布出去
  gh release upload "$UPSTREAM_VERSION" "${UPLOAD[@]}" --clobber "${GH_REPO_ARG[@]}"
else
  info "资产已齐全，无需上传"
fi

# ---- 6. 发布（此时才创建 tag）----------------------------------------------
if [[ "$REL_STATE" == "draft" ]]; then
  info "全部资产就绪，发布 Release（此刻才创建 tag）"
  gh release edit "$UPSTREAM_VERSION" --draft=false "${GH_REPO_ARG[@]}"
  ok "已发布 ${UPSTREAM_VERSION}"
else
  ok "Release ${UPSTREAM_VERSION} 已发布，保持原样"
fi
ok "06 完成"
