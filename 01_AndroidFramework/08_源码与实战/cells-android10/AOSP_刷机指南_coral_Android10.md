# AOSP 刷机指南（coral / Android 10）

> 基线：本仓 `android-10.0.0_r33`，设备配置 `device_google_coral/`。
> 权威来源：`source.android.com/setup/running`（Flash with Fastboot）、`developers.google.com/android/images`（Factory Images），2026-12-03 核实。
> 全部本地路径与行号基于本仓实测；与仓根 `项目分析.md` 的分工见文末 §7。

---

## 1. 结论前置（5 条）

1. **设备代号纠正（最重要）**：`coral` = **Pixel 4 XL**（SDM855 / sm8150），**不是** Pixel 3a XL。证据：`device_google_coral/aosp_coral.mk:47-49` 写 `PRODUCT_NAME := aosp_coral` / `PRODUCT_DEVICE := coral` / `PRODUCT_MODEL := Pixel 4 XL`；`board-info.txt:1` 为 `require board=coral|flame`；`BoardConfig-common.mk:39` 指向 `device/google/coral/sm8150`。Pixel 3a XL 的代号是 **bonito**（sdm670）。刷机镜像按 `coral` 选，按 `bonito` 选会变砖。
2. **本仓当前不能产出可刷镜像**：`项目分析.md` §1/§3.3 已实证——缺 `build/ art/ bionic/ libcore/ packages/`，且 `cells/cells_build.mk` 是未接入构建的孤儿文件。要在 coral 上刷机，只有两条现实路径：**刷 Google 官方 factory image**，或**另起完整 AOSP 树 + vendor binaries 编译**。
3. **官方一键刷机命令只有一条**：进入 fastboot 后执行 `fastboot flashall -w`。它会先校验镜像与 bootloader/radio 兼容性，再一次性写入 boot/recovery/system 并重启（source.android.com 原文）。`-w` 擦除 `/data`，首次刷或换版本时用。
4. **解锁是前置条件**：2015 年后的 Pixel 用 `fastboot flashing unlock`（非 `fastboot oem unlock`）；需在开发者选项里先打开 OEM unlocking + USB debugging。解锁会清空用户数据。
5. **两条低风险替代路径**：只升级系统且不想清数据 → 侧载完整 OTA（`adb sideload`），**无需解锁**；只想快速刷官方/自编译 build → `flash.android.com` 网页工具（需 Chrome/Edge 79+ WebUSB）。

---

## 2. 总览：三条刷机路径对比

| 路径 | 前置条件 | 是否清数据 | 适用场景 | 本仓可用性 |
|---|---|---|---|---|
| **Fastboot + factory image** | 解锁 BL、Windows/Linux 装 platform-tools | 是（`-w`） | 完整恢复原厂、换大版本 | ✅ 立即可做 |
| **Android Flash Tool** | 浏览器 WebUSB、解锁 BL | 可选 wipe | 快速刷官方 build，不用命令行 | ✅ 立即可做 |
| **自编译 AOSP 刷机** | 完整树 + vendor binaries + Linux 编译机 | 是 | 改 Framework/驱动后验证 | ❌ 本仓缺目录，需另起整树 |
| **侧载完整 OTA** | 无需解锁、recovery 可启动 | 否 | 仅升级、保数据 | ✅ 最安全 |

```mermaid
flowchart TD
    A["确定设备真实代号<br/>fastboot getvar product<br/>应为 coral"] --> B{"目标"}
    B -->|恢复原厂/换版本| C["下载 coral 对应 factory image"]
    B -->|只升级保数据| D["下载 OTA → adb sideload"]
    B -->|验证自改代码| E["完整 AOSP 树 + vendor binaries<br/>lunch aosp_coral-userdebug + m"]
    C --> F["OEM unlocking + USB debugging"]
    F --> G["adb reboot bootloader"]
    G --> H["fastboot flashing unlock"]
    H --> I["fastboot flashall -w"]
    E --> I
    I --> J["fastboot flashing lock<br/>（可选，恢复安全性）"]
    D --> K["完成，无需解锁"]
```

---

## 3. 分层拆解

### 3.1 刷机前：确认设备身份（不可跳过）

```bash
# 1) 系统内确认
adb devices                          # 应看到 device，不是 unauthorized/offline
adb shell getprop ro.product.device  # 期望：coral（若返回 bonito 则是 Pixel 3a XL，本指南不适用）

# 2) bootloader 内确认（更可靠）
adb reboot bootloader
fastboot getvar product              # 期望：coral
fastboot devices                     # 确认 fastboot 能识别设备
```

> 本仓矛盾点：`system/core/rootdir/cells/fstab.sdm670` 存在（sdm670 = Pixel 3a XL / bonito 平台），但 `device_google_coral/` 全套配置是 sm8150/coral。这是 cells 容器 root 树的历史遗留，**不能据此判断设备型号**——以 `aosp_coral.mk:49` 与 `fastboot getvar product` 为准。

### 3.2 解锁 Bootloader

开发者选项路径：Settings → About phone → 连点 Build number 7 次 → System → Developer options → 打开 **OEM unlocking** 和 **USB debugging**。

```bash
adb reboot bootloader
fastboot flashing unlock             # 2015 年后的 Pixel（含 coral）
# 设备屏幕出现确认界面，选 Unlock the Bootloader（会清除全部数据）
```

- 若 OEM unlocking 选项是灰的：联网让设备 check-in；仍不行可在拨号盘输入 `*#*#CHECKIN#*#*`（`*#*#2432546#*#*`）强制 check-in。运营商锁机可能永久无法解锁。
- Pixel 2 XL 旧 bootloader（早于 TMZ20a）才需要 `fastboot flashing unlock_critical`；coral 不需要。

### 3.3 刷官方 factory image（推荐主路径）

1. 从 <https://developers.google.com/android/images> 选 **Pixel 4 XL (coral)**、目标 Android 10 build，下载 tgz 并解压（官方包内含 `flash-all.bat`（Windows）/ `flash-all.sh`（Linux）+ 全部 img + radio/bootloader）。
2. 进入 fastboot，执行：

```bash
fastboot flashall -w                 # 官方推荐单命令：校验兼容性 + 写 boot/recovery/system + 重启
```

等价的手动分步（需要精细控制分区时用）：

```bash
fastboot flash bootloader <bootloader.img>
fastboot reboot-bootloader
fastboot flash radio <radio.img>
fastboot reboot-bootloader
fastboot flash boot boot.img
fastboot flash recovery recovery.img
fastboot flash system system.img
fastboot flash vendor vendor.img
fastboot -w reboot
```

> `flashall` 依赖解压出的 `android-info.txt` / `radio` / `bootloader` 做兼容性校验，缺文件会报 "product img is missing"。**不要只挑几个 img 手动刷**，除非明确知道在做什么。

### 3.4 自编译 AOSP 刷机（本仓不可直接做）

官方 Pixel 编译链（需在 Linux 完整树上执行，非本仓）：

```bash
# 前置：完整 AOSP 树 + 从 developers.google.com/android/drivers 下载 coral 对应 vendor binaries
source build/envsetup.sh
lunch aosp_coral-userdebug            # 本仓有 device_google_coral/aosp_coral.mk 定义该目标
m                                     # 全量编译，产出 out/target/product/coral/
adb reboot bootloader
fastboot -w flashall                  # 在 out/target/product/coral/ 目录下执行
```

- 本仓 `aosp_coral.mk:27-28` 用 `inherit-product-if-exists` 引入 `vendor/google_devices/coral/...`，缺 vendor 目录时这些行静默跳过 → 编出的镜像缺闭源 HAL，无法在真机启动。
- 用户级编译产物路径：`out/target/product/coral/`；典型输出 `boot.img` / `system.img` / `vendor.img` / `vbmeta.img` / `dtbo.img`。
- **完整操作链（repo 拉树 → vendor binaries → cells 接入 → `m nothing` → `m` → `fastboot -w flashall`）另见 `AOSP_自编译刷机_coral_Android10.md`**；本节只给命令骨架，不展开环境门槛与验收细节。

### 3.5 侧载完整 OTA（保数据路径）

```bash
# 从 developers.google.com/android/ota 下载 coral 的完整 OTA（full OTA，非 incremental）
adb sideload <ota>.zip
```

优点是**不擦数据、不需要解锁 BL**；官方明确推荐"通常 sideload 完整 OTA 更简单、更安全"。

### 3.6 收尾：重新上锁（恢复安全性）

```bash
fastboot flashing lock               # 2015 年后的设备
```

刷了自编译/未签名镜像后上锁会导致无法开机——只在确认当前系统是可信正式 build 时执行。

---

## 4. 速查表

| 查询项 | 答案 |
|---|---|
| coral 真机型号 | Pixel 4 XL（非 Pixel 3a XL） |
| 芯片平台 | SDM855 / sm8150（`BoardConfig-common.mk:39`） |
| Pixel 3a XL 代号 | bonito / sdm670（`system/core/rootdir/cells/fstab.sdm670` 为此遗留） |
| 设备配置证据 | `aosp_coral.mk:47-49`、`board-info.txt:1` |
| 解锁命令 | `fastboot flashing unlock` |
| 一键刷机命令 | `fastboot flashall -w` |
| 重锁命令 | `fastboot flashing lock` |
| 保数据升级 | `adb sideload <full-ota>.zip`（无需解锁） |
| 网页刷机工具 | `flash.android.com`（WebUSB，Chrome/Edge 79+） |
| 官方镜像下载 | `developers.google.com/android/images` |
| 官方 OTA 下载 | `developers.google.com/android/ota` |
| 编译目标 | `aosp_coral-userdebug`（`aosp_coral.mk:47`） |
| 本仓能否整编 | ❌ 缺 build/ art/ bionic/ libcore/ packages/ |
| cells 是否进镜像 | ❌ `cells_build.mk` 未被任何 .mk include |

---

## 5. 调试与验证

```bash
# 刷机前
adb shell getprop ro.product.device       # 期望 coral
fastboot getvar product                   # 期望 coral
fastboot getvar unlocked                   # 确认解锁状态
fastboot getvar anti                       # 查看 anti-rollback 版本（防回滚）

# 刷机后
adb wait-for-device
adb shell getprop ro.build.version.release # 期望 10
adb shell getprop ro.build.fingerprint     # 核对 build 号
adb shell getprop ro.boot.slot_suffix      # A/B 槽位：_a 或 _b
adb shell dmclient dumpControlProperty | grep -i upgrade   # 可选

# 失败排查
fastboot getvar all                        # 全量变量
adb shell logcat -b bootloader -d          # bootloader 日志（若可用）
```

Windows 环境注意：用户是 win32 + Git Bash，原生 `.exe`（platform-tools 里的 `fastboot.exe` / `adb.exe`）用 Windows 风格路径调用，例如 `C:/Users/.../platform-tools/fastboot.exe`，不要用 `/c/...` 转换；刷机脚本建议直接用官方 `flash-all.bat`，只在 Git Bash 里敲 `./flash-all.bat` 可能路径解析异常。

---

## 6. 踩坑清单

1. **coral ≠ Pixel 3a XL**：型号搞错 → 下载 bonito 镜像刷进 coral → 变砖。以 `fastboot getvar product` 为准。
2. **本仓无法整编**：别在 `cells-android10` 里直接 `mma` 期待产出可刷镜像；缺构建系统目录，且 cells 模块未接入。
3. **`-w` 会清数据**：`fastboot flashall -w` / `fastboot -w flashall` 都擦 `/data`，刷前备份。
4. **Anti-rollback（防回滚）**：Pixel 有 bootloader 反回滚版本，刷比当前更旧的 bootloader 会永久变砖。刷旧 build 前用 `fastboot getvar anti` 核对；官方 2025-05 / 2026-05 月度更新有专门的 bootloader 双槽位说明，务必读页面原文。
5. **A/B 无缝更新**：coral 是 A/B 设备，`fastboot flashall` 默认刷当前活动槽位；手动刷栈要确认 `ro.boot.slot_suffix`，别把系统刷进非活动槽。
6. **OEM unlocking 灰色**：先联网 check-in，拨号盘 `*#*#2432546#*#*`；运营商锁机可能无解。
7. **vbmeta 校验**：自编译改了 boot/vendor 后若卡在开机动画，通常是 AVB 校验失败；验证阶段可用 `--disable-verity --disable-verification` 临时刷 vbmeta，生产需正确签名。
8. **USB 传输错误**：不要用 USB hub / 延长线；优先主板后置 USB-A 口。Flash Tool 页面也明确这一条。
9. **vendor binaries 缺失**：`aosp_coral.mk:27-28` 是 `inherit-product-if-exists`，缺 vendor 不报错但镜像必崩；编译前必须从 Google drivers 页面下载 coral 对应版本。
10. **`fstab.sdm670` 是历史遗留**：它与 coral/sm8150 配置矛盾，不要当成设备型号依据。

---

## 7. 与仓根文档的分工

| 文档 | 边界 | 本文角色 |
|---|---|---|
| `项目分析.md` | 项目整体（cells 模块、构建缺口、版本锚点） | **本文互补**：只讲刷机操作链与设备身份核实 |
| `项目分析.md` §3.3 | cells_build.mk 孤儿问题 | **本文引用**：解释为何本仓不能产出可刷镜像 |

> 本文不改动任何刷机脚本或系统配置，仅提供可核验的操作流程；实际刷机前请在真机上复现 §5 的身份确认命令。
