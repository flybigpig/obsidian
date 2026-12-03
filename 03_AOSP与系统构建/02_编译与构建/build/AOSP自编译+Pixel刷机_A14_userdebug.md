# AOSP 自编译 + Pixel 刷机（Android 14 · userdebug）

> 适用：Pixel 8 (`shiba`) / Pixel 8 Pro (`husky`) · Android 14 · 远程 Linux 编译机
> 配套脚本：[`AOSP_Pixel8_A14_userdebug_编译刷机.sh`](03_AOSP与系统构建/02_编译与构建/build/AOSP_Pixel8_A14_userdebug_编译刷机.sh)
> 关键修正（容易踩坑）：**AOSP 14+ 的 lunch 必须三段式** `aosp_<device>-<buildtag>-<variant>`（如 `aosp_shiba-bp1a-userdebug`），旧的 `aosp_shiba-userdebug` 会报 invalid lunch combo。
> 设备代号易混：Pixel 8 = `shiba`，**Pixel 8 Pro = `husky`**（不是 `tokay`，`tokay` 是 Pixel 9）。

## 目录
1. 前置条件（编译机规格）
2. 拉源码
3. 取 vendor 专有驱动（刷机不 bootloop 的关键）
4. 编译（lunch + make）
5. 刷机（fastboot）
6. 验证
7. 常见错误与排查
8. 与 GKI/Kleaf 内核的关系（为什么必须 vendor blobs）

---

## 1. 前置条件
| 项 | 要求 |
|----|------|
| OS | Ubuntu 22.04+ / 其它 Linux |
| 内存 | 最低 16G，建议 64G+（userdebug 全量吃内存） |
| 磁盘 | 源码+产物约 200G+，建议 500G SSD |
| 工具 | `git`、`python3`、`openjdk-17`（A14 用 17）、`repo`、`adb/fastboot` |
| 设备 | Pixel 8/8Pro，USB-C 数据线，需**解锁 bootloader** |

`repo` 安装：
```bash
curl https://storage.googleapis.com/repo-releases/reposcript | bash
# 加到 PATH：~/.local/bin/repo
```
国内拉源码建议走清华镜像（`repo init -u https://mirrors.tuna.tsinghua.edu.cn/git/AOSP/manifest`），否则 `repo sync` 极易卡死。

## 2. 拉源码
```bash
mkdir -p ~/aosp && cd ~/aosp
repo init -u https://android.googlesource.com/platform/manifest \
          -b android14-release -g default --depth=1
repo sync -c -j8 --force-sync --optimized-fetch --no-tags
```
- 分支 `android14-release` 锁 A14；要追 A15 用 `android15-release`。
- 全量 sync 约 40–120G，按带宽估时。

## 3. 取 vendor 专有驱动（**刷机不 bootloop 的关键**）
Pixel 的 GPU/NPU/基带等闭源驱动 Google 单独打包发布，AOSP 树里没有。
```bash
cd ~/aosp
# 下载 device-shiba 驱动包并解压到 vendor/google_devices/shiba/
# 运行官方 extract 脚本（会校验 sha256 + 接受 license）
printf '\nI ACCEPT\n' | bash extract-google_devices-shiba.sh
```
验证存在：
```bash
ls vendor/google_devices/shiba/proprietary/device-vendor.mk
```
**缺它 → 编译出的镜像缺 vendor 组件 → 刷机后 bootloop 回 fastboot。** 这是最常见的"编译成功但刷进去开不了机"根因。

## 4. 编译（lunch + make）
```bash
cd ~/aosp
source build/envsetup.sh
lunch aosp_shiba-bp1a-userdebug   # ← 三段式！Pixel 8 Pro 用 aosp_husky-bp1a-userdebug
make -j$(nproc)
```
- `bp1a` 是 A14 首个 build id；要复现某稳定版可换对应 build tag。
- 变体 `userdebug`：可 `adb root`、可自签名、可调试；`eng` 更全但更重；`user` 接近正式不可 root。
- 产物落 `out/target/product/shiba/`（`system.img`/`vendor.img`/`boot.img`/`system_other.img` 等）。

## 5. 刷机（fastboot）
```bash
cd ~/aosp/out/target/product/shiba
# 设备进 fastboot： adb reboot bootloader   （或关机 音量下+电源 长按）
# 首次解锁：        fastboot oem unlock      （屏幕确认，会清数据）
# 或直接：          fastboot flashing unlock
fastboot devices                          # 确认识别
ANDROID_PRODUCT_OUT=$(pwd) fastboot flashall -w   # -w 清 userdata（等价 fastboot -w）
fastboot reboot
```
- `flashall` 脚本在 build 环境里由 `releasetools` 生成；**先 `lunch` 再 `cd $(get_build_var PRODUCT_OUT)`** 再跑。
- **A14+ Pixel 有 `init_boot.img`（GKI 内核 + init 分段）**，刷写时别漏掉它，否则开机后可能停在动画/进不了系统；`flash-all.sh` 已含该分区。
- 无 `flash-all.sh` 时逐分区刷写（`flashall -w` 失败也走这条）：
  ```bash
  fastboot flash bootloader bootloader*.img
  fastboot reboot-bootloader
  fastboot flash boot         boot.img
  fastboot flash init_boot    init_boot.img
  fastboot flash vendor_boot  vendor_boot.img
  fastboot flash dtbo         dtbo.img
  fastboot flash vendor       vendor.img
  fastboot flash system       system.img
  fastboot flash system_other system_other.img
  fastboot -w
  ```
- **刷机前务必备份数据**，`flashall -w` / `fastboot -w` 都会清空 userdata。

## 6. 验证
```bash
adb wait-for-device
adb shell getprop ro.build.fingerprint   # 应含 aosp_shiba-bp1a-userdebug
adb shell getprop ro.product.cpu.abi      # arm64-v8a
adb shell getprop ro.build.type           # userdebug
adb root                                   # userdebug 应能获取 root
```

## 7. 常见错误与排查
| 现象 | 根因 | 处理 |
|------|------|------|
| `Invalid lunch combo` | A14+ 用了两段式 lunch | 改三段式 `aosp_xxx-bp1a-userdebug` |
| 编译成功但刷机 bootloop 回 fastboot | 缺 vendor blobs | 回到 §3 重跑 extract + 重新 make |
| `repo sync` 卡死/超时 | 直连 googlesource 慢 | 换清华镜像；或 `repo sync -j4` 降并发 |
| `out` 空间不足 | 产物 100G+ | 清 `out`、换大盘；`make clean` 慎用（全重编） |
| `adb devices` 为空 | 线/驱动 | 换 USB 线、`sudo modprobe`、Linux 装 `libusb` |
| `fastboot` 识别不了 | 未进 fastboot | `adb reboot bootloader`；Pixel 需先解锁 |

## 8. 与 GKI / Kleaf 内核的关系
A14 起 Pixel 采用 **GKI（Generic Kernel Image）+ Kleaf** 构建内核，vendor 侧用 prebuilt 内核 + 专有驱动模块。所以：
- 内核本身不必从源码重编，但 **vendor 专有驱动**必须按 §3 单独下载解压。
- 改内核/驱动时走 Kleaf（`kernel/` 子树独立 repo），不要直接动 `kernel/` 主树旧结构。
- 刷机后 `boot.img` 是 GKI 内核 + init ramdisk，`vendor_boot`/`dtbo` 携带 vendor 模块。

---

## 快速命令速查（复制即用）
```bash
# 全量（拉源码+vendor+编译+刷机）
bash aosp_pixel8_build_flash.sh all
# 已有源码，只编译
source build/envsetup.sh && lunch aosp_shiba-bp1a-userdebug && make -j$(nproc)
# 只刷机
cd out/target/product/shiba && fastboot flashall -w
# 验证
adb shell getprop ro.build.fingerprint
```
