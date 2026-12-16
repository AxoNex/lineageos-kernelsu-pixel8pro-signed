#!/usr/bin/env bash
# ============================================================================
#  00-check-upstream.sh —— 检测「上游 LineageOS」与「blu_spark 内核」是否有更新
#
#  版本号（= Release 标签 = OTA/线刷包文件名）规则：
#      {上游版本}-bluspark-{内核版本}[-{重建后缀}]
#      例：24.0-20261204-NIGHTLY-husky-bluspark-20261111
#         24.0-20261204-NIGHTLY-husky-bluspark-20261111-r2
#
#  上游版本 = {主版本}-{构建日期}-{构建类型大写}-{设备}（由 LineageOS API 得到）
#  内核版本 = blu_spark release tag 去掉开头的 v（v20261111 → 20261111）
#  重建后缀 = workflow_dispatch 的 rebuild_revision 输入；用于不可变 Release
#             已经发布、但需要修复构建脚本/重新签名的情况。
#
#  SHOULD_BUILD=true 的条件：**上游 或 内核** 任一部分相对「最新已发布 Release」
#  发生变化；或显式指定了尚未发布的 rebuild_revision；或 FORCE_BUILD=true 且
#  目标 tag 尚未发布。**已发布的同一 tag 永远不原地重建**（GitHub immutable
#  release 改不了资产，强行重建会让 updates.json 指向另一个文件）。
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
  # 允许直接粘贴带内核后缀（含可选重建后缀）的完整标签
  TARGET_SEL="$(printf '%s' "$TARGET_SEL" \
    | sed -E 's/-[Bb][Ll][Uu][Ss][Pp][Aa][Rr][Kk]-.*$//')"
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

# ---- 1.5 构建时间：使用服务器时间，避免本机构建机时钟漂移 ----------------
# 之前只检查「新时间晚于上一个 release 的 publishedAt」。如果 build 机时钟
# 超前，写进设备 ro.build.date.utc 的值就会在未来，之后的更新会被更新器
# 当成旧包。这里优先使用 GitHub API 的 Date 响应头作为权威时间。
TRUSTED_HTTP_DATE=""
TRUSTED_NOW=""
if command -v curl >/dev/null 2>&1; then
  TRUSTED_HTTP_DATE="$(curl -sSI --max-time 15 \
    -H 'User-Agent: lineageos-kernelsu-pixel8pro-signed' \
    https://api.github.com 2>/dev/null \
    | grep -i '^date:' | head -n1 \
    | sed -E 's/^[Dd][Aa][Tt][Ee]:[[:space:]]*//' | tr -d '\r' || true)"
fi
if [[ -n "$TRUSTED_HTTP_DATE" ]]; then
  TRUSTED_NOW="$(date -u -d "$TRUSTED_HTTP_DATE" +%s 2>/dev/null || true)"
fi

LOCAL_NOW="$(date -u +%s)"
if [[ "$TRUSTED_NOW" =~ ^[0-9]+$ ]]; then
  BUILD_TIMESTAMP="$TRUSTED_NOW"
  BUILD_TIME_SOURCE="GitHub API Date"
  if (( LOCAL_NOW > TRUSTED_NOW + 900 || TRUSTED_NOW > LOCAL_NOW + 900 )); then
    warn "本机时钟与 GitHub 时间相差超过 15 分钟；构建时间将以 GitHub 时间为准"
  fi
elif [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
  err "无法获取可信的 GitHub 服务器时间，拒绝使用不可信的构建机时钟"
  exit 1
else
  BUILD_TIMESTAMP="$LOCAL_NOW"
  BUILD_TIME_SOURCE="本机时钟（本地运行回退）"
  warn "无法获取可信的 GitHub 服务器时间；本地运行将使用本机时钟"
fi

# 构建时间（秒）。以下位置必须全部一致：
#   1) updates.json 的 datetime
#   2) 设备 product/etc/build.prop 的 ro.build.date.utc
#   3) OTA metadata 的 postcondition.timestamp
#   4) payload manifest 的 max_timestamp
# 这样「服务器说这是某时刻的构建」与「设备自报的构建时刻」对齐：
# 内核单独更新的包也能被识别为更新，装完后又会因时间相等而被过滤掉。
BUILD_DATE_HUMAN="$(date -u -d "@${BUILD_TIMESTAMP}" '+%a %b %e %H:%M:%S UTC %Y' 2>/dev/null || date -u)"
info "构建时间戳 ${BUILD_TIMESTAMP}（${BUILD_DATE_HUMAN}，来源：${BUILD_TIME_SOURCE}）"

# ---- 2. blu_spark 内核版本 --------------------------------------------------
info "查询 blu_spark 最新 release（${BLUSPARK_REPO}）"
CURL_AUTH=()
[[ -n "${GH_TOKEN:-}" ]] && CURL_AUTH=(-H "Authorization: Bearer ${GH_TOKEN}")
BS_JSON="$(curl -fsSL --retry 3 "${CURL_AUTH[@]}" \
  -H 'Accept: application/vnd.github+json' \
  "https://api.github.com/repos/${BLUSPARK_REPO}/releases/latest")"
KERNEL_TAG="$(printf '%s' "$BS_JSON" | jq -r '.tag_name // empty')"
[[ -n "$KERNEL_TAG" ]] || { err "无法获取 blu_spark 最新 release 的 tag"; exit 1; }
KERNEL_VERSION="${KERNEL_TAG#v}"
[[ -n "$KERNEL_VERSION" ]] || { err "无法从 tag ${KERNEL_TAG} 解析内核版本"; exit 1; }
# 版本号解析用 '-' 分隔上游段、内核段和可选重建后缀；内核版本只允许数字，
# 防止 blu_spark 将来改成其它格式时把后缀解析错。
[[ "$KERNEL_VERSION" =~ ^[0-9]+$ ]] || {
  err "blu_spark 内核版本格式不支持（期望纯数字，实际：${KERNEL_VERSION}）"
  exit 1
}

REBUILD_REVISION="${REBUILD_REVISION:-}"
if [[ -n "$REBUILD_REVISION" && ! "$REBUILD_REVISION" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  err "rebuild_revision 格式非法：${REBUILD_REVISION}（只允许字母、数字、点、下划线、连字符）"
  exit 1
fi

UPSTREAM_SEMVER="${UPSTREAM_BASE}-bluspark-${KERNEL_VERSION}"
CANDIDATE_VERSION="${UPSTREAM_SEMVER}${REBUILD_REVISION:+-$REBUILD_REVISION}"

# ---- 3. 读取已发布 Release ------------------------------------------------
# Release 列表是判断「是否已发布」和防止时钟/版本倒退的必要输入。CI 中读不到
# 时宁可失败，也不能走「首次构建」分支把已发布版本重新构建出来。
RELEASES_JSON=""
RELEASES_AVAILABLE=false
GH_REPO_ARG=()
[[ -n "${GITHUB_REPOSITORY:-}" ]] && GH_REPO_ARG=(--repo "$GITHUB_REPOSITORY")
if command -v gh >/dev/null 2>&1; then
  if RELEASES_JSON="$(gh release list "${GH_REPO_ARG[@]}" \
      --limit 100 --json tagName,isDraft,publishedAt 2>/dev/null)" \
     && printf '%s' "$RELEASES_JSON" | jq -e 'type == "array"' >/dev/null 2>&1; then
    RELEASES_AVAILABLE=true
  fi
fi
if [[ "$RELEASES_AVAILABLE" != "true" ]]; then
  if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
    err "无法读取 GitHub Release 列表；状态未知时拒绝继续构建"
    exit 1
  fi
  warn "本地环境无法读取 Release 列表，将按没有历史 Release 处理"
  RELEASES_JSON="[]"
fi

LATEST_PUBLISHED="$(printf '%s' "$RELEASES_JSON" | jq -r '
  [.[] | select((.isDraft | not) and (.publishedAt != null))]
  | sort_by(.publishedAt) | reverse | .[0].tagName // empty')"
LATEST_PUBLISHED_ISO="$(printf '%s' "$RELEASES_JSON" | jq -r '
  [.[] | select((.isDraft | not) and (.publishedAt != null))]
  | sort_by(.publishedAt) | reverse | .[0].publishedAt // empty')"
LATEST_PUBLISHED_AT=""
if [[ -n "$LATEST_PUBLISHED_ISO" ]]; then
  LATEST_PUBLISHED_AT="$(date -u -d "$LATEST_PUBLISHED_ISO" +%s 2>/dev/null || true)"
fi

# 上一版 Release 说明里记录的真实构建时间戳（若有）。它比 publishedAt 更直接；
# 老版本说明里没有时，publishedAt 仍可作为保守下界。
PREV_BUILD_TIMESTAMP=""
if [[ -n "$LATEST_PUBLISHED" ]] && command -v gh >/dev/null 2>&1; then
  REL_BODY="$(gh release view "$LATEST_PUBLISHED" "${GH_REPO_ARG[@]}" \
    --json body --jq '.body // empty' 2>/dev/null || true)"
  if [[ -n "$REL_BODY" ]]; then
    PREV_BUILD_TIMESTAMP="$(printf '%s\n' "$REL_BODY" \
      | sed -n 's/^构建时间戳:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -n1)"
  fi
fi

# 解析最新已发布 tag：{base}-bluspark-{kernel}[-{revision}]
PRE_BASE=""
PRE_KERNEL=""
PRE_REVISION=""
if [[ -n "$LATEST_PUBLISHED" ]]; then
  case "$LATEST_PUBLISHED" in
    *-bluspark-*)
      PRE_BASE="${LATEST_PUBLISHED%-bluspark-*}"
      PRE_KERNEL_FULL="${LATEST_PUBLISHED##*-bluspark-}"
      PRE_KERNEL="${PRE_KERNEL_FULL%%-*}"
      if [[ "$PRE_KERNEL_FULL" != "$PRE_KERNEL" ]]; then
        PRE_REVISION="${PRE_KERNEL_FULL#"$PRE_KERNEL"}"
        PRE_REVISION="${PRE_REVISION#-}"
      fi
      ;;
    *)
      PRE_BASE="$LATEST_PUBLISHED"
      ;;
  esac
fi

# ---- 3.5 时间戳/版本可靠性 ------------------------------------------------
if [[ ! "$BUILD_TIMESTAMP" =~ ^[0-9]+$ ]]; then
  err "构建时间戳不是整数：${BUILD_TIMESTAMP}"
  exit 1
fi
if [[ -n "$LATEST_PUBLISHED_AT" && "$LATEST_PUBLISHED_AT" =~ ^[0-9]+$ ]]; then
  if (( BUILD_TIMESTAMP <= LATEST_PUBLISHED_AT )); then
    err "构建时间戳不可靠，已中止："
    err "  本次 ${BUILD_TIMESTAMP}（${BUILD_DATE_HUMAN}）"
    err "  上一版 ${LATEST_PUBLISHED} 发布于 ${LATEST_PUBLISHED_AT}"
    err "新包时间戳必须严格晚于上一版 release，否则设备会把它当成旧包丢弃。"
    exit 1
  fi
fi
if [[ -n "$PREV_BUILD_TIMESTAMP" && "$PREV_BUILD_TIMESTAMP" =~ ^[0-9]+$ ]] \
   && (( BUILD_TIMESTAMP <= PREV_BUILD_TIMESTAMP )); then
  err "构建时间戳不可靠：本次 ${BUILD_TIMESTAMP} 不晚于上一版实际构建时间 ${PREV_BUILD_TIMESTAMP}"
  exit 1
fi

# 防止手动 TARGET_VERSION 或上游 API 异常导致 base / 内核版本倒退。
if [[ -n "$LATEST_PUBLISHED" ]]; then
  PRE_DATE_COMPACT="$(printf '%s' "$PRE_BASE" \
    | sed -nE 's/^[0-9.]+-([0-9]{8})-.*$/\1/p' | head -n1)"
  NEW_DATE_COMPACT="${UPSTREAM_DATE//-/}"
  if [[ -n "$PRE_DATE_COMPACT" && "$NEW_DATE_COMPACT" =~ ^[0-9]{8}$ ]]; then
    if (( 10#$NEW_DATE_COMPACT < 10#$PRE_DATE_COMPACT )); then
      err "上游构建日期倒退：${PRE_DATE_COMPACT} → ${NEW_DATE_COMPACT}；拒绝构建"
      exit 1
    fi
  fi

  PRE_VER="$(printf '%s' "$PRE_BASE" | sed -nE 's/^([0-9]+\.[0-9]+)-.*$/\1/p')"
  CUR_VER="${UPSTREAM_BASE%%-*}"
  if [[ -n "$PRE_VER" && "$PRE_VER" != "$CUR_VER" ]]; then
    if [[ "$(printf '%s\n%s\n' "$PRE_VER" "$CUR_VER" | sort -V | tail -n1)" != "$CUR_VER" ]]; then
      err "上游主版本倒退：${PRE_VER} → ${CUR_VER}；拒绝构建"
      exit 1
    fi
  fi

  if [[ -n "$PRE_KERNEL" && "$PRE_KERNEL" =~ ^[0-9]+$ ]]; then
    if (( 10#$KERNEL_VERSION < 10#$PRE_KERNEL )); then
      err "blu_spark 内核版本倒退：${PRE_KERNEL} → ${KERNEL_VERSION}；拒绝构建"
      exit 1
    fi
  fi
fi

# ---- 3.6 目标 tag 是否已经发布 ---------------------------------------------
TAG_PUBLISHED=false
TAG_DRAFT=false
if printf '%s' "$RELEASES_JSON" | jq -e --arg t "$CANDIDATE_VERSION" \
     'any(.[]; .tagName == $t and (.isDraft | not))' >/dev/null 2>&1; then
  TAG_PUBLISHED=true
fi
if printf '%s' "$RELEASES_JSON" | jq -e --arg t "$CANDIDATE_VERSION" \
     'any(.[]; .tagName == $t and .isDraft)' >/dev/null 2>&1; then
  TAG_DRAFT=true
fi

# ---- 4. 是否需要构建 -------------------------------------------------------
FORCE="${FORCE_BUILD:-false}"
SHOULD_BUILD=false
BUILD_REASON=""
UP_CHANGED=false
KR_CHANGED=false
if [[ -z "$LATEST_PUBLISHED" ]]; then
  UP_CHANGED=true
  KR_CHANGED=true
else
  [[ "$PRE_BASE" != "$UPSTREAM_BASE" ]] && UP_CHANGED=true
  [[ "$PRE_KERNEL" != "$KERNEL_VERSION" ]] && KR_CHANGED=true
fi

if [[ -z "$LATEST_PUBLISHED" ]]; then
  SHOULD_BUILD=true
  BUILD_REASON="首次构建"
  UPSTREAM_VERSION="$CANDIDATE_VERSION"
elif [[ "$UP_CHANGED" != "true" && "$KR_CHANGED" != "true" && -z "$REBUILD_REVISION" ]]; then
  if [[ "$FORCE" == "true" ]]; then
    err "上游与内核均未变化，但该版本（${CANDIDATE_VERSION}）不能原地重建。"
    err "GitHub Release 已不可变；请通过 workflow_dispatch 的 rebuild_revision 指定新后缀（如 r2）。"
    exit 1
  fi
  SHOULD_BUILD=false
  BUILD_REASON="上游与内核均未变化（当前发布：${LATEST_PUBLISHED}）"
  # 不构建时，Pages 同步应以已发布的最新 tag 为准（可能带 -rN 后缀）。
  UPSTREAM_VERSION="$LATEST_PUBLISHED"
elif [[ "$TAG_PUBLISHED" == "true" ]]; then
  if [[ "$FORCE" == "true" || -n "$REBUILD_REVISION" ]]; then
    err "目标版本 ${CANDIDATE_VERSION} 已经发布且不可变，不能原地重建。"
    err "请为本次修复指定一个尚未使用的 rebuild_revision（例如 r2/r3）。"
    exit 1
  fi
  SHOULD_BUILD=false
  BUILD_REASON="目标版本已发布：${CANDIDATE_VERSION}"
  UPSTREAM_VERSION="$LATEST_PUBLISHED"
else
  SHOULD_BUILD=true
  UPSTREAM_VERSION="$CANDIDATE_VERSION"
  if [[ -n "$REBUILD_REVISION" ]]; then
    BUILD_REASON="指定重建后缀（${UPSTREAM_SEMVER} → ${CANDIDATE_VERSION}）"
  elif [[ "$UP_CHANGED" == "true" && "$KR_CHANGED" == "true" ]]; then
    BUILD_REASON="上游与内核均有更新（内核 ${PRE_KERNEL:-无} → ${KERNEL_VERSION}）"
  elif [[ "$UP_CHANGED" == "true" ]]; then
    BUILD_REASON="上游更新（${PRE_BASE} → ${UPSTREAM_BASE}），内核 ${KERNEL_VERSION} 未变"
  elif [[ "$KR_CHANGED" == "true" ]]; then
    BUILD_REASON="内核更新（${PRE_KERNEL:-无} → ${KERNEL_VERSION}），上游 ${UPSTREAM_BASE} 未变"
  fi
  [[ "$FORCE" == "true" ]] && BUILD_REASON="${BUILD_REASON}（force）"
fi

if [[ "$TAG_DRAFT" == "true" ]]; then
  warn "检测到未发布的草稿 Release ${CANDIDATE_VERSION}（上次发布中断）；本次将重新构建并续传/发布"
fi

# ---- 5. 输出 ---------------------------------------------------------------
info "构建原因: ${BUILD_REASON}"
info "目标版本: ${UPSTREAM_VERSION}"
info "  上游  : ${UPSTREAM_BASE}"
info "  内核  : ${KERNEL_VERSION}（${KERNEL_TAG}）"
info "  OTA   : ${OTA_FILENAME}（${OTA_SIZE} bytes, unix=${UPSTREAM_DATETIME}）"
if [[ -n "$LATEST_PUBLISHED" ]]; then
  info "上一版已发布: ${LATEST_PUBLISHED}（publishedAt=${LATEST_PUBLISHED_ISO:-?}，build=${PREV_BUILD_TIMESTAMP:-${LATEST_PUBLISHED_AT:-?}}）"
fi

cat > "$WORK_DIR/upstream.env" <<EOF
UPSTREAM_BASE='${UPSTREAM_BASE}'
UPSTREAM_VERSION='${UPSTREAM_VERSION}'
UPSTREAM_DATETIME='${UPSTREAM_DATETIME}'
UPSTREAM_TYPE='${UPSTREAM_TYPE}'
KERNEL_TAG='${KERNEL_TAG}'
KERNEL_VERSION='${KERNEL_VERSION}'
REBUILD_REVISION='${REBUILD_REVISION}'
BUILD_REASON='${BUILD_REASON}'
BUILD_TIMESTAMP='${BUILD_TIMESTAMP}'
BUILD_DATE_HUMAN='${BUILD_DATE_HUMAN}'
BUILD_TIME_SOURCE='${BUILD_TIME_SOURCE}'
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
