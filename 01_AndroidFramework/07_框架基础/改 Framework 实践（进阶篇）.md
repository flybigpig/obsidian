# 改 Framework 实践 — 进阶篇（子系统深读与自定义）

> 前置：已完成入门篇（`改 Framework 实践.md`），能编译、能增量刷机。
> 本篇是**进阶路线图**：从"会改"到"懂为什么"，每个子系统给「学习路径 → 库内笔记 → 动手项目」闭环。

---

## 一、进阶学习总路线（四条主线）

| 主线 | 核心问题 | 学习深度 | 对应库内目录 |
|------|---------|---------|------------|
| **Binder/IPC** | 跨进程调用如何发生 | 驱动 → 框架 → Java 三层全打通 | `02_Binder与IPC/binder/` |
| **SystemServer 与核心服务** | 系统服务如何组织与协作 | AMS/ATMS/WMS/PMS 逐一深读 | `03_系统服务/ams|wms|pms` |
| **Input 输入系统** | 一次触摸如何到达应用 | 内核 → native → framework 全链路 | `04_输入系统/` |
| **图形与渲染** | 一帧画面如何上屏 | WMS → SurfaceFlinger → HWC | `05_图形与显示/SurfaceFlinger/` |

> 建议顺序：**Binder → SystemServer 服务 → Input → 图形**。Binder 是后三者的地基，`03_AOSP与系统构建/01_AndroidFrameworkTutorial/3.学穿Binder篇/` 有系统化教程。

---

## 二、Binder 进阶（地基中的地基）

### 学习路径
1. 先跑通一个最小 AIDL 服务（入门篇项目 3），感受"客户端/服务端/驱动"三段
2. 读库内：
   - `02_Binder与IPC/binder/Android_Binder_详解.md`（总览）
   - `Android_Binder_ioctl_事务处理流程.md`、`Android_Binder_alloc_内存管理.md`（驱动侧）
   - `Android_ServiceManager_注册与查询流程.md`（框架侧）
   - `Binder系列1—Binder Driver初探 - Gityuan博客  袁辉辉的技术博客.md`（经典）
3. 进阶题：解释一次 `getService()` 完整走一遍 driver 的流程、binder 内存如何 mmap 复用

### 动手项目
- 给入门篇的 MyService 加**死亡通知**（linkToDeath）和 **oneway 异步**调用，观察 binder 线程池行为。

---

## 三、SystemServer 与核心服务深读

### 学习路径（按依赖序）
| 服务 | 读什么 | 库内笔记 |
|------|--------|---------|
| SystemServer 启动 | 服务如何注册、启动顺序 | `01_启动流程/systemservice/SystemServer 启动.md`、`08_源码与实战/androidSource/9 SystemServer进程启动流程.md` |
| AMS/ATMS | Activity 任务栈、启动流程 | `03_系统服务/ams/Android 中 ATMS 与 AMS 深度解析（关系+分工+流转+面试核心）.md` |
| WMS | 窗口层级、布局、Token | `03_系统服务/wms/WMS体系化深度分析.md`、`WMS-day1~4.md` |
| PMS | 包管理、安装、权限 | `03_系统服务/pms/PackageManagerService.md`、`PackageManagerService/01~09.md` |
| Handler/Looper | 一切消息循环的底层 | `03_系统服务/handler/` |

### 动手项目（二选一）
- **追踪一条链路**：`adb shell am start` 一个 Activity，用 `logcat` 全程打点，对照笔记里 AMS→ATMS→WMS 的调用链，自己画一张时序图。
- **改一个服务行为**：比如在 WMS 里改某个窗口策略（如默认窗口尺寸、分屏规则），增量编译 `m services` 验证。

---

## 四、Input 输入系统进阶

### 学习路径
1. 先理解整体链路：**内核输入事件 → InputReader → InputDispatcher → 应用窗口**
2. 读库内：
   - `04_输入系统/Android 输入系统核心.md`、`深入剖析 Android Input 输入事件处理全流程.md`
   - `InputManagerService体系化深度分析.md`、`InputManagerService的启动流程 代码详解.md`
   - `08_源码与实战/framework实战/Android 13-Input系列--*.md`（EventHub、InputReader、InputDispatcher、触摸分发）
3. 进阶题：一次触摸从 down 到 up，中间经过哪些线程、哪些队列、哪些 socketpair？

### 动手项目
- **按键重映射**：在 `frameworks/native/services/inputflinger/` 里改按键映射（如把某个键改成 Home），增量编译 `m inputflinger` 验证。
- **手势注入**：用 `input tap/swipe` 命令 + 观察 `dumpsys input` 的事件流。

---

## 五、图形与渲染进阶

### 学习路径
1. 先建立全链路：**App 绘制 → Surface → WMS → SurfaceFlinger → HWC → 屏幕**
2. 读库内：
   - `05_图形与显示/SurfaceFlinger/AOSP 图形显示链路 - WMS·BLAST·SurfaceFlinger·HWC.md`（强烈推荐，一条线）
   - `SurfaceFlinger体系化深度分析.md`、`SurfaceFlinger-android10.md`
   - `SurfaceFlinger 的核心作用.md`、`Android 显示系统概述.md`
   - Systrace 系列（`05_图形与显示/SurfaceFlinger/Android Systrace 基础知识 - *.md`）——定位卡顿的实战工具
3. 进阶题：VSYNC 如何产生？掉帧时 systrace 上能看到什么特征？

### 动手项目
- 用 `systrace`（或 Perfetto）抓一次滑屏/启动动画，找出掉帧点，对照笔记解释为什么。
- 进阶：改 SurfaceFlinger 的某个合成策略（如强制某层 GPU 合成），增量编译 `m surfaceflinger`。

---

## 六、HAL 与内核（再往下走）

> Framework 之上改完了，硬件相关定制要看 HAL/内核层。

| 层级 | 路径 | 库内笔记 |
|------|------|---------|
| HAL 接口 | `hardware/interfaces/` | `08_源码与实战/framework实战/Stable AIDL HAL 实战.md`、`Android 12+ AIDL HAL 模块.md` |
| HAL 实现 | `hardware/`、`vendor/` | `03_AOSP与系统构建/01_AndroidFrameworkTutorial/4.Hal与硬件服务/` |
| 内核驱动 | `kernel/` | `03_AOSP与系统构建/01_AndroidFrameworkTutorial/4.Hal与硬件服务/1.Kernel 下载与编译.md`、`2.Linux驱动开发入门.md` |

### 动手项目
- 在 HAL 层添加一个访问 linux 驱动的接口（`3.Hal 层添加访问 linux 驱动的接口.md` 有完整案例），打通 App→Service→HAL→驱动 全链路。

---

## 七、进阶调试工具箱

| 工具 | 用途 | 命令示例 |
|------|------|---------|
| `dumpsys` | 查各服务状态 | `dumpsys activity`、`dumpsys window`、`dumpsys input` |
| `service list` | 查已注册服务 | `adb shell service list` |
| `systrace` / Perfetto | 抓性能/卡顿 | 见 `08_源码与实战/framework实战/Perfetto 快速入门：在 Android 上记录跟踪.md` |
| `logcat` | 系统日志 | `adb logcat -s <TAG>:*` |
| `am` | 启动/模拟 Activity | `adb shell am start`、`am start-activity --windowingMode 5`（自由窗口） |

> 更多调试命令见 `08_源码与实战/framework实战/Android 调试之ADB基本指令收集-CSDN博客.md`、`Android 调试之dumpsys收集.md`。

---

## 八、建议的进阶学习顺序（30 天版）

| 阶段 | 时间 | 内容 | 产出 |
|------|------|------|------|
| 第 1 周 | 3-5 天 | Binder 驱动/框架/Java 三层打通 | 画一张 Binder 调用时序图 |
| 第 2 周 | 5-7 天 | SystemServer + AMS/WMS/PMS 深读 | 追踪一次 startActivity 全链路 |
| 第 3 周 | 5-7 天 | Input + 图形渲染 | 用 systrace 分析一次卡顿 |
| 第 4 周 | 3-5 天 | HAL/内核（可选） | 打通 App→Service→HAL→驱动 |
