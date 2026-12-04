# 改 Framework 实践 — 总览与指路

> 目标读者：已能编译 AOSP（见 `03_AOSP与系统构建/02_编译与构建/`），想动手改系统行为的开发者。
> 本文是**导览**：告诉你去哪改、怎么验证、库内哪些笔记能直接参考，**不重复**已有笔记的完整代码。

---

## 一、先建立心智模型：Framework 是什么、改哪一层

| 层 | 目录（AOSP 根） | 语言 | 改动效果 |
|----|----------------|------|---------|
| 系统应用 | `packages/apps/`（Settings、Launcher3…）、`packages/apps/Settings/` | Java/Kotlin | 改应用行为 |
| **Framework 核心** | `frameworks/base/core/java/` | Java | 公开/隐藏 API、核心类 |
| **系统服务** | `frameworks/base/services/core/java/com/android/server/` | Java | system_server 内服务行为 |
| **SystemUI** | `frameworks/base/packages/SystemUI/` | Java/Kotlin | 状态栏、通知、快捷开关、锁屏 |
| 多媒体/相机 | `frameworks/av/` | C++ | 音视频、相机栈 |
| 图形 | `frameworks/native/` | C++ | SurfaceFlinger、Binder、Input |

> 心法：**改 Framework 前先确认目标在哪一层**。改"系统默认行为"多数在 Framework Java / SystemUI；改"硬件行为"则要往下到 HAL / 内核（见 `framework实战/` 的 HAL 笔记）。

---

## 二、最实用的三种改法（由易到难）

### 1. 改默认值 / 配置（最容易，适合第一次）
- 位置：`frameworks/base/packages/SettingsProvider/res/values/defaults.xml`（默认设置）、`frameworks/base/core/res/res/values/config_*.xml`（系统配置）。
- 案例：改屏幕超时、默认音量、默认铃声、开机动画等。
- 验证：改完 `m SettingsProvider` → 刷入 → `adb shell settings reset` 或恢复出厂观察。

### 2. 改 SystemUI 界面行为（视觉可见，正反馈强）
- 位置：`frameworks/base/packages/SystemUI/src/`（代码）、`res/layout/`（布局）。
- 案例：状态栏时间居中、显示秒、自定义快捷开关、改通知栏。
- 库内参考：`09_面试与专题/实践/Android 13深度定制：SystemUI状态栏时间居中显示终极实战指南-CSDN博客.md`

### 3. 新增/修改系统服务（最核心的 Framework 实战）
- 位置：`frameworks/base/services/core/java/com/android/server/`
- 库内已有完整教程，直接看：
  - `08_源码与实战/framework实战/AOSP新增系统服务完整方案.md`（★★★ 推荐，AIDL + Stub + SystemServer + SELinux 全流程）
  - `09_面试与专题/实践/Android_System_Development_Cookbook.md`（七大场景，含 HAL 四段链路）
  - `09_面试与专题/实践/Android Framework 核心实战实例实现文档.md`（逐行注释版）

---

## 三、增量编译与快速验证（核心循环）

**改完不要全量 make**，只编对应模块：

```bash
source build/envsetup.sh
lunch <你的目标>          # 如 aosp_x86_64-userdebug
m SystemUI               # 改 SystemUI 后
m services               # 改 system_server 服务后
m framework              # 改 core 后
m SettingsProvider       # 改默认设置后
```

**只改 Java 服务时不用重刷机**，重启 system_server 即可：

```bash
adb root                # userdebug 变体必需
adb shell stop && adb shell start
```

**看日志**：

```bash
adb logcat -s <TAG>:* SystemServer:*  # 按标签过滤
```

> 细节见 `framework实战/Android10 全量编译  增量编译.md`；`framework实战/Android 调试之ADB基本指令收集-CSDN博客.md` 有更多调试命令。

---

## 四、必踩的坑速查

1. **SELinux（最常见）**：新增服务/访问文件/属性都要配 sepolicy，否则运行时报 `avc: denied`。先 `adb shell setenforce 0` 验证功能，再补规则。→ `framework实战/selinux.md`、`framework实战/SELinux for Android的基本知识和实战_...md`
2. **公开 API 变更**：改了 `frameworks/base/core/java` 的公开类，要 `m update-api` 更新 `api/current.txt`，否则编译报错。
3. **userdebug 才可调试**：`eng` 有 root 但非发布形态；`user` 无 root 无法 `adb root`。真机刷机用 userdebug。
4. **增量编译只对修改模块生效**：改了 AIDL 需要 `m framework`（接口变动）后再 `m services`。
5. **@hide API**：自定义服务接口记得 `/** {@hide} */`，避免泄漏到 SDK。

---

## 五、库内相关笔记导航

| 主题 | 笔记路径 |
|------|---------|
| 编译/刷机总流程 | `03_AOSP与系统构建/02_编译与构建/build/AOSP自编译+Pixel刷机_A14_userdebug.md` |
| 增量编译对比 | `03_AOSP与系统构建/02_编译与构建/aosp16/` 相关 |
| 新增系统服务 | `framework实战/AOSP新增系统服务完整方案.md` |
| 七大场景实战 | `09_面试与专题/实践/Android_System_Development_Cookbook.md` |
| 核心实例（带注释） | `09_面试与专题/实践/Android Framework 核心实战实例实现文档.md` |
| SystemUI 定制 | `09_面试与专题/实践/Android 13深度定制：SystemUI状态栏时间居中显示终极实战指南-CSDN博客.md` |
| 系统源码阅读方法 | `03_AOSP与系统构建/01_AndroidFrameworkTutorial/2.AOSP上手指南/012~013.如何阅读系统源码.md` |

> 注：`framework实战/` 下还有 Binder、Input、HAL、SELinux、OTA、Perfetto 等大量单点实战笔记，按需查阅。

---

## 六、建议的下一个动手项目（按难度递增）

1. 改 `defaults.xml` 屏幕超时默认值 → 体验"改→编→刷→验证"闭环
2. SystemUI 状态栏时间显示秒（改 `Clock.java` + 布局）→ 视觉正反馈
3. 新增一个返回当前时间/自定义字符串的系统服务 → 吃透 Binder 全流程
4. （进阶）AIDL HAL + 系统服务 → 走通 APP→Service→HAL→驱动 全链路
