#!/usr/bin/env bash
# ============================================================================
#  03-patch-product.sh —— 修改 product 分区：更新源地址 + 构建时间
#
#  流程: ota extract -p product → avb unpack(→raw.img) → debugfs 改 /etc/build.prop
#        → avb pack(重签+重建 hashtree) → product.new.img
#  写入属性: lineage.updater.uri / ro.build.date.utc / ro.build.date
#  追加 upstream.env: PRODUCT_NEW_IMG
#
#  ⚠️ 路径要点（android init property_service.cpp 源码确认）：
#    Android S 起 product 分区的规范属性文件是 **/product/etc/build.prop**；
#    init 的 load_properties_from_partition() 先读 "/<分区>/etc/build.prop"，
#    成功即返回，绝不加载 legacy 的 /product/build.prop（除非 etc 版缺失且
#    ro.product.build.version.sdk <= 30）。因此必须改 /etc/build.prop，
#    改 /build.prop 会被忽略（属性不生效）。
# ============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

step "03: 修改 product 分区（更新源地址 + LineageOS 版本 + 构建时间）"
resolve_paths
require_cmds debugfs e2fsck

source "$WORK_DIR/upstream.env"

# 构建时间戳是本步骤的核心产物之一（写进 ro.build.date.utc），同时必须与
# updates.json 的 datetime 一致。缺失或格式不对就立刻失败——绝不允许悄悄跳过，
# 否则会发布一个「设备永远看不到更新」的包。
if [[ -z "${BUILD_TIMESTAMP:-}" || ! "$BUILD_TIMESTAMP" =~ ^[0-9]+$ ]]; then
  err "BUILD_TIMESTAMP 缺失或不是整数（当前值：${BUILD_TIMESTAMP:-<空>}）"
  err "它必须由 00-check-upstream.sh 写入 upstream.env；请检查该步骤是否成功。"
  exit 1
fi

# 关于页显示的 LineageOS 版本取自 ro.lineage.version，本步骤会把它改写成我们自己的
# 版本串；若为空会把属性写成空值（关于页显示 unknown），因此同样提前拦截。
if [[ -z "${UPSTREAM_VERSION:-}" ]]; then
  err "UPSTREAM_VERSION 缺失；它由 00-check-upstream.sh 写入 upstream.env"
  exit 1
fi

AVB_KEY="$KEYS_DIR/avb.key"
OTA_ZIP="$DOWNLOAD_DIR/$OTA_FILENAME"

# 分区内属性文件路径（规范位置，见文件头说明）
PROP_IN_IMG="/etc/build.prop"

# ---- 1. 提取 product 分区 ---------------------------------------------------
info "提取 product 分区"
"$AVBROOT_BIN" ota extract -i "$OTA_ZIP" -d "$EXTRACT_DIR" -p product
PRODUCT_IMG="$EXTRACT_DIR/product.img"
[[ -f "$PRODUCT_IMG" ]] || { err "未提取到 product.img"; exit 1; }

# ---- 2. avb unpack → avb.toml + raw.img ------------------------------------
info "avb unpack product.img"
UNPACK_DIR="$MODIFY_DIR/product-unpack"
mkdir -p "$UNPACK_DIR"
(
  cd "$UNPACK_DIR"
  "$AVBROOT_BIN" avb unpack -i "$PRODUCT_IMG"
)
RAW_IMG="$UNPACK_DIR/raw.img"
[[ -f "$RAW_IMG" ]] || { err "未生成 raw.img"; exit 1; }

# ---- 3. debugfs 写入属性（更新源 + 构建时间）--------------------------------
info "写入属性：lineage.updater.uri=${UPDATER_BASE_URL}"
e2fsck -f -y "$RAW_IMG" >/dev/null 2>&1 || true   # 清理脏标志，避免 debugfs -w 拒绝

BP_TMP="$TMP_DIR/build.prop"
BP_VERIFY="$TMP_DIR/build.prop.verify"

# 用 dump（而不是 cat）提取：cat 在部分 debugfs 版本/镜像上会静默返回空，
# 导致后续把只有一行的空文件写回、截断整个 build.prop。
rm -f "$BP_TMP"
debugfs -R "dump $PROP_IN_IMG $BP_TMP" "$RAW_IMG" >/dev/null 2>&1 || true
[[ -s "$BP_TMP" ]] || {
  err "从镜像提取 $PROP_IN_IMG 失败（文件为空或不存在）。"
  err "若官方镜像使用 legacy 布局，请先确认分区内实际属性文件路径后再改。"
  exit 1
}
# 健全性检查：真实 build.prop 必然含 ro.* 属性，否则说明提取不完整
grep -q '^ro\.' "$BP_TMP" || {
  err "提取到的 $PROP_IN_IMG 不含任何 ro.* 属性，疑似提取不完整，已中止（不写回，避免截断）"
  exit 1
}
info "已提取 $PROP_IN_IMG（$(wc -l < "$BP_TMP") 行）"

# 要写入/覆盖的属性 -----------------------------------------------------------
PROPS_TO_SET=("lineage.updater.uri=${UPDATER_BASE_URL}")

# 设置 → 关于手机 → LineageOS 版本：Settings 的 LineageVersionDetailPreferenceController
# 直接 SystemProperties.get("ro.lineage.version")；该属性由 vendor/lineage 的
# PRODUCT_PRODUCT_PROPERTIES 落在本文件。更新器不读它（UpdatesRepository.filterUpdates
# 只用 timestamp / osSdkLevel / releasetype 过滤），所以改这里只影响展示。
PROPS_TO_SET+=("ro.lineage.version=${UPSTREAM_VERSION}")

# 方案 B：把设备自报的构建时间对齐到本次构建时间。
# 更新器用 ro.build.date.utc（秒）与 updates.json 的 datetime 比较判断新旧，
# 两者一致才能做到「内核单独更新的包能被识别为更新、装完后不再重复提示」。
if [[ -n "${BUILD_TIMESTAMP:-}" ]]; then
  PROPS_TO_SET+=("ro.build.date.utc=${BUILD_TIMESTAMP}")
  if [[ -n "${BUILD_DATE_HUMAN:-}" ]]; then
    PROPS_TO_SET+=("ro.build.date=${BUILD_DATE_HUMAN}")
  fi
fi

CHANGED=false
for kv in "${PROPS_TO_SET[@]}"; do
  key="${kv%%=*}"
  if grep -qxF "$kv" "$BP_TMP"; then
    info "  ${key} 已是目标值，跳过"
    continue
  fi
  if grep -q "^${key}=" "$BP_TMP"; then
    warn "  ${key} 已存在，覆盖为新值"
    grep -v "^${key}=" "$BP_TMP" > "$BP_TMP.cut" || true
    cat "$BP_TMP.cut" > "$BP_TMP"
    rm -f "$BP_TMP.cut"
  else
    info "  ${key} 追加"
  fi
  printf '%s\n' "$kv" >> "$BP_TMP"
  CHANGED=true
done

if [[ "$CHANGED" == "true" ]]; then
  # 写回：删旧 inode → 写入新文件 → 恢复权限位 0644
  debugfs -w -R "rm $PROP_IN_IMG" "$RAW_IMG" >/dev/null 2>&1 || true
  debugfs -w -R "write $BP_TMP $PROP_IN_IMG" "$RAW_IMG" >/dev/null 2>&1 \
    || { err "写入 $PROP_IN_IMG 失败"; exit 1; }
  debugfs -w -R "set_inode_field $PROP_IN_IMG mode 0100644" "$RAW_IMG" >/dev/null 2>&1 || true
  ok "已写回 $PROP_IN_IMG"
else
  warn "所有目标属性均已存在，无需写回"
fi
e2fsck -f -y "$RAW_IMG" >/dev/null 2>&1 || true

# ---- 3b. 写回后校验（绝不静默截断） ----------------------------------------
info "校验写回结果"
rm -f "$BP_VERIFY"
debugfs -R "dump $PROP_IN_IMG $BP_VERIFY" "$RAW_IMG" >/dev/null 2>&1 || true
[[ -s "$BP_VERIFY" ]] || { err "写回后无法从镜像读取 $PROP_IN_IMG"; exit 1; }
grep -q '^ro\.' "$BP_VERIFY" || {
  err "写回后 $PROP_IN_IMG 丢失 ro.* 属性（原内容被破坏），已中止"
  exit 1
}
for kv in "${PROPS_TO_SET[@]}"; do
  grep -qxF "$kv" "$BP_VERIFY" || {
    err "写回后未找到目标属性: ${kv}，已中止"
    exit 1
  }
done
ok "校验通过：$PROP_IN_IMG 含原属性 + ${#PROPS_TO_SET[@]} 项目标属性（共 $(wc -l < "$BP_VERIFY") 行）"

# ---- 4. avb pack（重签 + 重建 hashtree）-------------------------------------
info "avb pack product.img（重签 + 重建 hashtree）"
PASS_ARG=()
[[ -n "${KEY_PASSPHRASE:-}" ]] && PASS_ARG=(--pass-env-var KEY_PASSPHRASE)
(
  cd "$UNPACK_DIR"
  "$AVBROOT_BIN" avb pack -o "$MODIFY_DIR/product.new.img" -k "$AVB_KEY" \
    --recompute-size "${PASS_ARG[@]}"
)
[[ -f "$MODIFY_DIR/product.new.img" ]] || { err "product.new.img 生成失败"; exit 1; }

# 清理中间产物：raw.img 与原始 product.img 都是 2GB 级，留着会把后面的
# 04（还要解 system/product 做校验）和 05（要铺 4GB 线刷镜像）挤爆磁盘。
rm -rf "$UNPACK_DIR" "$EXTRACT_DIR/product.img" 2>/dev/null || true

cat >> "$WORK_DIR/upstream.env" <<EOF
PRODUCT_NEW_IMG='$MODIFY_DIR/product.new.img'
EOF
ok "03 完成"
