#!/usr/bin/env bash
# ============================================================================
#  09-pages-sync.sh —— GitHub Pages 状态检查 + 目标 updates.json 准备
#
#  解决的问题：
#    1. 即使本次「无需构建」（没有新上游版本），也要检查线上 Pages 上的
#       updates.json 是否与最新 Release 一致；不一致则触发重新部署。
#    2. 把 Pages 配置/线上版本/是否需要部署等信息写进 CI build summary。
#
#  判定依据：比较「目标 updates.json」与「线上 updates.json」的
#            version + files[0].sha256 + files[0].url 三元组。
#
#  目标 updates.json 的来源（按优先级）：
#    a) 本次构建产物      $PAGES_DIR/updates.json
#    b) 最近一次运行归档   工作流产物 pages-content（只存 CI，不进 Release）
#    两者都没有 → 只按最新 Release 的 tag 判断线上是否落后，不部署
#    （绝不拿残缺内容覆盖线上，否则会破坏流式更新）
#
#  输出（$GITHUB_OUTPUT）：needs_deploy / target_version / remote_version /
#                          pages_json_url / pages_base_url / reason
# ============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

step "09: 检查 GitHub Pages 状态"
resolve_paths
require_cmds curl python3

# 与 build-release.yml 里归档 updates.json 的 artifact 名称保持一致
PAGES_CONTENT_ARTIFACT="pages-content"

if [[ -z "${GITHUB_REPOSITORY:-}" ]]; then
  warn "非 CI 环境（无 GITHUB_REPOSITORY），跳过 Pages 检查"
  exit 0
fi

OWNER="${GITHUB_REPOSITORY%%/*}"
REPO="${GITHUB_REPOSITORY##*/}"

# ---- 1. 站点地址 ------------------------------------------------------------
# 账号主页仓库（<owner>.github.io）挂在站点根，其余仓库挂在 /<repo>/
if [[ "$REPO" == "${OWNER}.github.io" ]]; then
  PAGES_BASE="https://${OWNER}.github.io"
else
  PAGES_BASE="https://${OWNER}.github.io/${REPO}"
fi
PAGES_JSON_URL="${PAGES_BASE}/updates.json"

# ---- 2. 目标版本 + 目标 updates.json ---------------------------------------
UPSTREAM_VERSION="${UPSTREAM_VERSION:-}"
if [[ -z "$UPSTREAM_VERSION" && -f "$WORK_DIR/upstream.env" ]]; then
  # shellcheck disable=SC1090
  source "$WORK_DIR/upstream.env" || true
  UPSTREAM_VERSION="${UPSTREAM_VERSION:-}"
fi

# 最新 Release 的 tag；本项目的 tag 就等于版本号
LATEST_TAG="${UPSTREAM_VERSION:-}"
if [[ -z "$LATEST_TAG" ]]; then
  TAGS_JSON="$(gh release list --repo "$GITHUB_REPOSITORY" --limit 100 \
                 --json tagName,isDraft,publishedAt 2>/dev/null || true)"
  LATEST_TAG="$(printf '%s' "$TAGS_JSON" | python3 -c '
import json, sys
try:
    rows = json.load(sys.stdin)
except Exception:
    rows = []
rows = [r for r in rows if isinstance(r, dict) and r.get("publishedAt") and not r.get("isDraft")]
rows.sort(key=lambda r: r.get("publishedAt") or "", reverse=True)
print(rows[0].get("tagName", "") if rows else "")
' 2>/dev/null || true)"
fi
info "最新 Release tag：${LATEST_TAG:-（无）}"

# ---- 2.5 目标 Release 必须已经发布，才允许更新 Pages -----------------------
# 不能用 upstream.env 的 UPSTREAM_VERSION 直接当作“已发布版本”：构建失败时
# 它可能指向一个草稿/不存在的 tag。必须通过 Release API 确认 draft=false，
# 并且稍后核对 updates.json 与 Release 资产摘要完全一致。
RELEASE_JSON="$TMP_DIR/release.json"
RELEASE_READY=false
if [[ -n "$LATEST_TAG" ]]; then
  if gh api "repos/${GITHUB_REPOSITORY}/releases/tags/${LATEST_TAG}" \
       > "$RELEASE_JSON" 2>"$TMP_DIR/release-api.err"; then
    RELEASE_READY="$(python3 - "$RELEASE_JSON" "$LATEST_TAG" <<'PY'
import json
import sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    print("false")
    sys.exit(0)
print("true" if d.get("draft") is False and d.get("tag_name") == sys.argv[2] else "false")
PY
)"
  else
    warn "无法读取 Release ${LATEST_TAG}：$(head -n1 "$TMP_DIR/release-api.err" 2>/dev/null || echo '未知错误')"
  fi
fi
if [[ -n "$LATEST_TAG" && "$RELEASE_READY" != "true" ]]; then
  warn "目标 Release ${LATEST_TAG} 尚未发布或无法验证，本次不会部署 Pages"
fi

verify_updates_file() {
  local updates="$1"
  [[ "$RELEASE_READY" == "true" ]] || return 1
  python3 "$TOOLKIT_ROOT/scripts/verify-updates-release.py" \
    --updates "$updates" --release "$RELEASE_JSON" --tag "$LATEST_TAG"
}

DESIRED_JSON="$PAGES_DIR/updates.json"
DESIRED_SRC=""

# 从最近几次运行里取回被归档的 updates.json（工作流产物，不进 Release）
# 只在「本次没有构建产物」时才会被调用；且归档里的版本必须等于最新 Release，
# 避免构建失败时把旧版本的 JSON 覆盖到线上。
fetch_updates_from_artifacts() {
  local rid src ver runs errf first_err
  [[ -n "$LATEST_TAG" ]] || return 1
  [[ "$RELEASE_READY" == "true" ]] || return 1
  errf="$TMP_DIR/gh-run.err"

  runs="$(gh run list --repo "$GITHUB_REPOSITORY" --workflow build-release.yml \
            --limit 10 --json databaseId,conclusion \
            --jq '.[] | select(.conclusion == "success") | .databaseId' \
            2>"$errf" || true)"
  if [[ -z "$runs" ]]; then
    warn "无法列出历史运行（复用归档失败）：$(head -n1 "$errf" 2>/dev/null || echo '未知原因')"
    return 1
  fi

  first_err=""
  while read -r rid; do
    [[ -z "$rid" || "$rid" == "${GITHUB_RUN_ID:-}" ]] && continue
    src="$TMP_DIR/pages-artifact-$rid"
    rm -rf "$src"
    if ! gh run download "$rid" --repo "$GITHUB_REPOSITORY" \
           --name "$PAGES_CONTENT_ARTIFACT" --dir "$src" 2>"$errf"; then
      [[ -z "$first_err" ]] && first_err="$(head -n1 "$errf" 2>/dev/null || true)"
      continue
    fi
    [[ -f "$src/updates.json" ]] || continue
    ver="$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print((d[0] or {}).get("version","") if isinstance(d,list) and d else "")' "$src/updates.json" 2>/dev/null || true)"
    if [[ "$ver" != "$LATEST_TAG" ]]; then
      info "跳过运行 $rid 的归档（版本 ${ver:-未知} ≠ 最新 Release ${LATEST_TAG}）"
      continue
    fi
    if ! verify_updates_file "$src/updates.json" >/dev/null 2>&1; then
      info "跳过运行 $rid 的归档（updates.json 与 Release ${LATEST_TAG} 资产不一致）"
      continue
    fi
    mkdir -p "$PAGES_DIR"
    cp "$src/updates.json" "$DESIRED_JSON"
    return 0
  done <<<"$runs"

  if [[ -n "$first_err" ]]; then
    warn "未能取回归档的 updates.json：${first_err}"
  else
    warn "最近 10 次运行都没有 pages-content 归档（该功能上线前完成的构建不会留下归档）"
  fi
  return 1
}

DESIRED_LOCAL="false"
if [[ -f "$DESIRED_JSON" ]]; then
  DESIRED_LOCAL="true"
  DESIRED_SRC="本次构建产物"
elif fetch_updates_from_artifacts; then
  DESIRED_SRC="最近一次运行归档的 updates.json"
fi

if [[ -n "$DESIRED_SRC" ]]; then
  info "目标 updates.json 来源：${DESIRED_SRC}"
elif [[ -n "$LATEST_TAG" ]]; then
  warn "未取得 updates.json 内容（本次未构建，也没有可复用的归档）；本次只按 tag 判断线上是否落后"
else
  warn "仓库尚无任何 Release，无法确定目标版本"
fi

# ---- 3. Pages 站点配置 ------------------------------------------------------
PAGES_STATE="unknown"
PAGES_BUILD_TYPE=""
PAGES_HTML_URL=""
PAGES_SITE_STATUS=""
if gh api "repos/${GITHUB_REPOSITORY}/pages" > "$TMP_DIR/pages.json" 2>/dev/null; then
  PAGES_STATE="enabled"
  python3 - "$TMP_DIR/pages.json" > "$TMP_DIR/pages-info.env" <<'PY'
import json, sys


def q(v):
    return "'" + str(v).replace("'", "'\\''") + "'"


with open(sys.argv[1], "rb") as f:
    d = json.load(f)
print("PAGES_BUILD_TYPE=" + q(d.get("build_type", "") or ""))
print("PAGES_HTML_URL=" + q(d.get("html_url", "") or ""))
print("PAGES_SITE_STATUS=" + q(d.get("status", "") or ""))
PY
  # shellcheck disable=SC1090
  source "$TMP_DIR/pages-info.env" || true
  PAGES_BUILD_TYPE="${PAGES_BUILD_TYPE:-}"
  PAGES_HTML_URL="${PAGES_HTML_URL:-}"
  PAGES_SITE_STATUS="${PAGES_SITE_STATUS:-}"
else
  PAGES_STATE="not_enabled"
fi

if [[ "$PAGES_STATE" == "enabled" && "$PAGES_BUILD_TYPE" != "workflow" ]]; then
  warn "Pages 的 Source 是 '${PAGES_BUILD_TYPE}'；必须改成 'GitHub Actions'"
  warn "  Settings → Pages → Build and deployment → Source = GitHub Actions"
  warn "  否则 deploy-pages 会失败：Error: Deployment failed, try again later."
fi

# ---- 4. 读取线上 updates.json ----------------------------------------------
REMOTE_JSON="$TMP_DIR/remote-updates.json"
rm -f "$REMOTE_JSON"
REMOTE_OK=0
if curl -fsSL --retry 3 --retry-delay 2 --max-time 30 \
     -H 'Cache-Control: no-cache' \
     "${PAGES_JSON_URL}?v=$(date +%s)" -o "$REMOTE_JSON" 2>/dev/null; then
  REMOTE_OK=1
fi

# ---- 4.5 最后兜底：没有内容且线上确实落后/缺失时，从 Release 的 OTA 重建 ----
# 默认关闭（要下载约 1.5GB）；CI 由 workflow 显式开启。
REMOTE_VERSION_HINT=""
if [[ "$REMOTE_OK" -eq 1 ]]; then
  REMOTE_VERSION_HINT="$(python3 -c 'import json,sys
try:
    d = json.load(open(sys.argv[1]))
    print((d[0] or {}).get("version", "") if isinstance(d, list) and d else "")
except Exception:
    print("")' "$REMOTE_JSON" 2>/dev/null || true)"
fi

if [[ "$RELEASE_READY" == "true" && -z "$DESIRED_SRC" && -n "$LATEST_TAG" \
      && "${RECONSTRUCT_FROM_RELEASE:-false}" == "true" ]] \
   && { [[ "$REMOTE_OK" -eq 0 ]] || [[ "$REMOTE_VERSION_HINT" != "$LATEST_TAG" ]]; }; then
  warn "未取到 updates.json 且线上为 ${REMOTE_VERSION_HINT:-（缺失）}，改用 Release ${LATEST_TAG} 的 OTA 现场重建（需下载约 1.5GB）"
  if TARGET_VERSION="$LATEST_TAG" bash "$TOOLKIT_ROOT/scripts/10-bootstrap-pages.sh"; then
    # 已经落到 $DESIRED_JSON；顺手让本次运行把它归档，下次就不用再下载
    DESIRED_LOCAL="true"
    DESIRED_SRC="从 Release ${LATEST_TAG} 的 OTA 重建"
  else
    warn "从 Release 重建 updates.json 失败"
  fi
fi

# ---- 5. 比较 ----------------------------------------------------------------
python3 - \
  "$([[ -f "$DESIRED_JSON" ]] && echo "$DESIRED_JSON" || echo '-')" \
  "$REMOTE_JSON" "$REMOTE_OK" "$LATEST_TAG" > "$TMP_DIR/compare.env" <<'PY'
import json
import os
import sys

desired_path, remote_path = sys.argv[1], sys.argv[2]
remote_ok = sys.argv[3] == "1"
latest_tag = sys.argv[4] if len(sys.argv) > 4 else ""


def load(p):
    if not p or p == "-" or not os.path.exists(p):
        return None
    try:
        with open(p, "rb") as f:
            return json.load(f)
    except Exception:
        return None


def ident(d):
    if not isinstance(d, list) or not d:
        return None
    build = d[0] or {}
    files = build.get("files") or []
    f0 = files[0] if files else {}
    f0 = f0 or {}
    return {
        "version": build.get("version") or "",
        "datetime": build.get("datetime") or 0,
        "sha256": f0.get("sha256") or "",
        "url": f0.get("url") or "",
    }


def q(v):
    return "'" + str(v).replace("'", "'\\''") + "'"


desired = ident(load(desired_path))
remote = ident(load(remote_path)) if remote_ok else None
needs = "true" if (desired is not None and desired != remote) else "false"
# 目标版本：有内容用内容里的 version，否则退回最新 Release 的 tag
target = (desired["version"] if desired else latest_tag) or ""
behind = "true" if (latest_tag and (remote is None or remote["version"] != latest_tag)) else "false"

print("DESIRED_FOUND=" + q("true" if desired else "false"))
print("DESIRED_VERSION=" + q(desired["version"] if desired else ""))
print("DESIRED_SHA=" + q(desired["sha256"] if desired else ""))
print("TARGET_VERSION=" + q(target))
# 目标内容的构建时间戳：优先用目标 updates.json 的 datetime，取不到再退回线上那份
print("TARGET_DATETIME=" + q(str((desired["datetime"] if desired else 0)
                              or (remote["datetime"] if remote else 0)
                              or "")))
print("REMOTE_VERSION=" + q(remote["version"] if remote else ""))
print("REMOTE_SHA=" + q(remote["sha256"] if remote else ""))
print("REMOTE_BEHIND_LATEST=" + q(behind))
print("COMPUTED_NEEDS_DEPLOY=" + q(needs))
PY
# shellcheck disable=SC1090
source "$TMP_DIR/compare.env" || true
DESIRED_FOUND="${DESIRED_FOUND:-false}"
DESIRED_VERSION="${DESIRED_VERSION:-}"
DESIRED_SHA="${DESIRED_SHA:-}"
TARGET_VERSION="${TARGET_VERSION:-${LATEST_TAG:-}}"
TARGET_DATETIME="${TARGET_DATETIME:-}"
REMOTE_VERSION="${REMOTE_VERSION:-}"
REMOTE_SHA="${REMOTE_SHA:-}"
REMOTE_BEHIND_LATEST="${REMOTE_BEHIND_LATEST:-false}"
COMPUTED_NEEDS_DEPLOY="${COMPUTED_NEEDS_DEPLOY:-false}"
TARGET_SHA="${DESIRED_SHA:-}"

DESIRED_VERIFIED=false
if [[ "$DESIRED_FOUND" == "true" && "$RELEASE_READY" == "true" ]]; then
  if verify_updates_file "$DESIRED_JSON" >/dev/null 2>&1; then
    DESIRED_VERIFIED=true
  else
    warn "updates.json 与 Release ${LATEST_TAG} 的资产不一致，禁止部署"
  fi
fi

# ---- 6. 结论 ----------------------------------------------------------------
NEEDS_DEPLOY="false"
REASON=""
if [[ "$PAGES_STATE" != "enabled" ]]; then
  REASON="Pages 未启用：请在 Settings → Pages 把 Source 设为 GitHub Actions"
elif [[ -z "$LATEST_TAG" ]]; then
  REASON="仓库尚无 Release，跳过部署"
elif [[ "$RELEASE_READY" != "true" ]]; then
  REASON="目标 Release ${LATEST_TAG} 尚未发布或无法验证，跳过部署"
elif [[ "$DESIRED_FOUND" != "true" ]]; then
  if [[ "$REMOTE_BEHIND_LATEST" == "true" ]]; then
    REASON="线上版本 ${REMOTE_VERSION:-（缺失）} 落后于最新 Release ${LATEST_TAG}，但本次没有可复用的 updates.json，无法自动重部署（重新构建一次即可修复）"
  else
    REASON="线上已与最新 Release ${LATEST_TAG} 一致，无需重新部署"
  fi
elif [[ "$DESIRED_VERIFIED" != "true" ]]; then
  REASON="updates.json 与目标 Release 的资产校验失败，跳过部署"
elif [[ "$COMPUTED_NEEDS_DEPLOY" == "true" ]]; then
  NEEDS_DEPLOY="true"
  if [[ -z "$REMOTE_SHA" ]]; then
    REASON="线上 updates.json 缺失或无法解析，需要部署"
  else
    REASON="线上版本 ${REMOTE_VERSION} 与目标版本 ${TARGET_VERSION} 不一致，需要重新部署"
  fi
else
  REASON="线上已是最新（${TARGET_VERSION}），无需重新部署"
fi

ok "Pages 判定：needs_deploy=${NEEDS_DEPLOY}（${REASON}）"

# 线上落后但本次没有可用内容 —— 在运行页面上给一条显眼的 warning 注解
if [[ "$NEEDS_DEPLOY" != "true" && "$REMOTE_BEHIND_LATEST" == "true" ]]; then
  echo "::warning::线上版本 ${REMOTE_VERSION:-（缺失）} 落后于最新 Release ${LATEST_TAG}，但本次没有可用的 updates.json；可运行 Bootstrap Pages 工作流，或按新的 rebuild_revision 重新发布"
fi

# ---- 7. 供 upload-pages-artifact 使用的最小站点首页 -------------------------
if [[ "$NEEDS_DEPLOY" == "true" && ! -f "$PAGES_DIR/index.html" ]]; then
  cat > "$PAGES_DIR/index.html" <<'HTML'
<!doctype html>
<meta charset="utf-8">
<title>LineageOS OTA 更新源</title>
<h1>OTA 更新源</h1>
<p>更新器地址：<code>updates.json</code>（LineageOS 24 裸数组格式）</p>
<p><a href="updates.json">查看 updates.json</a></p>
HTML
fi

# ---- 8. 输出 ----------------------------------------------------------------
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  {
    echo "needs_deploy=${NEEDS_DEPLOY}"
    echo "target_version=${TARGET_VERSION}"
    echo "target_datetime=${TARGET_DATETIME}"
    echo "target_sha=${TARGET_SHA}"
    echo "latest_tag=${LATEST_TAG:-}"
    echo "release_ready=${RELEASE_READY}"
    echo "desired_verified=${DESIRED_VERIFIED}"
    echo "desired_local=${DESIRED_LOCAL}"
    echo "desired_src=${DESIRED_SRC:-}"
    echo "remote_version=${REMOTE_VERSION}"
    echo "pages_json_url=${PAGES_JSON_URL}"
    echo "pages_base_url=${PAGES_BASE}"
    echo "pages_state=${PAGES_STATE}"
    echo "pages_build_type=${PAGES_BUILD_TYPE}"
    echo "reason=${REASON}"
  } >> "$GITHUB_OUTPUT"
fi

if [[ -n "${TARGET_DATETIME:-}" ]]; then
  TARGET_DATETIME_HUMAN="$(date -u -d "@${TARGET_DATETIME}" '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null || echo '')"
  TARGET_DATETIME_LABEL="${TARGET_DATETIME_HUMAN:-未知}（Unix ${TARGET_DATETIME}）"
else
  TARGET_DATETIME_LABEL="（未知）"
fi

{
  echo ""
  echo "### GitHub Pages 状态"
  echo ""
  echo "| 项 | 值 |"
  echo "| --- | --- |"
  echo "| Pages 启用 | ${PAGES_STATE} |"
  echo "| Source 类型 | ${PAGES_BUILD_TYPE:-（未知）} |"
  echo "| 站点地址 | ${PAGES_HTML_URL:-$PAGES_BASE} |"
  echo "| updates.json | ${PAGES_JSON_URL} |"
  echo "| 目标版本 | ${TARGET_VERSION:-（无已发布版本）} |"
  echo "| 目标版本构建时间 | ${TARGET_DATETIME_LABEL} |"
  echo "| 目标内容来源 | ${DESIRED_SRC:-（未取得 updates.json，仅按 Release tag 判断）} |"
  echo "| 最新 Release | ${LATEST_TAG:-（无）} |"
  echo "| Release 已发布且已验证 | ${RELEASE_READY} |"
  echo "| updates.json 与 Release 资产一致 | ${DESIRED_VERIFIED} |"
  echo "| 目标 OTA sha256 | ${TARGET_SHA:-（未知）} |"
  echo "| 线上版本 | ${REMOTE_VERSION:-（缺失/无法解析）} |"
  echo "| 是否需要部署 | ${NEEDS_DEPLOY} |"
  echo "| 判定 | ${REASON} |"
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"

ok "09 完成"
