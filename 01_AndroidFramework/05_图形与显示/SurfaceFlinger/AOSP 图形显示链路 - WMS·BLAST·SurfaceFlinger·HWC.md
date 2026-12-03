# AOSP 图形显示链路笔记（WMS · BLAST · SurfaceFlinger · HWC）

> 整理日期：2026-10-22（2026-12-02 增补核心代码与逐行注释）
> 适用版本：Android 12~14 为主线（各篇附版本差异表）；类名/字段随版本略有出入
> 代码说明：各代码块为**节选整理**——结构与语义忠实源码，字段名/行序/次要分支按版本有出入，关键处均带中文注释
> 在线源码浏览：https://cs.android.com 搜索类名即可定位

## 目录

**第一部分：WMS 核心分析**
1. WMS 的位置与启动
2. 窗口树：六概念 + WindowContainer 通用抽象
3. 窗口类型与分层策略
4. 加窗全链（Session.addWindow）
5. 布局主干（relayoutWindow）与 BLAST 分水岭
6. Insets 框架
7. 焦点与输入的接线
8. 窗口死亡清理
9. 动画与过渡（12+ Shell Transitions）
10. 调试命令 / 11. 版本演进 / 12. 源码位置

**第二部分：BLAST 同步机制**
0. 一句话模型
1. 旧管线为什么撑不住
2. 新管线全景：一个 layer，两个 handle
3. BLASTBufferQueue 内部
4. 同步问题的定义
5. BLASTSyncEngine 机制
6. 一次 resize 的完整时序
7. 谁在用 sync engine / 8. 状态机与失败路径 / 9. 版本差异 / 10. 源码位置

**第三部分：SurfaceFlinger 核心分析**
0. 系统分工表
1. 进程与启动
2. 核心对象：Layer 树
3. 一条 Transaction 的旅程
4. VSYNC 与调度
5. 主循环：commit 与 composite
6. 合成策略：HWC overlay vs GPU
7. Fence 回流闭环 / 8. 一帧全链时间线 / 9. 调试工具箱 / 10. 版本差异 / 11. 源码位置

**第四部分：SurfaceFlinger 调试**
0. 症状 → 工具路由
1. dumpsys SurfaceFlinger 深读
2. --timestats
3. perfetto + frame_timeline
4. Transaction tracing 与 Winscope
5. 常用开关 / 6. 现场排查剧本 / 7. 合成路径健康检查 / 8. 版本差异 / 9. 源码位置

**第五部分：HWC（Hardware Composer）核心分析**
0. HWC 为什么存在
1. 接口演进
2. 核心协议：validate → present 两段式
3. Composition 类型全表
4. 能力协商 / 5. 显示管线与 DRM/KMS / 6. 色彩与 HDR / 7. 典型故障模式 / 8. 版本差异 / 9. 源码位置

---

# 第一部分：WMS 核心分析

这篇把 WindowManagerService 本体讲透：树结构、大锁、加窗/布局/Surface 三条主干流程、Insets、焦点与清理，以及 12 前后的两代范式差异。

## 1. WMS 的位置与启动

```
SystemServer.startOtherServices
 ├ WindowManagerService.main(context, im, factory, hasWideColorGamutSupport, ...)  ← 静态工厂
 │    └ new WindowManagerService(...)
 │       内部构建 mRoot(RootWindowContainer)、mPolicy(PhoneWindowManager)
 │       DisplayContent 由 RootWindowContainer 按 displayId 挂载
 └ ServiceManager.addService(Context.WINDOW_SERVICE, wm)   ← "window" 系统服务
```

```java
// frameworks/base/services/core/java/com/android/server/wm/WindowManagerService.java（节选整理）
public static WindowManagerService main(Context context, InputManagerService inputManager,
        boolean showBootMsgs, boolean onlyCore, WindowManagerPolicy policy,
        ActivityTaskManagerService atm) {
    return new WindowManagerService(context, inputManager, showBootMsgs, onlyCore, policy, atm);
}

private WindowManagerService(Context context, InputManagerService inputManager, ...) {
    ...
    mPolicy = policy;                          // PhoneWindowManager：窗口策略层（权限/层序/按键）
    mRoot = new RootWindowContainer(this);     // 窗口树根：持有全部 DisplayContent
    mWindowPlacerLocked = new WindowSurfacePlacer(this);
                                               // performSurfacePlacement 的执行者（批量布局+提交）
    mInputManager = inputManager;              // IMS 引用：焦点/InputWindowHandle 的推送目标（§7）
    mAtmService = atm;                         // ATM 引用：WMS 持有 ActivityTaskManagerService
                                               // （构造入参 atm 存进 mAtmService 字段）
    ...
    Watchdog.getInstance().addMonitor(this);   // 主线程卡死超时 → dump 窗口树，喂给 Watchdog
}
```

- 住在 **system_server**，与 ATM（ActivityTaskManagerService，11 拆出）互相持引用联动：`WMS.mAtmService = atm`，反向在 SystemServer 里 `atm.setWindowManager(wm)` 设置 ATMS 的 WMS 引用——Activity 启动/转屏/背靠背过渡由 ATM 发起、WMS 执行，二者经此互链联动
- **mGlobalLock（WM_LOCK）**：整个窗口树的全局单锁。所有 `*Locked()` 后缀方法约定"已持此锁"

```java
// 全系统唯一窗口大锁（12+ 改成独立锁对象，之前直接 synchronized(this)）
final WindowManagerGlobalLock mGlobalLock = new WindowManagerGlobalLock();

void addWindow(...) {
    synchronized (mGlobalLock) {          // binder 线程进锁后做树操作/遍历（重活）
        ...                                // → 持 WM 锁期间阻塞其他所有窗口操作，
    }                                      //   全系统最大锁竞争点之一（接 Binder 性能篇 §5）
}
```

## 2. 窗口树：六概念 + WindowContainer 通用抽象

```
RootWindowContainer
 └─ DisplayContent (每个 logical display 一棵子树)
     ├─ TaskDisplayArea → Task → TaskFragment → ActivityRecord(12+ 兼任 WindowToken)
     ├─ WindowToken (系统窗口组：状态栏/输入法/壁纸/overlay 各一个)
     │    └─ WindowState … (同 token 内按添加顺序叠放，新在上)
     └─ WindowState (mParentWindow 形成子窗口支链，type 1000-1999)
```

六概念一句话：

| 概念 | 一句话 |
|------|--------|
| `Session` | 每个 app 进程一条 `IWindowSession` 连接（进程级，非窗口级） |
| `WindowToken` | 一组窗口的 z-order 分组 + 身份凭证（type/权限判定都挂在它身上） |
| `ActivityRecord` | ATM 侧的活动记录，**12 起直接 extends WindowToken**（AppWindowToken 已删除），统领该 Activity 的全部窗口 |
| `WindowState` | 一个具体窗口：frame、surface、输入通道、动画状态 |
| `IWindow` | 回客户端的信箱（`ViewRootImpl.W`），WMS 用它回调 focus/resized/dead |
| `DisplayContent` | 一块逻辑屏的全局状态：窗口树、焦点、wallpaper、rotation |

树基类 `WindowContainer` 是"所有节点都是容器"的体现（DisplayContent 到 WindowState 全继承它）：

```java
// frameworks/base/services/core/java/com/android/server/wm/WindowContainer.java（节选整理）
abstract class WindowContainer<E extends WindowContainer> extends ConfigurationContainer<E>
        implements Comparable<E> {
    // 子列表：index 越大 z 越高（addChild 按 compareTo 插入，保持有序）
    protected final WindowList<E> mChildren = new WindowList<>();
    protected SurfaceControl mSurfaceControl;   // 本节点在 SF 里的 layer（容器层/窗口层）

    @Override
    public int compareTo(E other) {
        // z 序比较规则：这是"谁压在谁上面"的唯一真相
        //  · 无窗口身份的容器/有窗口身份的节点分层级比较
        //  · 普通窗口 ≥ 子窗口（子窗口跟着 mParentWindow 走，mSubLayer 微调）
        //  · 最终落到 mBaseLayer（type 静态映射，见 §3）与同层内的先后
        ...
    }

    void addChild(E child, int index) {
        if (child.getParent() != null) throw new IllegalArgumentException("...");
        // index < 0 = 叠到最上（新窗口的默认行为）
        mChildren.add(index < 0 ? mChildren.size() : index, child);
        child.assignParent(this);
        assignChildLayers(getSyncTransaction());
        // ↑ 插入即重算 layer：自底向上逐节点算 mLayer 值（BLAST 时代写进攒批事务）
    }

    void forAllWindows(Consumer<WindowState> callback, boolean traverseTopToBottom) {
        // 唯一权威遍历入口：焦点查找/Insets 计算/动画/输入快照全走它
        // traverseTopToBottom=true → 从 z 高处往下（焦点/命中测试）
        // false → 从底往上（layer 重算/绘制顺序）
        ...
    }
}
```

```java
// frameworks/base/services/core/java/com/android/server/wm/WindowState.java（节选整理）
class WindowState extends WindowContainer<WindowState> implements WindowManagerPolicy.WindowState {
    final Session mSession;          // 所属进程连接（binderDied 走 Session 清理）
    final IWindow mClient;           // 客户端信箱 ViewRootImpl.W
    final WindowToken mToken;        // z 序分组与身份凭证
    final WindowState mParentWindow; // 子窗口宿主（应用子窗口才有）
    final int mBaseLayer;            // getWindowLayerFromTypeLW 静态映射的系统层值
    final int mSubLayer;             // 子窗口相对父窗口的层偏移

    WindowFrames mWindowFrames;      // frame/contentFrame/insets 相关框（layout 产出）
    final InputWindowHandle mInputWindowHandle;
                                     // 每次 layout 后刷新的输入快照，推给 IMS（§7）
    SurfaceControl mSurfaceControl;  // 12+ BLAST：layer 由客户端持有并自主提交 buffer

    // DrawState 状态机（BLAST 同步复用它推进，见第二部分 §5）
    // NO_SURFACE → DRAW_PENDING → COMMIT_DRAW_PENDING → READY_TO_SHOW → HAS_DRAWN
    int mDrawState = NO_SURFACE;

    // 客户端进程死亡钩子：IWindow 这条 binder 断链即触发（§8）
    final IBinder.DeathRecipient mDeathRecipient = new IBinder.DeathRecipient() {
        @Override public void binderDied() { removeIfPossible(); }
    };
}
```

## 3. 窗口类型与分层策略

| 区段 | 含义 | 例子 |
|------|------|------|
| 1–99 | 应用窗口 | TYPE_BASE_APPLICATION=1, TYPE_APPLICATION=2 |
| 1000–1999 | 应用子窗口 | TYPE_APPLICATION_MEDIA(1001, SurfaceView 相关) |
| 2000–2999 | 系统窗口 | STATUS_BAR=2000, INPUT_METHOD=2011, VOLUME_OVERLAY=2020, APPLICATION_OVERLAY=2038 |

层值统一由策略层静态映射——**系统窗口之间的顺序在这张表里定死**：

```java
// frameworks/base/services/core/java/com/android/server/policy/WindowManagerPolicy.java（节选，层值 12 基线）
static int getWindowLayerFromTypeLW(int type, boolean roundedCornerOverlay,
        boolean ownerCanManageAppTokens) {
    if (type >= FIRST_APPLICATION_WINDOW && type <= LAST_APPLICATION_WINDOW) {
        return APPLICATION_LAYER;               // 2：应用窗口统一底层，组内再按 token/添加序排
    }
    switch (type) {
        case TYPE_WALLPAPER:            return 1;   // 壁纸：全屏最底
        case TYPE_PHONE:                return 3;
        case TYPE_SEARCH_BAR:           return 4;
        case TYPE_VOICE_INTERACTION:    return 5;
        case TYPE_SYSTEM_DIALOG:        return 7;
        case TYPE_TOAST:                return 8;   // Toast 压在普通应用之上
        case TYPE_DREAM:                return 10;  // 屏保
        case TYPE_APPLICATION_OVERLAY:  return 11;  // 2038 悬浮窗（含 SYSTEM_ALERT 族）
        case TYPE_SYSTEM_ERROR:         return 12;  // ANR/崩溃弹窗（仅系统 uid 可建）
        case TYPE_STATUS_BAR:           return 17;  // 状态栏
        case TYPE_INPUT_METHOD:         return 19;  // 输入法
        case TYPE_INPUT_METHOD_DIALOG:  return 20;
        case TYPE_VOLUME_OVERLAY:       return 22;  // 音量条
        case TYPE_NAVIGATION_BAR:       return 24;
        case TYPE_BOOT_PROGRESS:        return 30;
        case TYPE_ACCESSIBILITY_OVERLAY:return 32;  // 无障碍浮层：永远最上
        default:                        return APPLICATION_LAYER;
    }
}
```

- 权限闸门在 addWindow：`APPLICATION_OVERLAY` 需 `SYSTEM_ALERT_WINDOW`；`INTERNAL_SYSTEM_WINDOW` 类型仅系统 uid；`PhoneWindowManager` 还会做可见性/多屏策略复核

## 4. 加窗全链（Session.addWindow）

```
app: ViewRootImpl.setView
 └ mWindowSession.addToDisplayAsUser(mWindow, seq, attrs, …)        (AIDL → system_server)
    Session.addWindow                                              (每进程一条 Session)
     └ WMS.addWindow
        ├ mPolicy.checkAddPermission(type, …)                      ← 类型/权限第一道闸
        ├ displayContent = mRoot.getDisplayContent(displayId)
        ├ token 校验：
        │   ├ 应用窗口 → token 必须是 ATMS 下发的 ActivityRecord（伪造即拒）
        │   └ 系统窗口 → 找到已有 WindowToken 或 new WindowToken(dead=false)
        ├ mWindowMap.get(mClient) 已存在 → INVALID_DISPLAY/重复拒绝
        ├ new WindowState(...) → displayContent.addToWindowMap
        ├ openInputChannel(outInputChannel)
        │    └ socket pair：一端随 addToDisplay 返回值交给 app，
        │       另一端 IMS.registerInputChannel 进 dispatcher   (接 IMS 篇)
        └ 返回 AddWindowResult（含 input channel / 新 seq）
```

```java
// WindowManagerService.java — addWindow（节选整理，12~14 基线）
public int addWindow(Session session, IWindow client, int seq, LayoutParams attrs,
        int viewVisibility, int displayId, InsetsVisibilities requestedVisibilities,
        InputChannel outInputChannel, InsetsState outInsetsState,
        InsetsSourceControl[] outInsetsControls) {
    ...
    final int type = attrs.type;
    final int callingUid = Binder.getCallingUid();   // 身份内核回填，不可伪造

    synchronized (mGlobalLock) {
        // ① 权限闸门：type → uid/appOps 校验（PhoneWindowManager 策略）
        int res = mPolicy.checkAddPermission(attrs, new int[1]);
        if (res != WindowManagerGlobal.ADD_OKAY) return res;

        // ② display 合法性
        final DisplayContent dc = mRoot.getDisplayContent(displayId);
        if (dc == null) return WindowManagerGlobal.ADD_INVALID_DISPLAY;

        // ③ token 校验——z 序分组 + 身份凭证
        WindowToken token = dc.getWindowToken(attrs.token);
        if (type >= FIRST_APPLICATION_WINDOW && type <= LAST_APPLICATION_WINDOW) {
            // 应用窗口：token 必须是 ATMS 下发的 ActivityRecord，客户端传假的直接拒
            final ActivityRecord activity = token == null ? null : token.asActivityRecord();
            if (activity == null || activity.getDisplayContent() != dc) {
                return WindowManagerGlobal.ADD_NOT_AN_APP_WINDOW;
            }
            ...
        } else if (type == TYPE_INPUT_METHOD || type == TYPE_INPUT_METHOD_DIALOG) {
            // IME 类：只允许系统进程建（这里续做 uid 校验）
        } else if (token == null) {
            // 其他系统窗口：首次添加时由 WMS 代建 WindowToken
            token = new WindowToken(this, client.asBinder(), type, true, dc, ...);
        }

        // ④ 重复添加拒绝：同一 IWindow 只允许一个 WindowState
        if (mWindowMap.containsKey(client.asBinder()))
            return WindowManagerGlobal.ADD_DUPLICATE_ADD;

        // ⑤ 建 WindowState（构造器里 linkToDeath 注册 mDeathRecipient）+ 入表挂树
        final WindowState win = new WindowState(this, session, client, token, parentWindow,
                appOp[0], seq, attrs, viewVisibility, session.mUid, ...);
        if (win.mDeathRecipient == null)   // 客户端在两步之间死掉
            return WindowManagerGlobal.ADD_APP_DIED;
        mWindowMap.put(client.asBinder(), win);   // IBinder → WindowState 的 O(1) 反查表
        win.mToken.addWindow(win);                // 同 token 内按添加序叠放（新在上）

        // ⑥ 输入通道：socket pair 建立（IMS 接线闭环在这里）
        win.openInputChannel(outInputChannel);    // 一端 parcel 回 app；
                                                  // 另一端 registerInputChannel 进 IMS
        // ⑦ 初始 insets 下发 + 通知布局循环（真实 frame 由 performSurfacePlacement 产出）
        getInsetsStateController()....recalculateInsetsForTarget(...);
        ...
    }
}
```

11 起入口从 `addToDisplay` 换成 `addToDisplayAsUser`（多用户 display 语义）。

## 5. 布局主干（relayoutWindow）与 BLAST 分水岭

```
app: ViewRootImpl.performTraversals
 ├ measure / layout（app 自己的 measure-layout）
 └ mWindowSession.relayout(mWindow, seq, params, w, h, …, mSurfaceControl)
    └ WMS.relayoutWindow
       ├ WindowFrames 重算：给 frame、content insets、crop
       ├ createSurfaceControl：
       │    11-：服务端建 SurfaceControl，把 buffer 引用交回 app（旧范式）
       │    12+：客户端持有 SurfaceControl，服务端只同步约束（BLAST）
       ├ mRoot.performSurfacePlacement()                    ← 推迟批量执行的"表面安放"
       │    └ applySurfaceChangesTransaction：逐窗口 setFrame/insets/layer，
       │       SurfaceFlinger transaction 收口提交
       └ 返回：frame、可见 insets、（旧范式）surface
 └ 12+：app 端 BLASTBufferQueue 持 SurfaceControl 自主提交 buffer
    └ 所有涉及窗口的 buffer 到齐 → BLASTSyncEngine.onTransactionReady
       → WMS 统一 apply 给 SurfaceFlinger（消除"逐窗口撕裂提交"）
```

```java
// WindowManagerService.java — relayoutWindow（节选整理，核心三步注释）
int relayoutWindow(Session session, WindowState win, WindowManager.LayoutParams attrs,
        int requestedWidth, int requestedHeight, ..., SurfaceControl outSurfaceControl,
        InsetsState outInsetsState, InsetsSourceControl[] outInsetsControls) {
    ...
    // ① 参数差异检测（width/height/format/flags/gravity…）→ 决定要不要重走布局
    final int attrChanges = win.mAttrs? / performShowInProgress?...  // (意会：逐字段 diff)

    // ② 若可见：帧重算 + Surface 就绪
    if (viewVisibility == View.VISIBLE && ...) {
        result |= relayoutVisibleWindow(result, attrChanges);
        //   WindowFrames 落位：frame/contentFrame/crop/insets 框在这一步产出
        //   11-：createSurfaceControl 服务端建 layer，buffer 引用回传（outSurface）
        //   12+：客户端（BLASTBufferQueue）自持 SurfaceControl 提 buffer，
        //        服务端只在事务里同步 crop/layer/matrix 等约束（第二部分展开）

        // ③ 批量收口：绝不逐窗口立即执行——攒到 performSurfacePlacement 统一处理
        mRoot.performSurfacePlacement();
        //   内部 applySurfaceChangesTransaction：逐窗口写 setFrame/setInsets/setLayer，
        //   收口成一个 SurfaceFlinger Transaction（或 mSyncTransaction 攒批）
    }
    // ④ 回填客户端：新 frame / insets 镜像 / surface 句柄
    mWindowFrames...;                       // win.getFrame() → outFrame（app 按此摆 View）
    win.mAttrs? ...
    win.getInsetsState() → outInsetsState;  // insets 镜像下发（§6）
    outSurfaceControl.copyFrom(win.mSurfaceControl);
    ...
}
```

**12 前后范式一句话**：旧范式"服务端管 surface、app 每帧跨进程取 buffer 引用"；BLAST 后"buffer 走客户端直提交，跨进程交互只剩布局与同步屏障"——这是 12 之后丢帧形态大变的根源（渲染卡顿更多落在 app 自己轨道，而非 binder）。

## 6. Insets 框架

```java
// frameworks/base/services/core/java/com/android/server/wm/InsetsSourceProvider.java（节选整理）
class InsetsSourceProvider {
    private final InsetsSource mSource;        // 一类 inset 的定义：
                                               //   type=STATUS_BARS/NAVIGATION_BARS/IME/CUTOUT
                                               //   frame + flags + visible
    private WindowContainer mControlTarget;    // 谁能控制这类 inset（IME→当前焦点窗口）
    private boolean mControllable;             // 是否允许客户端通过 WindowInsetsController 控制
                                               //   （如 app 主动收起/弹出 IME）

    // layout 每轮后由 InsetsStateController 驱动更新 source frame
    void updateSourceFrame(Rect frame) { mSource.setFrame(frame); }
}

// frameworks/base/services/core/java/com/android/server/wm/InsetsStateController.java（示意）
//  · 每个 DisplayContent 一份：聚合全部 provider
//  · 焦点变化 → setImeInputTarget：IME 控制权随焦点窗口移交
//  · getStateForWindows：为每个窗口生成"只含对它可见 source"的镜像 state
```

- app 通过 `WindowInsetsController.show()/hide()/controlWindowInsetsAnimation()` 请求控制（如让 IME 收起），WMS 裁决后广播新 state
- 11 前的 `systemUiVisibility/SOFT_INPUT_*` 走 legacy 翻译层，新代码直接用 insets API

## 7. 焦点与输入的接线

```
DisplayContent.updateFocusedWindowLocked
 → findFocusedWindow()：自顶向下找第一个 canReceiveKeys 且可见的窗口
 → IMS.setFocusedWindow(old, new)      ← dispatcher 侧焦点切换
 → 旧焦点窗口 IWindow.windowFocusChanged(false) / 新窗口 (true)
```

```java
// frameworks/base/services/core/java/com/android/server/wm/DisplayContent.java（节选整理）
boolean updateFocusedWindowLocked(String reason, boolean updateInputWindows) {
    Trace.traceBegin(TRACE_TAG_WINDOW_MANAGER, "wmUpdateFocus");
    WindowState newFocus = findFocusedWindowIfNeeded();
    if (mCurrentFocus == newFocus) return false;      // 无变化快速返回（高频路径）

    final WindowState oldFocus = mCurrentFocus;
    mCurrentFocus = newFocus;
    ...
    // 推给 IMS：窗口焦点/可点区域/触摸区随 InputWindowHandle 走（WMS 是输入唯一上游事实源）
    mWmService.mInputManagerTransaction.setFocusedWindow(
            oldFocus != null ? oldFocus.mInputWindowHandle : null,
            newFocus.mInputWindowHandle);
    mWmService.mInputManager.applyInputChanges(mWmService.mInputManagerTransaction);
    ...
    // 回调客户端两个信箱：失焦/获焦（app 侧 View.onWindowFocusChanged）
    oldFocus.reportFocusChangedSerialized(false, mWmService.mInTouchMode);
    newFocus.reportFocusChangedSerialized(true, mWmService.mInTouchMode);
    ...
}

private WindowState findFocusedWindow() {
    // forAllWindows 自顶向下遍历，第一个满足者即焦点：
    //   · canReceiveKeys()：attrs.flags 无 NOT_FOCUSABLE，且窗口可见
    //   · 所在 ActivityRecord 可获焦（不可获焦 Activity 的窗口整体跳过）
    //   · 未被转场 collect 冻结/移除中
    ...
}
```

## 8. 窗口死亡清理

```
app 进程退出 → binderDied(IWindow/Session)
 → WMS.removeWindow / WindowState.removeIfPossible
    ├ 从 token/父容器树摘除，重排 layer
    ├ 移除 IMS 输入通道（残留会导致事件黑洞）
    ├ 销毁 SurfaceControl（延迟到 SF 侧无引用）
    └ 唤醒 layout 循环 → performSurfacePlacement 收口
```

```java
// WindowState.java（节选整理）
private final IBinder.DeathRecipient mDeathRecipient = new IBinder.DeathRecipient() {
    @Override
    public void binderDied() {
        // IWindow 断链 = 客户端进程死：binder 驱动的死亡通知（Binder 篇 §5）
        mSession.windowRemoved(mClient.asBinder());   // Session 级清理登记
        removeIfPossible();                            // 窗口级清理
    }
};

void removeIfPossible() {
    ...
    // 此时不能硬删：动画播放中 / 转场 collect 中 / 还有子窗口 → 挂起延迟
    if (mAnimatingExit? || inTransition?) { ... return; }
    removeImmediately();   // 真删：
    //   · mToken.removeWindow(this) → 树摘除 → assignChildLayers 重排 z
    //   · mWindowMap/mSession 清表
    //   · IMS 注销输入通道（漏了 = 输入黑洞，事件发进死通道）
    //   · SurfaceControl destroy 走 deferred（等 SF 确认无引用才释放内存）
    //   · ActivityRecord 引用计数 -1 → 0 时整组回收（Activity 结束的收尾路径之一）
}
```

## 9. 动画与过渡（12+ Shell Transitions）

- 12 前：`AppTransition` + 每个 WindowContainer 自带 `SurfaceAnimator`（服务端直接动 surface）
- 12+：**Transition** 对象收集（collect）参与窗口 → ATM 决定 finish → 合成快照 → 交给 **WMShell（SystemUI 进程）** 播放远程动画；13 默认开启

```java
// frameworks/base/services/core/java/com/android/server/wm/Transition.java（12+，节选整理）
void collect(WindowContainer wc) {
    // 参与者登记：wc 及其全部后代进 sync 集合（BLASTSyncEngine，第二部分 §5）
    //   几何改动全部改写进 mSyncTransaction 攒批、不上屏；
    //   等全员新帧 committed → onTransactionReady → 原子收口再拍快照
    ...
}
// TransitionController（WMS/ATM 侧）：收集/合并/中止的决策者
// Shell 侧（SystemUI 进程）：ShellTaskOrganizer 接管播放，实现跨应用远程动画
```

壁纸、IME 的过渡由专门的 `TransitionController` 参与者钩子接管。

## 10. 调试命令

```bash
adb shell dumpsys window windows      # 每窗口：token/frame/surface/动画/输入
adb shell dumpsys window displays     # display 树（z 序自底向上）
adb shell dumpsys window tokens
adb shell dumpsys window policy       # PhoneWindowManager：键拦截/亮度/旋转
adb shell dumpsys window | grep -i focus
adb shell dumpsys input | grep -A3 FocusedWindow
```

分析窗口层级问题的固定套路：`displays` 看树序 → `windows` 看单窗口 frame/layer/insets → 对照 SurfaceFlinger 层（`dumpsys SurfaceFlinger --list`）。

## 11. 版本演进

| 版本 | 变化 |
|------|------|
| 10 | WMS/AMS 职责预拆（Activity 启动逻辑迁往 ATM 方向） |
| 11 | **Insets 框架重构**（InsetsState/Provider）；ATMS 正式独立；AppWindowToken 与 ActivityRecord 双向引用 |
| 12 | **BLAST**（客户端 buffer 直提交 + BLASTSyncEngine）；**Shell Transitions**；AppWindowToken 并入 ActivityRecord |
| 13 | Shell Transitions 默认开启，旧 AppTransition 逐步降级 |
| 14+ | 输入接口 `InputWindowHandle`→`WindowInfo`；桌面窗口化铺垫 |

## 12. 源码位置

| 内容 | 位置 |
|------|------|
| WMS 本体 / Session / 窗口树 | `frameworks/base/services/core/java/com/android/server/wm/`（WindowManagerService、Session、WindowContainer、DisplayContent、WindowState、WindowToken、ActivityRecord） |
| 策略层 | `.../server/policy/PhoneWindowManager.java` |
| Insets | `.../wm/InsetsStateController.java`、`InsetsSourceProvider.java` + `frameworks/base/core/java/android/view/Insets*` |
| BLAST 同步 | `.../wm/BLASTSyncEngine.java` |
| 过渡 | `.../wm/Transition.java`、`TransitionController.java`；Shell 侧 `frameworks/base/libs/WindowManager/Shell/` |
| 客户端对接 | `frameworks/base/core/java/android/view/ViewRootImpl.java`（W、BLASTBufferQueue） |

---

# 第二部分：BLAST 同步机制

接上篇 WMS §5。BLAST = **B**asic **L**ow-level **A**sync **S**urface **T**ransaction，12 引入，分两半：`BLASTBufferQueue` 管"内容怎么提交"，`BLASTSyncEngine` 管"内容与几何怎么原子对齐"。

## 0. 一句话模型

```
旧范式（≤11）:  app 画完 → BufferQueue → SF 自己 latch buffer（时机 SF 说了算）
                WMS 改几何 → 事务立即上 SF
                → 内容与几何各自为政，resize/动画瞬间出现"新框架配旧内容"

新范式（12+）:  app 画完 → 自己组 Transaction{setBuffer} 直发 SF（不经 system_server）
                WMS 改几何 → 先攒进 mSyncTransaction 不上屏
                等 app 新帧 committed 回执 → 两者合成一个事务原子提交
```

## 1. 旧管线为什么撑不住

```
        ≤11
app ──dequeue/queue──▶ BufferQueue ──latch──▶ SF
                        ▲
WMS ── relayout 时      │ 两路无同步：
      setFrame 立即生效  ┘  · 窗口已到新位置/新 crop，SF latch 到的还是旧尺寸 buffer
                            · 转场开始拍快照，窗口还没画出目标状态的内容
```

后果：进入动画闪一下、分屏拖拽边条时内容抖动、SurfaceView 位置与视频内容短暂错位——全是**几何先到、内容后到**（或反过来）的撕裂帧。

## 2. 新管线全景：一个 layer，两个 handle

```
┌── app 进程 ────────────────────────────────────────┐
│ ViewRootImpl                                       │
│  ├ mSurfaceControl(客户端 handle) ◄─ relayout 下发  │
│  └ mBlastBufferQueue(BLASTBufferQueue)             │
│       HWUI 画完 → 取出 buffer → Transaction        │
│         {setBuffer, transform, fence}              │
│       └─ apply() ──binder──▶ SurfaceFlinger        │  ← 内容路：每帧直发，
└────────────────────────────────────────────────────┘     不经过 system_server
┌── system_server (WMS) ─────────────────────────────┐
│ WindowSurfaceController 持同一 layer 的服务端 handle│
│ 几何/setLayer/crop/reparent → mSyncTransaction 攒着 │
│ BLASTSyncEngine 收齐后 onTransactionReady ──apply──▶│  ← 几何路：成批原子提交
└────────────────────────────────────────────────────┘
```

- 同一 layer 双 handle：**内容归客户端、几何归 WMS**。SF 按 uid 校验 layer 归属（非 trusted 进程碰不了别人的 layer），字段分工靠协议约定——WMS 保住 z 序/多窗口/剪裁的裁决权，app 拿到每帧提交的低延迟
- 收益：去掉每帧 app↔system_server 的 binder 中转，丢帧归因更干净（接 Binder 性能篇：跨进程交互只剩布局与同步回执）

## 3. BLASTBufferQueue 内部

```
HWUI ──producer 入队──▶ BufferQueue（仍在，作为适配层）
                            │
              BLASTBufferItemConsumer（BLASTBufferQueue 内部的消费者）
                            │ 取出 buffer，包成 SurfaceControl.Transaction
                            ▼
                 apply() 直发 SF + 挂 TransactionCommittedListener
                            ▲
                 SF 回执 committed → 触发两件事：
                   ① 节流水位回收（防 app 无限超前提交，buffer 积压反压 HWUI）
                   ② 通知 ViewRootImpl → 回 WMS finishDrawing（§5 的就绪信号）
```

```cpp
// frameworks/native/libs/gui/BLASTBufferQueue.cpp（节选整理，12 基线）
void BLASTBufferQueue::onFrameAvailable(const BufferItem& item) {
    std::unique_lock _lock{mMutex};
    sp<GraphicBuffer> buffer = item.mGraphicBuffer;

    // ① 把"一帧内容"包成 SurfaceControl.Transaction
    SurfaceControl::Transaction transaction;
    transaction.setBuffer(mSurfaceControl, buffer);            // 内容
    transaction.setAcquireFence(mSurfaceControl, item.mFence); // GPU 渲染完成信号
    transaction.setFrameNumber(mSurfaceControl, item.mFrameNumber);
    // ② 挂 committed 回执：SF 消费该事务后回调 transactionCallbackThunk
    transaction.addTransactionCompletedCallback(
            transactionCallbackThunk, static_cast<void*>(callbackInfo.get()));

    // ③ 直发 SurfaceFlinger —— 内容路完全绕开 system_server
    transaction.apply();
}

void BLASTBufferQueue::transactionCallbackThunk(void* callbackContext, nsecs_t latchTime,
        const sp<Fence>& presentFence, const std::vector<SurfaceControlStats>& stats) {
    BLASTBufferQueue* self = static_cast<BLASTBufferQueue*>(callbackContext);
    self->transactionCallback(latchTime, presentFence, stats);
    // → Java 层 BLASTBufferQueue 的 TransactionCommittedListener
    // → ViewRootImpl 收到"SF 已 commit" → 回 WMS finishDrawing（§5）
}
```

```java
// frameworks/base/graphics/java/android/graphics/BLASTBufferQueue.java（封装层，示意）
// native 的 committed 回调 → 这里 → 透传 TransactionCommittedListener
// · ViewRootImpl 用它把"SF 已 commit"翻译成 finishDrawing 通知（BLAST 时代
//   仅存的 app→system_server 每帧回执）
// · SurfaceView 持另一个实例：视频层的内容提交同样直发 SF
```

- "提交了但没回执"的 in-flight 事务有上限，这就是动画期间 app 被节流、丢帧数可控的原因（13 重构为 `acquireNextBufferLocked` + pending 队列形态）

## 4. 同步问题的定义

WMS 侧一次批量变更（resize、reparent、转场 collect、IME 移动）要保证：

> **该批窗口的"新几何 + 新内容"在同一帧生效，不允许出现任何中间组合帧。**

即：几何事务必须**等**每个参与窗口提交了匹配新状态的内容帧，再一起 apply。这就是 BLASTSyncEngine 的工作。

## 5. BLASTSyncEngine 机制

```
① 收集    sync() 创建 ActiveSync：
          · 有客户端的窗口   → 状态置"等待新帧"，其几何改动全部改写进
                               WindowContainer.mSyncTransaction（不上屏）
          · 无客户端的容器   → 立即就绪（token/display 等纯服务端节点没有"画完"概念）

② 等待    各窗口的 app 端完成重绘 → BLASTBufferQueue 事务被 SF committed
          → libgui 回执 → ViewRootImpl → IWindowSession.finishDrawing(mWindow, …)

③ 就绪    WindowState.finishDrawing 推进 DrawState
          → onSyncFinishedDrawing(syncId) → 该成员退出等待

④ 收口    set 全员就绪 → 引擎把所有成员攒的 mSyncTransaction 合并成一个
          SurfaceControl.Transaction → onTransactionReady(syncId, t)
          → 调用方（WMS 路径或 Transition）apply：几何与内容同帧原子生效
```

```java
// frameworks/base/services/core/java/com/android/server/wm/BLASTSyncEngine.java（12 基线，节选整理）
public class BLASTSyncEngine {
    private final SparseArray<ActiveSync> mActiveSyncs = new SparseArray<>();
    private int mNextSyncId = 1;

    // ① 发起：分配 syncId、创建 ActiveSync、把容器标进 sync set
    int setupSync(Transaction readyListener, WindowContainer wc) {
        final int id = mNextSyncId++;
        ActiveSync aSync = new ActiveSync(id, readyListener, ...);
        mActiveSyncs.put(id, aSync);
        // 成员登记（意会）：wc 及其后代标记 mSyncId →
        //   WindowContainer.getSyncTransaction() 从此返回 mSyncTransaction，
        //   所有几何写入自动变成"攒批"，对调用方完全透明
        ...
        return id;
    }

    // ② 就绪上报：WindowState.finishDrawing → 这里
    void onSyncFinishedDrawing(int syncId) {
        ActiveSync aSync = mActiveSyncs.get(syncId);
        aSync.markSyncReady(window);      // 该成员退出等待
        if (aSync.isSyncReady())          // 全员就绪？
            finishSync(syncId, aSync);    // 收口
    }

    // ③ 收口：合并全部成员攒的事务 → 回调调用方 apply
    private void finishSync(int syncId, ActiveSync sync) {
        mActiveSyncs.remove(syncId);
        SurfaceControl.Transaction merged = new SurfaceControl.Transaction();
        // 遍历成员：mSyncTransaction 合并进 merged，并清除成员的 sync 标记
        ...
        sync.mReadyListener.onTransactionReady(syncId, merged);
        // 调用方（relayout/Transition）拿到 merged：
        //   几何 + 内容同帧原子生效（SF 侧一次事务原子 apply）
    }
}
// 13 重构出 SyncGroup 概念（merge/abort 能力），类名/方法随版本有出入
```

```java
// frameworks/base/services/core/java/com/android/server/wm/WindowState.java（节选整理）
void finishDrawing(PostDrawTransaction postDrawTransaction, int syncSeqId) {
    final boolean stateChanged = mDrawState == DRAW_PENDING;
    if (stateChanged) {
        commitDrawState();   // DRAW_PENDING → COMMIT_DRAW_PENDING → READY_TO_SHOW
                             // （内容可见时才走到 READY_TO_SHOW）
    }
    ...
    // 通知 sync 引擎：本窗口内容已被 SF committed
    //   （经 BLASTBufferQueue 回执链路，见 §3/§6）
    for (BLASTSyncEngine.SyncGroup s : ...) onSyncFinishedDrawing();
}
```

要点：

- `getSyncTransaction()` 的语义：**参与 sync set 时返回 mSyncTransaction（攒批），否则返回直发事务**——WMS 所有写几何的代码统一走它，所以"攒批"对调用方透明
- sync set 可 merge：转场 collect 期间又发生 resize，两组等待合并成一个批次，避免互相死等
- 完成判定锚点是 **SF 的 committed 回执**而不是 app 的 draw 调用——保证"内容真的已到 SF"

## 6. 一次 resize 的完整时序

```
[WMS binder 线程]                        [app 主线程 / HWUI]
WMS.relayoutWindow(新 frame)
 ├ 几何写入 win.mSyncTransaction
 ├ syncId = mSyncEngine.sync(listener, win)
 └ IWindow.resized(newFrame, …) ────────▶ windowResized
                                          └ performTraversals
                                             measure/layout/draw（新尺寸）
                                             HWUI 完成
                                             BLASTBufferQueue:
                                               Transaction{setBuffer}
                                               ──apply──▶ SF  (内容路)
                                               ◀─ committed 回执
 ── finishDrawing(mWindow, seq) ◀──────── mWindowSession.finishDrawing
WindowState.finishDrawing
 └ DrawState 推进 → onSyncFinishedDrawing
全员就绪 → onTransactionReady(syncId, 合并事务)
 └ apply ──▶ SF：新几何+新 buffer 同帧生效    （无撕裂帧）
```

```java
// frameworks/base/core/java/android/view/ViewRootImpl.java（app 进程，节选整理）
// ① WMS → app：新尺寸到达（IWindow Stub 回调段）
@Override
public void windowResized(Rect frame, ..., int seqId) {
    ...
    mHandler.sendMessage(...);   // → performTraversals：measure/layout/draw 新尺寸
}

// ② BLASTBufferQueue committed 回执 → 回 WMS（每帧唯一的 app→system_server 回执）
private void handleBlastSyncEvent(BLASTBufferQueue bbq) {
    // 内容已进 SF → 通知 WMS 推进 DrawState / 满足 sync 等待
    mWindowSession.finishDrawing(mWindow, postDrawTransaction, mSeqId?);
}
```

对比旧管线：同样的场景 11 会先上几何、SF 稍后 latch 旧内容——中间 1~2 帧就是肉眼可见的错位。

## 7. 谁在用 sync engine

| 场景 | 调用方 | 等什么 |
|------|--------|--------|
| resize / reparent | WMS relayoutWindow、TaskFragment 调整 | 目标窗口新帧 |
| Shell Transitions | `Transition.collect`（12+） | 全部参与窗口画出目标状态后拍快照/收口 |
| IME / 壁纸移动 | InsetsSourceProvider、WallpaperController | 相关窗口帧 |
| 显示区域变更（rotation 配合、多屏） | DisplayContent 路径 | 屏上受影响窗口帧 |

## 8. 状态机与失败路径

- `WindowState.DrawState`（沿用的老状态机，BLAST 复用其推进）：
  `NO_SURFACE → DRAW_PENDING → COMMIT_DRAW_PENDING → READY_TO_SHOW → HAS_DRAWN`
- sync 等待本身没有独立硬超时；**兜底在外层**——Shell Transition 有数秒级超时强制 finish（防 ANR/冻结 app 拖死转场，表现为跳变但不挂死）
- 与冻结器联动（接 Binder 性能篇 §8）：13+ 被冻结的 app 不会再提交帧，pending 事务排空前拿不到回执——冻结等待的另一处同步停顿源
- 排查：
  - logcat 关键字：`BLASTSyncEngine`、`SyncGroup`、`Transition`
  - `dumpsys window windows` 看各窗口 DrawState 是否长期停在 DRAW_PENDING
  - perfetto：内容路（app 直发 SF）与几何路（system_server apply）分属两条事务轨，未同步时可见几何事务孤立提交

## 9. 版本差异

| 版本 | 变化 |
|------|------|
| 11 | BLAST 预埋（flag 控制，实验性） |
| 12 | 默认开启；BLASTBufferQueue + BLASTSyncEngine/ActiveSync 落地；SurfaceView 同步迁移 |
| 13 | Shell Transitions 全面依赖 sync engine；引擎重构（SyncGroup/merge）；转场超时治理 |
| 14+ | 引擎成为多窗口/转场/桌面化的基础同步原语 |

## 10. 源码位置

| 内容 | 位置 |
|------|------|
| 引擎本体 | `frameworks/base/services/core/java/com/android/server/wm/BLASTSyncEngine.java` |
| 攒批载体 | `.../wm/WindowContainer.java`（`mSyncTransaction`、`applySyncTransaction`、`getSyncTransaction`） |
| 内容提交 | `frameworks/native/libs/gui/BLASTBufferQueue.cpp/.h`（BLASTBufferItemConsumer）；Java 封装 `frameworks/base/graphics/java/android/graphics/BLASTBufferQueue.java` |
| 接线 | `frameworks/base/core/java/android/view/ViewRootImpl.java`（mBlastBufferQueue、finishDrawing、windowResized） |
| 客户端事务 API | `frameworks/base/core/java/android/view/SurfaceControl.java`（Transaction 直发 SF） |
| 转场消费方 | `.../wm/Transition.java` + `frameworks/base/libs/WindowManager/Shell/` |

---

# 第三部分：SurfaceFlinger 核心分析

接 WMS / BLAST 两篇。SF 是图形链路的最后一跳：**唯一有权把所有进程的 layer 合成上屏的进程**。它只认识 layer 树和 buffer，不懂窗口/Activity——策略全在 WMS，SF 是纯粹的可组合执行器。

## 0. 系统分工表（图形链路分工）

| 角色 | 进程 | 职责 | 上屏物 |
|------|------|------|--------|
| WMS | system_server | 窗口树/几何/权限/z 序裁决 | 几何事务（reparent/setLayer/crop） |
| app + BLASTBufferQueue | app | 渲染 + 内容提交 | 内容事务（setBuffer + fence） |
| **SurfaceFlinger** | 独立 native 进程 | 收事务 → latch buffer → 决定合成方式 → present | 送 HWC / 自绘 |
| HWC (composer HAL) | vendor 进程 | 硬件 overlay / 显示控制器 | 扫描输出 |

```
WMS 几何事务 ─┐
              ├─▶ SF: applyTransaction → commit(latch) → composite → present ─▶ HWC ─▶ 屏
app 内容事务 ─┘        (binder)          (SF vsync)    (策略选择)   (release fence 回流)
```

## 1. 进程与启动

- `init.rc`: `service surfaceflinger /system/bin/surfaceflinger`，独立于 system_server——**system_server 卡死/被杀时屏幕仍能显示**（这就是为什么由它而非法拉 3 的进程持所有窗口）

```cpp
// frameworks/native/services/surfaceflinger/main_surfaceflinger.cpp（节选整理）
int main(int, char**) {
    // 13+：Factory 注入（便于测试/替换实现）
    sp<SurfaceFlinger> flinger = surfaceflinger::createFactory()->createSurfaceFlinger();
    flinger->init();   // 装配：HWC/Scheduler/CompositionEngine（见下）
    flinger->run();    // MessageQueue 主循环（§5）
    return 0;
}
```

```cpp
// frameworks/native/services/surfaceflinger/SurfaceFlinger.cpp — init()（节选整理）
void SurfaceFlinger::init() {
    // ① HWC 接管：composer HAL 连接 + 回调注册
    mCompositionEngine->setHwComposer(
            getFactory()->createHWComposer(getBE().mHwcServiceName));
    mCompositionEngine->getHwComposer().registerCallback(
            this, getBE().mComposerSequenceId);
    //   回调面：onHotplug（屏热插拔→建 DisplayDevice）/ onVsync（钟摆源头，§4）
    //           onRefresh（请 SF 立即重新合成）

    // ② 调度器：VsyncSchedule{Controller, Tracker(VsyncPredictor), Dispatch}
    auto scheduler = getFactory()->createScheduler(mSchedulerCallback, ...);
    mAppConnectionHandle = scheduler->createConnection("app");   // app 心跳轨（§4）
    mSfConnectionHandle  = scheduler->createConnection("sf");    // SF 主循环轨
    // 两轨的相位偏移（phase offset）由 sysprop/vendor 配置 → 先 app 画、后 SF 合

    // ③ RenderEngine：GPU 合成后端（GLES/Vulkan），CLIENT 段执行者（§6）
    mCompositionEngine->setRenderEngine(
            renderengine::RenderEngine::create(...));
    ...
}
```

## 2. 核心对象：Layer 树

```
SF 侧的树与 WMS 窗口树逐点对应（WMS reparent → SF reParentLayer）
Layer (基类)
 ├─ ContainerLayer        无 buffer 纯容器 —— 对应 WindowToken/TaskDisplayArea 等
 ├─ BufferStateLayer      10+ 默认：客户端用 Transaction setBuffer（BLAST 归宿）★
 ├─ BufferQueueLayer      旧形态：BufferQueue 消费模型（≤9 主力，已被取代）
 └─ EffectLayer           色块/模糊层（背景 blur、色罩）
```

```cpp
// frameworks/native/services/surfaceflinger/BufferStateLayer.h（节选整理）
class BufferStateLayer : public Layer {
    // 每个 Layer 双份状态：desired（事务写入）→ latch 时转成 current（本帧生效）
    // 与 WMS 的 mSyncTransaction 攒批完全同构：攒 → 等时机 → 一次性切换
    std::array<State, 2> mStates;      // pending / current
    sp<GraphicBuffer> mBuffer;         // 当前 buffer
    sp<Fence> mAcquireFence;           // → FrameFence 家族：acquire/present/release（§7）
};
```

- **UID 归属**：每个 layer 记录创建者 uid；事务里对别人 layer 的操作默认拒绝（trusted 进程除外）——BLAST 篇"一个 layer 两个 handle 分工"的安全底座就是这里
- `mirrorSurface`（12+）：把子树镜像成新 layer，投屏/录屏/转场快照的基础

## 3. 一条 Transaction 的旅程

```
app(BLAST) / WMS ─ binder: ISurfaceComposer.setTransactionState(states, displays, flags, time)
 └ SF::setTransactionState
    ├ 权限校验（uid vs layer 归属；trusted overlay；access display）
    ├ 按 desiredPresentTime/timeline 入队（为帧齐 queuing，否则下一帧立即消费）
    ▼ 主循环 COMMIT: applyTransaction(stateQueue)
    ├ 遍历 layer states：写 desired state（buffer/crop/matrix/z/alpha…）
    ├ setBuffer：暂存 acquire fence，等 latch 判定 fence 是否已发出信号
    └ applyTransaction 收口：处理 relayer/reparent 引发的树重排
```

```cpp
// SurfaceFlinger.cpp — setTransactionState（节选整理，12+）
status_t SurfaceFlinger::setTransactionState(const FrameTimelineInfo& frameTimelineInfo,
        const std::vector<ComposerState>& states, const std::vector<DisplayState>& displays,
        uint32_t flags, const sp<IBinder>& applyToken, InputWindowCommands inputWindowCommands,
        int64_t desiredPresentTime, bool isAutoTimestamp, ...) {
    ...
    Mutex::Autolock lock(mStateLock);
    // ① binder 线程内完成：校验 + 排队（重活留给主循环）
    // ② uid 校验：非 trusted 进程只能操作自己 uid 创建的 layer（BLAST 安全底座）
    // ③ 攒进 pending transactions（同 applyToken 可合并批次）
    ...
    // ④ 唤醒主循环：下一 vsync 的 COMMIT 消息（eEarlyWakeup 可提前）
    signalTransactionUpdate();
    return NO_ERROR;
}

void SurfaceFlinger::applyTransaction(
        const std::vector<std::unique_ptr<TransactionState>>& transactions,
        FrameTimelineInfo& frameTimelineInfo, ...) {
    // COMMIT 阶段第一件事：desired state 落盘
    for (const auto& transaction : transactions) {
        for (const ComposerState& cs : transaction->states) {
            const layer_state_t& s = cs.state;
            sp<Layer> layer = fromHandle(s.surface);
            if (!layer) continue;    // layer 已死：忽略并记 trace
            // 写 desired：buffer / crop / matrix / z / alpha / transform / blend
            // setBuffer 连 acquire fence 一起暂存 → latch 时判定"渲染完成没有"
            layer->setTransactionState? pushState(s);   // (意会)
        }
    }
    // 收口：relayer/reparent 缓存统一重算树（z 序变化一次处理完，不逐条动）
    ...
}
```

细节要点：

- **事务是原子单位**：一次 apply 里所有 layer 状态同帧生效——这是 BLASTSyncEngine 能"几何+内容对齐"的 SF 侧前提
- 事务里带 `vsyncId/frameTimeline` 元数据（12+），FrameTimeline 据此归因卡帧（第四部分 §3）
- display state（亮度/颜色模式/虚拟屏）与 layer state 同通道走

## 4. VSYNC 与调度（app 的心跳源头在 SF）

```
硬件 vsync ─▶ VsyncController（12+；≤11 是 DispSync 软件模型）
                │ 校准
             VsyncTracker(VsyncPredictor)  预测未来 vsync 时间点
                │
             VsyncDispatch ─┬─ app EventThread ──socket(BitTube)──▶ app 进程 Choreographer
                            └─ sf  EventThread ──▶ SF MessageQueue（主循环唤醒）
```

- **app 的 vsync 脉冲是 SF 进程经 socket 推过去的**（`DisplayEventReceiver`）——SF 不只是合成器，还是全系统渲染节拍器

```cpp
// frameworks/native/services/surfaceflinger/Scheduler/EventThread.cpp（节选整理）
void EventThread::threadMain() {
    std::unique_lock<std::mutex> lock(mMutex);
    while (mRunning) {
        ...
        // ① 按需向 VsyncDispatch 预约下一次唤醒（app 轨比 SF 轨相位提前）
        // ② 醒来构造 vsync 事件，经 BitTube socket 推给所有注册连接——
        //    app 进程那一端是 DisplayEventReceiver::onVsync → Choreographer 心跳
        const DisplayEventReceiver::Event vsyncEvent = makeVsync(...);
        for (const auto& consumer : mDisplayEventConnections) {
            consumer->postEvent(vsyncEvent);   // 每个连接自带 phaseOffset
        }
    }
}
```

- phase offset：app 与 SF 的唤醒相位错开（先 app 画、后 SF 合），由 sysprop 配置；错开的目的是让 app 的那一帧在 SF 本帧截止前到位
- 12 重构后统一叫 `VsyncSchedule{Controller, Tracker, Dispatch}`，`Scheduler` 持有并按需切硬件 vsync 开关（合成完关掉省电）

## 5. 主循环：commit 与 composite（13 拆分）

```
MessageQueue 等待（vsync 或事务到来）
 ├─ COMMIT（13 前叫 INVALIDATE）
 │    applyTransaction（§3）→ latchBuffers：desired→current 切换，
 │    acquire fence 未就绪的 buffer 跳过本帧（下帧再试）
 │    → 检查是否有变化，无变化可跳过合成（降载）
 ├─ COMPOSITE（13 前在 REFRESH）
 │    CompositionEngine::present
 │      ① prepareFrame：逐 layer 问 HWC "你来还是我来"
 │      ② client 合成部分 → RenderEngine(GLES/Vulkan) 画到输出 buffer
 │      ③ presentFrame → HWC 校验+上屏
 │      ④ 生成 release fence → 回流各 layer → app 可复用 buffer
```

```cpp
// SurfaceFlinger.cpp — 主循环入口（节选整理，13 语义命名）
void SurfaceFlinger::onMessageReceived(int32_t what) {
    switch (what) {
        case MessageQueue::INVALIDATE:    // 13 起对应 commit() 语义
            commit(...);                  // ① applyTransaction + latchBuffers
            break;
        case MessageQueue::REFRESH:       // 13 起对应 composite() 语义
            composite(...);               // ② CompositionEngine::present（见下）
            break;
    }
}

bool SurfaceFlinger::latchBuffers() {
    ...
    // 遍历本轮需要刷新的 layer：
    //   desired → current 切换（本帧生效的那一半状态）
    //   acquire fence 未 signal → 跳过本帧（下帧再试，FrameTimeline 记对应 jank）
    ...
}

// frameworks/native/services/surfaceflinger/CompositionEngine/src/Output.cpp（节选整理）
void Output::present(const compositionengine::CompositionRefreshArgs& refreshArgs) {
    updateColorProfile(...);              // 色彩模式/dataspace 协商（第五部分 §6）
    prepareFrame(refreshArgs);            // ① 逐层问 HWC validate → Device/Client 改判
    finishFrame(refreshArgs);             // ② Client 段：RenderEngine 画进 client target
    presentFrameAndReleaseLayers(refreshArgs);
                                          // ③ HWC present + present/release fence 回流
}
```

- 13 把"收事务/推进状态"与"合成/上屏"拆成两个消息，事务高峰期不再被合成拖住
- `mExpectedPresentTime` 贯穿全程：所有 buffer 的 fence 都对齐到这一显示时刻

## 6. 合成策略：HWC overlay vs GPU

| HWC2/AIDL 返回 | 含义 | 典型场景 |
|----------------|------|----------|
| `DEVICE` | 硬件 overlay 直接扫描 | 简单 UI/视频层（省电、省带宽） |
| `CLIENT` | 交回 GPU（RenderEngine）合成 | 超出 overlay 数量、需特效 |
| `SOLID_COLOR` / `CURSOR` / `SIDEBAND` | 特化通道 | 纯色/鼠标/视频旁路 |

- SF 每帧按 layer 数、旋转、transform、像素格式跑一次策略：**先全交 HWC，不行才逐层降级到 CLIENT**（协商协议见第五部分 §2）
- 圆角/阴影/窗口 blur：低版本 GPU；12 引入跨窗口 blur 走 RenderEngine（`EffectLayer`）
- 游戏/视频类把 layer 尽量"简单"（少透明叠加、别叠圆角裁剪）就是在帮 SF 保住 DEVICE 路径

## 7. Fence 回流闭环（接 BLAST 篇 §3）

```
app 提交 buffer（acquire fence：GPU 渲染完成信号）
  → SF latch（等待/透传 fence）→ HWC present
  → 显示完成 → release fence 回到 layer
  → BLASTBufferQueue 的 committed/throttle 水位回收
  → app 下一帧可 dequeue（buffer 复用圈闭合）
```

全链没有一处忙等：**渲染、合成、显示三段都靠 fence 传递"可以动这块内存了"的所有权**——死锁的表现通常是"某个 fence 永不发出信号 → 该窗口画面冻结"而非崩溃。

## 8. 一帧全链时间线

```
t0        t1(app vsync)          t2        t3(SF vsync)     t4
 │ Choreographer│ HWUI 渲染      │ BLAST    │ SF commit      │ composite+present
 │ 收到脉冲     │ measure/draw   │ apply事务 │ latch+策略      │ HWC 上屏
 ├──────────────┼────────────────┼──────────┼────────────────┼──────────▶
                └── 超过 t3 截止 → 顺延一帧（jank，FrameTimeline 记录类型）
```

perfetto 里这就是 `frame_timeline` 轨道的 expected vs actual present。

## 9. 调试工具箱

```bash
adb shell dumpsys SurfaceFlinger --list          # 全部 layer 名
adb shell dumpsys SurfaceFlinger                 # layer 树/每层 composition type/buffer/fence
adb shell dumpsys SurfaceFlinger --displays      # 显示设备与模式
adb shell dumpsys SurfaceFlinger --timestats enable|clear|dump   # 按层帧统计
adb shell su 0 setprop persist.sf.transaction_tracing true      # 13+ 事务追踪
# perfetto: 勾 surfaceflinger 类别 → frame_timeline / transactions / composition
# 层级问题套路：WMS dumpsys window(树/几何) ↔ SF dumpsys(实际 layer) 两侧对账
```

## 10. 版本差异

| 版本 | 变化 |
|------|------|
| 9 | BufferQueueLayer 时代尾声；DispSync 调度 |
| 10 | **BufferStateLayer** 引入（客户端事务式提交） |
| 11 | scheduler 初步整合；frameTimeline 雏形 |
| 12 | **VsyncSchedule/VsyncDispatch 重构**；事务队列重写（frame target/mirrorSurface/跨窗口 blur） |
| 13 | commit/composite 消息拆分；HWC AIDL 化；TransactionTracing |
| 14+ | frameTimeline/jank 归因成熟，为桌面窗口化多合成目标铺路 |

## 11. 源码位置

| 内容 | 位置 |
|------|------|
| SF 本体 | `frameworks/native/services/surfaceflinger/`（SurfaceFlinger.cpp、Layer.cpp、BufferStateLayer.cpp） |
| 调度 | `.../surfaceflinger/Scheduler/`（Scheduler、VsyncSchedule、EventThread） |
| 合成引擎 | `.../surfaceflinger/CompositionEngine/` + `RenderEngine/` |
| 客户端 API | `frameworks/native/libs/gui/`（SurfaceComposerClient、Transaction、BLASTBufferQueue） |
| HWC HAL | `hardware/interfaces/graphics/composer/` |

---

# 第四部分：SurfaceFlinger 调试

接上篇（第三部分）。SF 调试围绕四类证据源：**dumpsys 快照（静态对账）、timestats（帧统计）、frame_timeline（卡顿归因）、transaction tracing + Winscope（时序回放）**。

## 0. 症状 → 工具路由

| 症状 | 首选工具 |
|------|----------|
| 掉帧/卡顿 | perfetto frame_timeline（jank 类型直接指认责任段） |
| 层序/位置/裁剪/透明度不对 | dumpsys SurfaceFlinger 与 WMS 两侧对账；Winscope 回放 |
| 画面冻结不更新 | latch/fence 状态 + perfetto 看内容事务是否断流 |
| 整屏异常（刷新率/色彩/旋转） | `--displays` + logcat composer |
| 疑似事务风暴 | transaction tracing（13+） |

## 1. dumpsys SurfaceFlinger 深读

```bash
adb shell dumpsys SurfaceFlinger --list      # 全部 layer 名（通常含包名/窗口名，与 WMS 对账用）
adb shell dumpsys SurfaceFlinger             # 全量：layer 树+每层状态
adb shell dumpsys SurfaceFlinger --displays  # 显示设备：刷新率/模式/色彩模式
```

全量输出里每层的关键字段（逐个会读）：

```
Layer <名字>                                  ← 名字与 WMS WindowState 对应，两侧对账的锚点
  composition type: Device | Client           ← 硬件 overlay 还是 GPU 合成（§7）
  buffer: 1080x2400, stride 1080, RGBA_8888   ← 内容尺寸/格式（格式不对常致降级 Client）
  transform / crop / z / alpha / cornerRadius ← 几何四件套：错位/裁剪/圆角先查这里
  fence: acquire/present/release 状态          ← 冻结画面时看哪个 fence 永不 signal
  blur / shadow                               ← 特效层（EffectLayer），overlay 拿不下就转 GPU
```

```cpp
// SurfaceFlinger.cpp — dump 路由（源码定位用，节选整理）
status_t SurfaceFlinger::dump(int fd, const Vector<String16>& args) {
    // 参数路由：--list / --displays / --timestats(-enable|-dump|-clear|-disable)
    //           / --write-file-to / --frame-stats / --latency …
    ...
    dumpAllLocked(args, fd);   // 默认全量
}

void SurfaceFlinger::dumpAllLocked(...) {
    // 输出顺序即排查顺序：
    //   ① capabilities / display 列表（刷新率/模式/色彩）
    //   ② 合成统计（各 composition type 计数）
    //   ③ Layer 树：每层 buffer 尺寸/格式/transform/crop/z/alpha/fence/composition type
    //   与 WMS 对账：按层名逐层比几何（错位/裁剪/层序的静态证据都在这里）
    ...
}
```

**对账套路**：WMS 侧 `dumpsys window displays`（树+几何）↔ SF 侧 layer 树逐层比对。z 序、位置、crop 不一致时，差异点就是 WMS 几何事务没生效或被 sync 引擎攒住的证据。

## 2. --timestats：按层的帧统计（11+）

```bash
adb shell dumpsys SurfaceFlinger --timestats -enable        # 开始采样
# ……复现问题……
adb shell dumpsys SurfaceFlinger --timestats -dump -clear   # 导出并清零（参数按 -disable/-dump/-clear/-enable 顺序处理）
adb shell dumpsys SurfaceFlinger --timestats -maxlayers 20  # 限制统计层数
```

```cpp
// TimeStats/TimeStats.cpp（节选整理）
// 参数按出现顺序处理：-disable → -dump → -clear → -enable（顺序敏感！）
bool TimeStats::parseArgs(bool asProto, const Vector<String16>& args, std::string& result);
// 记录面（--timestats -dump 输出的全部来源）：
//   每层 presentToPresent 帧间隔直方图 / frameTime / acquireTime /
//   latchTime / droppedFrames 计数 / power 时间线
```

输出为每层一份：平均/最大帧间隔、掉帧计数、present-to-present 直方图。**适合长时间挂机定位"哪个层在间歇性掉帧"**。

## 3. perfetto + frame_timeline：卡顿归因（12+）

```bash
adb shell perfetto -o /data/misc/perfetto-traces/sf.pftrace -t 10s \
  surfaceflinger sched freq binder_driver gfx wm view am input
```

frame_timeline 给每个 SurfaceFrame / DisplayFrame 标注 **expected vs actual present** 与 jank 类型：

| jank type | 含义 | 责任段 |
|-----------|------|--------|
| AppDeadlineMissed | app 没赶上提交 deadline | app 渲染 |
| AppBufferStuffing | app 侧 buffer 积压/节流反压 | app / BLAST 水位 |
| SurfaceFlingerScheduling | SF 没赶上自己的 commit/composite | SF 调度 |
| SurfaceFlingerStuffing | SF 事务队列积压 | 发送方风暴/SF |
| PredictionError | vsync 预测偏差 | 调度器 |
| DisplayHAL | SF 准时送 HWC，HAL 没按时出帧 | vendor 显示链路 |
| Unknown | 信号缺失 | 需结合 trace 人工看 |

```cpp
// FrameTimeline/FrameTimeline.cpp（节选整理，归因核心逻辑）
JankType SurfaceFrame::classifyJank(...) {
    JankType jankType = JankType::None;
    // ① app 段：actualFinish 晚于 deadline（vsync 预测的提交线）
    if (actualFinishTime > deadline)  jankType |= AppDeadlineMissed;
    // ② 反压：in-flight buffer 积压/节流（BLAST 水位，第二部分 §3）
    if (stuffingDetected)             jankType |= AppBufferStuffing;
    // ③ SF 段：present 晚于 expectedPresentTime 且 app 准时 → SF 责任
    if (sfDeadlineMissed)             jankType |= SurfaceFlingerScheduling;
    // ④ 事务队列积压 → SurfaceFlingerStuffing；预测偏差 → PredictionError
    // ⑤ present fence 超时（SF 准时、HAL 慢）→ DisplayHAL
    return jankType;
}
```

归因顺序：先看 DisplayFrame（SF/HAL 段）再看 SurfaceFrame（app 段），jank 类型直接把锅甩到具体进程。

## 4. Transaction tracing 与 Winscope（13+）

```bash
adb shell su 0 setprop persist.sf.transaction_tracing true   # 开启事务环形记录
```

```cpp
// Tracing/TransactionTracing.cpp（13+，节选整理）
status_t TransactionTracing::addTraces(
        const std::vector<std::unique_ptr<TransactionState>>& transactions,
        int64_t vsyncId) {
    // 每条事务按 vsyncId 分组进环形 buffer：
    //   记录全部 layer states（几何/flags/transform + buffer 引用 + fences）
    // dump 时序列化成 proto —— 即 Winscope 的 transactions 数据源
}
```

- **Winscope**（官方网页工具，AOSP `tools/winscope`）：抓取 `android.surfaceflinger.layer` / `android.surfaceflinger.transactions` 数据源后，可**按时间轴回放 layer 树的每一次演化**——层序闪变、reparent 错乱、"哪条事务改坏了画面"这类时序问题，静态 dumpsys 查不出来，Winscope 一眼定位
- 配合 WMS/WM transitions trace 同抓，能同时看到"WMS 决策 → SF 执行"两层时间线

## 5. 常用开关

| 开关 | 作用 |
|------|------|
| 开发者选项「显示 Surface 更新」 | layer 更新时闪烁高亮（旧版等价 `setprop debug.sf.showupdates 1`） |
| 开发者选项「显示刷新率」 | 屏上叠加当前刷新率，验证切换 |
| `persist.sf.transaction_tracing` | 13+ 事务追踪 |
| `logcat -s SurfaceFlinger ComposerHal` | SF/HWC 错误（fence 失败、buffer 格式拒绝、validate 失败） |

## 6. 现场排查剧本

**① 层序/显示错误**

```
dumpsys SF --list 找目标层 → 全量 dump 记下 z/crop/transform
→ 与 dumpsys window displays 的树序对账
→ 静态看不出时序问题 → Winscope 回放 layer 树演化
```

**② 冻结画面**

```
dumpsys SF 看该层 buffer 是否更新（时间戳/fence）
├─ buffer 不动 + perfetto 无内容事务 → app 端断流（查 ANR/冻结/BLAST 回执）
└─ buffer 有提交但不上屏 → HWC/fence 段（logcat composer + DisplayHAL jank）
```

**③ 间歇掉帧**

```
timestats 挂机采样找掉帧的层 → perfetto 抓现场 → frame_timeline jank 类型定责
→ AppDeadlineMissed 转 app 侧（HWUI/choreographer）；SurfaceFlingerScheduling 查 SF 轨道
```

**④ 整屏异常**

```
--displays 看刷新率/色彩模式/active mode 是否被切换
→ logcat composer 看模式切换报错
```

## 7. 合成路径健康检查（HWC vs GPU）

```bash
adb shell dumpsys SurfaceFlinger | grep -c "composition type: Client"
```

- 视频/游戏主层应为 `Device`（硬件 overlay）；大量层退化为 `Client` 说明 overlay 资源耗尽或格式/特效不被支持
- GPU 合成过重 → RenderEngine slice 变长（perfetto 可见），典型表现是 SF 段 jank 上升
- 治理方向在调用方：减少透明叠加层、简化特效、用对 pixel format——SF 侧无参可调

## 8. 版本差异

| 版本 | 变化 |
|------|------|
| 11 | timestats 成熟（proto 支持） |
| 12 | frame_timeline 数据源上线；VsyncSchedule 重构（trace slice 名变化） |
| 13 | TransactionTracing；commit/composite slice 更名；Winscope 覆盖 transitions |
| 14+ | jank 分类细化，Winscope 成为官方标准排查入口 |

## 9. 源码位置

| 内容 | 位置 |
|------|------|
| dump 全逻辑 | `frameworks/native/services/surfaceflinger/SurfaceFlinger.cpp`（`dump()`/`dumpAllLocked`） |
| 帧统计 | `.../surfaceflinger/TimeStats/TimeStats.cpp` |
| 卡顿归因 | `.../surfaceflinger/FrameTimeline/FrameTimeline.cpp` |
| 事务追踪 | `.../surfaceflinger/Tracing/TransactionTracing.cpp` |

参考：

- [Android Jank detection with FrameTimeline — perfetto.dev](https://perfetto.dev/docs/data-sources/frametimeline)
- [SurfaceFlinger | Winscope 分析 — source.android.com](https://source.android.com/docs/core/graphics/winscope/analyze/sf)
- [TimeStats 参数处理顺序 — anlaki-py gist](https://gist.github.com/anlaki-py/d9c8cf06cd54149d522adb8e665bfbd0)
- [TransactionTracing.cpp — android.googlesource.com](https://android.googlesource.com/platform//frameworks/native/+/691db5e29775fc95c148c3a192669151bdddb005/services/surfaceflinger/Tracing/TransactionTracing.cpp)
- [Android Systrace：SurfaceFlinger 解析 — androidperformance.com](https://androidperformance.com/en/2020/02/14/Android-Systrace-SurfaceFlinger/)

---

# 第五部分：HWC（Hardware Composer）核心分析

接 SF 两篇。HWC 是 SF 与显示硬件之间的 vendor 侧 HAL——**SF 篇 §6 里"谁来合成"的另一半答案**。

## 0. HWC 为什么存在

```
没有 overlay 的世界：所有层都由 GPU 合成 → 每帧全屏渲染 → 功耗/带宽/发热爆表
硬件现实：显示控制器带若干 overlay plane，可以直接扫描输出，GPU 完全不碰像素

问题：每家 SoC 的 plane 数量/格式/尺寸/旋转能力都不同
      SF 是纯平台代码，不可能内置这些差异
解法：把"这批 layer 你硬件能吃下哪些"的判断外包给厂商 HAL —— 就是 HWC
```

- 运行在 **vendor 进程**（binder 化 HAL），SF 是它唯一的客户端
- 分工一句话：**SF 管策略（窗口树/事务/时机），HWC 管执行（这块像素从哪个 plane 出）**

## 1. 接口演进

| 阶段 | 形态 | 版本 |
|------|------|------|
| HWC legacy | `hwcomposer.so` 直接 dlopen | ≤7 |
| **HWC2** | hwbinder HAL `composer@2.x`，2.1→2.4 渐进加能力 | 8 引入，逐步强制 |
| **AIDL composer3** | `android.hardware.graphics.composer3`，普通 binder，批量命令 | 13+ 默认 |

SF 侧封装随之演进：`DisplayHardware/HWC2.cpp`（2.x）→ `ComposerHal.cpp`/`AidlComposerHal.cpp`（13+）。回调面（SF 注册）：

```
onHotplug          屏幕热插拔（HDMI/虚拟屏）
onVsync            显示控制器 vsync → 喂给 SF 的 VsyncController（接第三部分 §4）
onRefresh          请 SF 重新走一遍 validate/present
onVsyncPeriodTimingChanged (11/12+)  刷新率切换的时序预告 → 无感切帧率
```

## 2. 核心协议：validate → present 两段式

```
SF 每次合成：
 ① 提案   对每个 layer：setLayerBuffer / setLayerTransform / setLayerCompositionType(Device)
          setClientTarget(client target buffer + dataspace)   ← GPU 兜底段的画布
 ② 协商   validateDisplay()
          └─ HWC 逐层回报最终 composition type：
             · SF 报 Device，HWC 说吃不下 → 改判 Client
             · SF 报 Client，HWC 说能接管 → 改判 Device（反向优化）
          有改动 → SF acceptDisplayChanges() 读回
 ③ 兜底   存在 Client 层：RenderEngine 把它们画进 client target → 再交 HWC
 ④ 提交   presentDisplay(expectedPresentTime, 12+)
          → 扫描输出；返回 present(retire) fence + 逐层 release fence
```

```cpp
// hardware/interfaces/graphics/composer/aidl — composer3 命令面
// SF 侧经 AidlComposerHal 封装下发（节选意会，命令语义忠实协议）：
// ── 提案段（一次 executeCommands 批量下发）──────────────────────────
//   DisplayCommand{ displayId, layerCommands: [
//       LayerCommand{ layer,
//           setLayerBuffer(buffer, acquireFence)      ← 内容 + 渲染完成信号
//           setLayerTransform(H_FLIP|ROT_90|…)        ← 变换
//           setLayerComposition(COMPOSITION_DEVICE)   ← 提案：请硬件接管（§3）
//           setLayerColorTransform / setLayerBrightness … },
//       …每层一条… ],
//       setClientTarget(clientTargetBuffer, dataspace, fence)  ← GPU 兜底画布
//       validateDisplay }                             ← 协商闸门
// ── 回报段（HWC → SF）──────────────────────────────────────────────
//   CommandResultPayload{ changedCompositionTypes: [
//       { layer, COMPOSITION_CLIENT } … ] }           ← 改判："这层你 GPU 画"
//   → SF acceptDisplayChanges() 读回全部改判
//   → presentDisplay(expectedPresentTime)             ← 12+ 必带预期显示时刻
//   → 返回 presentFence + 逐层 releaseFence           ← fence 回流闭环（SF 篇 §7）
```

**两段式的意义**：合成方案是"协商"出来的而不是 SF 单方面宣布的——HWC 拒绝层不报错、静默改判，SF 下一帧自适应。所以 dumpsys 里看到 composition type 变来变去是常态，不是 bug。

## 3. Composition 类型全表

```java
// hardware/interfaces/graphics/composer/aidl/.../Composition.aidl（枚举原文语义）
@VintfStability
enum Composition {
    INVALID = 0,
    CLIENT = 1,       // 并入 client target，由 RenderEngine（GPU）画
    DEVICE = 2,       // 硬件 overlay plane 直出
    SOLID_COLOR = 3,  // 纯色直出，无 buffer
    CURSOR = 4,       // 硬件鼠标平面（独立异步更新）
    SIDEBAND = 5,     // 视频旁路流（能力声明才可用）
}
```

| 类型 | 谁定 | 含义 |
|------|------|------|
| `DEVICE` | HWC 最终接管 | 直接走硬件 overlay plane |
| `CLIENT` | HWC 改判 | 并入 client target，由 RenderEngine（GPU）画 |
| `SOLID_COLOR` | HWC | 纯色层，硬件直出，无 buffer |
| `CURSOR` | HWC | 硬件鼠标平面（独立异步更新） |
| `SIDEBAND` | HWC | 视频旁路流（能力声明才可用） |

**HWC 能反向把 SF 请求的 Client 层改判成 Device**——所以"SF 想用 GPU"不等于"真的用了 GPU"。

## 4. 能力协商（capabilities）

```java
// composer3 Capability.aidl（SF init 时协商一次；节选）
@VintfStability
enum Capability {
    INVALID = 0,
    SKIP_CLIENT_COMPOSITION = 1,  // 无变化/无 GPU 段时可跳过部分流程（对应 10+/2.3 SkipValidate 演化）
    DISPLAY_DECORATION = 2,       // 装饰层（圆角蒙版等）走专用 plane（13+）
}
// 其余能力随版本追加（如亮度控制 2.3/2.4、调度相关 14+），以 dumpsys 头部打印清单为准
```

SF 初始化时问 HWC 要能力清单（dumpsys SurfaceFlinger 开头可见）：

```
SkipValidate          内容没变时可跳过 validate（10+/2.3）—— 静止画面省一次协商
SidebandStream        视频旁路
ColorTransform        硬件色彩矩阵
亮度控制 (2.3/2.4+)   setDisplayBrightness
DisplayDecorationSupport (AIDL)  装饰层（圆角蒙版等）走专用 plane
```

## 5. 显示管线与 DRM/KMS

```
HWC(vendor 实现, 通常基于 DRM/KMS)
  CRTC ── 扫描输出 ──▶ 面板
   ├─ overlay plane ×N   ← DEVICE 层各占一个（数量有限！这是降级 Client 的最大根源）
   ├─ primary plane      ← client target
   └─ writeback          ← 虚拟屏/截屏的离线输出
```

- overlay plane 每家有定数（常 3~8 个），还要看格式/旋转/尺寸各 plane 的挑剔程度：`AFBC` 压缩、`YUV`、90°/270° 旋转常只有特定 plane 支持，不支持即改判 Client
- vsync 物理源头在显示控制器，经 HWC onVsync 上报——第三部分整个 VsyncSchedule 的钟摆从这来
- 90° 旋转：多数硬件 plane 不支持，退给 GPU（转屏掉帧大户的底层原因）

## 6. 色彩与 HDR

- dataspace 协商：buffer 带 dataspace（sRGB/Display P3/BT2020 HLG…），HWC 按面板能力决定直出或 tone map
- HDR→SDR tone mapping（10+ HWC 负责亮度压缩）；SF 只传元数据
- color mode 由 SF `setColorMode` 切（原生/sRGB/P3），整条链路 dataspace 不一致会表现为"颜色发灰/过饱和"——排查入口在 `--displays` 的 color mode 与层 dataspace 对账

## 7. 典型故障模式（对照第四部分调试篇）

| 现象 | HWC 侧根因 | 取证 |
|------|-----------|------|
| 大面积层全变 Client | plane 耗尽/格式不支持/特效层 | dumpsys composition type 分布 + `grep -c "composition type: Client"` |
| 转屏掉帧 | 90° 旋转无硬件支持 | perfetto RenderEngine 段变长 |
| 画面整体冻结 | HWC hang：present fence 永不 signal | DisplayHAL jank + `logcat -s ComposerHal` |
| 刷新率切换闪屏 | onVsyncPeriodTimingChanged 时序配合差 | logcat + FrameTimeline PredictionError |
| 颜色异常 | dataspace/color mode 链路不一致 | 层 dataspace vs --displays color mode |

vendor 侧深挖（Qualcomm 机型）：

```bash
adb shell su 0 cat /d/dri/0/summary    # DRM debugfs：每个 CRTC/plane 当前挂了什么、stride/格式
```

## 8. 版本差异

| 版本 | 变化 |
|------|------|
| 8 | HWC2 引入（treble 化前提） |
| 10 | HWC 2.3：SkipValidate、亮度 |
| 11 | HWC 2.4：刷新率切换回调 |
| 12 | expectedPresentTime 贯穿 present；装饰层铺垫 |
| 13 | **AIDL composer3 默认**，命令批量下发；DisplayDecorationSupport |
| 14+ | 多屏/桌面窗口化下多 HWC display 实例并行 |

## 9. 源码位置

| 内容 | 位置 |
|------|------|
| SF 侧封装 | `frameworks/native/services/surfaceflinger/DisplayHardware/`（HWC2.cpp、ComposerHal.cpp、AidlComposerHal.cpp） |
| HAL 接口定义 | `hardware/interfaces/graphics/composer/`（2.1~2.4 + aidl/） |
| vendor 实现 | 厂商仓库（如 Qualcomm `hardware/qcom/display/`，基于 DRM/KMS） |
| AIDL 回调/类型 | `hardware/interfaces/graphics/composer/aidl/android/hardware/graphics/composer3/` |

---

# 收口：图形链路一条线

```
WMS（策略/几何）→ BLAST（内容提交+同步原子化）→ SurfaceFlinger（节拍+合成）→ HWC（硬件执行）→ 调试（取证）
```

| 部件 | 一句话职责 | 详见 |
|------|-----------|------|
| WMS | 窗口树/几何/权限/z 序裁决，输入唯一上游事实源 | 第一部分 |
| BLAST | 客户端直提 buffer；SyncEngine 让内容与几何同帧原子生效 | 第二部分 |
| SurfaceFlinger | 收事务→latch→合成→present，全系统渲染节拍器 | 第三部分 |
| SF 调试 | dumpsys 对账 / timestats / frame_timeline / Winscope | 第四部分 |
| HWC | vendor 硬件 overlay 协商（validate/present 两段式） | 第五部分 |
