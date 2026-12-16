#!/usr/bin/env bash
# ============================================================================
#  05-package.sh —— 生成线刷包 + updates.json
#
#  - ota extract --all --fastboot : 提取全部镜像 + 生成线刷目录（含 fastboot-info.txt）
#  - 打包线刷 zip
#  - 调 gen-updates-json.py 生成 updates.json（裸数组，LineageOS 24 格式）
#  产物: $OUT_DIR/${UPSTREAM_VERSION}-fastboot.zip + $PAGES_DIR/updates.json
# ============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

step "05: 生成线刷包 + updates.json"
resolve_paths
require_cmds zip stat

source "$WORK_DIR/upstream.env"

AVB_PKMD="$KEYS_DIR/avb_pkmd.bin"

# ---- 0. 最终产物时间戳兜底校验 ---------------------------------------------
# 04 已经改过并校验过 OTA metadata / payload manifest；这里再确认最终发布
# 的 zip 确实同时带有 BUILD_TIMESTAMP。即使产物被替换或中间步骤出错，也不能
# 生成一个“更新器认为新、update_engine 认为旧”的 updates.json。
info "校验最终 OTA 的 metadata / payload 时间戳"
python3 "$TOOLKIT_ROOT/scripts/verify-ota-timestamps.py" \
  --ota "$PATCHED_OTA" --timestamp "$BUILD_TIMESTAMP"

# ---- 1. 提取线刷镜像 --------------------------------------------------------
info "提取线刷镜像（--all 提取全部分区 + --fastboot 生成 fastboot-info.txt）"
FASTBOOT_DIR="$OUT_DIR/fastboot"
rm -rf "$FASTBOOT_DIR"
mkdir -p "$FASTBOOT_DIR"
# 必须用 --all：默认只提取"可能被补丁"的镜像(system+boot+vbmeta)，会漏掉
# product/system_ext/vendor/system_dlkm/vendor_dlkm 等动态分区，导致线刷包不完整。
"$AVBROOT_BIN" ota extract -i "$PATCHED_OTA" -d "$FASTBOOT_DIR" --all --fastboot

# 加入 bootloader 信任根公钥 + 一键线刷脚本（脚本内含「刷入信任根」步骤）
cp "$AVB_PKMD" "$FASTBOOT_DIR/avb_pkmd.bin"
cp "$TOOLKIT_ROOT/flash/flash-all.sh" "$FASTBOOT_DIR/flash-all.sh"
cp "$TOOLKIT_ROOT/flash/flash-all.bat" "$FASTBOOT_DIR/flash-all.bat"

# ---- 2. 打包线刷 zip --------------------------------------------------------
FASTBOOT_ZIP="$OUT_DIR/${UPSTREAM_VERSION}-fastboot.zip"
info "打包线刷包: $(basename "$FASTBOOT_ZIP")"
rm -f "$FASTBOOT_ZIP"
(cd "$FASTBOOT_DIR" && zip -q -r "$FASTBOOT_ZIP" .)

# 线刷目录解压后有 4GB 级镜像，打包完就没用了；及时删掉，避免发布阶段磁盘告急
rm -rf "$FASTBOOT_DIR"

# ---- 3. 生成 updates.json ---------------------------------------------------
info "生成 updates.json"
mkdir -p "$PAGES_DIR"

# OTA 对外下载地址：GitHub Release 资产（下载器可跟随 302，无需直连 200）
if [[ -n "${GITHUB_REPOSITORY:-}" ]]; then
  OTA_DOWNLOAD_URL="https://github.com/${GITHUB_REPOSITORY}/releases/download/${UPSTREAM_VERSION}/${UPSTREAM_VERSION}-ota.zip"
else
  OTA_DOWNLOAD_URL="${UPDATER_BASE_URL%/updates.json}/${UPSTREAM_VERSION}-ota.zip"
fi

# datetime 用「本次构建时间」而非上游 post-timestamp：更新器是按时间戳判断新旧的，
# 只有它严格大于设备当前 ro.build.date.utc 才会被当成可用更新（内核单独更新的包也依赖这点）。
# 注意：这里**不允许回退**到上游时间，否则方案 B 会静默失效（设备永远看不到纯内核更新）。
if [[ -z "${BUILD_TIMESTAMP:-}" || ! "$BUILD_TIMESTAMP" =~ ^[0-9]+$ ]]; then
  err "BUILD_TIMESTAMP 缺失或不是整数（当前值：${BUILD_TIMESTAMP:-<空>}），拒绝生成 updates.json"
  exit 1
fi
BUILD_DATETIME="$BUILD_TIMESTAMP"

python3 "$TOOLKIT_ROOT/scripts/gen-updates-json.py" \
  --ota "$PATCHED_OTA" \
  --url "$OTA_DOWNLOAD_URL" \
  --version "$UPSTREAM_VERSION" \
  --type "${UPSTREAM_TYPE,,}" \
  --os-patch-level "${OS_PATCH_LEVEL:-}" \
  --os-sdk-level "${OS_SDK_LEVEL:-}" \
  --datetime "$BUILD_DATETIME" \
  --out "$PAGES_DIR/updates.json"

# ---- 交叉校验：updates.json 的 datetime 必须与本构建时间戳一致 ----------------
# 这是方案 B 的关键不变量（服务器说的时间 == 设备自报的 ro.build.date.utc）。
# 不一致就意味着设备端会判错新旧，直接失败，不发布。
info "校验 updates.json 的 datetime 与构建时间戳一致"
python3 - "$PAGES_DIR/updates.json" "$BUILD_TIMESTAMP" <<'PYCHECK'
import json, sys

path, expect = sys.argv[1], int(sys.argv[2])
with open(path, encoding="utf-8") as fh:
    data = json.load(fh)
if not isinstance(data, list) or not data:
    print("[ERROR] updates.json 不是非空数组", file=sys.stderr)
    sys.exit(1)
got = int(data[0].get("datetime") or 0)
if got != expect:
    print(f"[ERROR] updates.json datetime={got} 与构建时间戳={expect} 不一致", file=sys.stderr)
    sys.exit(1)
print(f"[ OK ] updates.json datetime={got} 与构建时间戳一致")
PYCHECK

cat >> "$WORK_DIR/upstream.env" <<EOF
FASTBOOT_ZIP='$FASTBOOT_ZIP'
OTA_DOWNLOAD_URL='$OTA_DOWNLOAD_URL'
EOF
ok "05 完成"
