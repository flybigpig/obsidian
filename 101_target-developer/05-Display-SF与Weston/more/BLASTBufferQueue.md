我先用本地源码确认 BLASTBufferQueue 的实现位置和关键方法，再讲清它要解决的本质问题。
找到了 native 与 Java 两侧实现。现在读取核心逻辑与 AOSP 源码注释，确认"目的"的官方表述与实现手段。
读取核心的 `acquireNextBufferLocked` 完整实现和头文件里的架构注释，确认 BLAS  ثلاث字母全称与"为什么能合并事务"的机制。
读取头文件顶部的架构注释（BLAST 全称与设计动因通常在那里），以及 `onFrameAvailable` 回调如何驱动"buffer 与事务合并"。



**结论先行**：BLASTBufferQueue（下称 BBQ，Android 12 引入）的核心目的只有一句——**把"buffer 提交"与"SurfaceControl 事务（位置/尺寸/变换/crop 等）"合并进同一笔事务，一次性原子提交给 SurfaceFlinger**，从而消除旧架构中两者分两次 Binder 上报导致的帧错位（buffer 变了但 geometry 还是上一帧），并顺带把背压与 buffer 生命周期收归客户端控制。

> 源码基线：native 侧 `android_frameworks_native/libs/gui/BLASTBufferQueue.cpp`（16.0 单仓，行号实测），Java 侧 `android_frameworks_base_seventeen/graphics/java/android/graphics/BLASTBufferQueue.java`。A15 机制同构。

---

## 一、它要解决什么（旧架构的病根）

旧路径：`Surface.queueBuffer()` → BufferQueue → SurfaceFlinger 的 `GLConsumer/Layer` 去 acquire；与此同时，客户端**另发一笔** `SurfaceControl.Transaction` 改 geometry。问题有三：

1. **两次独立的 Binder 事务**，buffer 与 geometry 可能在不同 vsync 生效 → 缩放/旋转时抖动、撕裂。
2. **事务是异步的**（one-way），客户端无法知道 buffer 何时被 latch，做不了精确同步。
3. **背压不可控**：BufferQueue 满了之后的行为由 SF 端决定，客户端难以按自身节奏节流。

---

## 二、BBQ 的实现手段（源码可验证）

| 目的             | 关键方法 / 位置                                              | 机制                                                         |
| ---------------- | ------------------------------------------------------------ | ------------------------------------------------------------ |
| 本地消费者       | `BLASTBufferQueue.cpp:230-246`                               | 进程内 `createBufferQueue()`，`BLASTBufferItemConsumer` 作为消费者，`setFrameAvailableListener(this)` 回连自己 |
| 收 buffer 进事务 | `acquireNextBufferLocked()` `:590`                           | `acquireBuffer()` 拿到 `BufferItem`（`:623`），把 buffer 塞进 `Transaction::setBuffer()`（`:690`），连同 dataspace/HDR/damage/transform/crop（`:692-710`） |
| 合并 geometry    | `mergePendingTransactions()` `:1075`                         | 按 `frameNumber` 把客户端排队的 `SurfaceControl.Transaction` 合并进同一笔事务（`:1084 t->merge()`）——**这就是"原子"的实现** |
| 一次提交         | `:749` `t->setApplyToken(mApplyToken).apply(false, true)`    | 用专属 apply token、one-way Binder 提交，保证顺序且不阻塞客户端线程（头文件 `:330-331` 注释） |
| 帧同步           | `syncNextTransaction()` `:902` / `onFrameAvailable()` `:794` | 提供回调，让 WMShell 等调用方在"buffer 已加入事务"时注入自己的事务，实现同步事务 |
| 背压             | `updateBufferReleaseProducer()` → `:323 eEnableBackpressure`，`:238 setDequeueTimeout(MAX)`，`:261 setMaxDequeuedBufferCount(2)` | 渲染侧 dequeue 会阻塞，倒逼按 SF 消费节奏生产                |
| 生命周期         | `makeReleaseBufferCallbackThunk()` `:676`、`releaseBufferCallback()` `:112` | buffer 被 SF 释放后回调客户端，配合 `mSubmitted`（`:654`）管理已提交 buffer |

流程骨架：

```
生产者 queueBuffer → onFrameAvailable(:794)
   → acquireNextBufferLocked(:590)
        → acquireBuffer(:623)
        → Transaction.setBuffer + geometry(:690-710)
        → mergePendingTransactions(:1075)   ← buffer 与窗口事务合一
        → apply(:749)  → SurfaceFlinger 一次 latch
   → SF latch 完成 → transactionCallback(:416) / releaseBufferCallback(:112)
```

---

## 三、目的的本质：从"两个对象两次上报"到"一个对象一次上报"

BBQ 相当于在客户端进程里放了一个**适配器**：对外暴露 `IGraphicBufferProducer`（`getIGraphicBufferProducer()` `:91`）伪装成普通 Surface 给 RenderThread 用；对内把消费者拿到的 buffer 翻译成一笔事务。于是：

- **一致性**：buffer 与 transform/crop/destination frame 在同一事务里，天然不会错位；
- **低延迟**：省掉客户端→SF 的额外 Binder 往返，acquire 在本地完成；
- **可同步**：`syncNextTransaction` 让窗口动画、截图、Wallpaper 等需要"帧级同步"的场景有了确定锚点（Java 侧 `nativeSyncNextTransaction` `BLASTBufferQueue.java:37`）；
- **可节流**：背压 + release callback 让"生产过快"变成可控阻塞，而不是无界堆积。

---

## 四、速查表

| 你关心的点       | 看哪里                                                       |
| ---------------- | ------------------------------------------------------------ |
| 一句话目的       | 本文结论 + `BLASTBufferQueue.cpp:690,746,749`                |
| 为什么不会帧错位 | `mergePendingTransactions()` `:1075`                         |
| 背压怎么来的     | `:238,261,323`                                               |
| 同步事务怎么用   | `syncNextTransaction()` `:902`，Java `:37`                   |
| 调试 trace       | `BBQ_TRACE` 宏 `:130`，Perfetto 里搜 `QueuedBuffer - <name>BLAST#<id>`（`:241`） |

---

需要继续拆哪一块？可选：① `syncNextTransaction` 与 WMShell 同步事务的完整调用链；② 背压（backpressure）与 `maxDequeuedBufferCount` 的帧率影响；③ 与旧 `GLConsumer` 架构的逐项对比。