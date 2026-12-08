# InputManagerService 核心分析（Android 10 / android-10.0.0_r33）

> 本仓：`C:/D/android_project/cells-android10`，基线 `android-10.0.0_r33`。
> 源码：`frameworks/base/services/core/java/com/android/server/input/InputManagerService.java`（2354 行）
> JNI： `frameworks/base/services/core/jni/com_android_server_input_InputManagerService.cpp`
> 全部行号基于本仓实测；与既有 Input 系列文档分工见文末 §9。

---

## 1. 结论前置（5 条核心）

1. **IMS 是 native InputManager 的 Java 外壳**：源码注释 `:118-120` 明确 "Wraps the C++ InputManager and provides its callbacks"。Java 层负责 Binder 接口、设置 observers、设备/键盘布局管理、回调分发；**真正的事件读取与派发在 native 层**（InputReader / InputClassifier / InputDispatcher）。
2. **`mPtr` 是贯穿全文的句柄**：构造函数 `nativeInit()` 返回 native 对象指针（`:137`、`:328`），所有 `nativeXXX(mPtr, ...)` 都靠它调用 C++ 侧。丢失 mPtr 等于丢失整个 native 世界。
3. **启动顺序是硬约束**：`SystemServer.java:1024` 先 `new InputManagerService()`，`:1033` 再把实例传给 `WindowManagerService.main()`。WMS 构造中 `mInputManager` 必须早于 `createDisplayContentLocked()`（`WMS.java:1080`）正是这个依赖。
4. **IMS 与 WMS 是双向桥接**：WMS → IMS 经 `InputMonitor.setInputFocusLw()`（`InputMonitor.java:334`）与 `mInputManager.setFocusedApplication()`（`:359/:365`）；IMS → WMS 经 `WindowManagerCallbacks`（`IMS.java:2075-2113`），其中包括 `notifyANR()`、`interceptKeyBeforeQueueing()`、`interceptKeyBeforeDispatching()`、`dispatchUnhandledKey()`。
5. **A10 的 IMS 跑在 DisplayThread**：`InputManagerHandler` 绑定 `DisplayThread.get().getLooper()`（`:317`），与 WMS 构造所在线程一致；native 侧通过 `MessageQueue` 反向 post 回 Java（`:328` → JNI `:1319`）。

---

## 2. 总览：IMS 在系统中的位置

```mermaid
graph TB
    subgraph APP["App 进程"]
        VRI["ViewRootImpl"]
        IM["InputManager（客户端）"]
    end
    subgraph SERVER["system_server"]
        SS["SystemServer :1024"]
        IMS["InputManagerService :121<br/>IInputManager.Stub + Watchdog.Monitor<br/>mPtr :137"]
        CB["WindowManagerCallbacks :2075<br/>notifyANR / interceptKey..."]
        WMS["WindowManagerService<br/>InputMonitor.setInputFocusLw :334"]
        SS --> IMS
        SS -->|"传 im 实例 :1033"| WMS
        WMS -->|"setFocusedApplication :359/365"| IMS
        IMS -->|"回调"| CB --> WMS
    end
    subgraph NATIVE["native（libinputflinger）"]
        NI["NativeInputManager :333<br/>new InputManager(this,this) :351<br/>addService 'inputflinger' :352"]
        RD["InputReader"]
        CL["InputClassifier"]
        DP["InputDispatcher"]
        NI --> RD --> CL --> DP
    end
    IM -->|"Binder: IInputManager / IWindowSession"| IMS
    IMS -->|"JNI nativeInit :328 / nativeStart :351"| NI
    VRI --> IM
```

**三层职责**：App 只描述"我要接收输入" → IMS 管"设备、策略回调、事件注入" → native InputDispatcher 按焦点窗口派发事件。

---

## 3. 分层拆解 A：Java 层结构

### 3.1 类声明与字段分组

| 分组 | 字段（行号） | 作用 |
|---|---|---|
| Binder 身份 | `extends IInputManager.Stub implements Watchdog.Monitor`（`:121-122`） | 对外 Binder 服务 + 纳入 Watchdog |
| native 句柄 | `mPtr`（`:137`，构造赋值 `:328`） | 后续所有 native 调用的第一参数 |
| 线程 | `mHandler = InputManagerHandler(DisplayThread looper)`（`:140`、`:317`） | 设备变更、键盘布局等异步处理 |
| WMS 回调 | `mWindowManagerCallbacks`（`:147`，setter `:341`） | 策略拦截 / ANR / 通道断开 |
| 有线配件回调 | `mWiredAccessoryCallbacks`（`:148`，setter `:345`） | 耳机/底座事件 |
| 设备状态锁 | `mInputDevicesLock`（`:163`）、`mInputDevices`（`:165`） | 设备列表变更通知 |
| 平板模式锁 | `mTabletModeLock`（`:152`）、`mTabletModeChangedListeners`（`:154`） | 按 pid 注册监听 |
| 振动器锁 | `mVibratorLock`（`:178`）、`mVibratorTokens`（`:179`） | token → Vibrator 映射 |
| 持久化 | `mDataStore = new PersistentDataStore()`（`:160`） | 键盘布局/校准数据落盘 |
| 就绪标志 | `mSystemReady`（`:149`，置位 `:381`） | 决定通知是否立即下发 |

### 3.2 JNI native 方法面（声明 `:191-218`）

| native 方法 | 声明行 | 作用 |
|---|---|---|
| `nativeInit(service, context, messageQueue)` | `:191` | 创建 NativeInputManager，返回 mPtr |
| `nativeStart(ptr)` | `:193` | 启动 native InputManager |
| `nativeSetInputDispatchMode(ptr, enabled, frozen)` | `:218` | 派发开关/冻结 |
| `nativeInjectInputEvent(...)` | 调用点 `:645` | 注入事件（测试/无障碍） |
| `nativeRegisterInputChannel` / `nativeUnregisterInputChannel` | 调用点 `:567` / `:579` | 注册输入目标 |

### 3.3 构造与启动顺序（不可调换）

```
InputManagerService(context)                  :313
  ├─ mHandler = InputManagerHandler(DisplayThread)  :317
  ├─ 读取 config_useDevInputEventForAudioJack       :320-321
  ├─ mPtr = nativeInit(this, context, queue)        :328   ← 创建 native 对象
  ├─ mDoubleTouchGestureEnableFile                  :331-334
  └─ LocalServices.addService(InputManagerInternal, LocalService)  :338

start()                                       :349
  ├─ nativeStart(mPtr)                              :351   ← 启动 Reader/Dispatcher 线程
  ├─ Watchdog.getInstance().addMonitor(this)        :354
  ├─ register*SettingObserver()                     :356-358
  └─ 从 Settings 刷新指针速度/显示触摸/大指针       :369-371

systemRunning()                               :375
  └─ mSystemReady = true                            :381
```

### 3.4 JNI 边界（`com_android_server_input_InputManagerService.cpp`）

```cpp
// :1317-1329：把 Java MessageQueue 转成 native Looper 交给 NativeInputManager
static jlong nativeInit(JNIEnv* env, jclass, jobject serviceObj, jobject contextObj,
        jobject messageQueueObj) {
    sp<MessageQueue> messageQueue = android_os_MessageQueue_getMessageQueue(env, messageQueueObj);
    NativeInputManager* im = new NativeInputManager(contextObj, serviceObj,
            messageQueue->getLooper());
    im->incStrong(0);
    return reinterpret_cast<jlong>(im);           // → Java mPtr
}
// :1331-1338：真正启动
status_t result = im->getInputManager()->start();
```

`NativeInputManager` 构造（`:333-354`）：
- `mServiceObj = env->NewGlobalRef(serviceObj)`（`:338`）——native 回调 Java 的引用；
- `mInputManager = new InputManager(this, this)`（`:351`）——`this` 同时作为 `InputReaderPolicyInterface` 与 `InputDispatcherPolicyInterface`；
- `defaultServiceManager()->addService("inputflinger", mInputManager, false)`（`:352`）——native 层也注册为独立 Binder 服务。

`dump()`（`:362-386`）依次打印 Reader / Classifier / Dispatcher 三段，是 native 三段式组成的直接证据。

---

## 4. 分层拆解 B：核心方法（带中文注释的源码逐行拆解）

> 以下代码块均摘自本仓 `InputManagerService.java` 真实源码，行号与源码一致；中文注释为分析标注。

### 4.1 输入通道注册（`registerInputChannel` `:557-568`）

```java
public void registerInputChannel(InputChannel inputChannel, IBinder token) {
    // ① 空指针防御：通道是事件投递的载体，不能为空
    if (inputChannel == null) {
        throw new IllegalArgumentException("inputChannel must not be null.");
    }
    // ② token 为空时造匿名 Binder：native 侧靠它识别通道身份  :562-564
    if (token == null) {
        token = new Binder();
    }
    // ③ token 写入通道；后续 channel broken / ANR 回调靠它反查窗口  :565
    inputChannel.setToken(token);
    // ④ 跨 JNI 注册进 native 输入目标集合。
    //    INVALID_DISPLAY 表示此刻不绑定具体屏，由后续 setDisplayViewports 补齐  :567
    nativeRegisterInputChannel(mPtr, inputChannel, Display.INVALID_DISPLAY);
}
```

WMS 侧窗口添加成功后，通过 `Session` → `InputMonitor` 创建并注册通道；通道的 `token` 就是 `IWindow.asBinder()`，ANR 时靠它定位窗口。

### 4.2 事件注入（`injectInputEvent` `:626-665`）

```java
@Override // Binder call                              // :625-628 Binder 入口
public boolean injectInputEvent(InputEvent event, int mode) {
    return injectInputEventInternal(event, mode);     // 转给内部实现
}

private boolean injectInputEventInternal(InputEvent event, int mode) {   // :630
    if (event == null) {                              // :631-633 事件不能空
        throw new IllegalArgumentException("event must not be null");
    }
    // 只允许三种注入模式：异步 / 等完成 / 等结果  :634-638
    if (mode != InputManager.INJECT_INPUT_EVENT_MODE_ASYNC
            && mode != InputManager.INJECT_INPUT_EVENT_MODE_WAIT_FOR_FINISH
            && mode != InputManager.INJECT_INPUT_EVENT_MODE_WAIT_FOR_RESULT) {
        throw new IllegalArgumentException("mode is invalid");
    }
    final int pid = Binder.getCallingPid();          // :640 记录调用方，供 native 权限校验
    final int uid = Binder.getCallingUid();          // :641
    final long ident = Binder.clearCallingIdentity();// :642 清身份，避免 native 侧误判权限
    final int result;
    try {
        // :645-646 timeout 与禁按键重复由 Java 统一给定
        result = nativeInjectInputEvent(mPtr, event, pid, uid, mode,
                INJECTION_TIMEOUT_MILLIS, WindowManagerPolicy.FLAG_DISABLE_KEY_REPEAT);
    } finally {
        Binder.restoreCallingIdentity(ident);        // :648 必须恢复，否则污染线程身份
    }
    switch (result) {                                // :650-664 native 结果码 → Java 语义
        case INPUT_EVENT_INJECTION_PERMISSION_DENIED:
            // 跨应用注入需 INJECT_EVENTS 权限
            throw new SecurityException("Injecting to another application requires INJECT_EVENTS permission");
        case INPUT_EVENT_INJECTION_SUCCEEDED:
            return true;
        case INPUT_EVENT_INJECTION_TIMED_OUT:         // 超时/失败返回 false，不抛异常
        case INPUT_EVENT_INJECTION_FAILED:
        default:
            return false;
    }
}
```

### 4.3 焦点下发（WMS → IMS，`:1501-1512`）

```java
public void setFocusedApplication(int displayId, InputApplicationHandle application) {
    // 一层薄封装：无锁、无校验。application 为 null 表示清空焦点应用
    nativeSetFocusedApplication(mPtr, displayId, application);   // :1502
}

public void setFocusedDisplay(int displayId) {
    nativeSetFocusedDisplay(mPtr, displayId);                    // :1506
}

/** 显示移除时清空该 display 的全部输入窗口句柄 */
public void onDisplayRemoved(int displayId) {
    nativeSetInputWindows(mPtr, null /* windowHandles */, displayId);  // :1511
}
```

调用链：`InputMonitor.setInputFocusLw()`（`InputMonitor.java:334`）算完焦点 → `mService.mInputManager.setFocusedApplication()`（`:359`/`:365`）→ IMS `:1501` → native 更新 InputDispatcher 焦点应用；`updateInputWindowsLw()`（`:305`）再刷新窗口列表。

WMS 直接调用 IMS 的其余面很窄：按键状态查询（`:4484-4491`）、切换键盘布局（`:3199`）、`getSwitchState`（`:3159`/`:3182`）、`setInputFilter`（`:7285`）。**绝大多数窗口/焦点同步走 `InputMonitor` 而非 WMS 直调。**

### 4.4 native 回调入口 → WMS（`:1770-1842`）

```java
// Native callback.                                    // :1769-1772
private void notifyConfigurationChanged(long whenNanos) {
    mWindowManagerCallbacks.notifyConfigurationChanged();   // 直接转发给 WMS
}

// Native callback.                                    // :1775-1785 设备列表变化
private void notifyInputDevicesChanged(InputDevice[] inputDevices) {
    synchronized (mInputDevicesLock) {
        if (!mInputDevicesChangedPending) {
            mInputDevicesChangedPending = true;
            // 注意：投递的是【旧】mInputDevices，新列表先暂存
            mHandler.obtainMessage(MSG_DELIVER_INPUT_DEVICES_CHANGED,
                    mInputDevices).sendToTarget();       // :1779-1780
        }
        mInputDevices = inputDevices;                     // :1783 更新为新列表
    }
}

// Native callback.                                    // :1820-1822
private void notifyInputChannelBroken(IBinder token) {
    mWindowManagerCallbacks.notifyInputChannelBroken(token);  // 通道断 = 客户端死亡
}

// Native callback                                     // :1825-1836 焦点变化
private void notifyFocusChanged(IBinder oldToken, IBinder newToken) {
    if (mFocusedWindow != null) {
        if (mFocusedWindow.asBinder() == newToken) {     // :1827 焦点未变
            Slog.w(TAG, "notifyFocusChanged called with unchanged mFocusedWindow=" + mFocusedWindow);
            return;                                       // :1830
        }
        setPointerCapture(false);                         // :1832 旧窗口失焦 → 释放指针捕获
    }
    mFocusedWindow = IWindow.Stub.asInterface(newToken);  // :1835 转本地 IWindow 代理
}

// Native callback.                                    // :1839-1842
private long notifyANR(IBinder token, String reason) {
    return mWindowManagerCallbacks.notifyANR(token, reason);  // 返回值=延迟 ANR 时长
}
```

> **易错点（已实测纠正）**：`notifyFocusChanged()` **不回调 WMS**，只维护 IMS 自己的 `mFocusedWindow`（供 pointer capture 使用）。焦点方向是 **WMS → IMS 单向**；IMS → WMS 的回调只有 `notifyANR`、`notifyInputChannelBroken`、`notifyConfigurationChanged`、`notifySwitch` 等，接口里没有"焦点变化回调"。

`WindowManagerCallbacks` 接口（`:2075-2113`）全貌：

| 回调 | 行号 | 触发场景 |
|---|---|---|
| `notifyConfigurationChanged()` | `:2076` | 全局配置变化 |
| `notifyLidSwitchChanged()` / `notifyCameraLensCoverSwitchChanged()` | `:2078` / `:2080` | 硬件开关 |
| `notifyInputChannelBroken(token)` | `:2082` | 客户端死亡 → 窗口移除 |
| `notifyANR(token, reason)` | `:2084` | **输入派发超时**，返回 ANR 延迟时长 |
| `interceptKeyBeforeQueueing()` / `interceptMotionBeforeQueueingNonInteractive()` | `:2086` / `:2093` | 入队前策略拦截（Keyguard、全局按键） |
| `interceptKeyBeforeDispatching()` | `:2096` | 派发前策略拦截 |
| `dispatchUnhandledKey()` | `:2099` | 未消费按键兜底 |
| `getPointerLayer()` / `getPointerDisplayId()` | `:2102` / `:2104` | 指针层级与显示 |
| `onPointerDownOutsideFocus()` | `:2112` | 失焦窗口上的 DOWN 事件 |

### 4.5 Handler 与 LocalService（`:2126-2157` / `:2318-2353`）

```java
private final class InputManagerHandler extends Handler {
    public InputManagerHandler(Looper looper) {
        super(looper, null, true /*async*/);   // :2128 async=true：不受同步屏障阻塞
    }
    @Override
    public void handleMessage(Message msg) {
        switch (msg.what) {
            case MSG_DELIVER_INPUT_DEVICES_CHANGED:    // :2134
                deliverInputDevicesChanged((InputDevice[]) msg.obj); break;
            case MSG_SWITCH_KEYBOARD_LAYOUT:           // :2137
                handleSwitchKeyboardLayout(msg.arg1, msg.arg2); break;
            case MSG_RELOAD_KEYBOARD_LAYOUTS:          // :2140
                reloadKeyboardLayouts(); break;
            case MSG_UPDATE_KEYBOARD_LAYOUTS:          // :2143
                updateKeyboardLayouts(); break;
            case MSG_RELOAD_DEVICE_ALIASES:            // :2146
                reloadDeviceAliases(); break;
            case MSG_DELIVER_TABLET_MODE_CHANGED:      // :2149
                // whenNanos 在 :1811-1812 拆成高低 32 位存入 argi1/argi2，此处重组
                long whenNanos = (args.argi1 & 0xFFFFFFFFl) | ((long) args.argi2 << 32);
                deliverTabletModeChanged(whenNanos, inTabletMode);
                break;
        }
    }
}

private final class LocalService extends InputManagerInternal {   // :2318
    // 同进程本地接口：绕过 Binder 序列化，复用同一内部实现
    public void setDisplayViewports(List<DisplayViewport> viewports) {
        setDisplayViewportsInternal(viewports);                   // :2321
    }
    public boolean injectInputEvent(InputEvent event, int mode) {
        return injectInputEventInternal(event, mode);             // :2326 与 Binder 入口共用
    }
    public void setInteractive(boolean interactive) {
        nativeSetInteractive(mPtr, interactive);                  // :2331 电源休眠/唤醒
    }
}
```

`LocalService` 其余方法：`toggleCapsLock()`（`:2335`）、`setPulseGestureEnabled()`（`:2340`，写内核节点文件）。`InputManagerInternal` 由构造函数 `:338` 注册进 `LocalServices`，供 WMS / PMS 同进程直调。

---

## 5. WMS ↔ IMS 双向桥接（与 WMS 分析的交叉点）

```mermaid
flowchart LR
    subgraph APP["App 进程"]
        VRI["ViewRootImpl"]
    end

    subgraph SYS["system_server"]
        SS["SystemServer<br/>:1024 / :1033"]
        WMS["WindowManagerService"]
        IMON["InputMonitor<br/>:334 / :305"]
        IMS["InputManagerService :121<br/>mPtr :137"]
        CB["WindowManagerCallbacks<br/>:2075-2113"]
        PWM["PhoneWindowManager<br/>策略"]
    end

    subgraph NAT["native · libinputflinger"]
        NIM["NativeInputManager :333"]
        RD["InputReader"]
        CF["InputClassifier"]
        DP["InputDispatcher"]
    end

    VRI -->|"IWindowSession Binder"| WMS
    SS -->|"new IMS :1024"| IMS
    SS -->|"im 传给 WMS.main :1033"| WMS

    WMS -->|"addWindow 后注册通道<br/>registerInputChannel :557"| IMS
    WMS --> IMON
    IMON -->|"setFocusedApplication :1501<br/>(:359/:365)"| IMS
    IMON -->|"updateInputWindowsLw :305"| IMS
    WMS -.->|"按键状态/键盘布局<br/>:4484 / :3199"| IMS

    IMS -->|"nativeInit :328<br/>nativeStart :351"| NIM
    NIM --> RD --> CF --> DP
    DP -->|"focus / broken / ANR<br/>:1825 / :1820"| IMS

    IMS -->|"notifyANR :2084<br/>notifyInputChannelBroken :2082"| CB
    IMS -->|"interceptKeyBeforeQueueing :2086<br/>dispatchUnhandledKey :2099"| CB
    CB -->|"ANR 判定 / 窗口移除"| WMS
    CB -->|"策略拦截"| PWM
```

> 读图规则：**实线 = 主动调用 / 数据下发**；**虚线 = 低频查询**。WMS→IMS 走 `InputMonitor` 与本地接口，IMS→WMS 走 `WindowManagerCallbacks`，native 不直接回调 WMS。

启动顺序证据（`SystemServer.java:1023-1038`）：`StartInputManagerService` → `new InputManagerService` → `StartWindowManagerService` → `WindowManagerService.main(context, inputManager, ..., new PhoneWindowManager(), atm)` → `ServiceManager.addService(INPUT_SERVICE, inputManager, ...)`。

---

## 6. 速查表

| 查询项 | 答案（本仓实测行号） |
|---|---|
| IMS 类声明 | `InputManagerService.java:121-122` |
| 源码行数 | 2354 |
| native 句柄 | `mPtr :137`，赋值 `:328` |
| 构造 / 启动 | `:313` / `:349` |
| native 创建 / 启动 | `nativeInit :328` / `nativeStart :351`（JNI `:1317` / `:1331`） |
| native 服务对象 | `NativeInputManager :333`，`new InputManager :351`，服务名 `inputflinger :352` |
| 输入通道注册 | `registerInputChannel :557`，native 调用 `:567` |
| 事件注入 | `injectInputEvent :626`，native 调用 `:645` |
| 焦点应用 | `setFocusedApplication :1501` |
| WMS 回调接口 | `WindowManagerCallbacks :2075-2113`（含 `notifyANR :2084`） |
| 本地服务 | `LocalService :2318` |
| Handler | `InputManagerHandler :2126`，DisplayThread `:317` |
| SystemServer 创建 | `SystemServer.java:1024` |
| WMS 接收实例 | `SystemServer.java:1033` / `WMS.java:1080` |

---

## 7. 调试与验证

```bash
# 1) Java 层骨架复现
grep -n "class InputManagerService\|nativeInit\|mPtr =\|public void start\|WindowManagerCallbacks\|class LocalService\|class InputManagerHandler" \
  frameworks/base/services/core/java/com/android/server/input/InputManagerService.java

# 2) JNI 边界
grep -n "nativeInit\|nativeStart\|new InputManager\|addService" \
  frameworks/base/services/core/jni/com_android_server_input_InputManagerService.cpp

# 3) WMS ↔ IMS 交叉点
grep -n "mInputManager\." frameworks/base/services/core/java/com/android/server/wm/WindowManagerService.java
grep -n "setInputFocusLw\|setFocusedApplication\|updateInputWindowsLw" \
  frameworks/base/services/core/java/com/android/server/wm/InputMonitor.java
```

设备侧：`adb shell dumpsys input`（含 native Reader/Classifier/Dispatcher 三段，对应 JNI `dump()` `:362-386`）；`adb shell service list | grep inputflinger` 验证 native 服务注册。ANR 现场先查 `dumpsys input` 的 `InputDispatcher` 焦点窗口与 `notifyANR` 原因串。

---

## 8. 踩坑清单

1. **IMS 不是事件处理主体**：改输入行为优先判断该改 native `InputDispatcher`（`frameworks/native/services/inputflinger/`）还是 Java 策略回调（`WindowManagerCallbacks`），勿在 Java 层做事件重写。
2. **`mPtr` 是 native 生命周期锚点**：Java 对象被回收或 native 侧未 `incStrong`（JNI `:1327`）会导致后续所有 `nativeXXX` 崩溃。
3. **`notifyInputChannelBroken` 不等于 ANR**：通道断开表示客户端死亡（WMS 移除窗口）；ANR 走 `notifyANR()`（`:2084`），两者排查路径不同。
4. **A10 的 `mGlobalLock` 与 IMS 的多个锁并存**：IMS 用 `mInputDevicesLock`/`mTabletModeLock`/`mVibratorLock` 分别保护不同状态（`:152/:163/:178`），不要假设 Input 侧只有一把锁。
5. **本地源码已被中文注释过**（`:314-315`、`:324-327`、`:336-337` 等），行号含注释行，与纯 AOSP r33 会有偏移，引用以本仓为准。
6. **InputManagerService 与 InputManager（客户端）同名易混**：客户端在 `frameworks/base/core/java/android/hardware/input/InputManager.java`，服务端在 `com.android.server.input`，Binder 接口是 `IInputManager`。
7. **焦点方向是 WMS → IMS 单向**：`notifyFocusChanged()`（`:1825`）只更新 IMS 的 `mFocusedWindow` 用于 pointer capture，**不回调 WMS**。`WindowManagerCallbacks` 里没有焦点变化回调；排查焦点问题要看 WMS 的 `InputMonitor.setInputFocusLw()`（`:334`）是否正确下发。
8. **`notifyInputDevicesChanged` 投递的是旧列表**（`:1780` 用旧 `mInputDevices`，`:1783` 才更新）：改设备列表通知逻辑时不要把顺序颠倒，否则客户端拿不到变更前快照。

---

## 9. 与既有 Input 文档的分工

| 文档 | 边界 | 本文角色 |
|---|---|---|
| `doc/InputDispatcher_核心分析_Android10.md` | native 派发线程 / ANR 判定细节 | **本文互补**：Java 服务层 + JNI 边界 + WMS 交叉点 |
| `doc/InputReader.cpp_解析.md` | native 事件读取 | **本文互补**：Reader 的持有者与启动链 |
| `doc/InputClassifier_分析解读_Android10.md` | native 事件分类 | **本文互补**：三段式组装关系 |
| `doc/inputDispatcher_anr.md` | ANR 时间线与日志 | **本文互补**：`notifyANR` 回调入口 `:2084` |
| `doc/WMS_核心分析_Android10.md` | WMS 双结构 + 容器树 | **本文互补**：WMS→IMS 焦点下发路径 |

> 本文聚焦「InputManagerService Java 服务单体」，native 三件套请回各自专题；仓根 `项目分析.md` §3.5 是唯一权威索引卡。
