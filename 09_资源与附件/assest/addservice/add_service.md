> **结论前置**：本文给出 Android Framework 添加系统服务的**唯一推荐路线**——纯 AIDL Java 服务（framework AIDL + Manager + services.jar Stub + SystemServer 注册 + SELinux 三件套）。旧版本草案中的 `SystemServer.smali 补丁`、`core/java/android/server/custom/` 下的 Stub、`HIDL + native` 混写、以及"改 Android.bp 导出 AIDL"均为错误，已全部修正。
>
> **版本基线**：AOSP 14 整树（`frameworks/base/services/core/java/...`）；本机 AOSP15/17 单仓实测路径剥离了 core 层（`services/java/...`），机制一致，按实际树调整前缀。

# Android Framework 添加系统服务完整实例

以添加 `MyCustomService`（读写 string 状态，提供 Binder 调用）为例，演示完整链路。

## 0. 先选路线

| 路线 | 适用场景 | 本文是否采用 |
|---|---|---|
| **A. 纯 AIDL Java 服务** | 逻辑在 Java 层，无 HAL/驱动依赖 | ✅ 采用 |
| B. AIDL HAL（`hardware/interfaces/.../aidl/` + `aidl_interface` + rc + VINTF） | vendor 实现、独立进程、跨版本稳定接口 | ❌ 另一套架构 |
| C. HIDL + native | 老项目兼容（Android 8–12 时代） | ❌ 不与 A 混用 |
| D. 反编译 smali 补丁 | 只有固件、无源码 | ❌ 与源码编译互斥 |

## 1. 服务整体架构

```mermaid
flowchart TB
    App["App 客户端<br/>getSystemService(Context.MY_CUSTOM_SERVICE)"] --> SSR["SystemServiceRegistry<br/>CachedServiceFetcher"]
    SSR --> SM["ServiceManager<br/>getService('custom')"]
    SM --> SVC["MyCustomService extends Stub<br/>system_server 进程 / services.jar"]
    SVC -.可选 JNI.-> Native["native 实现<br/>core/jni/... (非 HIDL)"]
```

关键点：`com.android.server.SystemServer` 由 `systemServerClasspath` 指定的 PathClassLoader 加载（AOSP15 实测 `ZygoteInit.java:632/671/738/442/509/513/488` → `SystemServer.java:660 main`），指向 **services.jar**，不是 framework.jar。因此 Stub 实现必须放 services.jar 侧。

## 2. 目录结构（修复后）

```
frameworks/base/
├── core/
│   ├── java/android/custom/                    [新增]
│   │   ├── IMyCustomService.aidl               # AIDL 接口
│   │   └── MyCustomManager.java                # 客户端 Manager
│   ├── java/android/content/Context.java       [改] + MY_CUSTOM_SERVICE 常量
│   └── java/android/app/SystemServiceRegistry.java [改] + registerService()
│
├── services/core/java/com/android/server/
│   ├── SystemServer.java                       [改] + startCustomService()
│   └── custom/MyCustomService.java             [新增] Stub 实现
│
├── Android.bp                                  [不改]
└── services/core/Android.bp                    [不改]

system/sepolicy/                                [新增]
├── private/service_contexts
├── public/service.te
└── private/system_server.te
```

**两个 Android.bp 都不用改**（实测）：
- 根 `Android.bp:185-188`：`framework` 模块 `aidl.export_include_dirs` 含 `core/java`，该目录下 AIDL 自动发现并编译。
- `services/core/Android.bp:21-24`：`services.core-sources` 为 `srcs: ["java/**/*.java"]`，新服务 Java 文件自动收编。

## 3. 定义 AIDL 接口

**`frameworks/base/core/java/android/custom/IMyCustomService.aidl`**

```java
package android.custom;

/** {@hide} */
interface IMyCustomService {
    /** 写一个 key/value */
    int setValue(String key, String value);
    /** 读一个 key，不存在返回 null */
    String getValue(String key);
    /** 列出所有 key */
    String[] listKeys();
}
```

`IMyCustomService.Stub`（服务端）与 `Proxy`（客户端）由 AIDL 编译器自动生成，不要手写。

## 4. 服务端 Stub 实现

**`frameworks/base/services/core/java/com/android/server/custom/MyCustomService.java`**

```java
package com.android.server.custom;

import android.custom.IMyCustomService;
import android.os.RemoteException;
import android.util.Log;

import java.util.HashMap;
import java.util.Map;

/** {@hide} */
public final class MyCustomService extends IMyCustomService.Stub {
    private static final String TAG = "MyCustomService";
    private final Map<String, String> mStore = new HashMap<>();

    public MyCustomService() {
        Log.d(TAG, "MyCustomService created");
    }

    @Override
    public int setValue(String key, String value) throws RemoteException {
        if (key == null) return -1;
        mStore.put(key, value);
        return 0;
    }

    @Override
    public String getValue(String key) throws RemoteException {
        return mStore.get(key);
    }

    @Override
    public String[] listKeys() throws RemoteException {
        return mStore.keySet().toArray(new String[0]);
    }
}
```

> 若服务要限制调用方，在 `onTransact()` 或业务方法内 `enforceCallingOrSelfPermission()`；不要依赖 `ServiceManager.addService` 本身做权限控制。

## 5. 注册到 system_server

### 5.1 Context 常量

**`frameworks/base/core/java/android/content/Context.java`**

```java
public static final String MY_CUSTOM_SERVICE = "custom";
```

### 5.2 SystemServer 启动

**`frameworks/base/services/core/java/com/android/server/SystemServer.java`** — 在 `startOtherServices()` 内：

```java
import android.content.Context;
import android.os.ServiceManager;
import com.android.server.custom.MyCustomService;

private void startCustomService() {
    try {
        ServiceManager.addService(Context.MY_CUSTOM_SERVICE,
                new MyCustomService(mSystemContext));
    } catch (Throwable e) {
        reportWtf("starting MyCustomService", e);
    }
}
```

并在 `startOtherServices()` 主体中调用 `startCustomService();`。若服务依赖 AMS/PMS，注意 `startBootstrapServices()`（AOSP15 实测 1064 行）与 `startOtherServices()`（1440 行）的启动顺序。

### 5.3 SystemServiceRegistry 客户端入口

**`frameworks/base/core/java/android/app/SystemServiceRegistry.java`** — 在 `static { ... }` 块内追加：

```java
import android.custom.MyCustomManager;
import android.os.ServiceManager;

registerService(Context.MY_CUSTOM_SERVICE, MyCustomManager.class,
    new CachedServiceFetcher<MyCustomManager>() {
        @Override
        public MyCustomManager createService(ContextImpl ctx) {
            IBinder b = ServiceManager.getService(Context.MY_CUSTOM_SERVICE);
            return new MyCustomManager(IMyCustomService.Stub.asInterface(b));
        }
    });
```

> 注意签名是 `createService(ContextImpl ctx)`，不是 `createService(int impl)`；注册的是 Manager 类，不是 AIDL 接口类。

### 5.4 客户端 Manager

**`frameworks/base/core/java/android/custom/MyCustomManager.java`**

```java
package android.custom;

import android.os.RemoteException;
import android.util.Log;

/** {@hide} */
public final class MyCustomManager {
    private static final String TAG = "MyCustomManager";
    private final IMyCustomService mService;

    public MyCustomManager(IMyCustomService service) {
        mService = service;
    }

    public int setValue(String k, String v) {
        try { return mService.setValue(k, v); }
        catch (RemoteException e) { Log.e(TAG, "setValue failed", e); return -1; }
    }

    public String getValue(String k) {
        try { return mService.getValue(k); }
        catch (RemoteException e) { Log.e(TAG, "getValue failed", e); return null; }
    }

    public String[] listKeys() {
        try { return mService.listKeys(); }
        catch (RemoteException e) { Log.e(TAG, "listKeys failed", e); return null; }
    }
}
```

## 6. SELinux 策略（必加，否则服务注册/查询失败）

| 文件 | 内容 |
|---|---|
| `system/sepolicy/private/service_contexts` | `custom u:object_r:custom_service:s0` |
| `system/sepolicy/public/service.te` | `type custom_service, service_manager_type;` |
| `system/sepolicy/private/system_server.te` | `allow system_server custom_service:service_manager add;`（多数平台由通用宏覆盖，实测确认） |
| 客户端 domain `.te` | `allow <client_domain> custom_service:service_manager find;` + `binder_call` 规则 |

> 旧笔记写的 `system/sepolicy/service.te` / `service_contexts` 是扁平路径，Android 8+ 真实布局在 `private/` 与 `public/` 下。漏配的典型症状：`getService("custom")` 返回 null，logcat 出现 `avc: denied { find } for service=custom`。

## 7. 客户端调用与验证

```java
MyCustomManager mgr = (MyCustomManager) getSystemService(Context.MY_CUSTOM_SERVICE);
mgr.setValue("hello", "world");
String v = mgr.getValue("hello");
```

```bash
adb shell service check custom          # Service custom: found
adb shell service list | grep custom
adb shell dumpsys -l | grep custom
adb shell service call custom 1 s16 "key" s16 "value"   # 1 = setValue
adb shell service call custom 2 s16 "key"                # 2 = getValue
adb logcat | grep -i avc                                 # 排查 SELinux
```

## 8.（可选）native / JNI 桩

若业务逻辑要下沉 native，**走 JNI，不是 HIDL**：

**`frameworks/base/core/jni/android_custom_NativeBridge.cpp`**

```cpp
#include <jni.h>
#include <android-base/logging.h>

static void nativeInit(JNIEnv* env, jobject) {
    LOG(INFO) << "MyCustom native init";
}

static const JNINativeMethod kMethods[] = {
    { "nativeInit", "()V", (void*)nativeInit },
};

extern "C" JNIEXPORT jint JNI_OnLoad(JavaVM* vm, void*) {
    JNIEnv* env;
    if (vm->GetEnv(reinterpret_cast<void**>(&env), JNI_VERSION_1_6) != JNI_OK) return -1;
    jclass cls = env->FindClass("android/custom/NativeBridge");
    if (!cls) return -1;
    if (env->RegisterNatives(cls, kMethods,
            sizeof(kMethods) / sizeof(kMethods[0])) < 0) return -1;
    return JNI_VERSION_1_6;
}
```

把 cpp 加入 `frameworks/base/core/jni/Android.bp`，并在 `firstboot/native_loader.cpp` 注册 `JNI_OnLoad`。若确实需要跨进程 HAL，改用路线 B（AIDL HAL），不要在本服务里混 HIDL。

## 9. 编译

```bash
source build/envsetup.sh
lunch aosp_x86_64-eng

make framework services -j$(nproc)     # AIDL + framework + services.jar
make sepolicy -j$(nproc)              # SELinux 策略
make update-api                       # 新增 Context 常量 / 公开 Manager，必须更新
make -j$(nproc)
```

`make update-api` 不可省：新增了 `Context` 常量与公开类，否则 `checkapi` 失败。

## 10. 关键点小结

| 步骤 | 关键文件 | 作用 |
|---|---|---|
| AIDL 定义 | `core/java/android/custom/IMyCustomService.aidl` | 自动生成 Binder Proxy/Stub |
| Stub 实现 | `services/core/java/com/android/server/custom/MyCustomService.java` | 继承 Stub，业务逻辑 |
| 注册 | `SystemServer.java` 的 `startOtherServices()` | 服务运行在 system_server 进程 |
| 客户端入口 | `Context.java` + `SystemServiceRegistry.java` | `getSystemService()` 获取 Manager |
| SELinux | `private/service_contexts` + `public/service.te` | 服务注册与查询授权 |
| API 更新 | `make update-api` | 同步 `api/current.txt` |
| 验证 | `service list` / `service call` / `avc` 日志 | 端到端跑通 |

## 11. 易踩的坑

1. **Stub 放错 jar**：放 `core/java/android/server/` 会进 framework.jar（bootclasspath），拿不到 services 层依赖；必须在 `services/core/java/com/android/server/`。
2. **smali 与源码混用**：源码能编就不要碰 smali，两者并存时生效的是编译产物，smali 是死文件。
3. **以为要改 Android.bp**：`aidl.export_include_dirs` 与 `services.core-sources` 的 glob 已覆盖，无需改（AOSP15 实测）。
4. **SystemServiceRegistry 签名错**：`createService(ContextImpl ctx)`，不是 `createService(int impl)`；注册 Manager 类而非 AIDL 接口类。
5. **SELinux 路径错**：Android 8+ 是 `private/service_contexts` + `public/service.te`，不是扁平的 `system/sepolicy/service.te`。
6. **漏 `make update-api`**：`checkapi` 失败。
7. **`@hide` 处理**：内部接口加 `/** {@hide} */`，避免误暴露到 SDK。
8. **服务名冲突**：`custom` 太通用，量产建议 `vendor_custom` / `mycompany_custom`。
9. **AIDL 方向符**：跨进程传引用类型时 `in/out/inout` 必须显式声明。

---

> 相关整合笔记：`01_AndroidFramework/08_源码与实战/framework实战/AOSP新增系统服务完整方案.md`。
> 目录方案审查（含真实源码行号）：工作区 `AOSP添加系统服务_目录方案审查.md`。
