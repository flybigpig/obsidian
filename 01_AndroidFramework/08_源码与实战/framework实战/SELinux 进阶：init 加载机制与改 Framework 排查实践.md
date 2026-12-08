# SELinux 进阶：init 加载机制与改 Framework 排查实践

> 定位：本笔记是 SELinux 的**机制 + 实践**篇，衔接库内已有笔记——
> - 入门概念/DAC/MAC/上下文：`08_源码与实战/framework实战/SELinux for Android的基本知识和实战_...CSDN博客.md`
> - avc 万能公式/audit2allow：`08_源码与实战/framework实战/selinux.md`
> - SEAndroid 框架总览：`01_启动流程/init/Android10 Framework—Init进程-5.SEAndroid机制权限控制介绍...掘金.md`
> - type/attribute/allow 语法：`03_AOSP与系统构建/01_AndroidFrameworkTutorial/2.AOSP上手指南/009.SeAndroid 使用入门.md`
>
> 本笔记回答两件事：**① Android 启动时 SELinux policy 怎么被加载（init 源码实测）② 改 Framework 时 SELinux 卡你怎么办（完整排查闭环）**。
> 源码依据：本机 aosps checkout（`platform_system_core/systemcore/init/selinux.cpp`，818 行）。⚠️ `system/sepolicy`（策略源文件）不在本 checkout（aosps 仅 4 个仓库），但 init 加载逻辑完整可考。

---

## 一、启动时序：SELinux policy 如何进入内核

### 1.1 一句话流程

```
kernel 启动（init 在 kernel domain）
   → init first stage 调 SetupSelinux()
   → 从分区读 policy（precompiled 或 secilc 现场编译）
   → security_load_policy() 装入内核
   → 设置 enforcing/permissive
   → restorecon /system/bin/init（打好标签）
   → execv 重新执行 init（second_stage，进入 init domain）
```

### 1.2 代码走读（selinux.cpp 实测行号）

**入口 `SetupSelinux(char** argv)` — selinux.cpp:762**：

```cpp
int SetupSelinux(char** argv) {
    SelinuxSetupKernelLogging();          // 日志走 kmsg（:772）
    if (IsMicrodroid()) {
        LoadSelinuxPolicyMicrodroid();    // 虚拟化场景，直接读预编译 policy（:776）
    } else {
        LoadSelinuxPolicyAndroid();       // 真机路径（:778）
    }
    SelinuxSetEnforcement();              // 设置 enforce/permissive（:781）
    // ...
    selinux_android_restorecon("/system/bin/init", 0);   // 给 init 打标签（:796）
    // ...
    execv("/system/bin/init", {path, "second_stage"});   // 重新 exec 进入 init domain（:806-808）
}
```

**真机加载 `LoadSelinuxPolicyAndroid()` — selinux.cpp:678**（注释里讲了 5 步，与 snapuserd 协同）：

1. `MountMissingSystemPartitions()` — 先确保动态分区可读。
2. `ReadPolicy(&policy)` — **在 snapuserd 还在运行时**读 policy（否则 OTA 后读不了 /system）。
3. `SnapuserdSelinuxHelper::CreateIfNeeded()` → `StartTransition()` — 杀掉旧 snapuserd，避免审计噪音；此后不能再读 /system。
4. `LoadSelinuxPolicy(policy)` — 真正加载。
5. `FinishTransition()` — 重新拉起 snapuserd，再开 enforcing 继续启动。

**加载内核 `LoadSelinuxPolicy()` — selinux.cpp:634**：

```cpp
static void LoadSelinuxPolicy(std::string& policy) {
    set_selinuxmnt("/sys/fs/selinux");                    // 挂载点
    if (security_load_policy(policy.data(), policy.size()) < 0) {
        PLOG(FATAL) << "SELinux:  Could not load policy"; // 失败直接 panic
    }
}
```

**enforce/permissive 决定 `SelinuxSetEnforcement()` — selinux.cpp:425**：

```cpp
void SelinuxSetEnforcement() {
    bool kernel_enforcing = (security_getenforce() == 1);   // 内核当前状态
    bool is_enforcing = IsEnforcing();                      // 期望状态
    if (kernel_enforcing != is_enforcing) {
        security_setenforce(is_enforcing);                  // 不一致则切换
    }
}
```

而期望状态来自 `IsEnforcing()`（:111）+ `StatusFromProperty()`（:100）：

```cpp
EnforcingStatus StatusFromProperty() {
    // kernel cmdline 或 bootconfig 的 androidboot.selinux=permissive
    if (GetKernelCmdline("androidboot.selinux", &value) && value == "permissive") return PERMISSIVE;
    if (GetBootconfig("androidboot.selinux", &value) && value == "permissive") return PERMISSIVE;
    return ENFORCING;
}
bool IsEnforcing() {
    if (ALLOW_PERMISSIVE_SELINUX) return StatusFromProperty() == ENFORCING;
    return true;    // 非 userdebug 编译永远 enforcing
}
```

> **关键结论（开发必知）**：`ALLOW_PERMISSIVE_SELINUX` 只有 **userdebug/eng** 编译才为 true。user 版固件即使 `setenforce 0` 也会被强制拉回 enforcing（`adb shell setenforce 0` 会失败）。这就是《改 Framework 实践》里强调**编译 userdebug** 的原因之一。

**restorecon `SelinuxRestoreContext()` — selinux.cpp:467**：对 `/dev`、`/dev/console`、`/dev/kmsg`、`/dev/socket`、`/dev/block`（RECURSE）、`/dev/dm-user`、`/apex`、`/linkerconfig` 等逐一 `selinux_android_restorecon()`，在 policy 加载后给早先创建的文件补打标签——**文件 xattr 里的标签可能过期，restorecon 按 file_contexts 重新校正**。

### 1.3 policy 的两种形态（selinux.cpp 头部注释，行 24-50）

- **monolithic**：旧式非 Treble 设备，单文件 `/sepolicy` 直接加载。
- **split（Treble）**：平台部分 `/system/etc/selinux` + 厂商部分 `/vendor/etc/selinux` 分开编译，保证 system 与 vendor 可独立升级。
  - 优先加载 `/vendor/etc/selinux/precompiled_sepolicy`（或 `/odm/...`），条件：附带的 sha256 与 /system、/system_ext、/product 上当前 policy 各部分的 hash **全部匹配**。
  - 不匹配（某分区升级不同步）→ 用 /system 里的编译器 **secilc** 现场编译再加载（`OpenSplitPolicy()`，selinux.cpp:226）。

---

## 二、改 Framework 的 SELinux 排查闭环

### 2.1 现象 → 定位（30 秒内锁定）

```bash
# 抓 avc 拒绝（logcat 与 dmesg 都看）
adb logcat -b events -d | grep -i avc
adb shell dmesg | grep avc
# 当前模式确认
adb shell getenforce          # Enforcing / Permissive
```

典型拒绝行：

```
avc: denied { write } for pid=7201 comm="system_server" name="my_dev"
     dev="tmpfs" ino=10322
     scontext=u:r:system_server:s0
     tcontext=u:object_r:mydev_device:s0
     tclass=chr_file permissive=0
```

| 字段 | 含义 | 对应 allow 语句 |
|------|------|----------------|
| `{ write }` | 缺的权限（属 tclass 组） | `{ write }` |
| `scontext` | **主体**（谁在访问）→ 源 domain | `allow <scontext类型>` |
| `tcontext` | **客体**（访问谁）→ 目标类型 | `<tcontext类型>:<tclass>` |
| `tclass` | 客体类别（file/chr_file/dir/property_type/binder 等） | `:<tclass> { write }` |
| `permissive=0` | 当前 enforcing（1 表示 permissive 下记录，未实际拦截） | — |

### 2.2 万能公式（引用 selinux.md，此处给标准形态）

```
allow <源类型> <目标类型>:<tclass> { 权限... };
# 加到 <源类型>.te，路径：system/sepolicy/{public|private}/ 或 vendor 自定义 BOARD_SEPOLICY_DIRS
```

例：`avc: denied { open } ... scontext=u:r:system_app:s0 tcontext=u:object_r:tty_device:s0 tclass=chr_file`
→ 在 `system_app.te` 加 `allow system_app tty_device:chr_file { open read write };`

### 2.3 改 Framework 的三类典型场景

**场景 A：新增系统服务（最常踩）**
- 现象：App/服务 `bind`/`addService` 被拒，或 SystemServer 里注册成功但客户端找不到。
- 原因：binder 服务要打标签。`service_contexts` 管 **servicemanager（binder）**，`hwservice_contexts` 管 **hwservicemanager（hwbinder）**。
- 修复：
  ```
  # service_contexts
  my.package.IMyService   u:object_r:my_service:s0
  # 新类型 my_service 需定义：type my_service, service_manager_type; 并给
  # 主体 allow ...:service_manager { add find }（system_server 已普遍授权，自研客户端要加）
  ```
- 验证：`adb shell service list | grep my`、`adb shell dumpsys service my.package.IMyService`。

**场景 B：新增系统属性（prop）**
- 现象：`setprop` 返回失败 / 属性写不进。
- 原因：属性也要标签。`property_contexts` 声明 `my_prop` 的标签，`property.te` 里定义类型并允许对应 domain `set`。
- 修复：
  ```
  # property_contexts（前缀匹配）
  my.   u:object_r:my_prop:s0
  # my_prop.te
  allow system_server my_prop:property_service set;   # 视写入者而定
  ```
- 验证：`adb shell getprop my.xxx`、`adb shell getprop | grep -i deny`。

**场景 C：新增设备节点 / 数据文件**
- 现象：访问 `/dev/xxx` 或新目录 EACCES（但 DAC 已放行）。
- 修复：`file_contexts` 加一行 `my_dev(/.*)? u:object_r:mydev_device:s0`，重启后 `restorecon` 生效；type 定义用 `type mydev_device, dev_type;`。
- 验证：`adb shell ls -Z /dev/xxx`。

### 2.4 neverallow：补权限被拒的隐形墙

- `neverallow` 是**编译期**全局约束（如 `neverallow { domain } self:capability sys_admin;`）。你加的 allow 若触犯 neverallow，**编译 sepolicy 直接报错**，不是运行时才炸。
- 开发时见到 `Error: neverallow ... violated` → 不能硬加，要找**替代域/替代通道**（换 tclass、换域、让有权限的域代做）。

---

## 三、编译与验证

### 3.1 改完 policy 的构建

```bash
# 在 AOSP 根目录（sepolicy 在 system/sepolicy）
source build/envsetup.sh && lunch <你的userdebug目标>
# 只重编 policy（快）：
m sepolicy
# 或打完整包时一起带上
m
```

> 本 checkout 提示：`system/sepolicy` 源码不在 aosps 里，实际开发在完整 AOSP 中进行；改动分布在 `system/sepolicy/{public,private,vendor}` 与设备 `device/<厂商>/<型号>/sepolicy`（`BOARD_SEPOLICY_DIRS` 挂载）。

### 3.2 烧录后验证清单

```bash
adb shell getenforce                 # 期望 Enforcing
adb shell dumpsys | grep -i sepolicy # 看编译产物版本（可选）
# 功能复测 + 无新 avc：
adb logcat -b events -d | grep -i avc
```

### 3.3 开发期便捷手段（仅 userdebug）

```bash
adb root
adb shell setenforce 0               # 临时 permissive，先确认功能本身 OK
# 功能通了，再 setenforce 1 复测，把 permissive 模式下攒的 avc 一次补全
adb shell dmesg | grep avc
```

> 不推荐长期 permissive 提交；上线前必须 enforcing 下全绿。

---

## 四、避坑速查表

| 坑 | 说明 | 对策 |
|----|------|------|
| user 固件 `setenforce 0` 无效 | `ALLOW_PERMISSIVE_SELINUX` 仅 userdebug/eng 为 true（selinux.cpp:111） | 编译 userdebug |
| 改了 .te 但没生效 | 没重编 policy 或没刷 boot/vendor | `m sepolicy` + 刷对应分区 |
| 新文件没标签 | 重启后 restorecon 用 file_contexts 覆盖（selinux.cpp:467） | 确认 file_contexts 正则正确，`ls -Z` 核对 |
| binder 服务找不到 | service_contexts 没加或标签类型缺 `service_manager_type` | 场景 A 步骤 |
| 属性写不进 | property_contexts 前缀没覆盖或 domain 无 `property_service set` | 场景 B 步骤 |
| neverallow 编译报错 | 策略全局约束 | 换方案，勿硬加 |
| avc 日志在 permissive 才出现 | permissive=1 时只记不拦 | 用 permissive 抓全量再 enforce 复测 |

---

## 五、与本库其他笔记的衔接

- 机制上游：`01_启动流程/init/`（init 各阶段，SELinux 在 first/second stage 之间）。
- 框架侧：`../../07_框架基础/改 Framework 实践.md`、`../../07_框架基础/改 Framework 实践（进阶篇）.md`（Binder 服务主线里新增服务的 SELinux 配套）。
- 属性服务：`Android10 Framework—Init进程-7.服务端属性安全上下文序列化...掘金.md`。
- 调试：`adb shell dmesg`/`logcat -b events` 与库内 dumpsys/systrace 系列配合。
