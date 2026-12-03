# WMS 体系化深度分析（WindowManagerService）

> 整理日期：2026-12-03
> 适用版本：Android 12~14 为主线（各节附版本差异）；类名/字段随版本略有出入
> 定位：与《AOSP 图形显示链路》第一部分呼应；本篇聚焦 WMS 本体——树、锁、加窗/布局/Surface 三主干、Insets、焦点、动画、多屏、12+ 范式
> 代码均为**节选整理**，忠实源码语义，关键处带中文注释；在线源码：https://cs.android.com 搜类名
> 源码根：`frameworks/base/services/core/java/com/android/server/wm/`

---

## 目录

**A 篇：定位与框架**
1. WMS 的定位与启动
2. 三大角色：Binder 服务 / Watchdog / 策略回调
3. 全局锁 mGlobalLock

**B 篇：窗口树**
4. 树结构：六概念 + WindowContainer 抽象
5. 核心对象：WindowState / WindowToken / AppWindowToken / ActivityRecord
6. 窗口类型与分层策略

**C 篇：三大主干流程**
7. 加窗全链（Session.addWindow）
8. 布局主干（relayoutWindow）与 BLAST 分水岭
9. Surface 生命周期

**D 篇：进阶机制**
10. Insets 框架
11. 焦点与输入的接线
12. 窗口死亡清理
13. 动画与过渡（12+ Shell Transitions）
14. 多屏 / 多窗口 / 自由形态

**E 篇：运维**
15. 调试命令（dumpsys window）
16. 版本演进表
17. 源码位置速查表
18. 关键问题清单（面试向）

---

# A 篇：定位与框架

## 1. WMS 的定位与启动

WMS 住在 **system_server** 进程，是 Android 窗口系统的**中枢**：所有窗口的创建、布局、层级、动画、焦点、输入路由都由它裁决，并把窗口的 Surface 变化下发给 SurfaceFlinger。

```
SystemServer.startOtherServices
 ├ WindowManagerService.main(context, im, factory, hasWideColorGamutSupport, ...)   ← 静态工厂
 │    └ new WindowManagerService(...)
 │        内部构建 mRoot(RootWindowContainer)、mPolicy(PhoneWindowManager)
 │        DisplayContent 由 RootWindowContainer 按 displayId 挂载
 └ ServiceManager.addService(Context.WINDOW_SERVICE, wm)   ← "window" 系统服务
```

```java
// WindowManagerService.java（节选整理）
public static WindowManagerService main(Context context, InputManagerService inputManager,
        boolean showBootMsgs, boolean onlyCore, WindowManagerPolicy policy,
        ActivityTaskManagerService atm) {
    return new WindowManagerService(context, inputManager, showBootMsgs, onlyCore, policy, atm);
}

private WindowManagerService(Context context, InputManagerService inputManager, ...) {
    ...
    mPolicy = policy;                        // PhoneWindowManager：策略层（权限/层序/按键）
    mRoot = new RootWindowContainer(this);   // 窗口树根：持有全部 DisplayContent
    mWindowPlacerLocked = new WindowSurfacePlacer(this);  // performSurfacePlacement 执行者
    mInputManager = inputManager;            // IMS 引用：焦点/InputWindowHandle 的推送目标
    mAtmService = atm;                       // ATM 引用：WMS 持有 ActivityTaskManagerService
    ...
    Watchdog.getInstance().addMonitor(this); // 主线程卡死超时 → dump 窗口树，喂给 Watchdog
}
```

- **与 ATM 双向引用**：`WMS.mAtmService = atm`，反向 `atm.setWindowManager(wm)`。Activity 启动/转屏/背靠背过渡由 ATM 发起、WMS 执行。
- **与 SF 的边界**：WMS 管"窗口逻辑层"（几何、z 序、可见性、动画的布局结果），SurfaceFlinger 管"合成执行层"（Layer 树、合成、上屏）。WMS 通过 `Transaction` 把每个窗口的最终状态同步给 SF。

## 2. 三大角色

```java
public class WindowManagerService extends IWindowManager.Stub
        implements Watchdog.Monitor, WindowManagerPolicy.WindowManagerFuncs {
```

| 接口 | 含义 |
|------|------|
| `IWindowManager.Stub` | Binder 服务端，App/系统经 IPC 调用 WMS |
| `Watchdog.Monitor` | 被看门狗监控：主线程卡死超时会 dump 窗口树，防止死锁拖垮系统 |
| `WindowManagerFuncs` | 窗口策略回调，供 PhoneWindowManager 调用（如 addStartingWindow、动画相关） |

## 3. 全局锁 mGlobalLock

```java
// 全系统唯一窗口大锁（12+ 改成独立锁对象，之前直接 synchronized(this)）
final WindowManagerGlobalLock mGlobalLock = new WindowManagerGlobalLock();

void addWindow(...) {
    synchronized (mGlobalLock) {   // binder 线程进锁后做树操作/遍历（重活）
        ...
    }
}
```

- 所有 `*Locked()` 后缀方法约定"已持此锁"。
- 它是**全系统最大锁竞争点之一**：持锁期间阻塞所有其他窗口操作（接 Binder 性能篇 §5）。
- 12+ 用独立锁对象 `WindowManagerGlobalLock`，便于加锁诊断/锁调试，且可与 `synchronized(this)` 时代区分。

---

# B 篇：窗口树

## 4. 树结构：六概念 + WindowContainer 抽象

```
RootWindowContainer
 └─ DisplayContent (每个 logical display 一棵子树)
     ├─ TaskDisplayArea → Task → TaskFragment → ActivityRecord(12+ 兼任 WindowToken)
     ├─ WindowToken (系统窗口/输入法的宿主)
     └─ ...
         └─ WindowState (叶子：真正的窗口)
```

**六概念速记：**

| 概念 | 职责 |
|------|------|
| `RootWindowContainer` | 树根，持有全部 DisplayContent |
| `DisplayContent` | 一个逻辑屏一棵子树，含物理屏幕 + 虚拟屏 |
| `TaskDisplayArea` / `Task` / `TaskFragment` | 组织 Activity 的容器（12 起引入） |
| `ActivityRecord` | 一个 Activity，12+ 兼任其 WindowToken 角色 |
| `WindowToken` | 一组同 token 窗口的宿主（如输入法、系统窗口） |
| `WindowState` | 叶子，真正的一个窗口实例 |

**WindowContainer 通用抽象：** 所有节点都继承 `WindowContainer<E>`，统一提供：
- 树操作：`addChild` / `removeChild` / `getParent`
- 遍历：`forAllWindows` / `getWindow(w)` / 排序比较
- 布局：`assignChildLayers` / `layoutForTrace`
- 事务：向 SF 提交 layer 树变化

这套抽象让 WMS 的树操作高度统一，不必区分"窗口/容器/屏"。

## 5. 核心对象

### 5.1 WindowState —— 窗口实例

```java
class WindowState extends WindowContainer<WindowState> implements WindowManagerPolicy.WindowManagerFuncs.WindowStateFuncs {
    final WindowToken mToken;          // 归属的 token
    final WindowManager.LayoutParams mAttrs;   // 窗口属性（类型/标志/布局）
    final Session mSession;            // 创建该窗口的进程会话
    ...
    // 几何状态
    Rect mFrame = new Rect();          // 最终布局位置
    Rect mContainingFrame;             // 父容器
    // 可见性
    boolean mViewVisibility;           // 应用可见性
    boolean mWinAnimating;             // 动画中
    // 输入
    InputWindowHandle mInputWindowHandle;
}
```

### 5.2 WindowToken / AppWindowToken / ActivityRecord

| 对象 | 说明 |
|------|------|
| `WindowToken` | 窗口的宿主；如输入法 `IMM`、系统窗口（statusbar/navbar）各有一个 token |
| `AppWindowToken`（13-） | 一组 Activity 相关窗口的 token；12+ 被 **ActivityRecord 兼任** 取代 |
| `ActivityRecord` | 12+ 直接充当 App 窗口的 token，减少一层间接 |

> **12 的大变化**：`AppWindowToken` 概念并入 `ActivityRecord`，配合 `TaskFragment` 重新组织，Activity 与窗口关系更直接。

## 6. 窗口类型与分层策略

窗口层级由 `getWindowLayerFromTypeLw()` 计算（12 基线值）：

| 类型 | 层值 | 典型 |
|------|------|------|
| TYPE_WALLPAPER | 1 | 壁纸 |
| TYPE_PHONE | 3 | 电话/杂项 |
| TYPE_TOAST | 8 | Toast |
| TYPE_DREAM | 10 | 屏保 |
| TYPE_APPLICATION_OVERLAY | 11 | 应用悬浮窗（最常用） |
| TYPE_SYSTEM_ERROR | 12 | 系统错误 |
| TYPE_STATUS_BAR | 17 | 状态栏 |
| TYPE_INPUT_METHOD | 19 | 输入法 |
| TYPE_NAVIGATION_BAR | 24 | 导航栏 |
| TYPE_BOOT_PROGRESS | 30 | 开机进度 |
| TYPE_ACCESSIBILITY_OVERLAY | 32 | 无障碍浮层 |

> 同类型内按 z-order / 添加顺序二次排序。层值决定该窗口在整棵层叠中的基准位置，**并非**其 SurfaceFlinger layer 编号（那个由 SF 按树再排）。

---

# C 篇：三大主干流程

## 7. 加窗全链（Session.addWindow）

App 侧 `WindowManager.addView` → `WindowManagerGlobal.addView` → `ViewRootImpl.setView` → **Binder 跨进程** → WMS。

```
App.addView
 └ ViewRootImpl.setView
    └ mWindowSession.addToDisplayAsUser(...)     ← Binder 到 system_server
       └ WMS.addWindow(session, clientWindow, ...)
```

```java
// WMS.addWindow（节选整理，12 语义）
public int addWindow(Session session, IWindow client, ...) {
    synchronized (mGlobalLock) {
        // 1. 校验 token 归属
        WindowToken token = mRoot.getWindowToken(...);
        if (token == null) return ADD_BAD_APP_TOKEN;
        if (type == TYPE_APPLICATION_STARTING) ... 

        // 2. 创建 WindowState 并挂到 token 下
        WindowState win = new WindowState(this, session, client, token, ..., attrs);
        win.attach();                       // 注册 InputWindowHandle、SurfaceControl 等

        // 3. 加入窗口树
        mWindowMap.put(win.mClient.asBinder(), win);  // 旧索引（13-）
        token.addWindow(win);                        // 挂到 token 子节点

        // 4. 触发布局
        mWindowPlacerLocked.performSurfacePlacement();  // 让新窗口参与本轮布局
        ...
    }
}
```

**要点：**
- token 不存在 → 报 `BAD_APP_TOKEN`（窗口必须先有 token 宿主）。
- `addWindow` 只负责"建窗口对象 + 挂树"，真正的几何/可见性由 `performSurfacePlacement` 布局时定。
- 输入侧在 `attach()` 里注册 `InputWindowHandle`，使输入事件能命中新窗口。

## 8. 布局主干（relayoutWindow）与 BLAST 分水岭

**relayoutWindow** 是窗口每帧/每次状态变化的**核心同步点**：

```
App 请求 relayout
 └ WMS.relayoutWindow()
    ├ 计算新几何（fitToFrame / computeFrame）
    ├ 更新可见性、输入
    ├ 触发 performSurfacePlacement 布局
    └ 返回新的 SurfaceControl / 布局结果给 App
```

**BLAST 分水岭（BLAST 同步机制，详见图形链路篇第二部分）：**
- **BLAST 之前**：App 通过 `Surface.lockCanvas/unlockCanvas` + BufferQueue 手动 dequeue/queue，几何与内容不同步，易撕裂/卡顿。
- **BLAST 之后**：App 直接向 SF 提交 Buffer，几何变化（relayout 结果）与内容（buffer）由 **BLASTSyncEngine** 对齐到同一帧原子生效——窗口 resize 不再撕裂。

**本质变化**：WMS 从"帮你管 buffer 流转"变成"只管几何状态，内容由 App 直提 + SF 同步"。

## 9. Surface 生命周期

- **SurfaceControl**：WMS 给每个 WindowState 建一个，作为 SF layer 的句柄。
- **WMS 主导**：窗口的 create/destroy 表面（`SurfaceControl`）、层级变化（`setLayer`/`setRelativeLayer`）、裁剪（`setCrop`）、动画（`setMatrix`/`setAlpha`）都由 WMS 在布局/动画时通过 `Transaction` 提交给 SF。
- 与 `relayoutWindow` 返回的 `Surface`（App 侧渲染用）区分：App 拿的是渲染表面，WMS 拿的是 SF 的 layer 控制句柄。

---

# D 篇：进阶机制

## 10. Insets 框架

Insets = 系统可占用的窗口边距（状态栏、导航栏、输入法、刘海等）。

```
InsetsStateController（WMS 内，12+）
 ├ 收集各系统窗口的 insets（statusbar/navbar/ime/displayCutout）
 ├ 计算 type → frame 映射
 └ 通过 WindowInsets 派发给 App，App 据此做 padding / 边距避让
```

- 输入法 insets 会触发 **IME 避让**（App 内容上移，避免被键盘遮挡）。
- WMS 是 insets 的**唯一事实源**：它统一收集并同步给 App 与 SF。
- `WindowInsets.Type.*`（statusBars / navigationBars / ime / displayCutout 等）即对应此。

## 11. 焦点与输入的接线

```
WindowManagerService
 ├ 焦点窗口（mCurrentFocus / mFocusedApp）
 └ 把焦点窗口的 InputWindowHandle 推给 InputManagerService
     └ IMS 据此做触摸命中测试（hit test）与焦点路由
```

- **WMS 是输入的唯一上游事实源**：谁获焦、谁的窗口几何在哪，WMS 决定后同步给 IMS。
- 触摸/按键事件由 IMS 分发给命中窗口；焦点变化（`focusChanged`）WMS 主动上报。
- 与 `07_输入系统` 的 `InputDispatcher` 对接：窗口的 `InputWindowHandle` 包含其几何、可见性、聚焦区域。

## 12. 窗口死亡清理

当 App 进程死亡 / 主动移除窗口：

```
WindowState.removeIfPossible()
 ├ 从 WindowToken 移除自己
 ├ 从 mWindowMap 移除
 ├ 移除 SurfaceControl（SF layer）
 ├ 清 InputWindowHandle（IMS 不再投递到该窗口）
 └ 触发 performSurfacePlacement 重排
```

- 进程死亡时，WMS 通过 `WindowContainerListener` / binder 死亡回调（`client.asBinder().linkToDeath`）自动清理该进程的全部窗口。
- 防止**僵尸窗口**（进程死但窗口残留）→ 系统界面卡死。看门狗 dump 窗口树即排查此。

## 13. 动画与过渡（12+ Shell Transitions）

- **12 前**：`AppTransition` + `WindowManagerAnimator` 在 WMS 内同步执行动画，过渡逻辑耦合在 system_server。
- **12+ Shell Transitions**：把窗口过渡编排**移到 SystemUI 的 Shell 进程**：
  ```
  WMS 声明"有过渡发生"
   └ 通知 Shell（TransitionPlayer）编排动画
      └ Shell 用 Transition 提交动画（由 SF 执行）
  ```
- 结果：过渡动画与 WMS 解耦，SystemUI 可自由定制（手势返回、多任务切换动画都由 Shell 编排）。
- WMS 侧的 `TransitionController` 管理"待定过渡/进行中过渡"的状态机。

## 14. 多屏 / 多窗口 / 自由形态

- **多屏**：每个 logical display 一棵 DisplayContent 子树；`DisplayArea`/`DisplayContent` 支持多物理屏 + 虚拟屏（Android 12 起 `TaskDisplayArea` 重构）。
- **多窗口**：`Task` 承载 App 窗口，`TaskFragment`（12+）支持同 Task 内拆分/分屏，配合 `SplitScreen` 组织。
- **自由形态（Freeform）**：窗口可自由 resize/移动，几何由 relayout 实时更新。
- **与分屏尺寸计算**：WMS 负责给分屏窗口算 bounds（`applyGravityAndUpdateFrame` 等），已有笔记《AndroidQ 分屏窗口尺寸计算 (WMS部分)》可对照。

---

# E 篇：运维

## 15. 调试命令（dumpsys window）

```bash
adb shell dumpsys window                     # 窗口树全览
adb shell dumpsys window windows             # 每窗口几何/可见性/type/layer
adb shell dumpsys window tokens              # 各 token 状态
adb shell dumpsys window displays            # 各显示设备
adb shell dumpsys window policy              # 策略层（PhoneWindowManager）
adb shell dumpsys window animations           # 动画状态
adb shell dumpsys window trace               # 开启/查看窗口 trace
adb shell dumpsys activity activities | grep mFocusedWindow   # 焦点窗口
```

**对账套路**：`dumpsys window`（逻辑几何）↔ `dumpsys SurfaceFlinger`（实际 layer）两侧对账，定位"逻辑有窗口但 SF 没上屏 / SF 有 layer 但逻辑不匹配"类问题。

## 16. 版本演进表

| 版本 | 变化 |
|------|------|
| 9 | 窗口树雏形；`AppWindowToken` 结构 |
| 10 | 动画/结构逐步重构 |
| 11 | `ActivityTaskManagerService` 从 AMS 拆出，WMS 与 ATM 互链 |
| 12 | **`AppWindowToken` 并入 `ActivityRecord`**；`TaskFragment` 引入；**Shell Transitions 接手动画**；`WindowManagerGlobalLock` 独立 |
| 13 | TransactionTracing；`mWindowMap` 逐步去化；输入/insets 继续重构 |
| 14+ | 桌面窗口化（多合成目标）、freeform 强化，为多 Task 多窗口铺路 |

## 17. 源码位置速查表

| 内容 | 位置 |
|------|------|
| WMS 本体 | `frameworks/base/services/core/java/com/android/server/wm/WindowManagerService.java` |
| 窗口树节点 | `.../wm/WindowContainer.java`、`RootWindowContainer.java`、`DisplayContent.java` |
| 窗口实例 | `.../wm/WindowState.java` |
| token 相关 | `.../wm/WindowToken.java`、`ActivityRecord.java` |
| 布局执行 | `.../wm/WindowSurfacePlacer.java` |
| 过渡管理 | `.../wm/TransitionController.java`（12+） |
| 输入接线 | `.../wm/InputMonitor.java`、`InputManagerService` |
| 客户端 API | `frameworks/base/core/java/android/view/WindowManager.java`、`WindowManagerGlobal.java` |

## 18. 关键问题清单（面试向）

1. **WMS 与 AMS/ATMS 的分工**？→ WMS 管窗口/布局/z 序/焦点；ATMS 管 Activity/任务/转屏发起。
2. **窗口树六概念**？→ Root → Display → Task/TaskDisplayArea → ActivityRecord/WindowToken → WindowState。
3. **addWindow 与 relayout 的区别**？→ addWindow 建对象挂树；relayout 每帧同步几何/可见性。
4. **BLAST 解决了什么**？→ 几何与内容同帧原子生效，消除 resize 撕裂。
5. **mGlobalLock 为何是热点锁**？→ 所有窗口操作都要持锁遍历树。
6. **12 的 Shell Transitions**？→ 动画从 WMS 移到 SystemUI Shell，过渡编排解耦。
7. **窗口 vs SurfaceFlinger layer**？→ WMS 管窗口逻辑，SF 管 layer 合成，WMS 经 Transaction 同步。
8. **Insets 谁裁决**？→ WMS 是唯一事实源，收集系统 insets 分发给 App。
9. **进程死亡怎么清理窗口**？→ binder 死亡回调 + WindowState.removeIfPossible。
10. **焦点怎么进输入系统**？→ WMS 决定焦点窗口 → 推 InputWindowHandle 给 IMS 做命中/路由。

---

## 与知识库其他笔记的衔接

| 主题 | 衔接笔记 |
|------|---------|
| WMS → SurfaceFlinger → HWC 全链 | `05_图形与显示/SurfaceFlinger/AOSP 图形显示链路` |
| 加窗细节 / Token 传递 | `03_系统服务/wms/流程分析：Android之WMS-窗口的添加`、`Token.md` |
| 分屏尺寸计算 | `03_系统服务/wms/AndroidQ 分屏窗口尺寸计算 (WMS部分)` |
| 输入系统 | `07_输入系统`（InputManagerService、InputDispatcher） |
| 生命周期服务写法 | `08_源码与实战/framework实战/AOSP新增系统服务完整方案` |