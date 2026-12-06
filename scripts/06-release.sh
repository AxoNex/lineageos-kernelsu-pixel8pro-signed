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
#  已发布的 release 受 immutable 保护，重复运行只会跳过或告警，不会中断流水线。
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

# ---- 4. 计算待上传资产 ------------------------------------------------------
REQUIRED=("$PATCHED_OTA" "$FASTBOOT_ZIP" "$AVB_PKMD#avb_pkmd.bin")
for f in "${EXTRA_ASSETS[@]}"; do REQUIRED+=("$f"); done

UPLOAD=()
if [[ "$REL_STATE" == "draft" ]]; then
  # 草稿：无法通过 gh release view 查到资产，直接全量上传（--clobber 覆盖）
  UPLOAD=("${REQUIRED[@]}")
else
  HAVE_ASSETS="$(gh release view "$UPSTREAM_VERSION" "${GH_REPO_ARG[@]}" \
                   --json assets --jq '.assets[].name' 2>/dev/null || true)"
  for f in "${REQUIRED[@]}"; do
    grep -qxF "$(basename "${f%%#*}")" <<<"$HAVE_ASSETS" || UPLOAD+=("$f")
  done
fi

# ---- 5. 上传 ----------------------------------------------------------------
if [[ ${#UPLOAD[@]} -gt 0 ]]; then
  info "上传 ${#UPLOAD[@]} 个资产"
  if [[ "$REL_STATE" == "draft" ]]; then
    # 草稿：上传失败必须中断，否则会把残缺 release 发布出去
    gh release upload "$UPSTREAM_VERSION" "${UPLOAD[@]}" --clobber "${GH_REPO_ARG[@]}"
  else
    # 已发布（不可变）：尽力补齐，失败只告警，不中断流水线
    if ! gh release upload "$UPSTREAM_VERSION" "${UPLOAD[@]}" --clobber "${GH_REPO_ARG[@]}"; then
      warn "无法向已发布的 Release 追加资产（多为 immutable 限制），本次跳过"
      for f in "${UPLOAD[@]}"; do warn "  缺失: $(basename "${f%%#*}")"; done
    fi
  fi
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
