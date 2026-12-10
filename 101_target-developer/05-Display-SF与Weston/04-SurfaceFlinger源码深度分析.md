# SurfaceFlinger 源码深度分析

> 基准：本地 checkout `C:\D\otherproject\aosps\platform_frameworks_native\`（main 分支，最后提交 `82fb2843d`，2026-05-06）。
> 本文所有标注"（本地核实）"的代码片段与行号均来自该 checkout；未含源码的模块（RenderEngine/Composer HAL 实现、Weston、DRM）按通用结构整理并明确标注。
> 阅读顺序建议：§2 启动 → §3 初始化 → §4 vsync 触发 → §5 事务就绪 → §6 快照/提交 → §7 合成 → §8 Layer 状态机 → §9 锁与线程模型 → §10 jank 归因。

## 一、全景：一帧是如何走完的

SurfaceFlinger（下称 SF）是一个**被动响应 vsync** 的 binder 服务。它不主动循环绘制，而是由 HWC 的 vsync 事件驱动メイン线程，在每个 vsync 周期里做一次"收集事务 → 应用状态 → 合成 → 提交 HWC"。

```mermaid
sequenceDiagram
    participant HWC as Composer HAL / HWC
    participant SF as SF 主线程
    participant APP as App / RenderThread
    HWC->>SF: onComposerHalVsync (hwcDisplayId, timestamp)
    SF->>SF: getHwComposer().onVsync → 重采样 vsync
    SF->>SF: scheduleCommit → Scheduler.scheduleFrame
    Note over SF: 下一个 vsync 到期，主线程被唤醒
    APP->>SF: Transaction (buffer + 几何/alpha) 入队
    SF->>SF: updateLayerSnapshots：收集 + 应用事务
    SF->>SF: transactionReady*Check：等 buffer fence / 时间戳
    SF->>SF: commit → composite
    SF->>SF: CompositionEngine::present → 各 output prepare/present
    SF->>HWC: validateDisplay / presentDisplay
    HWC-->>SF: present fence / release fence
    SF->>APP: onCommit 回调 + release fence（buffer 可复用）
```

一句话记：**vsync 触发、事务驱动、快照隔离、合成提交、fence 闭环**。

## 二、进程启动主线（main_surfaceflinger.cpp，本地核实）

`main()` 顺序固定，可拆成 5 段：

1. **线程池与调度准备**：`configureRpcThreadpool(1)`、`setThreadPoolMaxThreadCount(4)`（SF 独占进程时限制 binder 线程为 4）、`setSchedAttr(true)` 设 uclamp.min；把当前线程临时设为 `SCHED_FIFO`，使随后 `startThreadPool()` 创建的 binder 线程池继承该策略，创建完再还原（L83-127）。
2. **创建实例**：`surfaceflinger::createSurfaceFlinger()` 经工厂创建（便于测试替换）（L130）。
3. **初始化**：`flinger->init()`（L144），必须在客户端连接前完成。
4. **注册服务**：向 ServiceManager 注册两个名字——`SurfaceFlinger`（老 binder 接口）与 `SurfaceFlingerAIDL`（新 AIDL 接口 `gui::ISurfaceComposer`）（L148、L156）；随后 `startDisplayService()`（L159）。
5. **进入主循环**：`flinger->run()`（L166），实际只是 `mScheduler->run()`（SurfaceFlinger.cpp:585-587），主线程就此交给 Scheduler 驱动。

要点：`main` 里反复调整 SCHED_FIFO / uclamp，说明 SF 对**调度延迟**敏感——这是理解后面所有"提前一帧""重采样 vsync"设计的背景。

## 三、初始化主线（SurfaceFlinger::init，本地核实）

`SurfaceFlinger::init()`（L897 起，约 120 行）关键步骤：

| 顺序 | 代码 | 作用 |
|------|------|------|
| 1 | `addTransactionReadyFilters()`（L901） | 注册两个事务就绪过滤器（见 §5） |
| 2 | `RenderEngine::create(builder.build())`（L918） | 创建 GPU 合成引擎，设置 pixel format / image cache / protected context / 模糊算法 / 优先级 |
| 3 | `mCompositionEngine->setRenderEngine(...)`（L919） | 把 RenderEngine 注入合成引擎 |
| 4 | `createHWComposer(mHwcServiceName)`（L930） | 创建 HWC 客户端，回调指向 SF（`composer.setCallback(*this)`） |
| 5 | `configureLocked()`（L947） | 处理开机已连接 display 的热插拔；失败直接 fatal |
| 6 | `processDisplayAdded` + `mDrawingState.displays.add`（L960-961） | 提交主 display，因为 Scheduler 依赖 DisplayDevice 的 CompositionEngine 部分 |
| 7 | `initScheduler(display)`（L973） | 创建调度器（注意到 L970-972 的 TODO：这个依赖顺序本可消除） |
| 8 | `mDrawingState = mCurrentState`（L1008） | 初始化绘制状态 |

要点：`mCurrentState` 是"事务写入的目标状态"，`mDrawingState` 是"当前帧正在用的状态"——两者分离是 SF 状态机的核心（见 §8）。

## 四、vsync 到一帧的触发链（本地核实）

### 4.1 HWC vsync 回调

`onComposerHalVsync(hwcDisplayId, timestamp, vsyncPeriod)`（L2263）→ 持 `mStateLock` → `getHwComposer().onVsync(...)`（L2284）把 HAL display id 映射为 SF display id → `mScheduler->addResyncSample(displayId, timestamp, vsyncPeriod)`（L2285）做 vsync 重采样；若周期刷新完成则 `modulateVsync(...onRefreshRateChangeCompleted)`（L2287）。

### 4.2 提交预约

`scheduleCommit(hint, workDurationSlack)`（L2241）：活跃帧先 `resetIdleTimer()`，`notifyDisplayUpdateImminentAndCpuReset()`，再 `mScheduler->scheduleFrame(workDurationSlack)`（L2246）。

### 4.3 帧目标（FrameTarget）

`commit(PhysicalDisplayId pacesetterId, const FrameTargets&)`（L2645）用 `pacesetter`（节奏屏，多屏时选一台）的 `FrameTarget`：
- `didMissFrame()` → `mTimeStats->incrementMissedFrames()`（L2866-2867），这是掉了 vsync 的直接计数。
- 若 `isFramePending()` 且 `isModeSetPending()`，则 `scheduleFrame()` 并本帧不提交（L289-298）——刷新率切换期间宁可跳帧也不提交到不一致的显示模式。
- `clearTransactionFlags(eTransactionFlushNeeded)` → `updateLayerSnapshots(...)`（L2731-2734）。
- `mScheduler->getVsyncSchedule()->getTracker().onFrameBegin(...)`（L2740）在调度下一帧之前通知 vsync 追踪器。
- 还有 `sendCallbacks`：事务为空时提前发（L2750-2752），否则发 onCommit（L2755）。

## 五、事务就绪检查（本地核实）

SF 在 `init` 时给 `mTransactionHandler` 注册了两个过滤器（L4760-4765）：

```cpp
void SurfaceFlinger::addTransactionReadyFilters() {
    mTransactionHandler.addTransactionReadyFilter(
            std::bind(&SurfaceFlinger::transactionReadyTimelineCheck, this, std::placeholders::_1));
    mTransactionHandler.addTransactionReadyFilter(
            std::bind(&SurfaceFlinger::transactionReadyBufferCheck, this, std::placeholders::_1));
}
```

- **`transactionReadyTimelineCheck`（L4609）**：按时间判断事务是否"到点了"。显式 `desiredPresentTime` 若晚于 `expectedPresentTime` 且不超过 1 秒，返回 `NotReady`（L4621-4626，超过 1 秒的未来时间戳出于稳定性忽略）；带 INVALID_VSYNC_ID 且 vsync 无效时也 NotReady（L4634-4638）；自动时间戳且 `frameIsEarly(...)` 同样 NotReady（L4643-4647）。
- **`transactionReadyBufferCheck`（L4652）**：按 buffer fence 判断。遍历事务里带 buffer 的层，若 acquire fence 未 signal（L4742-4753 的 barrier/unsignaled 分支）则 `STOP_TRAVERSAL` 并返回未就绪——这就是"等所有 buffer ready 才提交"（与 BLAST 的同步语义呼应）。

应用：就绪的事务经 `flushTransactions()` 取出，`applyTransactionsLocked`（L4779）逐条 `applyTransactionState`（L4784）。这套机制保证了 **Transaction 的原子性**：一个事务里的位置/裁剪/alpha/buffer 要么一起生效，要么整组等待。

## 六、快照与提交（本地核实）

### 6.1 updateLayerSnapshots（L2461）

帧的"状态快照"阶段。先在**锁外**收集事务与新建图层：`mTransactionHandler.collectTransactions()`（L2477）、`flushTransactions()`（L2492）、`mLayerLifecycleManager.applyTransactions(...)`（L2498）；再进入 `mStateLock` 做 `applyTransactionsLocked` / `applyAndCommitDisplayTransactionStatesLocked`。锁的顺序（先 `mCreatedLayersLock` 后 `mStateLock`）与"锁外拷贝"是为了避免死锁——源码 L264-268 的注释明确列了三条约束。

### 6.2 commitTransactions（L3398）

```cpp
void SurfaceFlinger::commitTransactions() {
    SFTRACE_CALL();
    mDebugInTransaction = systemTime();
    mScheduler->modulateVsync({}, &VsyncModulator::onTransactionCommit);
    commitTransactionsLocked(clearTransactionFlags(eTransactionMask));
    mDebugInTransaction = 0;
}
```

`clearTransactionFlags` 在持锁状态下原子取出标志，避免漏掉并发提交的事务；提交后用 `onTransactionCommit` 调整 vsync 相位。`FTL_FAKE_GUARD` 是给静态分析看的"该数据须在某锁/上下文访问"的注解，**不是运行时锁**。

### 6.3 composite（L2788）

取 pacesetter 的 `FrameTarget`/`vsyncId` → 建 `CompositionRefreshArgs`（`powerCallback = this`）→ `FTL_FAKE_GUARD(mStateLock, mDisplays)` → 后续把 refreshArgs 交给 `mCompositionEngine->present(refreshArgs)`（L2918 附近，本地核实）。

## 七、合成与提交（CompositionEngine，本地核实）

`CompositionEngine::present(CompositionRefreshArgs&)`（CompositionEngine.cpp:130）是合成阶段总控：

```
preComposition(args)
  → 对每个 output：output->prepare(args, latchedLayers)
  → offloadOutputs(args.outputs)
  → 对每个 output：presentFutures.push_back(output->present(args))
  → SFTRACE_NAME("Waiting on HWC")：逐个 future.get() 等待
  → postComposition(args)
```

要点：
- **并行 present**：`offloadOutputs` + Future 让多屏的 HWC `present`（阻塞且慢）并发执行，L147-149 注释直说"these calls block and can be slow"。
- **client / device 合成**：`Output::prepare` 阶段根据 layer 与 HWC 能力决定哪些层走 GPU（client）合成、哪些交给 HWC（device）；device 路径最终到 `presentDisplay`，client 路径先经 RenderEngine 渲染到 client target。
- **fence 闭环**：present 返回后取 present fence 与每层 release fence，release fence 回传 BufferQueue，生产者才能复用 buffer（见 §10）。

## 八、Layer 状态机（本地核实）

`Layer` 维护两套状态：`mDrawingState`（当前帧生效）与事务里携带的待应用状态。

- `commitTransaction()`（Layer.cpp:365）：把 `bufferlessSurfaceFramesTX` 里的 surfaceFrame 标为 `Presented` 并交给 `mFrameTimeline`（L368-376），buffer 帧则在 `latchBuffer` 里处理。
- `setCrop()`（L383）：改动先写入 `mDrawingState.crop`，`sequence++`，置 `eTransactionNeeded` 标志——典型"写状态 + 打标志"模式。
- `setFrameTimelineVsyncForBufferTransaction()`（L396）：处理"同一 token 两个事务（先无 buffer、后有 buffer）"的合并，把 bufferless frame 提升为 bufferSurfaceFrameTX。

理解 Layer 的关键是：**setter 只改状态并打标志，真正应用到合成由 SF 主线程在事务提交阶段统一完成**，这保证了同一帧内状态的一致性。

## 九、锁与线程模型（本地核实）

| 锁/上下文 | 保护对象 | 约定 |
|-----------|----------|------|
| `mStateLock` | `mCurrentState` / `mDrawingState` / displays | 状态读写必须持锁；`FTL_FAKE_GUARD(mStateLock, ...)` 做静态标注 |
| `mCreatedLayersLock` | `mCreatedLayers` / `mNewLayers` | 先于 `mStateLock` 获取，顺序不可反 |
| `kMainThreadContext` | FrameTarget、Layer FE 状态 | `FTL_FAKE_GUARD(kMainThreadContext)` 标注只能在主线程访问 |
| binder 线程池（4 线程） | 事务入队 `queueTransaction` | 客户端 setTransaction 在 binder 线程入队，主线程消费 |

死锁规避：`updateLayerSnapshots` 先"锁外拷贝事务与新建图层"，再进 `mStateLock`，且源码注释（L264-268）解释了为何 `onHandleDestroyed` 不能在持 `mStateLock` 时触发。

## 十、jank 归因与调试（本地核实）

- **计数**：`commit()` 里 `didMissFrame()` → `incrementMissedFrames()`（L2866）。
- **FrameTimeline**：`transactionReadyTimelineCheck` 用 `desiredPresentTime` vs `expectedPresentTime` 判断事务是否及时；`Layer::commitTransaction` 把 surfaceFrame 交给 `mFrameTimeline`；present 后 `recordFrameDuration`（L322）。
- **present fence**：`presentFenceForPreviousFrame()->getSignalTime()` 用于估算 HWC 等上一帧 fence 的时间（L324-327），是区分 App / SF / HWC 三段耗时的关键。
- **dumpsys 入口**（L5682 起的 `dumpers` 表）：`--displays`、`--vsync`、`--scheduler`、`--comp-displays`、`--hdrinfo` 等。

调试命令（整合）：
```bash
adb shell dumpsys SurfaceFlinger            # 全局状态
adb shell dumpsys SurfaceFlinger --vsync     # vsync 迁移动画
adb shell dumpsys SurfaceFlinger --latency <window>
adb shell dumpsys gfxinfo <pkg> framestats   # App 侧帧统计
adb shell dumpsys SurfaceFlinger --scheduler # 调度器状态
```

## 补充：真实代码片段与逐行注释

> 来源说明：片段一~六均来自本地 checkout `C:\D\otherproject\aosps\platform_frameworks_native\services\surfaceflinger\` 与 `CompositionEngine\`，行号已核对。Weston/DRM 未在该 checkout 中，本文不含其逐行片段，避免臆造。

### 片段一：main() 的线程池调度与注册（main_surfaceflinger.cpp:118-166）

```cpp
    // start the thread pool（L118-120）
    sp<ProcessState> ps(ProcessState::self());
    ps->startThreadPool();                       // binder 线程池继承当前线程 SCHED_FIFO 策略

    // instantiate surfaceflinger（L129-130）
    sp<SurfaceFlinger> flinger = surfaceflinger::createSurfaceFlinger(); // 工厂创建，可测试替换

    // initialize before clients can connect（L143-144）
    flinger->init();                             // 初始化 RenderEngine/HWC/Scheduler/display

    // publish surface flinger（L146-149）
    sp<IServiceManager> sm(defaultServiceManager());
    sm->addService(String16(SurfaceFlinger::getServiceName()), flinger, false,
                   IServiceManager::DUMP_FLAG_PRIORITY_CRITICAL | IServiceManager::DUMP_FLAG_PROTO);

    // publish gui::ISurfaceComposer, the new AIDL interface（L151-157）
    sp<SurfaceComposerAIDL> composerAIDL = sp<SurfaceComposerAIDL>::make(flinger);
    sm->addService(String16("SurfaceFlingerAIDL"), composerAIDL, false,
                   IServiceManager::DUMP_FLAG_PRIORITY_CRITICAL | IServiceManager::DUMP_FLAG_PROTO);

    startDisplayService();                       // 依赖上面已注册 SF

    // run surface flinger in this thread（L165-166）
    flinger->run();                              // 实际是 mScheduler->run()
```

### 片段二：commitTransactions（SurfaceFlinger.cpp:3398-3409）

```cpp
void SurfaceFlinger::commitTransactions() {
    SFTRACE_CALL();                              // Perfetto 打点
    mDebugInTransaction = systemTime();          // 调试：记录进入事务的时刻
    // 源码注释：调 mStateLock 持有下清标志，保证 mCurrentState 在提交前不再变化
    mScheduler->modulateVsync({}, &VsyncModulator::onTransactionCommit); // 提交后调整 vsync 相位
    commitTransactionsLocked(clearTransactionFlags(eTransactionMask));   // 原子取标志并加锁应用
    mDebugInTransaction = 0;
}
```

### 片段三：两个事务就绪过滤器（SurfaceFlinger.cpp:4760-4765 / 4613-4626）

```cpp
void SurfaceFlinger::addTransactionReadyFilters() {
    mTransactionHandler.addTransactionReadyFilter(
            std::bind(&SurfaceFlinger::transactionReadyTimelineCheck, this, std::placeholders::_1));
    mTransactionHandler.addTransactionReadyFilter(
            std::bind(&SurfaceFlinger::transactionReadyBufferCheck, this, std::placeholders::_1));
}

// transactionReadyTimelineCheck（L4613-4626）
const TimePoint desiredPresentTime = TimePoint::fromNs(transaction.desiredPresentTime);
const TimePoint expectedPresentTime = mScheduler->expectedPresentTimeForPacesetter();
if (!transaction.isAutoTimestamp && desiredPresentTime >= expectedPresentTime &&
    desiredPresentTime < expectedPresentTime + 1s) {   // 1 秒内晚于预期 → 等下一帧
    return TransactionReadiness::NotReady;
}
```

### 片段四：applyTransactionsLocked（SurfaceFlinger.cpp:4774-4794）

```cpp
bool SurfaceFlinger::applyTransactions(std::vector<TransactionState>& transactions) {
    Mutex::Autolock lock(mStateLock);
    return applyTransactionsLocked(transactions);
}

bool SurfaceFlinger::applyTransactionsLocked(std::vector<TransactionState>& transactions) {
    bool needsTraversal = false;
    for (auto& transaction : transactions) {     // 逐条应用就绪事务
        needsTraversal |= applyTransactionState(
                transaction.frameTimelineInfo, transaction.states,
                transaction.displays, transaction.flags,
                transaction.inputWindowCommands, transaction.desiredPresentTime,
                transaction.isAutoTimestamp, std::move(transaction.uncacheBufferIds),
                transaction.postTime, transaction.hasListenerCallbacks,
                transaction.listenerCallbacks, transaction.originPid,
                transaction.originUid, transaction.id);
    }
    return needsTraversal;                       // 是否需要再合成一帧
}
```

### 片段五：CompositionEngine::present（CompositionEngine.cpp:130-166）

```cpp
void CompositionEngine::present(CompositionRefreshArgs& args) {
    SFTRACE_CALL();
    preComposition(args);
    {
        LayerFESet latchedLayers;
        for (const auto& output : args.outputs) {
            output->prepare(args, latchedLayers); // 确定 client/device 合成划分
        }
    }
    offloadOutputs(args.outputs);                // 把 HWC present 调用 offload 到线程池
    ui::DisplayVector<ftl::Future<std::monostate>> presentFutures;
    for (const auto& output : args.outputs) {
        presentFutures.push_back(output->present(args)); // 各 output 并行 present
    }
    {
        SFTRACE_NAME("Waiting on HWC");
        for (auto& future : presentFutures) {
            future.get();                        // 等所有 display 的 present 完成
        }
    }
    postComposition(args);
}
```

### 片段六：Layer::commitTransaction（Layer.cpp:365-377）

```cpp
void Layer::commitTransaction() {
    // 把无 buffer 的 surfaceFrame 标为 Presented（buffer 帧在 latchBuffer 里处理）
    for (auto& [token, surfaceFrame] : mDrawingState.bufferlessSurfaceFramesTX) {
        if (surfaceFrame->getPresentState() != PresentState::Presented) {
            surfaceFrame->setPresentState(PresentState::Presented, mLastLatchTime);
            mFlinger->mFrameTimeline->addSurfaceFrame(surfaceFrame); // 交给时间线做归因
        }
    }
    mDrawingState.bufferlessSurfaceFramesTX.clear();
}
```

## 相关笔记

- 知识地图与概念关系流程图：`00-知识地图.md`
- 逐节教程：`01-逐节教程.md`
- 调用链与更多片段：`02-源码拆解.md`
- 面试题：`03-面试题.md`
