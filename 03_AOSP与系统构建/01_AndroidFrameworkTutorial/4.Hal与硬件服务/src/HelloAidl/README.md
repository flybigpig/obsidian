# HelloAidl —— AIDL HAL 示例（含 SELinux 权限配置）

本示例仿照同目录 `HelloHidl_Bindered`，演示在 AOSP 中添加一个 **AIDL HAL**（替代传统 HIDL），并完整给出 SELinux 权限配置。`hello` 字符设备驱动与 HIDL 示例共用。

## 目录结构

```
HelloAidl/
├── jelly/hardware/interfaces/          # AIDL HAL 源码树（对应 vendor/jelly/hardware/interfaces）
│   ├── Android.bp                      # soong 包根 + aidl_interface
│   └── jelly/hardware/hello_aidl/
│       ├── IHello.aidl                 # 接口定义（包名匹配目录路径）
│       ├── default/                    # 服务实现
│       │   ├── Android.bp
│       │   ├── service.cpp             # 服务入口（vndbinder 注册）
│       │   ├── Hello.h / Hello.cpp     # 实现类（BnHello）
│       │   ├── jelly.hardware.hello_aidl-service.rc    # init 脚本
│       │   ├── jelly.hardware.hello_aidl-service.xml   # VINTF 声明 (format="aidl")
│       │   └── test/
│       │       ├── Android.bp
│       │       └── hello_aidl_test.cpp # 客户端测试
└── sepolicy/                           # SELinux 配置
    ├── device.te                       # /dev/hello 节点类型
    ├── file_contexts                   # 文件/设备/可执行文件标签
    ├── hello_aidl.te                   # 服务域
    ├── hello_aidl_test.te              # 客户端域
    ├── vndservice.te                   # vndservice 类型
    └── vndservice_contexts             # vndservicemanager 注册名上下文
```

## 在 AOSP 源码树中的位置

```
vendor/jelly/hardware/interfaces/          ← HelloAidl/jelly/hardware/interfaces
vendor/jelly/sepolicy/                     ← HelloAidl/sepolicy
```

`BoardConfig.mk` 需声明：

```makefile
BOARD_SEPOLICY_DIRS += vendor/jelly/sepolicy
```

## AIDL HAL 与 HIDL 的关键差异

| 项 | HIDL | AIDL |
|---|---|---|
| 接口文件 | `.hal` | `.aidl` |
| 版本 | `@1.0` 后缀 | `aidl_interface versions_with_info` |
| 服务注册 | `registerAsService()` / **hwbinder** | `AServiceManager_addService` / **vndbinder** |
| 返回 | `Return<T>` / `_cb` 回调 | 返回值 + out 参数 / ScopedAStatus |
| 服务名 | `pkg@ver::Iface` | `pkg.Iface/default` |

## SELinux 配置要点

AIDL HAL 与 HIDL 在 SELinux 上最核心的差异是 **binder 类型**：

- **HIDL** 服务走 **hwbinder**，在 hwservicemanager 注册 → `hwbinder_use()` + `add_hwservice()` + `hwservice_contexts`。
- **AIDL** 服务走 **vndbinder**（vendor 的普通 binder），在 vndservicemanager 注册 → `vndbinder_use()` + `vndservice` 类型 + `vndservice_contexts`。

本示例 sepolicy 覆盖三层：

1. **服务域 `hello_aidl`**（`hello_aidl.te`）：`vndbinder_use` 注册/通信；`allow hello_aidl hello_aidl_dev_t:chr_file rw_file_perms` 读写驱动。
2. **驱动节点 `hello_aidl_dev_t`**（`device.te` + `file_contexts`）：`/dev/hello` 打专属标签。
3. **客户端域 `hello_aidl_test`**（`hello_aidl_test.te`）：`domain_auto_trans(shell,...)` 进入，`vndbinder_use` + `allow ... hello_aidl_vndservice:vndservice_manager find`。

## 常见 AVC 拒绝及对应修复

```bash
# 1. 客户端找不到服务（vndservicemanager 拒绝 find）
avc: denied { find } scontext=hello_aidl_test tcontext=hello_aidl_vndservice tclass=vndservice_manager
allow hello_aidl_test hello_aidl_vndservice:vndservice_manager find;

# 2. 服务打不开驱动节点（缺标签 / 缺权限）
avc: denied { open } scontext=hello_aidl tcontext=hello_aidl_dev_t tclass=chr_file
# 修复：file_contexts 已写 /dev/hello -> hello_aidl_dev_t
allow hello_aidl hello_aidl_dev_t:chr_file rw_file_perms;

# 3. 服务域没开 vndbinder
avc: denied { call } tclass=binder
vndbinder_use(hello_aidl);

# 4. 服务名未在 vndservice_contexts 命中（注册时 AVC，domain 不生效）
# 确认服务名是 jelly.hardware.hello_aidl.IHello/default，与 vndservice_contexts 一致
```

## 编译与验证

```bash
source build/envsetup.sh && lunch <target>
m jelly.hardware.hello_aidl                    # 生成接口
m jelly.hardware.hello_aidl-service hello_aidl_test
m                                              # 或整体编译

adb shell getenforce                  # Enforcing
adb shell ls -Z /dev/hello            # u:object_r:hello_aidl_dev_t:s0
adb shell hello_aidl_test             # 期望读到服务返回
adb shell dmesg | grep avc            # 确认无新 AVC
```
