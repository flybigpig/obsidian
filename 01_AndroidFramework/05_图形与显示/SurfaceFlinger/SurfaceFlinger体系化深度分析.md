# SurfaceFlinger 体系化深度分析

> 定位：`01_AndroidFramework/05_图形与显示/SurfaceFlinger` · 与《WMS体系化深度分析》《InputManagerService体系化深度分析》同一套 A~E 篇结构。
> 一句话模型：**SurfaceFlinger（SF）是图形链路的最后一跳——唯一有权把所有进程的 layer 合成上屏的 native 进程。它只认 layer 树与 buffer，不懂窗口/Activity/策略（那些在 WMS），SF 是纯粹的可组合执行器，同时还是全系统渲染节拍器（vsync 源头）。**

## 目录
- A 篇 定位与框架：1 定位与系统分工 · 2 进程与启动
- B 篇 核心对象与数据流：3 Layer 树 · 4 Transaction 旅程 · 5 BufferQueue 与 BLAST · 6 VSYNC 与调度
- C 篇 主循环与合成：7 主循环 commit/composite · 8 合成策略 HWC vs GPU · 9 Fence 回流闭环
- D 篇 进阶机制：10 色彩与 HDR · 11 多屏/热插拔/镜像 · 12 卡顿归因与 FrameTimeline
- E 篇 运维：13 调试工具箱 · 14 版本演进 · 15 源码位置 · 16 面试关键问题清单 · 17 与知识库其他笔记衔接

---

# A 篇 定位与框架

## 1. 定位与系统分工

SF 上游是 WMS（几何）与 app（内容），下游是 HWC（硬件合成/显示控制器）。全链路四个角色：

| 角色 | 进程 | 职责 | 上屏物 |
|------|------|------|--------|
| WMS | system_server | 窗口树/几何/权限/z 序裁决 | 几何事务（reparent/setLayer/crop） |
| app + BLASTBufferQueue | app | 渲染 + 内容提交 | 内容事务（setBuffer + fence） |
| **SurfaceFlinger** | 独立 native 进程 | 收事务 → latch buffer → 决定合成方式 → present | 送 HWC / 自绘 |
| HWC（composer HAL） | vendor 进程 | 硬件 overlay / 显示控制器 | 扫描输出 |

```
WMS 几何事务 ─┐
              ├─▶ SF: applyTransaction → commit(latch) → composite → present ─▶ HWC ─▶ 屏
app 内容事务 ─┘        (binder)          (SF vsync)    (策略选择)   (release fence 回流)
```

- **两个独立进程持两棵并行树**：WMS 窗口树（几何/策略）与 SF layer 树（可合成物），经 binder 事务同步。窗口层级问题"两侧对账"是核心排查法。
- **SF 是唯一上屏执行者**：任何进程要画面可见，必须把自己的 buffer 交成 layer 挂进 SF 的树。
- **UID 安全底座**：每个 layer 记录创建者 uid，非 trusted 进程只能操作自己 uid 的 layer——BLAST"一个 layer 两个 handle"分工的根基就在此。

## 2. 进程与启动

- `init.rc`: `service surfaceflinger /system/bin/surfaceflinger`，独立于 system_server——**system_server 卡死/被杀时屏幕仍能显示**（设计上如此，否则一损俱损）。

```cpp
// frameworks/native/services/surfaceflinger/main_surfaceflinger.cpp（节选整理）
int main(int, char**) {
    // 13+：Factory 注入（便于测试/替换实现）
    sp<SurfaceFlinger> flinger = surfaceflinger::createFactory()->createSurfaceFlinger();
    flinger->init();   // 装配：HWC/Scheduler/CompositionEngine（见下）
    flinger->run();    // MessageQueue 主循环（§7）
    return 0;
}
```

```cpp
// frameworks/native/services/surfaceflinger/SurfaceFlinger.cpp — init()（节选整理）
void SurfaceFlinger::init() {
    // ① HWC 接管：composer HAL 连接 + 回调注册
    mCompositionEngine->setHwComposer(
            getFactory()->createHWComposer(getBE().mHwcServiceName));
    mCompositionEngine->getHwComposer().registerCallback(
            this, getBE().mComposerSequenceId);
    //   回调面：onHotplug（屏热插拔→建 DisplayDevice）/ onVsync（钟摆源头，§6）
    //           onRefresh（请 SF 立即重新合成）

    // ② 调度器：VsyncSchedule{Controller, Tracker(VsyncPredictor), Dispatch}
    auto scheduler = getFactory()->createScheduler(mSchedulerCallback, ...);
    mAppConnectionHandle = scheduler->createConnection("app");   // app 心跳轨（§6）
    mSfConnectionHandle  = scheduler->createConnection("sf");    // SF 主循环轨
    // 两轨相位偏移（phase offset）由 sysprop/vendor 配置 → 先 app 画、后 SF 合

    // ③ RenderEngine：GPU 合成后端（GLES/Vulkan），CLIENT 段执行者（§8）
    mCompositionEngine->setRenderEngine(
            renderengine::RenderEngine::create(...));
    ...
}
```

- **启动装配三件事**：HWC 连接、Scheduler 两条 vsync 轨、RenderEngine GPU 后端。三者构成 SF 三块基石。

---

# B 篇 核心对象与数据流

## 3. Layer 树

SF 侧树与 WMS 窗口树逐点对应（WMS reparent → SF reParentLayer）：

```
Layer (基类)
 ├─ ContainerLayer        无 buffer 纯容器 —— 对应 WindowToken/TaskDisplayArea 等
 ├─ BufferStateLayer      10+ 默认：客户端用 Transaction setBuffer（BLAST 归宿）★
 ├─ BufferQueueLayer      旧形态：BufferQueue 消费模型（≤9 主力，已被取代）
 └─ EffectLayer           色块/模糊层（背景 blur、色罩）
```

```cpp
// frameworks/native/services/surfaceflinger/BufferStateLayer.h（节选整理）
class BufferStateLayer : public Layer {
    // 每个 Layer 双份状态：desired（事务写入）→ latch 时转成 current（本帧生效）
    // 与 WMS 的 mSyncTransaction 攒批完全同构：攒 → 等时机 → 一次性切换
    std::array<State, 2> mStates;      // pending / current
    sp<GraphicBuffer> mBuffer;         // 当前 buffer
    sp<Fence> mAcquireFence;           // → FrameFence 家族：acquire/present/release（§9）
};
```

- **双份状态机制**：事务写入 `desired`，latch 时整体切到 `current` 本帧生效——SF 侧与 WMS 攒事务是同一抽象。
- `mirrorSurface`（12+）：把子树镜像成新 layer，投屏/录屏/转场快照的基础。

## 4. 一条 Transaction 的旅程

```
app(BLAST) / WMS ─ binder: ISurfaceComposer.setTransactionState(states, displays, flags, time)
 └ SF::setTransactionState
    ├ 权限校验（uid vs layer 归属；trusted overlay；access display）
    ├ 按 desiredPresentTime/timeline 入队（为帧齐 queuing，否则下一帧立即消费）
    ▼ 主循环 COMMIT: applyTransaction(stateQueue)
    ├ 遍历 layer states：写 desired state（buffer/crop/matrix/z/alpha…）
    ├ setBuffer：暂存 acquire fence，等 latch 判定 fence 是否已发出信号
    └ applyTransaction 收口：处理 relayer/reparent 引发的树重排
```

```cpp
// SurfaceFlinger.cpp — setTransactionState（节选整理，12+）
status_t SurfaceFlinger::setTransactionState(const FrameTimelineInfo& frameTimelineInfo,
        const std::vector<ComposerState>& states, const std::vector<DisplayState>& displays,
        uint32_t flags, const sp<IBinder>& applyToken, InputWindowCommands inputWindowCommands,
        int64_t desiredPresentTime, bool isAutoTimestamp, ...) {
    ...
    Mutex::Autolock lock(mStateLock);
    // ① binder 线程内完成：校验 + 排队（重活留给主循环）
    // ② uid 校验：非 trusted 进程只能操作自己 uid 创建的 layer（BLAST 安全底座）
    // ③ 攒进 pending transactions（同 applyToken 可合并批次）
    ...
    // ④ 唤醒主循环：下一 vsync 的 COMMIT 消息（eEarlyWakeup 可提前）
    signalTransactionUpdate();
    return NO_ERROR;
}

void SurfaceFlinger::applyTransaction(
        const std::vector<std::unique_ptr<TransactionState>>& transactions,
        FrameTimelineInfo& frameTimelineInfo, ...) {
    // COMMIT 阶段第一件事：desired state 落盘
    for (const auto& transaction : transactions) {
        for (const ComposerState& cs : transaction->states) {
            const layer_state_t& s = cs.state;
            sp<Layer> layer = fromHandle(s.surface);
            if (!layer) continue;    // layer 已死：忽略并记 trace
            // 写 desired：buffer / crop / matrix / z / alpha / transform / blend
            // setBuffer 连 acquire fence 一起暂存 → latch 时判定"渲染完成没有"
        }
    }
    // 收口：relayer/reparent 缓存统一重算树（z 序变化一次处理完，不逐条动）
    ...
}
```

要点：
- **事务是原子单位**：一次 apply 里所有 layer 状态同帧生效——BLASTSyncEngine 能"几何+内容对齐"的 SF 侧前提。
- 事务带 `vsyncId/frameTimeline` 元数据（12+），FrameTimeline 据此归因卡帧（§12）。
- display state（亮度/颜色模式/虚拟屏）与 layer state 同通道走。

## 5. BufferQueue 与 BLAST

```
SurfaceControl ─ 生产者(producer)  ┐
   ├ 产生 GraphicBuffer 填数据      ├─ BufferQueue（按需创建）
   └ dequeue/queue + fence         ┘ 消费(consumer) ─▶ SurfaceFlinger（latch）
```

- **BLAST（10+）**：app 不再直接对 BufferQueue 消费，改为 `BLASTBufferQueue` + `Transaction.setBuffer` 提交，内容与几何两条通道统一走事务。为图层提供 vsync 同步的独立控制（`bufferTransformHint`、`autoRefresh`）。
- Buffer 所有权全链靠 fence：**acquire fence**（渲染完成信号）→ **present fence**（开始显示）→ **release fence**（显示完成，可复用）。没有忙等。
- Buffer 池控制 app 帧率：`setMaxDequeuedBufferCounts`（7），BLAST 用 `setThrottle` 限流（9/10+），防 app 过度预渲染拖垮内存。

## 6. VSYNC 与调度（app 的心跳源头在 SF）

```
硬件 vsync ─▶ VsyncController（12+；≤11 是 DispSync 软件模型）
                │ 校准
             VsyncTracker(VsyncPredictor)  预测未来 vsync 时间点
                │
             VsyncDispatch ─┬─ app EventThread ──socket(BitTube)──▶ app 进程 Choreographer
                            └─ sf  EventThread ──▶ SF MessageQueue（主循环唤醒）
```

- **app 的 vsync 脉冲是 SF 进程经 socket 推过去的**（`DisplayEventReceiver`）——SF 不只是合成器，还是全系统渲染节拍器。
- phase offset：app 与 SF 唤醒相位错开（先 app 画、后 SF 合），由 sysprop 配置；目的让 app 那帧在 SF 本帧截止前到位。
- 12 重构统一叫 `VsyncSchedule{Controller, Tracker, Dispatch}`，`Scheduler` 按需开关硬件 vsync（合成完关掉省电）。

---

# C 篇 主循环与合成

## 7. 主循环：commit 与 composite（13 拆分）

```
MessageQueue 等待（vsync 或事务到来）
 ├─ COMMIT（13 前叫 INVALIDATE）
 │    applyTransaction（§4）→ latchBuffers：desired→current 切换，
 │    acquire fence 未就绪的 buffer 跳过本帧（下帧再试）
 │    → 检查是否有变化，无变化可跳过合成（降载）
 ├─ COMPOSITE（13 前在 REFRESH）
 │    CompositionEngine::present
 │      ① prepareFrame：逐 layer 问 HWC "你来还是我来"
 │      ② client 合成部分 → RenderEngine(GLES/Vulkan) 画到输出 buffer
 │      ③ presentFrame → HWC 校验+上屏
 │      ④ 生成 release fence → 回流各 layer → app 可复用 buffer
```

```cpp
// SurfaceFlinger.cpp — 主循环入口（节选整理，13 语义命名）
void SurfaceFlinger::onMessageReceived(int32_t what) {
    switch (what) {
        case MessageQueue::INVALIDATE:    // 13 起对应 commit() 语义
            commit(...);                  // ① applyTransaction + latchBuffers
            break;
        case MessageQueue::REFRESH:       // 13 起对应 composite() 语义
            composite(...);               // ② CompositionEngine::present
            break;
    }
}

bool SurfaceFlinger::latchBuffers() {
    // 遍历本轮需刷新的 layer：desired → current 切换（本帧生效的那一半状态）
    // acquire fence 未 signal → 跳过本帧（下帧再试，FrameTimeline 记对应 jank）
}

// frameworks/native/services/surfaceflinger/CompositionEngine/src/Output.cpp（节选整理）
void Output::present(const compositionengine::CompositionRefreshArgs& refreshArgs) {
    updateColorProfile(...);              // 色彩模式/dataspace 协商（§10）
    prepareFrame(refreshArgs);            // ① 逐层问 HWC validate → Device/Client 改判
    finishFrame(refreshArgs);             // ② Client 段：RenderEngine 画进 client target
    presentFrameAndReleaseLayers(refreshArgs);  // ③ HWC present + present/release fence 回流
}
```

- 13 把"收事务/推进状态"与"合成/上屏"拆成两个消息，事务高峰期不再被合成拖住。
- `mExpectedPresentTime` 贯穿全程：所有 buffer 的 fence 对齐到这一显示时刻。

## 8. 合成策略：HWC overlay vs GPU

| HWC2/AIDL 返回 | 含义 | 典型场景 |
|----------------|------|----------|
| `DEVICE` | 硬件 overlay 直接扫描 | 简单 UI/视频层（省电、省带宽） |
| `CLIENT` | 交回 GPU（RenderEngine）合成 | 超出 overlay 数量、需特效 |
| `SOLID_COLOR` / `CURSOR` / `SIDEBAND` | 特化通道 | 纯色/鼠标/视频旁路 |

- SF 每帧按 layer 数、旋转、transform、像素格式跑一次策略：**先全交 HWC，不行才逐层降级到 CLIENT**（协商协议见 §11/HWC 篇）。
- 圆角/阴影/窗口 blur：低版本 GPU；12 引入跨窗口 blur 走 RenderEngine（`EffectLayer`）。
- 游戏/视频类把 layer 尽量"简单"（少透明叠加、别叠圆角裁剪）就是在帮 SF 保住 DEVICE 路径。

## 9. Fence 回流闭环（接 BLAST 篇 §5）

```
app 提交 buffer（acquire fence：GPU 渲染完成信号）
  → SF latch（等待/透传 fence）→ HWC present
  → 显示完成 → release fence 回到 layer
  → BLASTBufferQueue 的 committed/throttle 水位回收
  → app 下一帧可 dequeue（buffer 复用圈闭合）
```

全链没有一处忙等：**渲染、合成、显示三段都靠 fence 传递"可以动这块内存了"的所有权**——死锁的表现通常是"某个 fence 永不发出信号 → 该窗口画面冻结"而非崩溃。

---

# D 篇 进阶机制

## 10. 色彩与 HDR

- **色彩管理**（8+）：`DisplayColorSetting` / `ColorMode` / `Dataspace`，SF 按显示设备能力协商 gamma/色彩空间，`updateColorProfile` 在每帧 present 前做。
- **HDR**（10+ 成熟）：app 用 `setLayerDataspace` 声明内容色彩空间，SF 结合屏幕 `HDR` capability 决定 tone mapping（HWC 或 RenderEngine）。`SIDEBAND` 常用于 HDR 视频旁路。
- 屏幕失真排查常落在：dataspace 声明错、HWC 色彩能力不足、`persist.sys.sf.color_saturation` 类 sysprop 覆盖。

## 11. 多屏 / 热插拔 / 镜像

- **热插拔**：HWC `onHotplug` → SF 建/删 `DisplayDevice`，`DisplayDevice` 关联一个 output（CompositionEngine 的 Output）。
- **虚拟显示**（VirtualDisplay）：无硬件输出，`setVirtualDisplaySurface` 接到投屏/录屏 consumer；`mirrorSurface`（12+）把任意子树镜像成新 layer。
- **多 display 合成**：每个 output 独立走 `prepare → finish → present`，mExpectedPresentTime 各自对齐。

## 12. 卡顿归因与 FrameTimeline

- **FrameTimeline（12+）**：perfetto `frame_timeline` 轨道，记录每帧 expected vs actual present。
- **jank 类型**（常见）：
  - `AppDeadlineMissed`：app 渲染超过 SF 截止时间（vsync deadline 没赶上）。
  - `AppBufferStuffing`：app 预渲染了过多 buffer（stuffed，帧堆积）。
  - `SurfaceFlingerScheduling` / `SurfaceFlingerStuffing`：SF 调度或合成本身拖沓。
  - `PredictionError`：vsync 预测偏差（VsyncPredictor 校准）。
  - `DisplayHAL`：HWC/屏幕刷新路径问题。
- 排查套路：先看 frame_timeline 是 app 段还是 SF 段 jank，再回到对应进程查 trace。

---

# E 篇 运维

## 13. 调试工具箱

```bash
adb shell dumpsys SurfaceFlinger --list          # 全部 layer 名
adb shell dumpsys SurfaceFlinger                 # layer 树/每层 composition type/buffer/fence
adb shell dumpsys SurfaceFlinger --displays      # 显示设备与模式
adb shell dumpsys SurfaceFlinger --timestats enable|clear|dump   # 按层帧统计
adb shell su 0 setprop persist.sf.transaction_tracing true      # 13+ 事务追踪
# perfetto: 勾 surfaceflinger 类别 → frame_timeline / transactions / composition
# 层级问题套路：WMS dumpsys window(树/几何) ↔ SF dumpsys(实际 layer) 两侧对账
```

- **Winscope（13+）**：可视化 transaction + layer 树 + SurfaceFlinger，配合 transaction tracing 还原一帧的改动来源。
- 屏幕冻结排查：`dumpsys SurfaceFlinger` 看该 layer 的 acquire/present/release fence 卡在哪一段。

## 14. 版本演进

| 版本 | 变化 |
|------|------|
| 9 | BufferQueueLayer 时代尾声；DispSync 调度 |
| 10 | **BufferStateLayer** 引入（客户端事务式提交） |
| 11 | scheduler 初步整合；frameTimeline 雏形 |
| 12 | **VsyncSchedule/VsyncDispatch 重构**；事务队列重写（frame target/mirrorSurface/跨窗口 blur） |
| 13 | commit/composite 消息拆分；HWC AIDL 化；TransactionTracing |
| 14+ | frameTimeline/jank 归因成熟，为桌面窗口化多合成目标铺路 |

## 15. 源码位置

| 内容 | 位置 |
|------|------|
| SF 本体 | `frameworks/native/services/surfaceflinger/`（SurfaceFlinger.cpp、Layer.cpp、BufferStateLayer.cpp） |
| 调度 | `.../surfaceflinger/Scheduler/`（Scheduler、VsyncSchedule、EventThread） |
| 合成引擎 | `.../surfaceflinger/CompositionEngine/` + `RenderEngine/` |
| 客户端 API | `frameworks/native/libs/gui/`（SurfaceComposerClient、Transaction、BLASTBufferQueue） |
| HWC HAL | `hardware/interfaces/graphics/composer/` |

## 16. 面试关键问题清单

1. SurfaceFlinger 是进程还是服务？启动方式？为什么独立于 system_server？
2. SF 主循环的 COMMIT 与 COMPOSITE 各做什么？13 为什么拆分？
3. BufferStateLayer 的 desired/current 双状态是干嘛的？与 WMS 攒事务什么关系？
4. 一条 Transaction 从 app 到上屏经历了哪几步？原子性如何保证？
5. HWC 的 DEVICE/CLIENT/SOLID_COLOR/CURSOR/SIDEBAND 各代表什么？何时降级到 GPU？
6. acquire/present/release 三个 fence 分别语义是什么？卡住的表现？
7. app 的 vsync 脉冲是谁推的？相位偏移 phase offset 作用？
8. BLAST 解决了旧 BufferQueue 管线的什么问题？
9. 怎么排查"某窗口画面冻结但系统不崩"？
10. FrameTimeline 的 AppDeadlineMissed 与 SurfaceFlingerStuffing 分别指什么？

## 17. 与知识库其他笔记衔接

| 相关主题 | 笔记 | 衔接点 |
|----------|------|--------|
| 上游几何策略 | `03_系统服务/wms/WMS体系化深度分析` | 窗口树 ↔ SF layer 树两侧对账 |
| 整条显示链路 | `05_图形与显示/SurfaceFlinger/AOSP 图形显示链路 - WMS·BLAST·SurfaceFlinger·HWC` | 本篇为其 SF 部分的独立体系化 |
| Vsync/调度 | `05_图形与显示/systrace/DispSync` | DispSync → VsyncSchedule 演进 |
| 渲染测量 | `05_图形与显示/SurfaceFlinger/Android Systrace 基础知识 - SurfaceFlinger 解读` | perfetto 读法 |
| App 渲染端 | `09_面试专题/努力学/Android 图形系统之四：Choreographer` | 客户端心跳与 SF 对齐 |
| Buffer 分配 | `09_面试专题/努力学/Android 图形系统之五：Gralloc` | GraphicBuffer 底层分配 |
