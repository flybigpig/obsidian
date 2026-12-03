# InputManagerService 体系化深度分析

> 整理日期：2026-12-03
> 适用版本：Android 12~14 为主线（各节附版本差异）；类名/字段随版本略有出入
> 定位：与《WMS 体系化深度分析》呼应——WMS 是输入的上游事实源，IMS 是输入的分发执行中枢
> 代码均为**节选整理**，忠实源码语义，关键处带中文注释；在线源码：https://cs.android.com 搜类名
> 源码根：`frameworks/base/services/core/java/com/android/server/input/`（Java）、`frameworks/native/services/inputflinger/`（C++）

---

## 目录

**A 篇：定位与框架**
1. IMS 的定位与启动
2. Java / native 双层架构
3. 与 WMS / SF 的接线

**B 篇：核心对象与数据流**
4. 一条输入事件的完整流水线
5. EventHub：从内核读事件
6. InputReader：加工事件
7. InputDispatcher：分发事件
8. 目标窗口判定与触摸命中

**C 篇：应用侧链路**
9. InputChannel 与 InputEventReceiver
10. 触摸事件在 App 进程的分发
11. 事件回执（finished / consumed）

**D 篇：进阶机制**
12. 焦点窗口与全局事件（InputMonitor）
13. 注入 / 手势 / 按键策略
14. 输入冻结与卡顿排查

**E 篇：运维**
15. 调试命令（dumpsys input / getevent）
16. 版本演进表（12/13/14 InputFlinger）
17. 源码位置速查表
18. 关键问题清单（面试向）

---

# A 篇：定位与框架

## 1. IMS 的定位与启动

IMS（InputManagerService）是 Android 的**输入中枢**：它从内核读取输入设备事件（触摸/按键/鼠标/手柄），经加工后按"目标窗口"分发到正确的 App 进程。

```
SystemServer.startOtherServices
 ├ new InputManagerService(context)      ← Java 层创建
 ├ wm = WindowManagerService.main(context, inputManager, ...)   ← WMS 拿到 IMS 引用
 ├ ServiceManager.addService(INPUT_SERVICE, inputManager)       ← 注册 "input" 服务
 ├ inputManager.setWindowManagerCallbacks(wm.getInputMonitor()) ← 接线 WMS 的 InputMonitor
 └ inputManager.start()                   ← 启动 native 输入循环
```

```java
// InputManagerService.java（节选整理）
public InputManagerService(Context context) {
    this.mContext = context;
    this.mHandler = new InputManagerHandler(DisplayThread.get().getLooper());
    ...
    mPtr = nativeInit(this, mContext, mHandler.getLooper().getQueue());  // 进 C++
}

public void start() {
    nativeStart(mPtr);   // 启动 InputReader/InputDispatcher 线程
}
```

- **system_server** 进程内，Java 壳 + native 核心（inputflinger）。
- 输入事件处理放在 **DisplayThread** 的 looper 上（避免抢占主线程）。
- 注册名 `Context.INPUT_SERVICE` = `"input"`。

## 2. Java / native 双层架构

| 层 | 位置 | 职责 |
|----|------|------|
| Java 壳 | `services/core/java/com/android/server/input/InputManagerService.java` | 对外 Binder API、与 WMS/Activity 交互、注入事件 |
| JNI 桥 | `core/jni/com_android_server_input_InputManagerService.cpp` | 转发 Java ↔ native |
| native 核心 | `frameworks/native/services/inputflinger/` | 真正读/加工/分发事件的引擎 |

native 核心两大组件（13 前在 `libinputflinger`，13 起独立为 **InputFlinger** 进程）：
- **InputReader**：从 EventHub 拿原始事件 → 加工成 InputEvent。
- **InputDispatcher**：把 InputEvent 按目标窗口分发给 App。

```
native 核心
 ├ EventHub        —— 打开 /dev/input 设备，epoll 监听
 ├ InputReader     —— 原始事件 → 语义事件（坐标/键值/手势）
 └ InputDispatcher —— 事件 → 目标窗口 → InputChannel 送出
```

## 3. 与 WMS / SF 的接线

- **WMS（上游事实源）**：窗口几何、z 序、焦点由 WMS 裁决；WMS 把每个窗口的 `InputWindowHandle`（几何/可见性/聚焦）推给 IMS 的 **InputMonitor**，IMS 据此做触摸命中与焦点路由。
- **InputMonitor**：WMS 内持有，负责把窗口状态同步给 native 层（`setInputWindows` / `setFocusedWindow`）。
- **SF（下游）**：输入本身不走 SF；但"命中测试"用的窗口坐标与 SF 渲染的 layer 几何保持一致（都由 WMS 派发）。

> 一句话：**WMS 告诉 IMS"窗口在哪、谁获焦"，IMS 决定"事件发给谁"。**

---

# B 篇：核心对象与数据流

## 4. 一条输入事件的完整流水线

```
内核 /dev/input
 └ EventHub（epoll 读到 raw_event）
    └ InputReader（线程：读 → 加工 → 分类）
       └ InputDispatcher（线程：查目标窗口 → 排队 → 发送）
          └ InputChannel（socketpair，送到 App 进程）
             └ InputEventReceiver → ViewRootImpl → View 分发
                └ App 处理完 → finishInputEvent 回执
```

关键点：**Reader 和 Dispatcher 各有一个独立线程**，通过队列解耦——Reader 慢不阻塞 Dispatcher，反之亦然。

## 5. EventHub：从内核读事件

```cpp
// inputflinger/reader/EventHub.cpp（节选整理）
class EventHub {
    int openDevice(...);          // open /dev/input/eventX
    void getEvents(timeout) {
        epoll_wait(...);          // 阻塞等事件
        for (每个 fd) read raw_event;   // 读到 input_event 结构
        ...
    }
};
```

- 监听 `/dev/input/` 下所有输入设备（触摸屏、按键、鼠标、手柄）。
- 用 **epoll** 多路复用（I/O 多路复用），避免每个设备一个线程。
- `raw_event`（时间戳、type、code、value）是最原始输入。
- 设备热插拔：`addDevice`/`removeDevice` 动态管理。

## 6. InputReader：加工事件

```cpp
// inputflinger/reader/InputReader.cpp（节选整理）
void InputReader::loopOnce() {
    ...
    size_t count = mEventHub->getEvents(&mEventBuffer);  // 拿原始事件
    for (每个 rawEvent) {
        if (设备事件) processEventsForDevice(...);
        else processEventsLocked(...);
    }
    mQueuedListener->flush();   // 把加工后的事件交给 dispatcher
}
```

**加工内容：**
- 触摸：原始坐标 → 屏幕坐标映射（含旋转/缩放）、手势状态机（down/move/up）。
- 按键：键值 → KeyCode、扫描码映射。
- 鼠标/触控板：相对/绝对坐标转换。
- 把 `raw_event` 转成语义化的 `InputEvent`（MotionEvent / KeyEvent）。

**关键：InputReader 产出的是"业务可理解"的事件，而非裸内核事件。**

## 7. InputDispatcher：分发事件

```cpp
// inputflinger/dispatcher/InputDispatcher.cpp（节选整理）
void InputDispatcher::dispatchOnce() {
    ...
    mPendingEvent = mInboundQueue.dequeue();   // 从入队队列取一个事件
    if (mPendingEvent) {
        dispatchEventLocked(mPendingEvent);    // 找目标窗口并发送
    }
}
```

- **inbound queue**：待处理事件队列（按时间戳排序）。
- **outbound queue**：发往各目标窗口的队列。
- 对每个窗口维护 `Connection`（一条 InputChannel 的封装）。
- 触摸：发给命中测试命中的窗口；按键：发给焦点窗口。

## 8. 目标窗口判定与触摸命中

**触摸命中测试（findTouchedWindow）：**
```
InputDispatcher.findTouchedWindow
 └ 遍历 WMS 提供的 InputWindowHandle 列表（按 z 序）
     ├ 判断触摸点 (x,y) 是否落在窗口 frame 内
     └ 命中 → 建立 touchable region 判定
```

- 使用 WMS 同步的**窗口几何**（`InputWindowHandle` 含 frame、visible、focusable）。
- 事件分发后把该窗口设为"触摸目标"，后续 move/up 都发给它（**触摸手势跟随**）。
- 按键事件则发给**焦点窗口**（WMS 指定的 `mFocusedWindow`）。

---

# C 篇：应用侧链路

## 9. InputChannel 与 InputEventReceiver

- **InputChannel**：由 native 层与 App 之间建立的 **socketpair**，一端在 inputflinger，一端在 App 进程；事件经它传输。
- **InputEventReceiver**（App 侧）：`Looper` 监听 channel 的 fd，收到事件回调 `onInputEvent`。

```java
// ViewRootImpl（节选整理）
final InputEventReceiver mInputEventReceiver =
        new WindowInputEventReceiver(mInputChannel, Looper.myLooper());

// 收到事件后：
// dispatchInputEvent → View.dispatchTouchEvent / dispatchKeyEvent
```

## 10. 触摸事件在 App 进程的分发

```
InputEventReceiver.onInputEvent
 └ InputStage.process（按 stage 链）
    └ View.dispatchTouchEvent（PhoneWindow.DecorView）
       └ ViewGroup.dispatchTouchEvent（树分发）
          ├ onInterceptTouchEvent（拦截判断）
          └ child.dispatchTouchEvent（命中子 View）
             └ View.onTouchEvent（业务处理）
```

- **InputStage 链**：ViewPreImeStage → ViewPostImeStage → NativePostImeStage → SyntheticInputStage，逐级处理。
- 触摸命中在 View 树内再做一次（由事件坐标 + View 可见性/命中区域决定）。
- 与 WMS 层的命中测试不同：WMS/IMS 决定"事件给哪个窗口"，View 树决定"给哪个 View"。

## 11. 事件回执（finished / consumed）

- App 处理完一个事件必须回执 `finishInputEvent`，通知 native 层该事件已消费/丢弃。
- 回执原因：`FINISHED`（已处理）、`FINISHED_DROPPED`（丢弃，如窗口不可见时）。
- native 层据此决定下一个事件是否可发（**背压**：App 没回执前，Dispatcher 不会继续发同一 channel 的下一个事件，保证有序）。

---

# D 篇：进阶机制

## 12. 焦点窗口与全局事件（InputMonitor）

- **InputMonitor**（WMS 内）负责：把窗口树状态同步给 IMS，并**全局监听输入**（`InputMonitor.monitorInput`）。
- **焦点切换**：WMS 更新 `mFocusedWindow` → 同步给 IMS → Dispatcher 把按键发给新焦点窗口。
- **全局事件**：某些事件（如系统手势、状态栏下拉、全局搜索）不走普通窗口，由 InputMonitor/策略层处理。

## 13. 注入 / 手势 / 按键策略

- **事件注入**：`InputManager.injectInputEvent`（系统权限）可模拟事件，常用于自动化测试。
- **手势导航**：12+ 全面屏手势由 Shell 监听边缘滑动，替代部分按键。
- **按键策略**：`PhoneWindowManager.interceptKeyBeforeQueueing` 在 WMS 策略层拦截 HOME/BACK/POWER 等系统按键。

## 14. 输入冻结与卡顿排查

- **ANR（输入超时）**：App 太久不回执 `finishInputEvent` → 触发 "Input dispatching timed out"（ANR）。
- **输入卡顿**：App 主线程忙（不做事件处理）→ Dispatcher 队列堆积 → 触摸无响应。
- **掉帧与输入延迟**：输入到渲染的延迟 = 事件读取 → 分发 → App 处理 → 下一帧 vsync 上屏，与 SF 帧节奏耦合。
- **排查套路**：`dumpsys input` 看 Dispatcher 状态、`dumpsys activity ANR` 定位卡住的窗口。

---

# E 篇：运维

## 15. 调试命令

```bash
adb shell dumpsys input                       # 输入系统全览（设备/Dispatcher/焦点/队列）
adb shell dumpsys input --dispatcher          # Dispatcher 状态、inbound/outbound 队列
adb shell dumpsys input --reader              # InputReader 状态
adb shell dumpsys input | grep -i "focus"     # 焦点窗口
adb shell getevent                            # 直接读 /dev/input 原始事件（看设备是否上报）
adb shell input keyevent 4                    # 注入 BACK 键
adb shell input tap x y                       # 注入触摸
adb shell service call input 1 s16 ...        # 底层调用
```

**对账套路**：`getevent`（内核是否上报）↔ `dumpsys input`（native 是否收到）↔ `dumpsys window`（窗口几何/焦点）三段定位"设备→系统→App"哪一环断。

## 16. 版本演进表

| 版本 | 变化 |
|------|------|
| 9-10 | 双层架构稳定：Java IMS + native inputflinger（EventHub/Reader/Dispatcher） |
| 11 | 输入管线继续优化；`DisplayThread` 上处理 |
| 12 | 全面屏手势；InputDispatcher 结构调整 |
| 13 | **InputFlinger 独立**（`frameworks/native/services/inputflinger`，Reader/Dispatcher 拆分更清晰）；事务/一致性加强 |
| 14+ | 多显示输入路由增强；桌面/多窗口输入聚焦强化 |

> 13 起 native 输入核心稳定命名为 **InputFlinger**，与 SurfaceFlinger 并列，各自独立管理"输入"与"合成"。

## 17. 源码位置速查表

| 内容 | 位置 |
|------|------|
| IMS Java 壳 | `frameworks/base/services/core/java/com/android/server/input/InputManagerService.java` |
| JNI 桥 | `frameworks/base/services/core/jni/com_android_server_input_InputManagerService.cpp` |
| EventHub | `frameworks/native/services/inputflinger/reader/EventHub.cpp` |
| InputReader | `frameworks/native/services/inputflinger/reader/InputReader.cpp` |
| InputDispatcher | `frameworks/native/services/inputflinger/dispatcher/InputDispatcher.cpp` |
| 窗口状态同步 | `frameworks/base/services/core/java/com/android/server/wm/InputMonitor.java` |
| 客户端接收 | `frameworks/base/core/java/android/view/InputEventReceiver.java`、`ViewRootImpl.java` |

## 18. 关键问题清单（面试向）

1. **IMS 与 WMS 怎么分工**？→ WMS 决定窗口在哪/谁获焦，IMS 负责读/加工/分发事件到目标窗口。
2. **Reader 与 Dispatcher 为何分开**？→ 解耦读取与分发，各自独立线程/队列，互不阻塞。
3. **EventHub 用什么监听设备**？→ epoll 多路复用 + `/dev/input` 动态热插拔。
4. **触摸事件怎么找目标窗口**？→ InputDispatcher 按 WMS 同步的窗口几何做命中测试。
5. **InputChannel 是什么**？→ native 与 App 之间的 socketpair，事件传输通道。
6. **为什么 App 要 finishInputEvent**？→ 回执驱动背压，保证事件有序、防队列堆积。
7. **Input ANR 何时触发**？→ App 太久不回执事件，Dispatcher 超时。
8. **13 的 InputFlinger 是什么**？→ native 输入核心独立，与 SurfaceFlinger 并列。
9. **输入延迟来自哪**？→ 读取→分发→App 处理→下一帧 vsync 上屏，与 SF 帧节奏耦合。
10. **全局事件怎么拦截**？→ WMS 策略层（PhoneWindowManager）+ InputMonitor 全局监听。

---

## 与知识库其他笔记的衔接

| 主题 | 衔接笔记 |
|------|---------|
| 输入完整链路 / 启动流程 | `04_输入系统/InputManagerService的启动流程`、`深入剖析 Android Input 输入事件处理全流程` |
| EventHub / Reader / Dispatcher | `08_源码与实战/framework实战/Android 13-Input系列-*` |
| InputChannel / socketpair | `04_输入系统/InputChannel.md`、`socket pair.md` |
| 触摸命中与目标窗口 | `08_源码与实战/码上就好/InputDispatcher 如何找到目标窗口` |
| 窗口侧接线（InputMonitor） | `03_系统服务/wms/WMS体系化深度分析`（第 11 节） |
| 图形/渲染侧 | `05_图形与显示/SurfaceFlinger/AOSP 图形显示链路` |