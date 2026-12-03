# AOSP 新增系统服务完整方案

> 整理日期：2026-12-03
> 适用版本：Android 12~14 为主线（各步骤附版本差异）；类名/路径随版本略有出入
> 整合自：《Android 12添加系统服务》《车载系列·自定义系统服务》add_service.md 三篇笔记，补齐缺失步骤并更新到 AIDL 化最佳实践
> 一句话：新增系统服务 = **写 AIDL 接口 + 写服务端 Stub + 注册到 SystemServer + 加 SELinux 权限 + （可选）封装客户端 Manager**

---

## 目录

1. 整体架构与实现方式选型
2. 完整链路图
3. 步骤一：定义 AIDL 接口
4. 步骤二：服务端实现（Stub）
5. 步骤三：客户端封装（Manager）
6. 步骤四：注册进 SystemServer
7. 步骤五：SELinux 权限（最容易漏）
8. 步骤六：Context/常量接线
9. 步骤七：编译与验证
10. 使用自定义服务（应用层两种方式）
11. 版本差异：12 / 13 / 14（AIDL 化演进）
12. 源码位置速查表
13. 易踩的坑清单
14. 思考题（生命周期管理）

---

## 1. 整体架构与实现方式选型

新增系统服务本质是：**在 system_server 进程里新增一个 Binder 服务**，App 通过 ServiceManager 查找到它，经 Binder 跨进程调用。

三种实现方式：

| 方式 | 适用 | 推荐度 |
|------|------|--------|
| **A. 纯 AIDL/Java 服务** | 简单逻辑、无 native 依赖 | ★★★★★（AOSP 14 主推） |
| **B. AIDL + native（JNI）** | 涉及 HAL/驱动/性能敏感 | ★★★★ |
| **C. 纯 native Service 挂 ServiceManager** | 纯 C/S 服务 | ★★★ |

> 本文以 **A（+ 可选 B）** 为最小可用版：AIDL 定义接口，Java 注册到 system_server，可带 native 桩。

---

## 2. 完整链路图

```
App 客户端
  └─ getSystemService("demo")  →  Context/SystemServiceRegistry
       └─ DemoManager（客户端包装，屏蔽 IPC）
            └─ ServiceManager.getService("demo")
                 └─ DemoManagerService（system_server 进程，服务端 Stub）
                      └─（可选）native 实现 / JNI 桥
```

- **AIDL** 编译期自动生成 `Stub`（服务端）与 `Proxy`（客户端），不要手写。
- **ServiceManager** 是全局注册表；SystemServer 启动时把服务实例注册进去。
- **SELinux** 决定谁能 find/调用这个服务，漏配则 `getService` 返回 null 或 `avc: denied`。

---

## 3. 步骤一：定义 AIDL 接口

在 `frameworks/base/core/java/android/app/` 下新建（`app` 是系统服务惯例包，也可用自定义包）：

```java
// frameworks/base/core/java/android/app/IDemoManager.aidl
package android.app;

interface IDemoManager {
    int getValue();
    String request(String msg);
}
```

- 参数方向修饰 `in / out / inout` 按需标注（跨进程传引用类型必须写，否则失败）。
- 记得加 `/** {@hide} */`，避免暴露给普通 App 的公开 SDK。
- 若用自定义包（如 `android.custom`），需把 `.aidl` 加进 `core` 的 `Android.bp` 的 `framework-aidl` filegroup：

```diff
// frameworks/base/core/Android.bp
filegroup {
    name: "framework-aidl",
    srcs: [
+       "java/android/custom/IMyCustomService.aidl",
    ],
    ...
}
```

> 放 `android.app` 包下通常无需额外加 bp（该包已被收集）；放新包必须加。

---

## 4. 步骤二：服务端实现（Stub）

服务端继承自动生成的 `IDemoManager.Stub`，实现业务逻辑。

**方式一（最简，直接注册）：**

```java
// frameworks/base/services/core/java/com/android/server/DemoManagerService.java
package com.android.server;

import android.app.IDemoManager;
import android.os.RemoteException;
import android.util.Log;

public class DemoManagerService extends IDemoManager.Stub {
    private static final String TAG = "DemoManagerService";

    @Override
    public int getValue() throws RemoteException {
        Log.d(TAG, "return value to client.");
        return 1024;
    }

    @Override
    public String request(String msg) throws RemoteException {
        return "DemoManagerService 收到:" + msg;
    }
}
```

**方式二（推荐，带生命周期管理）：** 内部静态类 `Lifecycle extends SystemService`，交给系统管理启动/发布/启动阶段回调：

```java
public class DemoManagerService extends IDemoManager.Stub {
    ...
    public static final class Lifecycle extends SystemService {
        private final DemoManagerService mService;
        public Lifecycle(Context context) {
            super(context);
            mService = new DemoManagerService();
        }
        @Override
        public void onStart() {
            publishBinderService(Context.DEMO_SERVICE, mService); // 注册进 ServiceManager
            mService.start();
        }
        @Override
        public void onBootPhase(int phase) {
            // PHASE_BOOT_COMPLETED 等阶段可在此做依赖就绪后的初始化
        }
        public DemoManagerService getService() { return mService; }
    }
    private void start() { /* todo */ }
}
```

> 方式二让服务有标准的启动/阶段回调，贴近 AMS/PMS 等系统服务做法（见第 14 节思考题）。

---

## 5. 步骤三：客户端封装（Manager）

供 system_server 侧或（配合系统 API）应用侧使用，包装 Binder、屏蔽 IPC 细节：

```java
// frameworks/base/core/java/android/app/DemoManager.java
package android.app;

import android.annotation.SystemService;
import android.compat.annotation.UnsupportedAppUsage;
import android.content.Context;
import android.os.IBinder;
import android.os.RemoteException;
import android.os.ServiceManager;
import android.util.Log;
import android.util.Singleton;

@SystemService(Context.DEMO_SERVICE)
public class DemoManager {
    private static final String TAG = "DemoManager";

    /** @hide */
    @UnsupportedAppUsage
    public static IDemoManager getService() {
        return IDemoManagerSingleton.get();
    }

    @UnsupportedAppUsage
    private static final Singleton<IDemoManager> IDemoManagerSingleton =
            new Singleton<IDemoManager>() {
                @Override
                protected IDemoManager create() {
                    final IBinder b = ServiceManager.getService(Context.DEMO_SERVICE);
                    return IDemoManager.Stub.asInterface(b);
                }
            };

    public int getValue() throws RemoteException {
        return getService().getValue();
    }

    public String request(String msg) throws RemoteException {
        return getService().request(msg);
    }

    /** @hide */
    public DemoManager() {}
}
```

---

## 6. 步骤四：注册进 SystemServer

**方式一（SystemServiceManager 模式，推荐）：**

```java
// frameworks/base/services/java/com/android/server/SystemServer.java
private void startOtherServices() {
    ...
    t.traceBegin("StartDemoManagerService");
    try {
        mSystemServiceManager.startService(DemoManagerService.Lifecycle.class);
    } catch (Throwable e) {
        reportWtf("starting DemoManagerService", e);
    }
    t.traceEnd();
}
```

**方式二（直接 addService，最简单）：**

```java
// 若服务没走 Lifecycle，直接：
ServiceManager.addService(Context.DEMO_SERVICE, new DemoManagerService());
```

> 之后 `ServiceManager.addService(Context.WINDOW_SERVICE...)` 同理；`addService` 的 string key 要与 `Context.DEMO_SERVICE` 一致。

---

## 7. 步骤五：SELinux 权限（最容易漏！）

不配 SELinux 会导致：`avc: denied { find } ... service=demo`，system_server 起不来或 App 拿不到服务。

**① `system/sepolicy/private/service.te`**（自定义服务类型声明）

```te
type demo_service,
    app_api_service,
    ephemeral_app_api_service,
    system_server_service,
    service_manager_type;
```

**② `system/sepolicy/private/service_contexts`**（末尾追加一行，把服务名映射到类型）

```
demo    u:object_r:demo_service:s0
```

**③ （若允许第三方 App 调用）`system/sepolicy/private/untrusted_app_all.te`**

```te
allow untrusted_app_all demo_service:service_manager find;
```

> 高版本需要在 `system/sepolicy/prebuilts/api/<版本>.0/private/` 也同步修改（与 `private/` 两份都改）。

---

## 8. 步骤六：Context / 常量接线

**① 在 `Context.java` 定义服务名常量：**

```java
// frameworks/base/core/java/android/content/Context.java
public static final String DEMO_SERVICE = "demo";
```

**② 在 `Context.java` 的 `@StringDef` 里登记（若做系统公开 API）：**

```java
@StringDef(suffix = { "_SERVICE" }, value = {
    POWER_SERVICE,
    WINDOW_SERVICE,
    ...
    DEMO_SERVICE,   // 新增
})
```

**③ 在 `SystemServiceRegistry.java` 的 static 块注册客户端获取逻辑：**

```java
// frameworks/base/core/java/android/app/SystemServiceRegistry.java
static {
    ...
    registerService(Context.DEMO_SERVICE, DemoManager.class,
            new CachedServiceFetcher<DemoManager>() {
                @Override
                public DemoManager createService(ContextImpl ctx) {
                    return new DemoManager();
                }});
}
```

这样 `Context.getSystemService("demo")` 就能拿到 `DemoManager`。

---

## 9. 步骤七：编译与验证

```bash
source build/envsetup.sh
lunch aosp_x86_64-eng

# 更新系统 API（新增了公开 @hide API 时）
make update-api

# 单模块编译（改动集中在 framework / services / sepolicy 时）
make framework services -j$(nproc)
make sepolicy -j$(nproc)

# 整编
make -j$(nproc)

# 启动模拟器
emulator
```

**验证服务是否注册成功：**

```bash
adb shell service check demo          # 期望输出: Service demo: found
adb shell service list | grep demo    # 在列表里能看到
```

**端到端单元调用（transaction code 从 aidl 自动生成，`1`=第一个方法）：**

```bash
# IDemoManager 里 getValue() 是第1个方法 → code 1，无参
adb shell service call demo 1
# request(String) 是第2个 → code 2，带一个 s16 字符串参数
adb shell service call demo 2 s16 "hello"
```

**验证 SELinux 上下文：**

```bash
adb shell ls -lZ /system/bin/servicemanager
```

---

## 10. 使用自定义服务（应用层两种方式）

### 方式一：双亲委托机制（仅调试用）

利用系统 App 的 classloader 委托，直接改包内同名类：

```java
package android.app;
public class DemoManager {
    public String request(String msg) { return null; }
}

// 使用
DemoManager dm = (DemoManager) getSystemService("demo");
String s = dm.request("app msg!");
Log.i("demo", s);
```

### 方式二：自定义 SDK（正式集成给应用）

1. 复制一份正在用的 SDK（如 `android-32`）为 `android-32.car`，`platforms` 与 `sources` 下平台同步复制。
2. 用自己编译出的 `android.jar` 替换 `android-32.car/platforms/.../android.jar`：
   `out/target/common/obj/JAVA_LIBRARIES/android_stubs_current_intermediates/classes-header.jar`
3. 改 `source.properties` 与 `package.xml` 里的 `Platform.Version` / `AndroidVersion.ApiLevel` 等标识（用三位数区分，如 `321`）。
4. 配置源码跳转（`sources` 目录同步改标识）。

---

## 11. 版本差异：12 / 13 / 14（AIDL 化演进）

| 版本 | 关键变化 | 对新增系统服务的影响 |
|------|---------|---------------------|
| 12 | `WindowManagerGlobalLock` 独立；`ActivityTaskManagerService` 拆分 | 服务注册仍走 `SystemServiceRegistry` / `SystemServiceManager` |
| 13 | 系统服务大量 **HIDL→AIDL 化**；composer/连接 HAL 迁移 | 若服务要暴露给 native，优先用 **AIDL** 而非 HIDL 定义 |
| 14 | 主推 **纯 AIDL/Java 服务**；`aidl` 模块支持 `stability` 声明 | 新服务**首选**：AIDL 接口 + Java Stub + `SystemServiceRegistry`；`vintf` 仅当跨分区 |

**推荐：Android 13+ 新服务一律走 AIDL（不再用 HIDL）**；`SystemServiceRegistry` + `CachedServiceFetcher` 是标准接入姿势。

> 旧接口（HIDL 1.x / 2.x）仅保留兼容老 vendor，新功能直接用 AIDL。

---

## 12. 源码位置速查表

| 内容 | 位置 |
|------|------|
| AIDL 接口（系统服务） | `frameworks/base/core/java/android/app/*.aidl` |
| 服务端 Stub | `frameworks/base/services/core/java/com/android/server/*.java` |
| 客户端 Manager | `frameworks/base/core/java/android/app/*Manager.java` |
| 服务名常量 / StringDef | `frameworks/base/core/java/android/content/Context.java` |
| 注册表 static 块 | `frameworks/base/core/java/android/app/SystemServiceRegistry.java` |
| SystemServer 启动入口 | `frameworks/base/services/java/com/android/server/SystemServer.java` |
| SELinux 类型 | `system/sepolicy/private/service.te` |
| SELinux 服务映射 | `system/sepolicy/private/service_contexts` |
| SELinux App 放行 | `system/sepolicy/private/untrusted_app_all.te` |
| AIDL 模块声明 | `frameworks/base/core/Android.bp`（framework-aidl） |

---

## 13. 易踩的坑清单

1. **忘了把 `.aidl` 加进 `framework-aidl` 文件组**（自定义包时）→ 编译报 `IDemoManager` 找不到。
2. **忘了 `service_contexts` 加一行** → `getService("demo")` 返回 null，且 `avc: denied`。
3. **SELinux `private/` 与 `prebuilts/api/` 只改了一处** → 不同 target 上行为不一致。
4. **Android 12+ 用 `ServiceManager.addService(String,..)` 直接加** → 仍可用，但推荐走 `SystemServiceRegistry` 以支持 `getSystemService`。
5. **`@hide` 没加** → 公开 SDK 暴露不该暴露的 API。
6. **服务名 key 太普通（如 `demo`/`custom`）** → 与既有服务冲突，建议加厂商前缀（如 `vendor_demo`）。
7. **AIDL `in/out/inout` 关键字漏写** → 跨进程传引用类型失败。
8. **改了服务没 `make update-api`** → 新 @hide API 未纳入 current API，编译报 api 差异。
9. **服务没注册就调用** → `getService` 返回 null，`Stub.asInterface(null)` 抛异常；先 `service check demo` 确认。

---

## 14. 思考题（生命周期管理）

**问：如何让自定义服务像 AMS 一样被系统执行完整的生命周期管理？**

答：不要 `new XxxService()` 后裸 `addService`，而是：
1. 让服务提供 `public static final class Lifecycle extends SystemService`，构造里 `new` 服务实例；
2. `onStart()` 里 `publishBinderService(...)` 注册 + 做启动初始化；
3. `onBootPhase(int phase)` 里按 `PHASE_WAIT_FOR_DEFAULT_DISPLAY` / `PHASE_BOOT_COMPLETED` 等阶段做依赖就绪后的初始化；
4. SystemServer 里用 `mSystemServiceManager.startService(XxxService.Lifecycle.class)` 启动。

这样服务就纳入系统统一的服务生命周期，可被 `dump`、可被 watchdog 监控、按启动阶段顺序就绪（与 AMS/PMS 一致）。

---

## 附：与现有笔记的对应关系

| 本方案章节 | 整合来源 |
|-----------|---------|
| 步骤一~四、六 | 《Android 12添加系统服务》 |
| 步骤七（SELinux 三文件）、第10节（使用方式） | 《车载系列·自定义系统服务》 |
| 选型、native 桩、编译验证、踩坑 | add_service.md（AOSP 14） |
| 第11节版本差异、第14节生命周期 | 本方案新增整合 |