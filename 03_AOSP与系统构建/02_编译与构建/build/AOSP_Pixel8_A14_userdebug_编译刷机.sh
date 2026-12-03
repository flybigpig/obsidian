#!/usr/bin/env bash
# ============================================================
# AOSP Android 14 自编译 + Pixel 8/8 Pro 刷机（userdebug 变体）
# 运行环境：Linux 编译机（Ubuntu 22.04+ / 内存 16G+ 建议 64G、磁盘 100G+ 建议 200G）
# 目标设备：Pixel 8 (shiba) / Pixel 8 Pro (husky)
# 变体：userdebug（可 adb root、可自签名、刷机调试首选）
#
# 用法：
#   1) 全量（含拉源码 + 取 vendor 驱动）：bash aosp_pixel8_build_flash.sh all
#   2) 已同步源码，只编译+刷机：        bash aosp_pixel8_build_flash.sh build
#   3) 只刷机（产物已就位）：            bash aosp_pixel8_build_flash.sh flash
#   4) 只验证：                          bash aosp_pixel8_build_flash.sh verify
#
# 注意：刷机前会清空设备数据（flashall -w 等价 fastboot -w），确认数据已备份！
# ============================================================
set -euo pipefail

# ---------- 可配置区（按实际改） ----------
AOSP_DIR="${AOSP_DIR:-$HOME/aosp}"        # AOSP 源码根目录
DEVICE="shiba"                              # Pixel 8=shiba；Pixel 8 Pro 改成 husky
BUILD_TAG="bp1a"                             # A14 首个 release tag；按需换对应 build id
VARIANT="userdebug"                          # userdebug / eng / user
BUILD_ID="${DEVICE}-${BUILD_TAG}-${VARIANT}"# 三段式 lunch：aosp_shiba-bp1a-userdebug
JOBS="${JOBS:-$(nproc)}"                    # 并行度
# -----------------------------------------

log(){ echo -e "\n\033[1;36m== $* ==\033[0m"; }

cmd_env(){ # 进入 AOSP 构建环境
  cd "$AOSP_DIR"
  # shellcheck disable=SC1091
  source build/envsetup.sh
  # A14+ 必须三段式 lunch
  lunch "aosp_${DEVICE}-${BUILD_TAG}-${VARIANT}"
}

cmd_repo(){
  log "1) 初始化 + 同步源码（repo init / repo sync）"
  command -v repo >/dev/null || {
    echo "缺 repo 工具，安装：curl https://storage.googleapis.com/repo-releases/reposcript | sudo bash"
    exit 1; }
  mkdir -p "$AOSP_DIR" && cd "$AOSP_DIR"
  # 首次：指向 android14-release 分支
  if [ ! -d .repo ]; then
    repo init -u https://android.googlesource.com/platform/manifest \
      -b android14-release -g default --depth=1
  fi
  # 国内可用清华镜像替换 origin：
  #   repo init -u https://mirrors.tuna.tsinghua.edu.cn/git/AOSP/manifest -b android14-release
  repo sync -c -j8 --force-sync --optimized-fetch --no-tags
}

cmd_vendor(){
  log "2) 下载并解压 Pixel 专有 vendor 驱动（proprietary blobs）"
  cd "$AOSP_DIR"
  # Google 提供 extract-google_devices-<device>.sh；需先下载 vendor 驱动包并放好
  if [ ! -f "vendor/google_devices/${DEVICE}/proprietary/device-vendor.mk" ]; then
    echo "缺少 vendor 驱动：下载 device-${DEVICE} 驱动包解压到 vendor/google_devices/${DEVICE}/"
    echo "再执行 extract 脚本并确认 license（脚本会校验 sha256）"
  fi
  printf '\nI ACCEPT\n' | bash "extract-google_devices-${DEVICE}.sh" || true
}

cmd_build(){
  log "3) 编译（make 全量镜像）"
  cmd_env
  make -j"$JOBS"   # 产物落在 out/target/product/${DEVICE}/
  log "校验产物"
  ls -l "$AOSP_DIR/out/target/product/${DEVICE}/system.img" \
        "$AOSP_DIR/out/target/product/${DEVICE}/vendor.img" \
        "$AOSP_DIR/out/target/product/${DEVICE}/boot.img"
}

cmd_flash(){
  log "4) 刷机（fastboot flashall）"
  command -v fastboot >/dev/null || { echo "缺 platform-tools：sudo apt install adb"; exit 1; }
  cmd_env
  cd "$(get_build_var PRODUCT_OUT)"
  # 设备需进入 fastboot：  adb reboot bootloader  （或关机后 音量下+电源）
  # 首次需解锁 bootloader：fastboot oem unlock / fastboot flashing unlock（会清数据）
  echo "确认设备在 fastboot："; fastboot devices
  ANDROID_PRODUCT_OUT="$(pwd)" fastboot flashall -w
  echo "刷写完成，重启："; fastboot reboot
}

cmd_verify(){
  log "5) 验证（开机后）"
  echo "  adb wait-for-device"
  echo "  adb shell getprop ro.build.fingerprint   # 应含 ${BUILD_ID}"
  echo "  adb shell getprop ro.product.cpu.abi       # 应 arm64-v8a"
  echo "  adb shell getprop ro.build.type             # 应 ${VARIANT}"
  echo "  若 bootloop：检查 vendor blobs 是否存在并重建（见 cmd_vendor）"
}

case "${1:-all}" in
  all)    cmd_repo; cmd_vendor; cmd_build; cmd_flash; cmd_verify ;;
  repo)   cmd_repo ;;
  build)  cmd_build ;;
  flash)  cmd_flash ;;
  verify) cmd_verify ;;
  env)    cmd_env; echo "进入 AOSP 环境成功，当前 lunch=${BUILD_ID}" ;;
  *) echo "用法：$0 {all|repo|vendor|build|flash|verify|env}"; exit 1 ;;
esac
