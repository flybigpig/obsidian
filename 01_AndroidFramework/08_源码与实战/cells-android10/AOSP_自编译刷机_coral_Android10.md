# AOSP 自编译刷机指南（coral / Android 10）

> 基线：本仓 `android-10.0.0_r33`、`device_google_coral/`（coral = Pixel 4 XL，非 Pixel 3a XL）。
> 权威来源：`source.android.com/docs/setup/build/building`、`/docs/setup/develop`（下载与专有二进制）、`developers.google.com/android/drivers`，2026-12-03 核实。
> 边界：本文只讲 **从源码编出镜像再刷机**；刷官方 factory image / OTA 见 `AOSP_刷机指南_coral_Android10.md`。

---

## 1. 结论前置（6 条）

1. **本仓不能整编，这是硬约束**：`项目分析.md:14` / `:209` 实证——顶层缺 `build/ art/ bionic/ libcore/ packages/`（无 Soong/Make 入口）。自编译必须在**另起的完整 AOSP 树**上做，把本仓的 `frameworks/`、`device_google_coral/`、`cells/` 增量迁进去。
2. **vendor binaries 是真正的门槛**：`device_google_coral/aosp_coral.mk:27-28` 用 `inherit-product-if-exists` 引入 `vendor/google_devices/coral/...`，**缺目录时静默跳过、编译不报错**，但镜像缺闭源 HAL，真机必崩（详见 §3.2）。
3. **A10 的 lunch 目标格式是 `aosp_coral-userdebug`**：官方现行文档写的是 `product_name-release_config-build_variant`（Android 14+ trunk stable 格式），**不要照抄**到 A10。目标在 `aosp_coral.mk:47-49` 定义（`PRODUCT_NAME=aosp_coral` / `PRODUCT_DEVICE=coral` / `PRODUCT_MODEL=Pixel 4 XL`）。
4. **编译机必须 Linux**：官方要求 64 位 x86 + glibc ≥ 2.17，A10 用 Ubuntu 18.04 + OpenJDK 8；Windows 本机只承担编辑/ADB/fastboot，不参与 `m`。
5. **先 `m nothing` 再 `m`**：`m nothing` 只解析校验 build 图、不产镜像，能在花数小时前暴露 makefile/cells 接入错误。产物统一在 `out/target/product/coral/`。
6. **解锁 + userdebug 测试签名可刷，但不要重锁**：自编译 userdebug 用 AOSP 测试密钥，解锁态下 AVB 放行；刷完执行 `fastboot flashing lock` 会导致无法开机。

---

## 2. 总览：全链路与环境门槛

```mermaid
flowchart LR
    subgraph WIN["Windows 本机 · C:/D/android_project/cells-android10"]
        SRC["本仓增量源码<br/>frameworks/ · device_google_coral/ · cells/"]
    end
    subgraph LIN["Linux 编译机 · 完整 AOSP 树"]
        TREE["repo sync<br/>android-10.0.0_r33"]
        VEN["vendor binaries<br/>extract-*.sh → vendor/"]
        MK["cells 接入 product mk<br/>cells_build.mk :2"]
        BUILD["source envsetup.sh<br/>lunch aosp_coral-userdebug<br/>m nothing → m"]
        OUT["out/target/product/coral/<br/>boot / vendor / vbmeta / (super)"]
        TREE --> VEN --> MK --> BUILD --> OUT
    end
    subgraph DEV["coral 真机 · Pixel 4 XL"]
        FB["fastboot -w flashall"]
        BOOT["Android 10 + cells service"]
        FB --> BOOT
    end
    SRC -.迁移增量.-> TREE
    OUT -.fastboot.-> FB
```

官方环境门槛（source.android.com 实测）：

| 项 | 官方要求 | A10 本例取值 |
|---|---|---|
| 架构 | 64 位 x86 | x86_64 |
| 磁盘 | ≥ 400 GB（250 签出 + 150 构建） | 同左，别在 Windows 盘凑合 |
| 内存 | ≥ 64 GB（官方构建机 72 核/64 GB） | 6 核 64 GB 全编约 6 小时，72 核约 40 分钟 |
| 系统 | 64 位 Linux + glibc ≥ 2.17；Android 11+ 需 Ubuntu 18.04+ | Ubuntu 18.04 |
| JDK | Android 8 及以下会因版本错误中止 | **OpenJDK 8**（A11+ 才换 11） |
| 传输 | 真机直连主板后置 USB 口 | 禁用 USB hub / 延长线 |

三路径边界：`刷官方 factory image`（不改代码）→ `自编译刷机`（改 Framework/驱动后验证，本文）→ `adb sideload OTA`（保数据升级）。三者都要求设备身份是 **coral**，以 `fastboot getvar product` 为准。

---

## 3. 分层拆解

### 3.1 完整树拉取（Linux 上执行）

```bash
mkdir ~/aosp10 && cd ~/aosp10
repo init -u https://android.googlesource.com/platform/manifest -b android-10.0.0_r33
repo sync -c -j8          # -c 只取当前清单分支，-j8 并发；首次约 1 小时+
```

> 官方现行示例用 `repo init --partial-clone -b main`；A10 是**已标记版本**，必须用 `-b android-10.0.0_r33` 指定 tag，否则拿到的是新版本代码，与 `device_google_coral/` 的配置不匹配。
> tag/build ID 对照见 `source.android.com/setup/build/build-numbers`；vendor binaries 必须按**同一 build ID** 下载。

### 3.2 专有二进制文件（最关键、最易漏）

官方规则：AOSP 本体可直接在 Cuttlefish 上跑，但**真机必须补设备专有闭源库**。已标记版本从 `developers.google.com/android/drivers` 按设备 + build ID 下载。

```bash
# 1) 下载 coral 对应 build ID 的两个 tgz（vendor / google 驱动），解压得 extract-*.sh
# 2) 必须 cd 到 AOSP 源码树根目录再执行——脚本按相对路径写 vendor/
cd ~/aosp10
./extract-google_devices-coral.sh
./extract-coral.sh
# 3) 阅读并接受授权条款；脚本自行把二进制与配对 makefile 装到 vendor/
```

执行后应出现 `vendor/google_devices/coral/proprietary/device-vendor.mk` 与 `vendor/google_devices/coral/prebuilts/device-vendor-coral.mk`——正是 `aosp_coral.mk:27-28` 两个 `inherit-product-if-exists` 的目标。**没有这两个文件就不要开始 `m`**。

校验：

```bash
ls vendor/google_devices/coral/proprietary/device-vendor.mk \
   vendor/google_devices/coral/prebuilts/device-vendor-coral.mk
grep -n "inherit-product-if-exists" device/google/coral/aosp_coral.mk   # 期望命中 :27/:28
```

### 3.3 把本仓 cells 增量接入构建（本仓特有）

本仓 `cells/cells_build.mk` 全文只有一行：

```make
PRODUCT_PACKAGES += busybox celld cellc cellsservice switchsystem cellssync cellsupdownvm cswitch   # cells_build.mk:2
```

全树无任何 `.mk` include 它（`项目分析.md:11`），所以即便在完整树上编译，cells 模块也不会进镜像；而 `init.rc` 里 service 已注册 → 真机表现为 `celld` 反复重启、`servicemanager` onrestart 抖动（`:207`）。

两种接法（与 `项目分析.md:203-205` 一致）：

| 方案 | 改动 | 适用 |
|---|---|---|
| A · inherit | 在 `device/google/coral/device-common.mk` 加 `$(call inherit-product, $(LOCAL_PATH)/../../cells/cells_build.mk)` | 保持 cells 独立、后续好维护 |
| B · 直写 | 把 `cells_build.mk:2` 那行直接追加到 `device-common.mk` / `aosp_coral.mk` | 最少改动、无需处理相对路径 |

> 坑：`cells/` 在仓根而非 `device/` 下，`$(LOCAL_PATH)/../../cells/cells_build.mk` 的相对层级**必须 `realpath` 验证**；写错时 inherit 静默失效，与 vendor 缺失同类故障。

配套两项尚未完成，自编译前要有心理预期：

- **8 个模块的 Android.mk 未验证**：`项目分析.md:222` 提示 Android 10 已弃用部分 mk 语法（如 `BUILD_MULTI_PREBUILT`），需先 `mmm cells/cells` 单模块编过。
- **sepolicy 未补**：`init.rc` 用 `seclabel u:r:init:s0` 让 daemon 跑在 init 全域（`:208`），生产应补 `celld.te` / `cellsservice.te` 并去掉硬编码 seclabel。

### 3.4 编译

```bash
cd ~/aosp10
source build/envsetup.sh      # 注入 lunch/m/mmm 等命令（官方原文）
lunch aosp_coral-userdebug    # A10 目标格式；输出里 TARGET_PRODUCT=aosp_coral / TARGET_BUILD_VARIANT=userdebug
m nothing                     # 先只解析校验 build 图，不产镜像——暴露 cells/vendor 接入错误
m                             # 全量编译（可按核数自动并行；也可 m -j8 限流）
```

增量与单模块：

```bash
mmm cells/cells               # 只编 cells 模块，验证 §3.3 接入是否成功
m bootimage                   # 只重编 boot.img（改了 kernel/ramdisk/init.rc 时）
mmma frameworks/base/services # 改 WMS/IMS 后的局部验证
```

产物目录（`out/target/product/coral/`）典型文件：`boot.img` / `vendor.img` / `vbmeta.img` / `dtbo.img` / `ramdisk.img`；若该版本启用动态分区，则出现 `super.img` 替代分离的 system/vendor。**不要手动挑 img 刷**——用 `flashall` 让脚本按 `fastboot-info.txt` 自动处理（详见 §3.5）。

### 3.5 刷机

```bash
# 在编译机或 Windows 本机均可，只要 platform-tools 能识别设备
adb reboot bootloader
fastboot getvar product        # 必须 coral；不是则停手
fastboot getvar unlocked       # 必须 yes
cd ~/aosp10/out/target/product/coral/
fastboot -w flashall           # -w 擦 /data；不带 -w 则保留数据
```

要点：

- 自编译产物**没有** bootloader / radio（Google factory image 才有），`flashall` 只刷本目录内的 img，不会动 bootloader/radio——这反而降低了 anti-rollback 风险。
- coral 是 **A/B 设备**，`flashall` 刷当前活动槽位；手动刷时先 `adb shell getprop ro.boot.slot_suffix` 确认 `_a` / `_b`。
- 若改过 boot/vendor 卡在开机动画，是 AVB 校验失败：调试期可刷关闭校验的 vbmeta，`--disable-verity --disable-verification`；**生产必须正确签名**。
- 刷完**不要** `fastboot flashing lock`：userdebug 用 AOSP 测试密钥，重锁会直接无法开机。

### 3.6 开机验证

```bash
adb wait-for-device
adb shell getprop ro.build.version.release    # 期望 10
adb shell getprop ro.product.device           # 期望 coral
adb shell getprop ro.build.fingerprint        # 核对是否为自己的 build 用户/主机
adb shell getprop ro.boot.slot_suffix         # _a 或 _b

# cells 增量是否真的进了镜像（§3.3 验收）
adb shell ls /system/bin/celld /system/bin/cellsservice 2>/dev/null
adb shell getprop | grep -i cell
adb logcat -b main -d | grep -iE "celld|cellsservice"   # 无反复 restart 才正常
```

---

## 4. 速查表

| 查询项 | 答案 |
|---|---|
| 本仓能否整编 | ❌ 缺 `build/ art/ bionic/ libcore/ packages/`（`项目分析.md:14`） |
| 正确基线 tag | `android-10.0.0_r33`（`-b` 指定，勿用 main） |
| 官方下载命令 | `repo init -u .../platform/manifest -b android-10.0.0_r33` → `repo sync -c -j8` |
| vendor 下载源 | `developers.google.com/android/drivers`（按设备 + build ID） |
| vendor 安装位置 | 树根执行 `extract-*.sh` → `vendor/google_devices/coral/` |
| 缺 vendor 的症状 | 编译成功但真机不开机；`aosp_coral.mk:27-28` 静默跳过 |
| lunch 目标 | `aosp_coral-userdebug`（A10 格式，非新版的 `...-release_config-...`） |
| 先验命令 | `m nothing` |
| 全量编译 | `m` |
| 单模块 | `mmm cells/cells` / `m bootimage` |
| 产物目录 | `out/target/product/coral/` |
| cells 接入行 | `cells/cells_build.mk:2`（8 个 PRODUCT_PACKAGES） |
| 刷机命令 | `fastboot -w flashall`（在产物目录执行） |
| 重锁 | ❌ 自编译 userdebug 禁止 `fastboot flashing lock` |

---

## 5. 调试与验证

```bash
# 编译前：确认构建图能解析（30 秒内出结果，别等到几小时后才发现）
m nothing

# 编译后：确认关键产物齐全
ls -lh out/target/product/coral/{boot.img,vendor.img,vbmeta.img} 2>/dev/null

# 刷机前：身份 / 解锁 / 反回滚
fastboot getvar product
fastboot getvar unlocked
fastboot getvar anti              # 自编译不动 bootloader，通常无需担心

# 刷机失败：查看 fullated 错误上下文
fastboot getvar all
fastboot -w flashall              # 重刷一次，注意会再次清数据

# Windows 本机调用原生 exe 用 Windows 风格路径（用户环境 Git Bash）
C:/Users/<user>/AppData/Local/Android/Sdk/platform-tools/fastboot.exe devices
```

`<user>` 换成实际用户名；Windows 下不要写 `/c/Users/...` 给原生 `.exe`（路径解析会失败）。

---

## 6. 踩坑清单

1. **不要在 `cells-android10` 里 `m`**：缺 build 系统目录，必然失败；先迁增量到完整树。
2. **lunch 别抄新版格式**：官方示例的 `product_name-release_config-build_variant` 是 Android 14+ 格式，A10 用 `aosp_coral-userdebug`。
3. **vendor binaries 按 build ID 下载**：与 `android-10.0.0_r33` 不匹配时 extract 脚本可能不覆盖生成正确 makefile；刷进真机表现为卡开机动画/WiFi 与相机不可用。
4. **`inherit-product-if-exists` 静默跳过**：缺 vendor 或 cells 路径写错都不报错，必须按 §3.2/§3.3 的命令逐项 ls/grep 验收。
5. **extract 脚本必须在树根运行**：它按相对路径写 `vendor/`，换目录执行会散落一地且编译找不到。
6. **`m nothing` 别省**：全量编译数小时，`m nothing` 能在几十秒内暴露接入错误。
7. **cells sepolicy 未补**：`seclabel u:r:init:s0` 只是兜底，真机可能 audit deny；生产必须补 `.te` 并移除硬编码。
8. **coral ≠ Pixel 3a XL**：Pixel 3a XL 是 bonito/sdm670；仓里 `fstab.sdm670` 是 cells 容器 root 树遗留，不可作型号依据（见刷机指南 §3.1）。
9. **A/B 槽位与动态分区**：手动刷要确认 `ro.boot.slot_suffix`；有 `super.img` 时不要分别刷 system/vendor。
10. **解锁态 vs 重锁**：解锁态可刷 userdebug；重锁 = 无法开机。`-w` 每次都会擦 `/data`，刷前备份。
11. **磁盘空间**：400 GB 是官方下限，Windows 编辑机与 Linux 编译机分别留足，别在 WSL 跨文件系统编译（权限与性能都差）。

---

## 7. 与既有文档的分工

| 文档 | 边界 | 本文角色 |
|---|---|---|
| `AOSP_刷机指南_coral_Android10.md` | 刷官方 factory image / OTA / 网页工具、设备身份核实 | **互补**：那篇是"不编代码直接刷"，本篇是"编完再刷" |
| `项目分析.md` §1/§6/§7 | 本仓构建缺口、cells 接入方向 | **落地**：把 `cells_build.mk` 孤儿问题变成完整树上的可执行步骤 |
| `InputManagerService_核心分析_Android10.md` / `WMS_*` | Framework 源码分析 | 改完这些模块后的验证出口即本文 §3.4 / §3.6 |

> 本文不改动任何源码或系统配置，仅提供可核验的操作链；实际刷机前请在真机上复现 `fastboot getvar product` 与 `unlocked`。
