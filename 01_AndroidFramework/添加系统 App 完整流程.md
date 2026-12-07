# 添加系统 App 完整流程

> 前置：能编译 AOSP、能刷机/跑模拟器（见 `03_AOSP与系统构建/02_编译与构建/`）。
> 本文是一步到位的手把手流程：**建工程 → 配 Android.bp → 挂 Product → 编译 → 刷入/验证 → 加 SELinux 权限**。
> 权威参考：`03_AOSP与系统构建/01_AndroidFrameworkTutorial/2.AOSP上手指南/007.添加系统 App 源码.md`（本文是其提炼版 + 补齐常见坑）。

---

## 一、先想清楚：系统 App 和普通 App 的区别

| 维度 | 普通 App（三方） | 系统 App |
|------|----------------|---------|
| 可调 API | 仅公开 SDK API | 可调 `@hide` 隐藏 API（`platform_apis: true`） |
| 权限级别 | normal / dangerous，需运行时申请 | 可拿 `signature\|privileged` 特许权限 |
| 签名 | 任意 keystore | 必须 `platform` 平台签名 |
| 编译 | Android Studio / Gradle | AOSP 源码内 `mmm` / `m` |
| 装/卸 | 可卸载、可 adb install | 预置进镜像，改不了只能 OTA 或重刷 |
| 保活 | 艰难（进程可被 LMK 杀） | `android:persistent="true"` 被杀自动拉起 |
| 改系统行为 | 受限 | 可写全局设置、调系统服务、访问受保护资源 |

> 关键点：系统 App 的"特权" = **目录 + 平台签名 + 权限白名单 + SELinux 规则** 四者叠加。放对目录但签名不对、或没配 SELinux，都会失败（详见第五节）。

---

## 二、建系统 App 工程（在 AOSP 源码树内）

### 1. 目录结构

系统 App 源码放在 `packages/apps/`（或厂商目录 `vendor/<vendor>/packages/apps/`）。以一个 `FirstSystemApp` 为例：

```
packages/apps/FirstSystemApp/
├── Android.bp              # 构建脚本（新版本推荐）
├── AndroidManifest.xml     # 清单
├── src/com/yuandaima/firstsystemapp/
│   └── MainActivity.java
└── res/                    # 资源（从 Android Studio 工程拷贝）
```

> 快速做法：先在 Android Studio 里建一个空项目 `FirstSystemApp`，把 `res/` 和 `MainActivity.java` 拷进来，再补 `Android.bp` + `AndroidManifest.xml`。代码本身写法与普通 App 无差别。

### 2. AndroidManifest.xml

```xml
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    package="com.yuandaima.firstsystemapp">

    <application
        android:icon="@mipmap/ic_launcher"
        android:label="@string/app_name"
        android:supportsRtl="true"
        android:theme="@style/Theme.FirstSystemApp">
        <activity
            android:name=".MainActivity"
            android:exported="true">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
            </intent-filter>
        </activity>
    </application>
</manifest>
```

### 3. Android.bp（核心，Soong 语法）

```json
android_app {
    name: "FirstSystemApp",

    srcs: ["src/**/*.java"],

    resource_dirs: ["res"],

    manifest: "AndroidManifest.xml",

    // 关键：用平台 API 编译，才能调 @hide API
    platform_apis: true,
    sdk_version: "",

    // 关键：平台签名（系统 App 的必要条件）
    certificate: "platform",

    // 放到 /product 分区（可选，也可用 product_specific / system_ext_specific 等）
    product_specific: true,

    // 依赖库
    static_libs: ["androidx.appcompat_appcompat",
                 "com.google.android.material_material",
                 "androidx-constraintlayout_constraintlayout"],
}
```

**几个必懂的关键字**：

| 配置 | 作用 |
|------|------|
| `platform_apis: true` + `sdk_version: ""` | 用平台 API 而非 SDK 编译，可访问非 SDK/`@hide` 接口。`platform_apis=true` 时 `sdk_version` 必须为空 |
| `certificate: "platform"` | 平台签名。可选值还有 `testkey`（默认，等同普通 apk）、`shared` 等 |
| `product_specific: true` | 产物放 `/product` 分区（Android 10+ 动态分区）。要特权时常用 `privileged` 相关配置 |
| `static_libs` | 依赖的 AndroidX/三方库（prebuilts 里预置的） |

---

## 三、把 App 挂进 Product 并编译

### 1. 在 device.mk / product.mk 里加包

修改对应设备的 `device/<厂商>/<产品>/<产品>.mk`：

```makefile
PRODUCT_PACKAGES += FirstSystemApp
```

### 2. 编译（三种方式）

```bash
source build/envsetup.sh
lunch <你的产品>-eng        # 或 aosp_x86_64-userdebug 等

# ① 只编这个模块（最快，推荐）
mmm packages/apps/FirstSystemApp

# ② 全量
make -j16
```

编译产物在 `out/target/product/<设备>/product/`（因为配了 `product_specific`）下对应的 app 目录。

> 如果想只推 APK 而不重刷整机：`adb root && adb remount` 后把 APK 推到对应分区目录再重启 system_server，但**系统 App 的 SELinux 上下文需要正确标注**，改分区文件后必须 `adb shell restorecon` 或重启（详见第五节）。

---

## 四、运行验证

模拟器：

```bash
# 启动模拟器
emulator
# 打开 app
adb shell am start -n com.yuandaima.firstsystemapp/.MainActivity
```

真机：

```bash
adb root
adb remount
adb push out/target/product/<设备>/product/app/FirstSystemApp/FirstSystemApp.apk /product/app/FirstSystemApp/
adb reboot     # 或重启 system_server 后 restorecon
adb shell am start -n com.yuandaima.firstsystemapp/.MainActivity
```

看日志：

```bash
adb logcat -s FirstSystemApp:* ActivityManager:I
```

---

## 五、SELinux 权限（系统 App 最容易翻车的点）

> 为什么需要？Android 8.0 起 SELinux 默认 enforcing。系统 App 若想访问某个文件、设备节点、属性或系统服务，而策略没放开，**进程会直接崩溃**（`avc: denied` 或 `SecurityException`）。

### 1. 先确认你的 App 落在哪个 SELinux 域

- 普通系统 App（`/system/app`、`/product/app`）→ 通常落 `system_app` 域
- 特权系统 App（`/system/priv-app`）→ `priv_app` 域
- 平台签名 + `android.uid.system` 的 → `system_app`（共享 system uid）

### 2. 手动验证功能，再补规则

开发期先用宽容模式确认功能没问题（**只做验证，不能交付**）：

```bash
adb shell setenforce 0
# 跑一下功能，没问题再补规则
adb shell setenforce 1
```

### 3. 补 SELinux 规则

在 `system/sepolicy/private/`（或设备目录的 sepolicy）下对应的 `.te` 文件追加。以 `system_app` 域为例：

```te
type system_app, domain;
type system_app_exec, exec_type, vendor_file_type, file_type;

# 允许 system_app 调用自定义 Service
binder_call(system_app, my_hal_service)

# 允许访问 /dev/mydev 设备节点
allow system_app my_device:chr_file rw_file_perms;

# 允许读取某属性（示例）
allow system_app my_prop:property_service set;
```

### 4. file_contexts 标注 APK 路径

保证 APK 安装后进程拿到正确的上下文：

```
/system/app/FirstSystemApp(/.*)?     u:object_r:system_app_exec:s0
```

> 若是 `priv-app`，则上下文是 `priv_app_exec`。`restorecon` 会用 file_contexts 恢复正确标注。

### 5. 调试 SELinux

```bash
# 抓 denied 日志
adb logcat -b events | grep -i avc
adb shell dmesg | grep avc
# 常用工具生成 allow 规则
adb shell audit2allow   # 或 extract_avc / sesearch
```

典型报错与解法：

| 现象 | 原因 | 解决 |
|------|------|------|
| 启动崩溃 `SecurityException` | 缺 SELinux 规则 | 在对应 `.te` 追加 allow 规则 |
| 访问设备节点 `avc: denied { open }` | 设备节点未授权 | `allow system_app tty_device:chr_file { open read write };` |
| 写属性被拒 `PROP_ERROR_PERMISSION_DENIED` | 属性未授权 | 加 `allow system_app <prop>:property_service set;` |

---

## 六、特权系统 App（priv-app）的额外步骤

如果要 App 拿到 `signature|privileged` 级别的特许权限（如 `WRITE_SECURE_SETTINGS`、`MODIFY_PHONE_STATE` 等），除了放 `priv-app` 目录，还必须：

1. **放入特权目录**：`/system/priv-app`、`/product/priv-app` 或 `/system_ext/priv-app`
   - 在 Android.bp 中对应 `privileged: true`（system 分区）或 `product_specific: true`（product 分区）等
2. **平台签名**：`certificate: "platform"`
3. **特权权限白名单**：在对应分区的 `etc/permissions/privapp-permissions-*.xml` 声明。例：

   ```xml
   <!-- /system/etc/permissions/privapp-permissions-foo.xml -->
   <permissions>
       <privapp-permissions package="com.example.foo">
           <permission name="android.permission.WRITE_SECURE_SETTINGS"/>
       </privapp-permissions>
   </permissions>
   ```

   > AOSP 自身的白名单在 `frameworks/base/data/etc/privapp-permissions-platform.xml`。漏配 → 特许权限不生效。
4. **SELinux**：特权应用通常落 `priv_app` 域，按第五节补规则。

> 记住公式：**特权 = 正确目录 + 平台签名 + privapp 白名单 + SELinux 规则**，缺一不可。

---

## 七、给系统 App 加依赖库

### 1. 用 AOSP 预置库

先在 prebuilts 里找配置好的 bp：

- **androidx 库**：`prebuilts/sdk/current/androidx/`（如 `androidx.recyclerview_recyclerview`）
- **其他三方库**：`prebuilts/tools/common/m2/`

找到后在 Android.bp 的 `static_libs` 里引用模块名即可。

### 2. 自建 Android 库（源码）

`device/<厂商>/<产品>/` 下建一个 `android_library` 模块，再被 App 依赖：

```json
android_library {
    name: "FirstSystemAndroidLibrary",
    srcs: ["src/**/*.java"],
    resource_dirs: ["res"],
    manifest: "AndroidManifest.xml",
    sdk_version: "current",
    product_specific: true,
    static_libs: ["androidx.appcompat_appcompat"],
    installable: true,
}
```

然后在 App 的 `static_libs` 里加 `"FirstSystemAndroidLibrary"`。

### 3. 引入 aar 包

```bash
liblottie/
├── Android.bp
└── lottie-5.2.0.aar
```

```json
android_library_import {
    name: "lib-lottie",
    aars: ["lottie-5.2.0.aar"],
    sdk_version: "current",
}
```

再在 App 的 `static_libs` 里加 `"lib-lottie"`。

---

## 八、JNI（native 代码）版本差异与坑

- **Android 13 起**：Soong（Android.bp）**完美支持 JNI**，可直接用 `android_app` + `jni_libs`。
- **Android 10/11**：对 JNI 支持有坑，通常用 **Android.mk** 方式：
  - `LOCAL_JNI_SHARED_LIBRARIES := myjnilib`（打包时把 so 打进去）
  - native 模块 `LOCAL_SDK_VERSION := current` 时**不能链接平台库**，报错 `myjnilib (native:ndk:none:none) should not link to libmymath (native:platform)` → 注释掉 `LOCAL_SDK_VERSION` 即可。

示例 JNI 模块（Android.mk）：

```makefile
LOCAL_PATH := $(call my-dir)
include $(CLEAR_VARS)
LOCAL_MODULE_TAGS := optional
LOCAL_MODULE := myjnilib
LOCAL_SRC_FILES := native.cpp
LOCAL_LDLIBS := -llog
LOCAL_NDK_STL_VARIANT := none
LOCAL_SDK_VERSION := current
include $(BUILD_SHARED_LIBRARY)
```

Java 侧加载：

```java
class Native {
    static {
        System.loadLibrary("myjnilib");   // 运行时自动补 lib 前缀
    }
    static native int add(int a, int b);
}
```

---

## 九、常见坑速查

| 现象 | 原因 | 解决 |
|------|------|------|
| 编译报 `requires libraries that are not visible to the system` | 未平台签名 / 未链 framework | `certificate: "platform"` + `platform_apis: true` |
| 调 `@hide` API 报找不到 | 普通 SDK 看不到隐藏 API | 改用 `platform_apis: true` 并在源码内全编 |
| 启动崩溃 `SecurityException` | 缺 SELinux 规则 | 补对应 `.te` 的 allow |
| 特许权限不生效 | 不在 priv-app / 未配 privapp 白名单 | 放对目录 + 平台签名 + 白名单 |
| App 不出现 Launcher | `category.LAUNCHER` 没写 | 检查 intent-filter |
| `persistent=true` 但被杀不拉起 | 没 `coreApp` 或被 LMK 杀 | 检查 `coreApp` 与 `oom_adj` |
| 改了 APK 推上去没生效 | SELinux 上下文没恢复 | `adb shell restorecon` 或重启 |
| 属性写不进去 `PROP_ERROR_PERMISSION_DENIED` | 属性未在 SELinux 授权 | 补 property_service 规则 |

---

## 十、关联笔记导航

| 主题 | 笔记 |
|------|------|
| 系统 App 与普通 App 区别 | 本笔记第一部分、`framework实战/Android_Framework_实战开发指南.md` |
| AOSP 完整版教程 | `03_AOSP与系统构建/01_AndroidFrameworkTutorial/2.AOSP上手指南/007.添加系统 App 源码.md` |
| 编译/刷机总流程 | `03_AOSP与系统构建/02_编译与构建/build/AOSP自编译+Pixel刷机_A14_userdebug.md` |
| SELinux 通用排查 | `framework实战/selinux.md`、`framework实战/SELinux 进阶：init 加载机制与改 Framework 排查实践.md` |
| 用 Android Studio 开发系统 App | `framework实战/用Android Studio开发系统App---搭建开发环境.md` |
| 新增系统服务（配合使用） | `framework实战/AOSP新增系统服务完整方案.md` |
