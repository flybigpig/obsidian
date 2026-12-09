---
tags:
  - AOSP
  - SELinux
  - 权限配置
  - sepolicy
created: 2026-12-07
---

# AOSP SELinux 权限配置指导

AOSP 的 SELinux 和服务器版差异很大：**策略是源码的一部分，靠编译进镜像，不是运行时 `semanage`**。改权限 = 改源码 + 重编 sepolicy + 刷机。

## 一、目录结构（Android 10+ / AOSP）

```
system/sepolicy/                # 平台策略（只读，vendor 不应改）
├── public/                     # public 类型：vendor 可引用
├── private/                    # private 类型：仅 system 内可见
├── vendor/                     # vendor 可用的类型（对应 VNDK 稳定接口）
├── prebuilts/api/<ver>/        # 历史 API 快照（做兼容性校验）
├── Android.bp
└── README.md

device/<vendor>/<board>/sepolicy/          # 板级定制（放你的策略）
├── file_contexts
├── genfs_contexts
├── property_contexts
├── service_contexts
├── vendor/ 或 直接 *.te
└── BoardConfig.mk 里: BOARD_SEPOLICY_DIRS += device/xxx/sepolicy
```

> Android 5.0 之前是 `external/sepolicy`；后续逐步迁移，新项目一律放在 `device/<vendor>/<board>/sepolicy`。

## 二、开发流程：从 AVC 拒绝到策略

### 1. 抓 AVC 日志

```bash
adb shell dmesg | grep avc
adb shell logcat -b all | grep avc
adb pull /sys/fs/selinux/policy       # 拉取二进制策略
```

典型 AVC：

```
avc: denied { write } for pid=1234 comm="myapp" name="foo"
  dev="mmcblk0p5" ino=1234
  scontext=u:r:myapp_domain:s0              ← 主体（进程的域）
  tcontext=u:object_r:system_data_file:s0   ← 客体（文件类型）
  tclass=file permissive=0
```

**读法**：`scontext`（谁）对 `tcontext`（对什么）需要 `tclass`（什么对象）的 `perm`（哪些权限）。

### 2. 在 AOSP 源码里搜索关键词

```bash
# 1. 找域定义
grep -rn "myapp" system/sepolicy/ device/*/sepolicy/

# 2. 找类型定义
grep -rn "system_data_file" system/sepolicy/

# 3. 用 seinfo 查某类型的属性
seinfo --all -t system_data_file --policy out/.../system/etc/selinux/plat_sepolicy.cil
```

### 3. 添加策略（.te 文件）

假设你的服务 `myapp` 需要写 `/data/system/foo.db`：

```te
# device/vendor/board/sepolicy/myapp.te

type myapp, domain;
type myapp_exec, exec_type, vendor_file_type, file_type;
init_daemon_domain(myapp)

# 允许写 system_data_file 的 file
allow myapp system_data_file:file { read write open getattr };
# 需要打开父目录
allow myapp system_data_file:dir { search };
```

常用宏（refpolicy / Android 都有）：

| 宏 | 作用 |
|---|---|
| `init_daemon_domain(x)` | 注册 init 拉起的服务域 |
| `type x, domain;` | 定义域 |
| `typeattribute x, mlstrustedsubject;` | 信任主体 |
| `allow a b:dir { search }` | 搜索目录（进目录必需） |

### 4. 注册服务 / 属性 / 文件标签

**service_contexts**（让 init 知道这是服务）：

```
myapp                                             u:object_r:myapp_service:s0
```

或 Android 12+ 在 `.te` 里声明：`type myapp_service, service_manager_type;`

**property_contexts**（如果服务读写属性）：

```
persist.sys.myapp.                        u:object_r:myapp_prop:s0 exact string
```

**file_contexts**（如果你的文件要自己专属类型）：

```
/data/system/myapp(/.*)?        u:object_r:myapp_data_file:s0
/dev/myapp                      u:object_r:myapp_device:s0
```

### 5. 编译

```bash
source build/envsetup.sh
lunch <target>

# 只编 sepolicy（快）
m sepolicy

# 完整编译
m -j$(nproc)

# 产物
out/target/product/<dev>/system/etc/selinux/plat_sepolicy.cil
out/target/product/<dev>/vendor/etc/selinux/vendor_sepolicy.cil
```

> 若遇到 **neverallow** 报错，编译直接失败。这是 AOSP 故意的：平台策略禁止越权。解决办法：把规则改成只作用于 vendor 域或 vendor 类型，或申请新的 vendor 类型；直接改平台策略一般不推荐。

### 6. 验证

```bash
adb shell getenforce                     # 期望 Enforcing
adb shell getprop ro.boot.selinux
adb shell dmesg | grep -i "avc.*myapp"
```

编译期兼容性检查：`system/sepolicy/prebuilts/api/` 下的快照会做向前兼容校验。

## 三、无源码场景：设备已经出厂

如果手上是成品设备（无源码、刷不了），只能：

```bash
adb root
adb remount
setenforce 0    # 临时禁用（多数 Android 需要 ro.debuggable 才能 setenforce）
```

Android **不允许** `semanage` / `semodule` 运行时修改策略 —— 策略是编译期产物。想在成品设备上改权限，基本只能靠修改 boot.img / vendor 分区后刷机。

## 四、常见坑

1. **`neverallow` 跨版本编译失败** —— AOSP 用 `prebuilts/api/` 快照做向前兼容，规则若违反旧快照的 neverallow 也会报错，需看清 `Neverallow check failed at ... on system/sepolicy/prebuilts/api/...`。
2. **类型定义位置** —— `type x` 必须定义在 `public/`（vendor 可见）或 `vendor/`；定义在 `private/` 的 vendor 策略无法引用。
3. **service 类型声明方式** —— Android 12 起不再走 `service_contexts` 文本，而是 `.te` 里 `type myapp_service, service_manager_type;`。注意版本差异。
4. **`permissive` 调试** —— 临时用 `permissive myapp;` 或 `setenforce 0` 收集全量 AVC，再逐个收窄；**上线必须 Enforcing**。
5. **SELinux 与 `init.rc` 联动** —— 服务必须有 `init_daemon_domain`，否则 init 拉不起来。
6. **`file_contexts` 只对 `restorecon` 可见** —— 文件类型由 `file_contexts` 决定；新增自己类型必须同时写 file_contexts 并在镜像里 `restorecon -R`。

## 五、常用命令速查

```bash
# 查类型定义位置
grep -rn "^\s*type myapp" system/sepolicy/ device/*/sepolicy/

# seinfo 查策略
seinfo --all -t system_data_file out/.../plat_sepolicy.cil
seinfo --all -c file

# 检查属性
sesearch --all -t myapp_prop out/.../plat_sepolicy.cil

# 验证 neverallow
m sepolicy

# 运行时查拒绝（debug 版）
adb shell dmesg | grep avc
adb shell cat /sys/fs/selinux/checkreqprot
```

## 六、参考

- [Red Hat: Creating and enforcing an SELinux policy for a custom application](https://docs.redhat.com/zh-cn/documentation/red_hat_enterprise_linux/10/html/using_selinux/creating-and-enforcing-an-selinux-policy-for-a-custom-application)
- [Gentoo Wiki: Creating your own policy module file](https://wiki.gentoo.org/wiki/SELinux/Tutorials/Creating_your_own_policy_module_file)
- [openSUSE: WritingPolicy](https://en.opensuse.org/Portal:SELinux/WritingPolicy)
