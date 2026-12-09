# AOSP SELinux 深度笔记（策略源码 · 域与标签 · 卡点 · 调试）

> 基线 Android 12~14，兼顾 8~11；按你的约定只在对话里交付，不写文件

## 0. 一句话模型

```
每个主体（进程域）和客体（文件/socket/service/property/binder…）都带一个安全上下文
策略 = 一张 (源域, 目标类型, 客体类, 权限) 的白名单表 + 一批 neverallow 铁律
默认全拒 → 命中 allow 才放行；不在表里就是 avc: denied
```

三段式上下文：`user : role : type [ : mls_level ]`

```
u:r:system_server:s0                 ← system_server 的域（type 就是"域"）
u:object_r:app_data_file:s0:c512,c768 ← 某 app 的数据文件（带 MLS category，跨 app 隔离靠它）
```

- Android 只用 **TE（类型强制）+ MLS**，`role` 基本固定（`r`），所以实际看的是 `type` 和 `level`
- **域（domain）= 进程的 type**；客体类型带 `_exec/_file/_service/_prop/...` 约定；`attribute` 是类型集合，allow 写一次对全体成员生效

## 1. 标签从哪来（客体侧）

| 载体                             | 标签来源                                  | 说明                                                         |
| -------------------------------- | ----------------------------------------- | ------------------------------------------------------------ |
| ext4/f2fs 普通文件               | xattr `security.selinux`                  | 由 `file_contexts` + `restorecon` 打；装 APK/解包时 `installd` 补打 |
| `/data/data/<pkg>`               | xattr **+ MLS category**                  | category 由 uid 派生 → 同 app 可见、跨 app 不可见            |
| 设备节点 `/dev/*`                | 创建时按 `file_contexts` 路径匹配         | 内核设备驱动自建节点最容易漏标签（新节点没进 file_contexts → `unlabeled` → 直接拒） |
| tmpfs / proc / sysfs / selinuxfs | `genfs_contexts`（无法存 xattr）          | 按路径前缀匹配                                               |
| 属性 `sysprop`                   | `property_contexts`                       | 12+ 支持 `exact/regex` + 值类型标注                          |
| binder 服务名                    | `service_contexts` / `hwservice_contexts` | servicemanager 侧裁决（接 Binder 篇 §6）                     |
| socket                           | `sockcreatecon*` / 对端类型               | app 域自建 socket 的 label 由 `seapp_contexts`/`setsockcreatecon` 决定 |

```
# 未打标签的客体是重灾区：
avc: denied { search } ... tcontext=u:object_r:unlabeled:s0   ← 十有八九是 file_contexts 漏配
```

## 2. 策略源码组织（`system/sepolicy/`）

```
system/sepolicy/
├── public/          # ★平台对外承诺的 API：vendor 可引用的 type/attribute（冻结，只能加不能改）
├── private/         # 平台内部策略：*.te + 各类 contexts（vendor 不可见）
├── compatible/      # 老版本 vendor 策略的兼容层（把旧 API 映射到当前）
├── metadata/        # 属性的文件清单与测试（如 file_contexts 覆盖度）
├── tests/           # neverallow / policy 单测（CI 必过）
├── tools/           # sepolicy-analyze / polgen / checkfc 等主机侧工具
└── Android.mk       # 编译产物：plat_sepolicy.cil / mapping / *_contexts
device/<vendor>/<chip>/sepolicy/    # vendor 侧：te + vendor.file_contexts + hwservice_contexts
```

编译与加载链：

```
make selinux_policy
 → plat_sepolicy.cil（平台）  +  vendor_sepolicy.cil（厂商）
 → plat_pub_versioned.cil（把 public 按 vendor API level 版本化）  +  mapping/*.cil（兼容旧 vendor）
设备上 init 启动：
 system/core/init/selinux.cpp  SetupSelinux()
  ① 挂载 selinuxfs（/fs/selinux → /sys/fs/selinux）
  ② 优先用 /vendor/etc/selinux/precompiled_sepolicy（要校验 plat_sepolicy 与 mapping 的 sha256，
     不匹配则现场用 secilc 编译合并 —— 改了平台策略后首启慢/失败往往在这）
  ③ 写 /sys/fs/selinux/load 装入内核 → 按 androidboot.selinux 切 enforcing
```

## 3. 策略语法（逐行注释）

```te
# ---- 声明 ----
type app_data_file, file_type, data_file_type, core_data_file_type;
#   ^新类型      ^属性们（相当于"继承"：所有对 data_file_type 写的规则自动适用）

attribute coredomain;      # 平台侧域集合（非 vendor）
attribute appdomain;       # 所有 app 域（untrusted_app/priv_app/... 的成员）
attribute domain;          # 一切"进程域"的总集合

# ---- 规则：allow 源域 目标类型 : 客体类 { 权限 } ----
allow untrusted_app system_data_file:dir { search getattr };
allow surfaceflinger graphics_device:chr_file { open read write ioctl };
allow system_server activity_service:service_manager find;   # getService("activity") 的放行点

# ---- 域转换：exec 某可执行文件时换域 ----
type surfaceflinger_exec, exec_type, file_type;
type_transition init surfaceflinger_exec : process surfaceflinger;
# 策略里统一写宏：domain_auto_trans(init, surfaceflinger_exec, surfaceflinger)
#   语义：init fork+exec /system/bin/surfaceflinger → 子进程新域 = surfaceflinger

# ---- neverallow：编译期断言（不是运行时规则！）----
neverallow { domain -init -ueventd } device:dir write;
#   任何域（除 init/ueventd）都不得获得写 /dev 目录的权限；
#   违规 = make 直接失败，连 vendor 提的 allow 也一并被否（CI 里 sepolicy_neverallows 检查）
```

关键区分：`allow` 影响运行时，**`neverallow` 只影响构建**——它是平台对厂商的"宪法"，用来堵后门。12+ neverallow 覆盖面大幅扩张（尤其 `appdomain` 与 `domain` 的越权组合），vendor 老规则升级编译失败的根因基本都在这。

## 4. 上下文映射文件全表

```text
# private/file_contexts —— 路径 → 客体标签
/system/bin/surfaceflinger    u:object_r:surfaceflinger_exec:s0
/dev/kgsl-3d0                 u:object_r:gpu_device:s0
/data/system                  u:object_r:system_data_file:s0
/data/data(/.*)?              u:object_r:app_data_file:s0        # MLS 由运行时按 uid 补
/vendor/bin/hw/android\.hardware\.graphics\.composer3-service\..*  u:object_r:hal_graphics_composer_default_exec:s0

# private/genfs_contexts —— 无 xattr 的伪文件系统
genfscon proc /selinux? /sys/kernel/debug u:object_r:debugfs_tracing_file:s0
genfscon sysfs /class/devfreq              u:object_r:sysfs_devfreq:s0

# private/property_contexts —— 属性名前缀 → 类型（12+ 带匹配模式与值类型）
dalvik.vm.heapsize      u:object_r:dalvik_config_prop:s0   exact size? 
persist.sys.usb.config  u:object_r:usb_config_prop:s0      exact string
ctl.restart             u:object_r:ctl_restart_prop:s0     # ctl.* 触发 init 动作，权限单独收口

# private/service_contexts —— framework 服务名 → 类型
activity                u:object_r:activity_service:s0
window                  u:object_r:window_service:s0
input                   u:object_r:input_service:s0
SurfaceFlinger          u:object_r:surfaceflinger_service:s0

# vendor/hwservice_contexts —— HAL 服务名（hwbinder/vndbinder 域）
android.hardware.graphics.composer3::IComposer/default  u:object_r:graphics_hwservice:s0
```

```text
# private/seapp_contexts —— app 域怎么定（Zygote 侧查询，见 §5）
isSystemServer=true domain=system_server user=system seuser=system type=system_data_file
user=_app seinfo=platform   domain=platform_app  type=app_data_file levelFrom=all
user=_app isPrivApp=true    domain=priv_app      type=privapp_data_file levelFrom=all
user=_app minTargetSdkVersion=33 domain=untrusted_app type=app_data_file levelFrom=all
user=_app seinfo=media      domain=mediaprovider  type=app_data_file levelFrom=all
user=isolated_app           domain=isolated_app  levelFrom=all
```

```xml
<!-- private/mac_permissions.xml —— APK 签名证书 → seinfo（seapp_contexts 的输入） -->
<policy>
  <signer signature="@PLATFORM"><seinfo>platform</seinfo></signer>  <!-- 平台签名 → platform_app -->
  <signer signature="@MEDIA"><seinfo>media</seinfo></signer>
  <default><seinfo>default</seinfo></default>                       <!-- 第三方签名 → untrusted_app -->
</policy>
<!-- 也可按包名/uid 精准映射：
     <policy><user user="mediadrm" seinfo="mediadrm"/></policy> -->
```

## 5. 域的两条产生路径（务必分清）

**① 服务进程：exec 触发 type_transition**

```
init 解析 .rc：
service surfaceflinger /system/bin/surfaceflinger
    class core            # 触发 class_start（boot 阶段分组拉起）
    user system           # uid 切换发生在 exec 之前
    group system graphics # ← 补充组影响 MLS/客体匹配
    oneshot? disabled? seclabel u:r:surfaceflinger:s0   # rc 里也能显式指定域
→ init fork + execve → 内核查 type_transition(init, surfaceflinger_exec, process) → 新域 surfaceflinger
```

**② app 进程：fork 不改域 → 只能显式 `setcon`**

```
Zygote fork 出的子进程，域仍是 zygote（SELinux 的 process transition 只挂 execve）
→ app 侧靠 libselinux 显式切换：
   frameworks/base/services/core/jni/com_android_internal_os_Zygote.cpp
     selinux_android_setcontext(uid, /*isSystemServer=*/false, seInfo, friendlyName)
       ① 查 /system/etc/selinux/seapp_contexts（输入：uid/user/seinfo/isPrivApp/targetSdkVersion）
       ② 得到 domain（如 untrusted_app）+ type（app_data_file）+ MLS level
       ③ setcon("u:r:untrusted_app:s0:cXX,cYY")  +  setsockcreatecon(...)
       ④ 之后 fork 前/attach 时的 socket、文件创建都自动带对 label
   system_server 路径同理（isSystemServer=true → domain=system_server）
```

**MLS category 的意义**：`c512,c768` 由 uid 派生，两个 13-bit category 编码进 level。约束写在 `support/te? policy/mls` 里——同 app 内匹配，跨 app 不匹配，于是 `untrusted_app` 即使被 allow 读 `app_data_file`，也读不到**别的 uid** 的目录。这是"SELinux + mount namespace + Unix uid"三层里的一层（另两层：per-app mount ns 遮蔽 `/data/data/*`，DAC 靠 0700 + 各自 uid）。

## 6. App 沙箱与域族谱

```
domain
 ├── coredomain（平台：init/system_server/surfaceflinger/zygote/installd/...）
 ├── appdomain（所有 app 域，12+ 起被 neverallow 反复收紧）
 │    ├── untrusted_app        第三方 app（按 targetSdk 还有 untrusted_app_30/29/27/25 等历史变体，
 │    │                        用于"老 app 保留旧宽松规则"的向下兼容）
 │    ├── priv_app             特权（/system/priv-app，受 privapp-permissions 白名单约束）
 │    ├── platform_app         平台签名
 │    ├── system_app / theme_app / print_app  特定系统 app
 │    ├── isolated_app         进程级隔离（如渲染/媒体解析子进程：无网络? 无 app data，最窄）
 │    └── ephemeral_app        免安装/AAB 即时运行（Android 10+ 的沙箱形态）
 └── vendor domain（HAL 服务域，见 §8）
```

```te
# private/app_neverallows.te（节选语义）
neverallow appdomain { dev_touchscreen input_device }:chr_file *;   # app 不能直接摸 /dev/input（必须走 InputFlinger，接 IMS 篇）
neverallow appdomain activity_service:service_manager *;            # 老 app 直连 activity 的口子逐步封死
neverallow untrusted_app proc_type:file *;                          # /proc 全局信息收紧（10+）
neverallow appdomain art_apex? /system? ...
```

对业务开发的实际含义：
- `READ_EXTERNAL_STORAGE` 之类的 Android 权限通过 ≠ SELinux 放行；存储访问由 `mediaprovider`/`sdcardfs→FUSE→privfs(13)` 中转，app 域拿到的是"passthrough 后的视图"
- 自建 native 进程（PDA 上常见的守护进程/串口/USB 设备访问）想从 app 直连 `/dev/*` 必然 denied → 正确做法是加一个 vendor HAL 域代持设备（§10）

## 7. 内核与用户态的卡点（把前几篇串起来）

```c
// ① binder：drivers/android/binder.c — binder_transaction()
r = security_binder_transaction(sender_proc->tsk, target_proc->tsk, &bpf);
//   → security/selinux/hooks.c: selinux_binder_transaction()
//     → avc_has_perm(scaller_sid, tsid, SECCLASS_BINDER, BINDER__CALL, ...)
//   策略类 binder 的权限：call（发起）/ transfer（句柄跨第三进程传递）/
//                        set_context_mgr（当 servicemanager）/ impersonate（14+ 身份代理）
// ② fd 传递：security_binder_transfer_file()  → file_class 的 use 权限
// ③ 服务注册/查找：frameworks/native/cmds/servicemanager/ServiceManager.cpp
//      checkServiceAccess(callerSid, ctx, name, allow_isolated)
//      → 先 service_manager { add }（注册方必须拥有该 svc 类型）
//      → 再 service_manager { find }，且非系统域必须命中 app_api_service 属性（12+ neverallow 收口）
```

```cpp
// ④ property：init 侧 property_service.cpp 的权限检查（节选意会）
static bool CheckPropertyPermissions(const std::string& name, uint32_t cmd, const ucred& cr) {
    // 属性名 → property_contexts 查 type（如 heapprofd_prop）
    // 12+：ctl.* 走 ctl_restart_prop/ctl_stop_prop 一类专用类型，普通域只能 set 自己那类
    // 校验：avc_has_perm(caller_sid, type_sid, SECCLASS_PROPERTY_SERVICE, PROPERTY__SET)
    // 注意 Android 8+ 的"读"不再经 binder：属性在 /dev/__properties__ 的 mmap 区，
    //      读权限 = 对那个 label 目录的 file:{read open map getattr}
}
// ⑤ ptrace：security_ptrace_access_check → process:{ptrace}（调试器/ANR 抓取相关）
// ⑥ 设备节点 ioctl：chr_file:ioctl（GPU/DRI/CAN 这类必查，且 ioctl 号还受 *_device 类型细分）
```

## 8. Treble：平台策略与厂商策略的分界

```
coredomain（平台）                vendor domain（厂商）
  只用 private + public             只能引用 public/ 里声明过的类型
  演进自由                          跨版本二进制兼容 → 用"版本化 public API"
                                  老 vendor 跑新平台 → mapping/<ver>.cil 兜住
```

- `public_policy_version` = 设备的 vendor API level；平台每版新增 public 类型时会重出一份 `plat_pub_versioned.cil`
- **改 public 里的东西是破坏性变更**：只能加类型/加属性成员，不能改语义、不能删（否则旧 vendor 策略 mapping 失败，VTS `vts_treble_policy`/`sepolicy_tests` 红）
- 厂商自检：`make selinux_policy` 必须过 neverallow 检查 + `atest sepolicy_*`（AOSP CI 里 `sepolicy_test` 就是这个）

## 9. 取证与调试

```bash
adb shell getenforce                       # Enforcing / Permissive / Disabled
adb shell getprop ro.boot.selinux          # androidboot.selinux 传参
adb shell cat /proc/<pid>/attr/current     # 某进程的域（ps -Z | grep xxx 更快）
adb shell ls -Zd /data/data/<pkg>          # 客体标签（stat -Z 亦可）
adb shell id -Z                            # 当前 shell 的上下文（u:r:shell:s0）
adb shell su 0 setenforce 0                # 临时关（仅 userdebug/eng；改行为必须重启回 enforcing 验证）
adb shell su 0 restorecon -Rv /data/xxx    # 重打标签（标签丢失/unlabeled 的首选修复）
adb shell su 0 cat /sys/fs/selinux/policy > /tmp/policy   # 抓设备真实生效策略（含 vendor 合并结果）
```

**avc 日志逐字段读法**（`dmesg | grep 'avc:.*denied'` / `logcat | grep avc`）：

```
avc: denied { read } for pid=4213 comm="mypda" path="/dev/ttyUSB0" dev="tmpfs" ino=1287
     scontext=u:r:untrusted_app:s0:c512,c768   ← 源：谁在做（域 + MLS）
     tcontext=u:object_r:device:s0             ← 目标：客体类型（device = 没细分配标签！）
     tclass=chr_file permissive=0              ← 客体类 + 是否 permissive（0=真拦）
```

判读要点：
1. `permissive=0` 才是被拦；`=1` 是只记不拦（该域被声明 `permissive xxx;` 或全局 setenforce 0）
2. **没日志 ≠ 没被拒**：策略里有大量 `dontaudit` 规则专门静音预期失败（探测类操作）。排查时要临时 `auditallow` 或换角度验证
3. `tclass` 决定加什么规则：`file/dir/chr_file/lnk_file` → 文件类；`service_manager` → 服务；`property_service` → 属性；`binder` → 调用；`unix_stream_socket`/`tcp_socket` → socket
4. 批量生成候选规则（**只作草稿，禁止照抄上线**）：`adb shell dmesg | grep avc | audit2allow`
5. 主机侧分析工具：`system/sepolicy/tools/sepolicy-analyze`（`neverallow` 违规定位、`assume` 找可疑放行、`dups` 找重复规则、`perm` 查权限名）；`sesearch --allow -s untrusted_app -t app_data_file -c dir policy`

## 10. 加一条规则的标准流程（以 vendor 设备节点为例）

适配顺序（改硬件类一律按此）：**DTS → 内核 defconfig → 驱动 → SELinux → 刷 vendor → 验证**

```te
# ① device/<vendor>/<chip>/sepolicy/file_contexts —— 先给客体打标签
/dev/can[0-9]*          u:object_r:can_device:s0
/vendor/bin/hw/vendor.xxx.can-service  u:object_r:can_hal_exec:s0

# ② 声明类型/域（vendor 侧用 `type` 直接声明；新命名规则建议加 vendor_ 前缀或 hwservice 约定）
type can_device, dev_type;              # dev_type 属性让它落在 /dev 语义组里
type can_hal, domain, coredomain? ;     # HAL 域（vendor 域不带 coredomain）
type can_hal_exec, file_type, vendor_file_type, exec_type;

# ③ 主体规则：域 → 设备节点
allow can_hal can_device:chr_file { open read write ioctl };
allow can_hal can_device:dir search;      # 如果还要枚举 /dev

# ④ 让 init 能把服务切到该域
type_transition init can_hal_exec : process can_hal;
# ⑤ 内核模块自动加载需要的权限（GKI 外挂 .ko 场景）
allow kernel self:capability sys_module;
allow init vendor_file:dir search; allow init vendor_file:file read;   # 模块文件可读

# ⑥ HAL 还要向 servicemanager 注册（接 Binder 篇 §6）
allow can_hal can_hwservice:hwservice_manager add;
allow untrusted_app can_hwservice:hwservice_manager find;   # 谁能连这个 HAL
```

```bash
# 生效与验证：必须重编策略并重刷对应分区
make selinux_policy && (fastboot flash vendor || adb sync vendor && adb reboot)
adb shell dmesg | grep -i 'avc.*can'      # denied 是否消失
adb shell ps -Z | grep can                # 确认落在 can_hal 域（不是 hal_default 兜底）
```

常见坑：`avc` 里出现 `permissive=0` 且 `tcontext` 是 `hal_client_domain`/`default_android` 一类兜底域，说明域转换没生效 → 十有八九是 **exec 文件标签没配对**（file_contexts 与 rc 里 service 路径不一致），先查 `ls -Z /vendor/bin/hw/...`。

## 11. 安全红线（评审必查）

| 禁止                                                       | 原因                                                         |
| ---------------------------------------------------------- | ------------------------------------------------------------ |
| 生产镜像 `setenforce 0` / `androidboot.selinux=permissive` | 一次性掩盖所有策略缺陷，CTS/认证不过，安全等级归零           |
| `permissive mydomain;` 留在发布版本                        | 等于该域全放行；只允许调试期临时用                           |
| `allow domain * *;` / `allow appdomain xxx:file *;`        | 全域/全 app 放行，neverallow 会拦；即使侥幸编译过也是重大后门 |
| 给 `shell`/`su` 扩权限来"方便测试"                         | 掩盖真实 app 侧缺失的规则，问题在量产复现                    |
| 照抄 `audit2allow` 输出上线                                | 它会为每个 denied 生成 allow，不区分"本该失败"的探测访问，且可能撞上 neverallow 之外更糟的越权 |
| 改 `public/` 已有类型的语义                                | 破坏 vendor API 兼容，旧设备策略 mapping 失败                |

## 12. 版本演进

| 版本 | 变化                                                         |
| ---- | ------------------------------------------------------------ |
| 8    | Treble 起步：vendor 策略与 `hwservice_contexts` 分离；`neverallow` 开始成体系 |
| 9    | `PRODUCT_FULL_TREBLE` 强制；public 类型边界收紧；APEX 出现后的 `apex_meta? /apk_data_file` 标签 |
| 10   | 完整 Treble：平台/厂商策略分文件编译；`app_data_file` 沙箱收紧（/proc、/sys 访问限流）；`ephemeral_app` |
| 11   | **策略 API 冻结 + cil mapping**（vendor_api_level 机制），`sepolicy` 从 make 走向 Soong 化 |
| 12   | 属性系统重写（`property_contexts` 支持 exact/regex + 值类型）；`service_manager find` 与 `app_api_service` 约束强化；`pvmfw`/虚拟化域 |
| 13   | 存储链路换 `privfs` + FUSE passthrough → app 数据标签与中转域调整；isolated/sandbox 变体细化 |
| 14   | binder 引入 `impersonate` 权限（身份代理）；neverallow 再收紧；`untrusted_app_<新SDK>` 变体追加 |
| 15+  | 策略进一步拆分与 `virtualizationservice`、`sdk_sandbox` 类隔离域继续演进 |

## 13. 源码位置

| 内容              | 位置                                                         |
| ----------------- | ------------------------------------------------------------ |
| 平台策略          | `system/sepolicy/`（`public/` `private/` `compatible/` `tests/` `tools/`） |
| 域转换/属性宏     | `system/sepolicy/support/*.t? ` → 实为 `private/te_macros`（`domain_auto_trans` 等） |
| 上下文文件        | `private/{file,genfs,property,service,seapp}_contexts`、`private/mac_permissions.xml` |
| app 域决策        | `private/seapp_contexts` + `external/selinux/libselinux/src/android/{seapp_contexts,setrans? }.c` |
| Zygote 切换域     | `frameworks/base/services/core/jni/com_android_internal_os_Zygote.cpp`（`selinux_android_setcontext`） |
| 启动加载策略      | `system/core/init/selinux.cpp`（`SetupSelinux`）、`system/core/libselinux` |
| 内核 LSM 实现     | `security/selinux/`（`hooks.c` 各类 hook、`ss/avc.c` 缓存与 deny 日志、`ss/services.c`） |
| binder 侧调用校验 | `drivers/android/binder.c` + `security/selinux/hooks.c: selinux_binder_*` |
| 服务/属性校验     | `frameworks/native/cmds/servicemanager/ServiceManager.cpp`、`system/core/init/property_service.cpp` |
| vendor 策略       | `device/<vendor>/<chip>/sepolicy/`、`vendor/<soc>/proprietary/.../sepolicy` |

