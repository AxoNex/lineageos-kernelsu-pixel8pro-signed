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
#    b) Release 资产      <tag>/updates.json（由 06-release.sh 一并上传）
#    两者都没有 → 跳过部署（不拿残缺内容覆盖线上，避免破坏流式更新）
#
#  输出（$GITHUB_OUTPUT）：needs_deploy / target_version / remote_version /
#                          pages_json_url / pages_base_url / reason
# ============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

step "09: 检查 GitHub Pages 状态"
resolve_paths
require_cmds curl python3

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

DESIRED_JSON="$PAGES_DIR/updates.json"
DESIRED_SRC=""
if [[ -f "$DESIRED_JSON" ]]; then
  DESIRED_SRC="本次构建产物"
else
  TAG="${UPSTREAM_VERSION:-}"
  if [[ -z "$TAG" ]]; then
    TAG="$(gh release list --repo "$GITHUB_REPOSITORY" --limit 1 \
             --json tagName --jq '.[0].tagName // empty' 2>/dev/null || true)"
  fi
  if [[ -n "$TAG" ]]; then
    if gh release download "$TAG" --repo "$GITHUB_REPOSITORY" \
         --pattern updates.json --dir "$PAGES_DIR" --clobber >/dev/null 2>&1; then
      UPSTREAM_VERSION="$TAG"
      DESIRED_SRC="Release ${TAG} 的 updates.json 资产"
    fi
  fi
fi
if [[ -n "$DESIRED_SRC" ]]; then
  info "目标 updates.json 来源：${DESIRED_SRC}"
else
  warn "未能取得目标 updates.json（无本次产物，也没有 Release 资产 updates.json）"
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

# ---- 5. 比较 ----------------------------------------------------------------
python3 - \
  "$([[ -f "$DESIRED_JSON" ]] && echo "$DESIRED_JSON" || echo '-')" \
  "$REMOTE_JSON" "$REMOTE_OK" > "$TMP_DIR/compare.env" <<'PY'
import json
import os
import sys

desired_path, remote_path, remote_ok = sys.argv[1], sys.argv[2], sys.argv[3] == "1"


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
        "sha256": f0.get("sha256") or "",
        "url": f0.get("url") or "",
    }


def q(v):
    return "'" + str(v).replace("'", "'\\''") + "'"


desired = ident(load(desired_path))
remote = ident(load(remote_path)) if remote_ok else None
needs = "true" if (desired is not None and desired != remote) else "false"

print("DESIRED_FOUND=" + q("true" if desired else "false"))
print("DESIRED_VERSION=" + q(desired["version"] if desired else ""))
print("DESIRED_SHA=" + q(desired["sha256"] if desired else ""))
print("REMOTE_VERSION=" + q(remote["version"] if remote else ""))
print("REMOTE_SHA=" + q(remote["sha256"] if remote else ""))
print("COMPUTED_NEEDS_DEPLOY=" + q(needs))
PY
# shellcheck disable=SC1090
source "$TMP_DIR/compare.env" || true
DESIRED_FOUND="${DESIRED_FOUND:-false}"
DESIRED_VERSION="${DESIRED_VERSION:-}"
DESIRED_SHA="${DESIRED_SHA:-}"
REMOTE_VERSION="${REMOTE_VERSION:-}"
REMOTE_SHA="${REMOTE_SHA:-}"
COMPUTED_NEEDS_DEPLOY="${COMPUTED_NEEDS_DEPLOY:-false}"

# ---- 6. 结论 ----------------------------------------------------------------
NEEDS_DEPLOY="false"
REASON=""
if [[ "$PAGES_STATE" != "enabled" ]]; then
  REASON="Pages 未启用：请在 Settings → Pages 把 Source 设为 GitHub Actions"
elif [[ "$DESIRED_FOUND" != "true" ]]; then
  REASON="无法确定目标 updates.json，跳过部署（不影响 Release 发布）"
elif [[ "$COMPUTED_NEEDS_DEPLOY" == "true" ]]; then
  NEEDS_DEPLOY="true"
  if [[ -z "$REMOTE_SHA" ]]; then
    REASON="线上 updates.json 缺失或无法解析，需要部署"
  else
    REASON="线上版本 ${REMOTE_VERSION} 与目标版本 ${DESIRED_VERSION} 不一致，需要重新部署"
  fi
else
  REASON="线上已是最新（${DESIRED_VERSION}），无需重新部署"
fi

ok "Pages 判定：needs_deploy=${NEEDS_DEPLOY}（${REASON}）"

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
    echo "target_version=${DESIRED_VERSION}"
    echo "remote_version=${REMOTE_VERSION}"
    echo "pages_json_url=${PAGES_JSON_URL}"
    echo "pages_base_url=${PAGES_BASE}"
    echo "pages_state=${PAGES_STATE}"
    echo "pages_build_type=${PAGES_BUILD_TYPE}"
    echo "reason=${REASON}"
  } >> "$GITHUB_OUTPUT"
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
  echo "| 目标版本 | ${DESIRED_VERSION:-（未知）} |"
  echo "| 线上版本 | ${REMOTE_VERSION:-（缺失/无法解析）} |"
  echo "| 是否需要部署 | ${NEEDS_DEPLOY} |"
  echo "| 判定 | ${REASON} |"
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"

ok "09 完成"
