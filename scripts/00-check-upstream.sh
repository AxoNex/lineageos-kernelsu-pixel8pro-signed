#!/usr/bin/env bash
# ============================================================================
#  00-check-upstream.sh —— 检测「上游 LineageOS」与「blu_spark 内核」是否有更新
#
#  版本号（= Release 标签 = OTA/线刷包文件名）规则：
#      {上游版本}-bluspark-{内核版本}
#      例：24.0-20261204-NIGHTLY-husky-bluspark-20261111
#
#  上游版本 = {主版本}-{构建日期}-{构建类型大写}-{设备}（由 LineageOS API 得到）
#  内核版本 = blu_spark release tag 去掉开头的 v（v20261111 → 20261111）
#
#  SHOULD_BUILD=true 的条件：**上游 或 内核** 任一部分相对「最新已发布 Release」
#  发生变化；FORCE_BUILD=true 时无条件构建。
#
#  TARGET_VERSION（可选）用于手动指定上游构建，支持：
#      20261120 / 2026-11-20 / 24.0-20261120 / 24.0-20261120-NIGHTLY-husky
#  若粘贴带 -bluspark- 后缀的完整标签，后缀会被自动剥离。
# ============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

step "00: 检测上游 LineageOS 与 blu_spark 内核"
resolve_paths
require_cmds curl jq

# ---- 1. 选定上游构建 --------------------------------------------------------
info "查询 LineageOS API: ${LINEAGE_API}"
API_JSON="$(curl -fsSL --retry 3 "$LINEAGE_API")"
[[ -n "$API_JSON" && "$API_JSON" != "null" ]] || { err "LineageOS API 返回为空"; exit 1; }

IDX=0
TARGET_SEL="${TARGET_VERSION:-}"
if [[ -n "$TARGET_SEL" ]]; then
  # 允许直接粘贴带内核后缀的完整标签
  TARGET_SEL="$(printf '%s' "$TARGET_SEL" \
    | sed -E 's/-[Bb][Ll][Uu][Ss][Pp][Aa][Rr][Kk]-[^-]+$//')"
fi

if [[ -n "$TARGET_SEL" ]]; then
  TARGET_UPPER="$(printf '%s' "$TARGET_SEL" | tr '[:lower:]' '[:upper:]' | tr -d '[:space:]')"
  MATCH_IDX="$(printf '%s' "$API_JSON" | jq -r --arg t "$TARGET_UPPER" --arg dev "$DEVICE_CODENAME" '
    to_entries
    | map(
        .value as $b
        | ($b.date | gsub("-"; "")) as $dc
        | {
            i: .key,
            date: ($b.date | ascii_upcase),
            dc: ($dc | ascii_upcase),
            short: (($b.version + "-" + $dc) | ascii_upcase),
            full: (($b.version + "-" + $dc + "-" + ($b.type | ascii_upcase) + "-" + $dev) | ascii_upcase)
          }
      )
    | map(select(.date == $t or .dc == $t or .short == $t or .full == $t))
    | .[0].i // empty
  ')"
  if [[ -z "$MATCH_IDX" ]]; then
    err "未在上游构建列表中找到指定版本: ${TARGET_VERSION}"
    warn "上游可用版本（最新在前）:"
    printf '%s' "$API_JSON" | jq -r --arg dev "$DEVICE_CODENAME" \
      '.[] | "\(.version)-\(.date | gsub("-"; ""))-\(.type | ascii_upcase)-\($dev)"'
    exit 1
  fi
  IDX="$MATCH_IDX"
  ok "已选定上游版本（列表索引 [$IDX]）: ${TARGET_SEL}"
fi

VERSION_MAJOR="$(printf '%s' "$API_JSON" | jq -r ".[$IDX].version")"          # 24.0
UPSTREAM_DATE="$(printf '%s' "$API_JSON" | jq -r ".[$IDX].date")"             # 2026-11-20
UPSTREAM_DATETIME="$(printf '%s' "$API_JSON" | jq -r ".[$IDX].datetime")"     # unix 秒
UPSTREAM_TYPE="$(printf '%s' "$API_JSON" | jq -r ".[$IDX].type")"             # nightly

OTA_FILENAME="$(printf '%s' "$API_JSON" | jq -r ".[$IDX].files[0].filename")"
OTA_URL="$(printf '%s' "$API_JSON" | jq -r ".[$IDX].files[0].url")"
OTA_SHA256="$(printf '%s' "$API_JSON" | jq -r ".[$IDX].files[0].sha256")"
OTA_SIZE="$(printf '%s' "$API_JSON" | jq -r ".[$IDX].files[0].size")"
OS_PATCH_LEVEL="$(printf '%s' "$API_JSON" | jq -r ".[$IDX].files[0].os_patch_level // empty")"
OS_SDK_LEVEL="$(printf '%s' "$API_JSON" | jq -r ".[$IDX].files[0].os_sdk_level // empty")"

[[ -n "$VERSION_MAJOR" && "$VERSION_MAJOR" != "null" ]] || { err "无法解析上游版本号"; exit 1; }
[[ -n "$UPSTREAM_DATE" && "$UPSTREAM_DATE" != "null" ]] || { err "无法解析上游构建日期"; exit 1; }
[[ -n "$OTA_URL" && "$OTA_URL" != "null" ]] || { err "上游未提供 OTA 下载地址"; exit 1; }

UPSTREAM_BASE="${VERSION_MAJOR}-${UPSTREAM_DATE//-/}-${UPSTREAM_TYPE^^}-${DEVICE_CODENAME}"

# 本次构建时间（秒）。两个用途必须一致：
#   1) updates.json 的 datetime（更新器按它判断「是否比当前构建新」）
#   2) 设备 product/etc/build.prop 里的 ro.build.date.utc
# 这样「服务器说这是某时刻的构建」与「设备自报的构建时刻」对齐：
# 内核单独更新的包也能被识别为更新，装完后又会因时间相等而被过滤掉。
BUILD_TIMESTAMP="$(date -u +%s)"
BUILD_DATE_HUMAN="$(date -u -d "@${BUILD_TIMESTAMP}" '+%a %b %e %H:%M:%S UTC %Y' 2>/dev/null || date -u)"

# ---- 2. blu_spark 内核版本 --------------------------------------------------
info "查询 blu_spark 最新 release（${BLUSPARK_REPO}）"
BS_JSON="$(curl -fsSL --retry 3 \
  -H 'Accept: application/vnd.github+json' \
  "https://api.github.com/repos/${BLUSPARK_REPO}/releases/latest")"
KERNEL_TAG="$(printf '%s' "$BS_JSON" | jq -r '.tag_name // empty')"
[[ -n "$KERNEL_TAG" ]] || { err "无法获取 blu_spark 最新 release 的 tag"; exit 1; }
KERNEL_VERSION="${KERNEL_TAG#v}"
[[ -n "$KERNEL_VERSION" ]] || { err "无法从 tag ${KERNEL_TAG} 解析内核版本"; exit 1; }

# 最终版本号 = 上游版本 + 内核版本
UPSTREAM_VERSION="${UPSTREAM_BASE}-bluspark-${KERNEL_VERSION}"

# ---- 3. 是否需要构建（上游段 / 内核段任一变化）------------------------------
FORCE="${FORCE_BUILD:-false}"
GH_REPO_ARG=()
[[ -n "${GITHUB_REPOSITORY:-}" ]] && GH_REPO_ARG=(--repo "$GITHUB_REPOSITORY")

RELEASES_JSON=""
if command -v gh >/dev/null 2>&1; then
  RELEASES_JSON="$(gh release list "${GH_REPO_ARG[@]}" \
    --limit 100 --json tagName,isDraft,publishedAt 2>/dev/null || true)"
fi

TAG_PUBLISHED=false
TAG_DRAFT=false
LATEST_PUBLISHED=""
LATEST_PUBLISHED_AT=""
if [[ -n "$RELEASES_JSON" ]]; then
  if printf '%s' "$RELEASES_JSON" | jq -e --arg t "$UPSTREAM_VERSION" \
       'any(.[]; .tagName == $t and (.isDraft | not))' >/dev/null 2>&1; then
    TAG_PUBLISHED=true
  fi
  if printf '%s' "$RELEASES_JSON" | jq -e --arg t "$UPSTREAM_VERSION" \
       'any(.[]; .tagName == $t and .isDraft)' >/dev/null 2>&1; then
    TAG_DRAFT=true
  fi
  LATEST_PUBLISHED="$(printf '%s' "$RELEASES_JSON" \
    | jq -r '[.[] | select(.isDraft | not)][0].tagName // empty' 2>/dev/null || true)"
  # 上一个已发布 Release 的发布时间（ISO 8601）→ epoch 秒，用于时钟可靠性校验
  LATEST_PUBLISHED_ISO="$(printf '%s' "$RELEASES_JSON" \
    | jq -r '[.[] | select(.isDraft | not)][0].publishedAt // empty' 2>/dev/null || true)"
  if [[ -n "$LATEST_PUBLISHED_ISO" ]]; then
    LATEST_PUBLISHED_AT="$(date -u -d "$LATEST_PUBLISHED_ISO" +%s 2>/dev/null || true)"
  fi
fi

# ---- 3.5 时间戳可靠性（方案 B 的前提）---------------------------------------
# 更新器只按时间戳判新旧，时间戳一旦不可信，后果是「设备永远看不到更新」或
# 「永远提示有更新」，都属于静默故障，所以这里必须硬性检查。
if [[ ! "$BUILD_TIMESTAMP" =~ ^[0-9]+$ ]]; then
  err "构建时间戳不是整数：${BUILD_TIMESTAMP}"
  exit 1
fi
if [[ -n "$LATEST_PUBLISHED_AT" && "$LATEST_PUBLISHED_AT" =~ ^[0-9]+$ ]]; then
  if (( BUILD_TIMESTAMP <= LATEST_PUBLISHED_AT )); then
    err "构建机时钟异常，已中止："
    err "  本次构建时间戳 ${BUILD_TIMESTAMP}（${BUILD_DATE_HUMAN}）"
    err "  上一个已发布 Release ${LATEST_PUBLISHED} 发布于 ${LATEST_PUBLISHED_AT}（$(date -u -d "@${LATEST_PUBLISHED_AT}" '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null || echo '?')）"
    err "新包时间戳必须严格晚于上一个 Release，否则设备会把它当成旧包丢弃。请校准构建机时钟后重试。"
    exit 1
  fi
fi
info "构建时间戳 ${BUILD_TIMESTAMP}（${BUILD_DATE_HUMAN}）"

SHOULD_BUILD=false
BUILD_REASON=""
if [[ "$FORCE" == "true" ]]; then
  SHOULD_BUILD=true
  BUILD_REASON="手动强制构建（force）"
elif [[ "$TAG_PUBLISHED" == "true" ]]; then
  SHOULD_BUILD=false
  BUILD_REASON="该版本（含内核 ${KERNEL_VERSION}）已发布，无需构建"
elif [[ -z "$LATEST_PUBLISHED" ]]; then
  SHOULD_BUILD=true
  BUILD_REASON="首次构建"
else
  # 最新已发布标签拆成「上游段 / 内核段」
  case "$LATEST_PUBLISHED" in
    *-bluspark-*)
      PRE_BASE="${LATEST_PUBLISHED%-bluspark-*}"
      PRE_KERNEL="${LATEST_PUBLISHED##*-bluspark-}"
      ;;
    *)
      PRE_BASE="$LATEST_PUBLISHED"
      PRE_KERNEL=""
      ;;
  esac

  UP_CHANGED=false
  KR_CHANGED=false
  if [[ "$PRE_BASE" != "$UPSTREAM_BASE" ]]; then UP_CHANGED=true; fi
  if [[ "$PRE_KERNEL" != "$KERNEL_VERSION" ]]; then KR_CHANGED=true; fi

  if [[ "$UP_CHANGED" == "true" && "$KR_CHANGED" == "true" ]]; then
    SHOULD_BUILD=true
    BUILD_REASON="上游与内核均有更新（内核 ${PRE_KERNEL:-无} → ${KERNEL_VERSION}）"
  elif [[ "$UP_CHANGED" == "true" ]]; then
    SHOULD_BUILD=true
    BUILD_REASON="上游更新（${PRE_BASE} → ${UPSTREAM_BASE}），内核 ${KERNEL_VERSION} 未变"
  elif [[ "$KR_CHANGED" == "true" ]]; then
    SHOULD_BUILD=true
    BUILD_REASON="内核更新（${PRE_KERNEL:-无} → ${KERNEL_VERSION}），上游 ${UPSTREAM_BASE} 未变"
  else
    SHOULD_BUILD=false
    BUILD_REASON="上游与内核均未变化"
  fi
fi

if [[ "$TAG_DRAFT" == "true" ]]; then
  warn "检测到未发布的草稿 Release ${UPSTREAM_VERSION}（上次发布中断）；本次将重新构建并续传/发布"
fi

# ---- 4. 输出 ----------------------------------------------------------------
info "构建原因: ${BUILD_REASON}"
info "目标版本: ${UPSTREAM_VERSION}"
info "  上游  : ${UPSTREAM_BASE}"
info "  内核  : ${KERNEL_VERSION}（${KERNEL_TAG}）"
info "  OTA   : ${OTA_FILENAME}（${OTA_SIZE} bytes, unix=${UPSTREAM_DATETIME}）"

cat > "$WORK_DIR/upstream.env" <<EOF
UPSTREAM_BASE='${UPSTREAM_BASE}'
UPSTREAM_VERSION='${UPSTREAM_VERSION}'
UPSTREAM_DATETIME='${UPSTREAM_DATETIME}'
UPSTREAM_TYPE='${UPSTREAM_TYPE}'
KERNEL_TAG='${KERNEL_TAG}'
KERNEL_VERSION='${KERNEL_VERSION}'
BUILD_REASON='${BUILD_REASON}'
BUILD_TIMESTAMP='${BUILD_TIMESTAMP}'
BUILD_DATE_HUMAN='${BUILD_DATE_HUMAN}'
OTA_FILENAME='${OTA_FILENAME}'
OTA_URL='${OTA_URL}'
OTA_SHA256='${OTA_SHA256}'
OTA_SIZE='${OTA_SIZE}'
OS_PATCH_LEVEL='${OS_PATCH_LEVEL}'
OS_SDK_LEVEL='${OS_SDK_LEVEL}'
EOF

printf '%s\n' "$SHOULD_BUILD" > "$WORK_DIR/SHOULD_BUILD"

if [[ "$SHOULD_BUILD" != "true" ]]; then
  ok "无需构建：${BUILD_REASON}"
  exit 0
fi
ok "00 完成：可开始构建（${BUILD_REASON}）"
