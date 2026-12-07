# ATMS 与 WMS 源码级协作：从 SystemServer 到窗口上屏

> 定位：库内已有 ATMS/AMS **职责分工**类笔记（`03_系统服务/ams/`：Android 10 拆分、ATMS 管页面/AMS 管进程、面试核心）与 WMS **窗口管理**类笔记（`03_系统服务/wms/`：37 篇，含 WMS 体系化分析、Token 传递、窗口添加）。
> 本笔记**不重复职责**，专注**协作机制**：ATMS 与 WMS 在 system_server 里怎么互相引用、谁先启动、锁怎么共享、startActivity 后窗口怎么加进来、RootWindowContainer 为何是二者的粘合剂。
> 源码依据：本机 aosps checkout（Android 15 时代）：`SystemServer.java`（3510 行）、`ActivityTaskManagerService.java`（7436 行）、`WindowManagerService.java`（10255 行）、`ActivityManagerService.java`（21170 行）。

---

## 一、启动时序：谁先创建谁（SystemServer 源码实测）

**关键结论先行：ATMS 先于 WMS 创建；WMS 构造时就把 ATMS 传进来；随后 AMS 的 setWindowManager 把两者正式绑定。**

### 1.1 第一步：ATMS 先启动（startBootstrapServices）

`SystemServer.java:1160`（startBootstrapServices 内）：

```java
// Activity manager runs the show.
t.traceBegin("StartActivityManager");
ActivityTaskManagerService atm = mSystemServiceManager.startService(
        ActivityTaskManagerService.Lifecycle.class).getService();
mActivityManagerService = ActivityManagerService.Lifecycle.startService(
        mSystemServiceManager, atm);          // AMS 构造时接收 atm 引用
mActivityManagerService.setSystemServiceManager(mSystemServiceManager);
mWindowManagerGlobalLock = atm.getGlobalLock();   // ★ 全局锁取自 ATMS
t.traceEnd();
```

要点：
- **ATMS 先于 AMS**（AMS 构造参数里带上 atm）。
- `mWindowManagerGlobalLock = atm.getGlobalLock()` —— **整个窗口/任务世界的全局锁来自 ATMS**，WMS 之后会用它。

### 1.2 第二步：WMS 创建（startOtherServices）

`SystemServer.java:1626`：

```java
t.traceBegin("StartWindowManagerService");
mSystemServiceManager.startBootPhase(t, SystemService.PHASE_WAIT_FOR_SENSOR_SERVICE);
wm = WindowManagerService.main(context, inputManager, !mFirstBoot,
        new PhoneWindowManager(), mActivityManagerService.mActivityTaskManager);
ServiceManager.addService(Context.WINDOW_SERVICE, wm, /* allowIsolated= */ false,
        DUMP_FLAG_PRIORITY_CRITICAL | DUMP_FLAG_PRIORITY_HIGH | DUMP_FLAG_PROTO);
t.traceEnd();
```

- `WindowManagerService.main()`（WindowManagerService.java:1189）在 **DisplayThread** 上构造 WMS（:1204-1215），并把 **atm** 作为构造参数传入。
- 注册到 servicemanager：`Context.WINDOW_SERVICE`（`window`），dump 权限给足。

### 1.3 第三步：AMS.setWindowManager 完成绑定

`SystemServer.java:1638`：

```java
t.traceBegin("SetWindowManagerService");
mActivityManagerService.setWindowManager(wm);
t.traceEnd();
t.traceBegin("WindowManagerServiceOnInitReady");
wm.onInitReady();   // initPolicy + Watchdog monitor + watermark（WindowManagerService.java:1495）
t.traceEnd();
```

`ActivityManagerService.setWindowManager()`（ActivityManagerService.java:2114）：

```java
public void setWindowManager(WindowManagerService wm) {
    synchronized (this) {
        mWindowManager = wm;
        mWmInternal = LocalServices.getService(WindowManagerInternal.class);
        mActivityTaskManager.setWindowManager(wm);   // ★ 转发给 ATMS
    }
}
```

`ActivityTaskManagerService.setWindowManager()`（ActivityTaskManagerService.java:1057）：

```java
public void setWindowManager(WindowManagerService wm) {
    synchronized (mGlobalLock) {
        mWindowManager = wm;
        mRootWindowContainer = wm.mRoot;                       // ★ ATMS 直接取 WMS 的根容器
        mWindowOrganizerController.mTransitionController.setWindowManager(wm);
        mLifecycleManager.setWindowManager(wm);
        ...
        mRootWindowContainer.onConfigurationChanged(mTempConfig);  // 首次配置同步
        mLockTaskController.setWindowManager(wm);
        mTaskSupervisor.setWindowManager(wm);
        mRootWindowContainer.setWindowManager(wm);
        mBackNavigationController.setWindowManager(wm);
    }
}
```

> **架构粘合剂**：`mRootWindowContainer = wm.mRoot`（ATMS.java:1060）—— ATMS 的 Activity 容器树与 WMS 的窗口树在 **RootWindowContainer** 这一棵树上合并。`RootWindowContainer` 是 `WindowContainer<DisplayContent>`，ATMS 的 Task 与 WMS 的 Window 都在它的子树里，共享同一把 `mGlobalLock`。

---

## 二、锁与线程模型（协作的根基）

| 维度 | 详情 |
|------|------|
| 全局锁 | `mGlobalLock`（定义在 ATMS，SystemServer.java:1166 取出）。WMS 构造里 `mGlobalLock = atm.getGlobalLock()`（WindowManagerService.java:1239）。**所有窗口/任务状态变更都在这把锁下** |
| 主线程 | WMS 构造在 DisplayThread（`main()` 用 `DisplayThread.getHandler().runWithScissors`，WMS.java:1210），但后续绝大多数操作走 WMS 自己的 `mH`（WMHandler） |
| 消息循环 | WMS 有自己的 `mH` + `WindowSurfacePlacer`（mWindowPlacerLocked，WMS.java:1309）；ATMS 有 `mH`（ATMS Handler）与 `mTaskSupervisor` 调度 |
| 跨服务调用 | 同进程，直接 Java 方法调用（非 binder），但**必须持锁**，且注意锁序避免死锁（先 ATMS 锁再 WMS 内锁等） |

> 面试可答：ATMS 与 WMS 虽各自是 binder 服务，但都跑在 **system_server 进程**，内部用**共享的 RootWindowContainer 树 + 同一把 mGlobalLock** 协作，外部客户端走 `IActivityTaskManager` / `IWindowManager` binder 接口。

---

## 三、协作链路：startActivity → 窗口上屏

### 3.1 阶段一：ATMS 决策（页面/任务栈）

1. 客户端 `startActivity` → `IActivityTaskManager` → **ATMS.startActivity()**。
2. ATMS 的 `ActivityStarter`/`Task` 决定：放哪个 Task、启动哪个 Activity、要复活哪个进程。
3. 若进程不存在 → ATMS 通过 `mAmInternal`（AMS 内部接口）请求 AMS **启动进程**（Zygote fork）。
4. 进程起来后，`ActivityThread` 创建 Activity，`performResumeActivity` 走 `onCreate/onStart/onResume`。

### 3.2 阶段二：窗口创建（App 侧 → WMS）

1. App 端 `Activity.attach()` 创建 `PhoneWindow`（Window）与 `WindowManagerImpl`。
2. `setContentView` → DecorView；`WindowManagerImpl.addView` → `ViewRootImpl`。
3. `ViewRootImpl.setView()` → `mWindowSession.addToDisplay`（binder `IWindowSession`，WMS.Session）→ **WMS.addWindow()**（WindowManagerService.java:1523）。
4. `addWindow` 里创建 `WindowState`，挂到 `mRoot`（RootWindowContainer）下的对应 `DisplayContent`/`Task`/`AppWindowToken` 树。

### 3.3 阶段三：布局与合成

1. WMS `performSurfacePlacement`（`WindowSurfacePlacer`）→ `relayoutWindow`/`applySurfaceChangesTransaction` 计算窗口尺寸、层级。
2. SurfaceFlinger 通过 BLAST/Transaction 接收窗口 Surface 更新。
3. 动画/转场由 `TransitionController`（WMS.java:3787 等多处 `mAtmService.getTransitionController()`）与 `WindowOrganizerController` 协调（Shell 转场）。

### 3.4 关键交叉引用点（WMS 中大量回调 ATMS）

grep 实测（WindowManagerService.java）：
- `mAtmService.mTaskSupervisor.scheduleLaunchTaskBehindComplete(...)`（:1160）
- `mAtmService.getProcessController(appThread)`（:2941/:2977/:3023）—— 窗口绑定进程
- `mAtmService.getTransitionController()`（:3787/:3971）—— 转场
- `mAtmService.enforceTaskPermission(...)`（:4669/:5001/:5013）—— 权限校验
- `mAtmService.dumpActivity(...)`（:544）—— dumpsys 联调

---

## 四、分工对照速查（协作视角）

| 事项 | 谁主导 | 协作点 |
|------|--------|--------|
| Activity 生命周期 | ATMS | WMS 通过 `mAtmService` 查询/通知 |
| 窗口添加/布局 | WMS | addWindow 时挂到 RootWindowContainer |
| 进程启动 | AMS | ATMS 经 `mAmInternal` 请求 |
| 任务栈/返回栈 | ATMS（Task 在 RWC 树） | WMS 布局依赖 Task 树层级 |
| 输入事件 | IMS → WMS 回调 | WMS 把输入通道关联到 WindowState |
| 转场动画 | ATMS TransitionController + Shell | WMS 收集窗口状态参与收集 |
| 权限校验 | WMS 调用 ATMS 的 enforce* | 窗口相关权限集中 |

---

## 五、调试命令（配套）

```bash
adb shell dumpsys activity activities        # ATMS 侧：Task/Activity 树
adb shell dumpsys window                     # WMS 侧：WindowState 树
adb shell dumpsys activity               # 两者联动的 dump（含窗口关联）
adb shell dumpsys window windows | head      # 顶层窗口快速视图
adb shell dumpsys activity top               # 当前焦点 Activity
```

> dumpsys 时注意：`dumpsys activity` 内部会同时走 ATMS 与 WMS 的 dump（WMS.java:544 `mAtmService.dumpActivity` 反向联调），观察两个树是否一致是排查"窗口有但 Activity 无"类问题的入口。

---

## 六、与本库笔记的衔接

- 职责拆分背景：`03_系统服务/ams/Android 中 ATMS 与 AMS 深度解析（关系+分工+流转+面试核心）.md`、`AMS-ATMS.md`、`ATMS-AMS.md`
- 窗口机制基础：`03_系统服务/wms/WMS体系化深度分析.md`、`WindowManagerService对窗口的管理过程.md`、`带你了解Android窗口机制Window、PhoneWindow和DecorView之间的关系.md`
- 启动流程：`03_系统服务/wms/Android10.0 startActivity启动过程-CSDN博客.md`、`startActivity启动过程  Skytoby.md`
- Token：`03_系统服务/wms/Android Token在APP,AMS,WMS之间传递.md`、`Token.md`
- 输入：`03_系统服务/wms/IMS 事件读取与分发 + WMS 事件获取与分发 详解.md`
- 图形链路：`05_图形与显示/SurfaceFlinger/HWC（Hardware Composer）详解.md`（合成下游）
