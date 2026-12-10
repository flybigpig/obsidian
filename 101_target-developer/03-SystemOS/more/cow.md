我先核对本地 AOSP 源码，确保方法名与行号可验证，然后展开 Zygote 预加载与 COW 机制的完整拆解。
已核对到本地源码的关键路径与行号，再补齐 fork 调用链的边界。
**结论先行**：Zygote 的核心价值不是"预加载"这个动作本身，而是**把类加载、资源解析、SO 映射、JIT 编译这些一次性开销，提前固化到一块只读内存里，再用 `fork()` 让所有 App 进程以写时复制（COW）的方式共享它**。预加载负责"把页变热"，fork 负责"把热页廉价地复制成进程"，二者缺一不可。

> 源码基线说明：本机没有完整 AOSP 14 主树，以下行号来自本地可验证的 **A15**（`aosps/frameworks_base_15/framework15`）与 **A17**（`android_frameworks_base_seventeen`）。A14 逻辑同构，但精确行号需联网核对。

---

## 一、为什么必须这么做（三个动因）

| 动因      | 机制                                              | 不做的后果                                  |
| --------- | ------------------------------------------------- | ------------------------------------------- |
| 启动延迟  | App 进程启动时无需重复 `Class.forName` / 资源解析 | 每个 App 冷启动多几百毫秒                   |
| 内存      | 共享页在物理内存只有一份，计入各进程 PSS 时被均摊 | N 个 App 各持一份 framework 类对象，内存 ×N |
| CPU / dex | boot classpath 的 dex cache、JIT 产物提前预热     | 每个进程各自触发解释执行与 JIT              |

---

## 二、完整调用链（A17 实测路径）

```
app_process (native) → ZygoteInit.main()                       [ZygoteInit.java:824]
  ├─ RuntimeInit.preForkInit()                                 [:849]
  ├─ 解析 argv: --enable-lazy-preload / start-system-server     [:855-867]
  ├─ preload(bootTimingsTraceLog)                              [:892]
  │    └─ 详见第三节
  ├─ gcAndFinalize()  ← 关键：fork 前清堆，压缩 COW 面          [:900]
  ├─ Zygote.initNativeState()                                  [:905]
  ├─ new ZygoteServer()                                        [:909]
  ├─ forkSystemServer()                                        [:912]
  └─ runSelectLoop()  ← 进入 socket 命令循环                    [:926]
       └─ ZygoteConnection.processCommand()
            ├─ isPreloadComplete()? no → lazyPreload()          [ZygoteConnection.java:359,462]
            └─ Zygote.forkAndSpecialize(...)                    [:250]
                 └─ Zygote.java:376
                      ├─ ZygoteHooks.preFork()                  [:382]
                      ├─ nativeForkAndSpecialize()              [:385] → JNI → kernel fork()
                      └─ ZygoteHooks.postForkCommon()           [:403]
```

**lazy preload 分支**：配置 `--enable-lazy-preload` 时，启动时跳过 preload，在**第一次 fork 之前**由 `ZygoteConnection.java:462` 的 `lazyPreload()` 补做 —— 好处是缩短开机时间，代价是首个 App 启动变慢。

---

## 三、preload 到底预加载了什么（A17 `ZygoteInit.java:128-176`）

| 类别                       | 方法 / 位置                                      | 加载内容                                                     |
| -------------------------- | ------------------------------------------------ | ------------------------------------------------------------ |
| 类                         | `preloadClasses()` `:291`                        | 读 `/system/etc/preloaded-classes`（常量 `:112`），逐行 `Class.forName(line, true, null)`（`:345`），强制初始化 |
| dex cache                  | `runtime.preloadDexCaches()` `:382`              | 填充 class/field/method 索引                                 |
| 非 boot classpath 类加载器 | `cacheNonBootClasspathClassLoaders()` `:137`     | A17 新增，缓存系统 server 复用                               |
| 资源                       | `Resources.preloadResources()` `:140`            | framework 资源表、drawable、color state list                 |
| HAL                        | `nativePreloadAppProcessHALs()` `:143`           | 常用 app process HAL                                         |
| 图形驱动                   | `maybePreloadGraphicsDriver()` `:146`            | 触发一次 GL/Vulkan 调用，把驱动映射进内存                    |
| 共享库                     | `preloadSharedLibraries()` `:197`                | `libandroid.so`、`libjnigraphics.so`、`libperfetto_framework_jni.so`、`libcompiler_rt.so` |
| 文本/字体                  | `preloadTextResources()` `:229`                  | `Hyphenator.init()` + `TextView.preloadFontCache()`          |
| 兼容配置                   | `preloadCompatConfig()` `:234`                   | `CompatibilityRules.loadSystemRules()`                       |
| WebView                    | `WebViewFactory.prepareWebViewInZygote()` `:170` | WebView 初始化在 zygote 完成以便共享                         |
| JCA                        | `warmUpJcaProviders()` `:245`                    | 安装 KeyStoreProvider，预热所有 Provider                     |

两个易被忽略的细节：
1. **降权执行静态初始化**：`preloadClasses()` 在 `:305-322` 临时把 euid 从 root 降到 `UNPRIVILEGED_UID`，防止恶意类初始化代码以 root 运行，`:394-402` 再恢复 root。
2. **JIT 计数器重置**：`shouldProfileBootClasspath()` 为真时（`:388`）在预加载后 `VMRuntime.resetJitCounters()`，避免把"预加载"本身的执行算进 profile。

---

## 四、COW 到底复用了什么（核心）

`fork()` 时内核**只复制页表，不复制物理页**，并把父子页表项标记为只读。写操作触发 `do_wp_page` 缺页异常，才复制该物理页。

- **永不 COW 的页**：boot image（ART 镜像）、`.so` 代码段、dex 文件的只读映射 —— 这些是文件映射且只读，所有进程永久共享一份物理页。
- **会 COW 的页**：zygote 预加载在 heap 上创建的类对象、静态字段、资源对象、dex cache 的可写元数据、线程栈。App 写这些对象时才逐页复制。
- **为什么 fork 前要 `gcAndFinalize()`**（`:900`）：清掉预加载过程产生的垃圾对象，减小 zygote 常驻 heap，从而缩小后续每个 App 的 COW 复制量。
- **为什么 zygote 禁止创建线程**（`ZygoteHooks.startZygoteNoThreadCreation()` `:829`）：`fork()` 只保留调用线程，其它线程持有的锁会被原样复制进子进程，导致子进程死锁。所有 preload 必须在单线程内同步完成。
- **USAP 优化**：A17 `Zygote.java:414` 的 `specializeAppProcess()` 表明系统还维护**未特化进程池**，提前 fork 一批空白进程，命中时直接 specialize，连 `fork()` 开销都省掉。

---

## 五、A15 → A17 版本差异

| 项目                       | A15 位置 | A17 位置 | 变化                                                         |
| -------------------------- | -------- | -------- | ------------------------------------------------------------ |
| `preload()`                | `:125`   | `:128`   | A17 新增 `cacheNonBootClasspathClassLoaders`、兼容配置、HttpEngine 预热 |
| `preloadClasses()`         | `:258`   | `:291`   | 逻辑一致，行号偏移                                           |
| `preloadSharedLibraries()` | `:176`   | `:197`   | A17 增加 `perfetto_framework_jni`（`:201`）                  |
| `main()`                   | `:771`   | `:824`   | 整体后移 53 行                                               |

---

## 六、调试验证手段

1. `adb logcat -s ZygoteInit` → 观察 `begin preload` / `preloaded N classes in Xms` / `end preload`，量化预加载耗时。
2. `adb shell cat /system/etc/preloaded-classes | wc -l` → 查看预加载类数量（AOSP 典型数千行）。
3. `adb shell dumpsys meminfo <pid>` 或 `cat /proc/<pid>/smaps_rollup` → 对比 `Pss` 与 `Private_Dirty`，共享页占比高即说明 COW 生效。
4. Perfetto 抓 `ZygotePreload` / `PreloadClasses` / `PostZygoteInitGC` slice（源码中 `traceBegin` 已埋点），定位启动瓶颈。

---

## 七、踩坑清单

- **预加载类太多**：`preloaded-classes` 每增一类，开机时间线性上升且所有进程内存基线抬高 —— 定制时只加真正高频的类。
- **在 zygote 里创建线程**：直接破坏 fork 安全性，表现为子进程随机死锁，极难复现。
- **静态初始化里做耗时/持锁操作**：运行在 zygote 单线程阶段，会阻塞所有后续 App 启动。
- **误以为 fork 是全量拷贝**：改了 zygote 的全局状态却没意识到子进程会继承，导致跨进程状态污染（典型：静态单例被 App 改写后影响 fork 出的下一个进程 —— 实际因 COW 互不影响，但容易误判）。
- **A14 行号不可直接套用**：升级/降级分支时务必重新定位，不能照搬 A15/A17 数字。

需要我把这份拆解整理成单一 Markdown 速查卡落盘（含 Mermaid 时序图），还是继续深入某一段（例如 JNI 层 `ForkAndSpecializeCommon` 的 native 实现）？