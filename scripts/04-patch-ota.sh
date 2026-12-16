#!/usr/bin/env bash
# ============================================================================
#  04-patch-ota.sh —— avbroot 重新打包 + 签名 OTA
#
#  - --prepatched <blu_spark boot> : 替换 boot 为 blu_spark 内核（校验兼容）
#  - --replace product <img>       : 替换 product 为改过属性的分区
#  - 自动替换 system/recovery 内 otacerts.zip 为自定义 OTA 证书
#  产物: $OUT_DIR/${UPSTREAM_VERSION}-ota.zip（补丁后的全量 OTA）
# ============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

step "04: avbroot 重新打包 + 签名 OTA"
resolve_paths
source "$WORK_DIR/upstream.env"

# 后面要用它校验「产物里写进去的 ro.build.date.utc」，缺失就没法验证，直接失败
if [[ -z "${BUILD_TIMESTAMP:-}" || ! "$BUILD_TIMESTAMP" =~ ^[0-9]+$ ]]; then
  err "BUILD_TIMESTAMP 缺失或不是整数（当前值：${BUILD_TIMESTAMP:-<空>}），无法校验产物属性"
  exit 1
fi

AVB_KEY="$KEYS_DIR/avb.key"
OTA_KEY="$KEYS_DIR/ota.key"
OTA_CRT="$KEYS_DIR/ota.crt"
AVB_PKMD="$KEYS_DIR/avb_pkmd.bin"
OTA_ZIP="$DOWNLOAD_DIR/$OTA_FILENAME"
PATCHED_OTA="$OUT_DIR/${UPSTREAM_VERSION}-ota.zip"

PASS_AVB_ARG=(); PASS_OTA_ARG=()
if [[ -n "${KEY_PASSPHRASE:-}" ]]; then
  PASS_AVB_ARG=(--pass-avb-env-var KEY_PASSPHRASE)
  PASS_OTA_ARG=(--pass-ota-env-var KEY_PASSPHRASE)
fi

info "ota patch: 替换 boot=blu_spark，替换 product=改过属性，替换 system/recovery 的 otacerts"
# --clear-vbmeta-flags：官方 LineageOS 构建 vbmeta header flags=0x3
#   (HASHTREE_DISABLED|VERIFICATION_DISABLED)，即关闭了 verified boot。
#   回锁 bootloader 需要 verified boot 生效，故清零这些 flag 重新启用，
#   再用 avb.key 重签整个信任链。
PATCH_LOG="$OUT_DIR/avbroot-ota-patch.log"
"$AVBROOT_BIN" ota patch \
  -i "$OTA_ZIP" \
  -o "$PATCHED_OTA" \
  --key-avb "$AVB_KEY" \
  --key-ota "$OTA_KEY" \
  --cert-ota "$OTA_CRT" \
  --prepatched "$BOOT_IMG" \
  --replace product "$PRODUCT_NEW_IMG" \
  --clear-vbmeta-flags \
  "${PASS_AVB_ARG[@]}" "${PASS_OTA_ARG[@]}" 2>&1 | tee "$PATCH_LOG"

# 关键校验：avbroot 必须真的把 system 分区的 otacerts.zip 换成我们的证书。
# 设备上运行的 update_engine 用「当前系统」的 otacerts.zip 校验新 payload；
# 若这里没替换，设备仍信任官方证书 → 安装我们自签的 OTA 会瞬间失败
# （错误码通常是 kDownloadStateInitializationError / 签名校验失败）。
# avbroot 只在成功写回新 zip 后才打印该行，因此可作为「确实替换过」的可靠证据。
if ! grep -q "Patched otacerts.zip offsets in system" "$PATCH_LOG"; then
  err "avbroot 没有替换 system 的 otacerts.zip！"
  err "设备将仍信任官方证书，无法通过内置更新器安装自签 OTA。"
  err "详见 avbroot 输出：$PATCH_LOG"
  exit 1
fi
ok "已确认 system 的 otacerts.zip 已替换为我们的 OTA 证书"

info "校验补丁后 OTA 的签名"
"$AVBROOT_BIN" ota verify -i "$PATCHED_OTA" --cert-ota "$OTA_CRT" --public-key-avb "$AVB_PKMD"

# ---- 产物级校验：payload 偏移 ----
# 【实测根因 2026-11-27】avbroot 产出的 zip，每个条目后面都跟着 16 字节
# data descriptor（`PK\x07\x08` + crc + csize + usize），这是它的固定行为，
# 与 zip 模式无关。逐条累加本地头时若漏算这 16 字节，payload.bin 的真实偏移
# 3250 会被算成 3218，设备更新器照着读得到全零，报
#   invalid delta magic: 00000000 / kDownloadInvalidMetadataMagicString (21)
# 因此 updates.json 的 ota_property_files 必须直接取自 zip 内
# META-INF/com/android/metadata 的真实偏移，不能自行累加。
# 该自检已内置在 gen-updates-json.py（声明偏移处必须是 CrAU，否则 exit 1）。

# 附加校验：ota-property-files 声明的 payload 偏移确实指向 CrAU 魔数
META_TXT="$(unzip -p "$PATCHED_OTA" 'META-INF/com/android/metadata' 2>/dev/null || true)"
DECL_OFF="$(printf '%s\n' "$META_TXT" | tr -d '\r' \
            | grep -oE 'payload\.bin:[0-9]+' | head -n1 | cut -d: -f2 || true)"
if [[ -n "$DECL_OFF" ]]; then
  DECL_MAGIC="$(od -An -tx1 -j "$DECL_OFF" -N 4 "$PATCHED_OTA" 2>/dev/null | tr -d ' \n' || true)"
  if [[ "$DECL_MAGIC" != "43724155" ]]; then
    err "ota-property-files 声明偏移 $DECL_OFF 处不是 CrAU（读到 ${DECL_MAGIC:-空}）"
    exit 1
  fi
  ok "ota-property-files 声明偏移 $DECL_OFF 处为 CrAU"
fi

# ---- 产物级校验：直接确认 system 分区里的 otacerts.zip 就是我们的证书 ----
# 上面那条日志断言只能证明「avbroot 替换了某个它认出来的 otacerts.zip」，
# 无法证明换的是正确的那一个。这里把产物 system 里的真文件抽出来做指纹
# 比对——不一致就当场让构建失败，避免发布一个设备装不上的包。
info "校验产物 system 分区内的 otacerts.zip 证书指纹"
SYSCHECK_DIR="$TMP_DIR/syscheck"
rm -rf "$SYSCHECK_DIR"; mkdir -p "$SYSCHECK_DIR"
"$AVBROOT_BIN" ota extract -i "$PATCHED_OTA" -d "$SYSCHECK_DIR" -p system

OTACERT_ZIP="$SYSCHECK_DIR/otacerts.zip"
if ! debugfs -R "dump /etc/security/otacerts.zip $OTACERT_ZIP" \
        "$SYSCHECK_DIR/system.img" >/dev/null 2>&1; then
  warn "debugfs 直接读取失败，改为先剥离 AVB footer 再取"
  mkdir -p "$SYSCHECK_DIR/raw"
  ( cd "$SYSCHECK_DIR/raw" && "$AVBROOT_BIN" avb unpack -i "$SYSCHECK_DIR/system.img" )
  debugfs -R "dump /etc/security/otacerts.zip $OTACERT_ZIP" \
      "$SYSCHECK_DIR/raw/raw.img" >/dev/null 2>&1
fi
if [[ ! -s "$OTACERT_ZIP" ]]; then
  err "无法从产物 system 分区中取出 otacerts.zip"
  exit 1
fi

ACTUAL_FP="$(unzip -p "$OTACERT_ZIP" 2>/dev/null | openssl x509 -noout -fingerprint -sha256 2>/dev/null | head -n1 | tr 'A-F' 'a-f' || true)"
EXPECT_FP="$(openssl x509 -in "$OTA_CRT" -noout -fingerprint -sha256 2>/dev/null | head -n1 | tr 'A-F' 'a-f' || true)"
if [[ -z "$ACTUAL_FP" || -z "$EXPECT_FP" ]]; then
  err "无法计算证书指纹（openssl / unzip 异常）"
  exit 1
fi
if [[ "$ACTUAL_FP" != "$EXPECT_FP" ]]; then
  err "产物 system 内的 otacerts.zip 证书与 ota.crt 不一致！"
  err "  system otacerts : $ACTUAL_FP"
  err "  ota.crt         : $EXPECT_FP"
  err "设备将信任错误的证书，内置更新器安装本包会失败。"
  exit 1
fi
{
  echo "ota.crt (OTA 签名证书) : $EXPECT_FP"
  echo "system otacerts.zip    : $ACTUAL_FP"
} > "$OUT_DIR/otacert-fingerprints.txt"
ok "system otacerts 证书指纹一致：$EXPECT_FP"
rm -rf "$SYSCHECK_DIR"

# ---- 产物级校验：最终 OTA 的 product 分区里属性是否真的生效 --------------------
# 03 只校验了「中间产物 raw.img」；这里再对**最终发布物**回读一次：把 OTA 里的
# product 抽出来、读 /etc/build.prop，确认更新源地址与构建时间戳都在且值正确。
# 任一项不满足就失败——绝不让设备装上一个「更新源没生效 / 时间戳对不上」的包。
info "校验产物 product 分区内的属性（更新源地址 + LineageOS 版本 + 构建时间戳）"
PRODCHECK_DIR="$TMP_DIR/prodcheck"
rm -rf "$PRODCHECK_DIR"; mkdir -p "$PRODCHECK_DIR"
"$AVBROOT_BIN" ota extract -i "$PATCHED_OTA" -d "$PRODCHECK_DIR" -p product

PROP_OUT="$PRODCHECK_DIR/build.prop"
if ! debugfs -R "dump /etc/build.prop $PROP_OUT" "$PRODCHECK_DIR/product.img" >/dev/null 2>&1 \
   || [[ ! -s "$PROP_OUT" ]]; then
  warn "debugfs 直接读取失败，改为先剥离 AVB footer 再取"
  mkdir -p "$PRODCHECK_DIR/raw"
  ( cd "$PRODCHECK_DIR/raw" && "$AVBROOT_BIN" avb unpack -i "$PRODCHECK_DIR/product.img" )
  debugfs -R "dump /etc/build.prop $PROP_OUT" "$PRODCHECK_DIR/raw/raw.img" >/dev/null 2>&1 || true
fi
[[ -s "$PROP_OUT" ]] || { err "无法从产物 product 分区取出 /etc/build.prop"; exit 1; }
grep -q '^ro\.' "$PROP_OUT" || { err "产物 product 的 /etc/build.prop 不含 ro.* 属性，疑似内容损坏"; exit 1; }

EXPECT_PROPS=("lineage.updater.uri=${UPDATER_BASE_URL}" "ro.lineage.version=${UPSTREAM_VERSION}" "ro.build.date.utc=${BUILD_TIMESTAMP}")
for kv in "${EXPECT_PROPS[@]}"; do
  if ! grep -qxF "$kv" "$PROP_OUT"; then
    err "最终 OTA 的 product 分区里缺少属性：${kv}"
    err "说明 product 替换 / 属性写入没有真正落到发布物上，拒绝发布。"
    exit 1
  fi
done
ACTUAL_TS="$(sed -n 's/^ro\.build\.date\.utc=//p' "$PROP_OUT" | head -n1 | tr -d '[:space:]')"
if [[ "$ACTUAL_TS" != "$BUILD_TIMESTAMP" ]]; then
  err "产物内 ro.build.date.utc=${ACTUAL_TS} 与构建时间戳 ${BUILD_TIMESTAMP} 不一致，拒绝发布。"
  exit 1
fi
ok "产物属性校验通过：lineage.updater.uri + ro.lineage.version=${UPSTREAM_VERSION} + ro.build.date.utc=${BUILD_TIMESTAMP}"
rm -rf "$PRODCHECK_DIR"

# ---- 产物级校验 4：同步 OTA metadata / payload manifest 的构建时间戳 --------
# AOSP 生成 OTA 时，payload manifest 的 max_timestamp 来自 OTA metadata 的
# postcondition.timestamp。本项目只改了 product 的 ro.build.date.utc，而
# avbroot ota patch 会保留上游 OTA 的上述两个值。若不改：
#   * 更新器（看 updates.json.datetime）会认为有新版本；
#   * update_engine（看 payload.max_timestamp）会认为目标比当前系统旧，报
#     kPayloadTimestampError (51)。
# 同时有多个 kernel-only 重建包时，上一版用户都会被挡住。因此这里用 avbroot
# 解出 OTA 文件；只改 OTA metadata 和 payload header 的时间戳，再用 payload
# repack 重新签名，最后用 zip pack 重算 care_map 并签整个 OTA。
#
# 注意不要用 `zip pack --payload` 来做这一步：该 OTA 的
# dynamic_partition_metadata.vabc_enabled 未设置，avbroot 的
# pack_payload 会因此生成空 care_map，随后 ota verify 报
# "Care map does not match"。这里的 payload repack 不重压分区，
# zip pack（不带 --payload）走 full-payload 的 care_map 生成路径。
info "同步 OTA metadata / payload manifest 的构建时间戳（不重压分区镜像）"
TIMESTAMP_REPACK_DIR="$TMP_DIR/timestamp-repack"
rm -rf "$TIMESTAMP_REPACK_DIR"
mkdir -p "$TIMESTAMP_REPACK_DIR"

# 不使用 --payload：只需要 payload.bin 和 OTA 里的其它文件，不解出 26 个
# 分区镜像（约 4.8 GiB），避免 runner 磁盘被撑爆。
# 这些 avbroot 命令都带 -q；否则它会以 Debug 格式打印完整 PayloadHeader，
# 本项目一次约 14.8 万行，会淹没真正的错误。
"$AVBROOT_BIN" zip unpack -q -i "$PATCHED_OTA" \
  --output-info "$TIMESTAMP_REPACK_DIR/ota.toml" \
  --output-files "$TIMESTAMP_REPACK_DIR/ota_files"

python3 "$TOOLKIT_ROOT/scripts/set-ota-timestamps.py" \
  --ota-info "$TIMESTAMP_REPACK_DIR/ota.toml" \
  --payload-bin "$TIMESTAMP_REPACK_DIR/ota_files/payload.bin" \
  --timestamp "$BUILD_TIMESTAMP"

PACK_OTA_ARG=()
if [[ -n "${KEY_PASSPHRASE:-}" ]]; then
  PACK_OTA_ARG=(--pass-env-var KEY_PASSPHRASE)
fi

# payload repack 只重新计算头部/签名并原样复制压缩后的 blob，不重压任何
# 分区镜像。set-ota-timestamps.py 改的 max_timestamp 会在这里一起被签名。
"$AVBROOT_BIN" payload repack -q \
  -i "$TIMESTAMP_REPACK_DIR/ota_files/payload.bin" \
  -o "$TIMESTAMP_REPACK_DIR/payload.bin.new" \
  -O "$TIMESTAMP_REPACK_DIR/payload_properties.txt" \
  -k "$OTA_KEY" \
  "${PACK_OTA_ARG[@]}"

mv -f "$TIMESTAMP_REPACK_DIR/payload.bin.new" \
  "$TIMESTAMP_REPACK_DIR/ota_files/payload.bin"
mv -f "$TIMESTAMP_REPACK_DIR/payload_properties.txt" \
  "$TIMESTAMP_REPACK_DIR/ota_files/payload_properties.txt"

PATCHED_OTA_TIMESTAMPED="${PATCHED_OTA}.timestamped"
rm -f "$PATCHED_OTA_TIMESTAMPED"
"$AVBROOT_BIN" zip pack -q -o "$PATCHED_OTA_TIMESTAMPED" \
  --input-info "$TIMESTAMP_REPACK_DIR/ota.toml" \
  --input-files "$TIMESTAMP_REPACK_DIR/ota_files" \
  -k "$OTA_KEY" -c "$OTA_CRT" \
  "${PACK_OTA_ARG[@]}"

info "校验时间戳重新打包后的 OTA 签名"
"$AVBROOT_BIN" ota verify -i "$PATCHED_OTA_TIMESTAMPED" \
  --cert-ota "$OTA_CRT" --public-key-avb "$AVB_PKMD"

python3 "$TOOLKIT_ROOT/scripts/verify-ota-timestamps.py" \
  --ota "$PATCHED_OTA_TIMESTAMPED" --timestamp "$BUILD_TIMESTAMP"

mv "$PATCHED_OTA_TIMESTAMPED" "$PATCHED_OTA"
rm -rf "$TIMESTAMP_REPACK_DIR"
ok "OTA metadata 与 payload manifest 的时间戳已统一为 ${BUILD_TIMESTAMP}"

# 记录本次构建时间戳，供 workflow 的 build summary 与发布说明引用。
# 注意：值里可能含空格（BUILD_DATE_HUMAN），因此统一加引号；解析请用 grep/cut，
# 不要 source（否则未加引号时会把 "Sun Dec 7 ..." 当命令执行，CI 直接 127）。
{
  echo "# machine-readable key=value; parse with grep/cut, do NOT source"
  echo "BUILD_TIMESTAMP='${BUILD_TIMESTAMP}'"
  echo "BUILD_DATE_HUMAN='${BUILD_DATE_HUMAN:-}'"
} > "$OUT_DIR/build-timestamp.txt"

cat >> "$WORK_DIR/upstream.env" <<EOF
PATCHED_OTA='$PATCHED_OTA'
EOF
ok "04 完成：$PATCHED_OTA"
