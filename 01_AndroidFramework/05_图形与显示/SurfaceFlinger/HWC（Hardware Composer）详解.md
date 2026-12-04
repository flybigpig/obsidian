# HWC（Hardware Composer）详解

> HWC 是 Android 显示系统中的**硬件合成器 HAL**：把 SurfaceFlinger 提交的多层 layer 通过硬件（显示控制器 / GPU 组合管线）合成并输出到屏幕。
> 核心思想：**能交给硬件做的合成就交给硬件，尽量少让 GPU 参与**——省电、省带宽、保证流畅度。
> 本笔记基于本机 aosps checkout（Android 15 时代，Composer 3 / AIDL）实际源码核实。

---

## 一、源码位置（本 checkout 实测）

| 层级 | 本 checkout 实际路径 | 说明 |
|------|---------------------|------|
| **SF 侧主封装** | `platform_frameworks_native/services/surfaceflinger/DisplayHardware/HWComposer.cpp`（1294 行）/.h（585 行） | SF 对 Composer HAL 的封装：validate/present、fence、回调分发 |
| **HWC2 抽象层** | `platform_frameworks_native/services/surfaceflinger/DisplayHardware/HWC2.h`（466 行）/.cpp | `HWC2::Display`/`HWC2::Layer` 接口 + impl（HIDL 时代命名保留） |
| **Composer HAL 基类** | `.../DisplayHardware/ComposerHal.h`（319 行）/.cpp | `Composer::create()` 按服务名选 HIDL(2.x) 或 AIDL(composer3) 实现 |
| **AIDL 实现** | `.../DisplayHardware/AidlComposerHal.h`（311 行）/.cpp | 包装 `composer3::IComposer/IComposerClient`，内部走 **ComposerClientWriter/Reader 命令缓冲** |
| **HIDL 实现** | `.../DisplayHardware/HidlComposerHal.h` | 包装 `graphics.composer@2.x`（V2_1~V2_4） |
| 契约头 | `hardware/libhardware/include/hardware/hwcomposer2.h` | ⚠️ **本 checkout 未拉取** libhardware（aosps 仅含 frameworks_base_15 / kernel_common / platform_frameworks_native / platform_system_core 四个仓库），该文件是标准 AOSP 路径 |

> **演进脉络**：HWC1（`hwcomposer.h`，`hw_module_t` 传统 HAL）→ HWC2（`hwcomposer2.h`，函数指针 vtable，Android 7~13）→ 现代 Composer HAL（`android.hardware.graphics.composer@2.x` HIDL，Android 14+ 逐步迁移到 `composer3` AIDL + command-buffer 批量命令）。本 checkout 的 SurfaceFlinger 同时支持 2.x HIDL 与 composer3 AIDL 两条通路（`ComposerHal.cpp` 按 serviceName 分发）。

---

## 二、HWC 在显示体系中的位置（一条完整链路）

```
App (Canvas/Skia) ──┬─ GLES 渲染 → BufferQueue
                    └─ 直接 dequeue → GraphicBuffer
                            │
              BufferQueue (Producer/Consumer)
                            │
                    SurfaceFlinger (合成决策)
                            │  acquireBuffer / Layer 状态
                            ▼
              HWComposer (SurfaceFlinger 内封装)
                            │  validate / present
                            ▼
        ┌────────────────────────────┐
        │  Composer HAL (厂商实现)     │
        │  ├── 硬件合成 (overlay/DSC)  │ ← 无 GPU，硬件管线
        │  └── GPU 合成 (CLIENT)      │ ← 回退，GLES 合成
        └────────────────────────────┘
                            │
                     显示控制器 / HDMI
```

关键分工：
- **SurfaceFlinger** 决定**哪一层交给谁合成**（每帧做合成策略）。
- **HWC** 通过 validate 告诉 SF 哪些层它能硬件合成（`DEVICE`），哪些它做不了、必须由 SF 用 GPU 合成进 client target（`CLIENT`）。
- 理想的省电状态：所有层都由 HWC 硬件合成，GPU 完全不参与。

---

## 三、HWC2 核心数据模型（来自标准契约 `hwcomposer2.h`）

**1. 组合类型 `hwc2_composition_t`**：
- `HWC2_COMPOSITION_CLIENT` — 客户端（SF/GPU）合成到 client target buffer，HWC 不得改此类型。
- `HWC2_COMPOSITION_DEVICE` — HWC 用硬件 overlay 合成；validate 时 HWC 可要求改回 CLIENT。
- `HWC2_COMPOSITION_SOLID_COLOR` — HWC 直接填充纯色（`setLayerColor`），不需要 buffer。
- `HWC2_COMPOSITION_CURSOR` — 硬件光标层，可用 `setCursorPosition` 异步移动位置；不支持则退回 DEVICE/CLIENT。
- `HWC2_COMPOSITION_SIDEBAND` — 侧带流层（需 `SIDEBAND_STREAM` 能力），内容更新不走 validate/present 同步。

**2. 能力 `hwc2_capability_t`**：
- `HWC2_CAPABILITY_SIDEBAND_STREAM` — 支持侧带流。
- `HWC2_CAPABILITY_SKIP_CLIENT_COLOR_TRANSFORM` — HWC 自己应用颜色变换，SF 不用做。
- `HWC2_CAPABILITY_PRESENT_FENCE_IS_NOT_RELIABLE` — present fence 不可靠（仅 HWC1 模拟场景，HWC2 永远不置位）。
- `HWC2_CAPABILITY_SKIP_VALIDATE` — 可跳过 validateDisplay 直接 present，加速无变化帧。

**3. 回调**：HOTPLUG、REFRESH、VSYNC、VSYNC_2_4、VSYNC_PERIOD_TIMING_CHANGED、SEAMLESS_POSSIBLE。

**4. 显示属性**：WIDTH/HEIGHT（像素）、VSYNC_PERIOD（纳秒）、DPI_X/Y（DPI×1000）、CONFIG_GROUP。

**5. 混合模式 `hwc2_blend_mode_t`**：NONE、PREMULTIPLIED、COVERAGE。

> 本 checkout 的 SF 侧对应物：`HWC2.h` 中 `HWC2::Display` 接口（行 98-206）提供 `validate()/present()/acceptChanges()/setClientTarget()/getChangedCompositionTypes()/getReleaseFences()/setPowerMode()/setVsyncEnabled()` 等；`ComposerCallback`（行 81-95）对应 HOTPLUG/VSYNC/REFRESH 等回调。类型定义已迁移到 AIDL 生成头 `aidl/android/hardware/graphics/composer3/{Composition,Capability,DisplayCapability}.h`。

---

## 四、核心协议：validate → present（每帧流程）

### 4.1 标准流程（HWC2 契约）

1. **`createLayer` / `destroyLayer`** — SF 为每个可见 layer 创建 HWC layer 句柄。
2. **`setLayerBuffer`** — 把层绑定的 `buffer_handle_t`（GraphicBuffer）交给 HWC。
3. 设置层状态：`setLayerDisplayFrame`（显示区域）、`setLayerSourceCrop`（裁剪）、`setLayerZOrder`、`setLayerBlendMode`、`setLayerTransform`、`setLayerPlaneAlpha`、`setLayerColor` 等。
4. **`validateDisplay`** — 核心！HWC 检查当前层组合能否硬件合成：
   - 若全部能 → 返回 0 changes，类型不变。
   - 若某些层做不了 → 要求改类型为 `CLIENT`（返回 outNumTypes / outNumRequests）。
5. SF 读取请求 → 把被拒的层改回 `CLIENT` → 用 GLES 合成进 **client target**（`setClientTarget` 提交该 buffer）→ 再次 validate。
6. **`acceptDisplayChanges`** — 接受 HWC 要求的类型变更（若 validate 未调用返回 `HWC2_ERROR_NOT_VALIDATED`）。
7. **`presentDisplay`** — 提交合成，返回 **present fence**（该帧真正上屏的时间点）。若 `SKIP_VALIDATE` 能力开启，SF 可跳过 validate 直接 present，失败再回退。

### 4.2 本 checkout 的实际实现（HWComposer.cpp 走读）

**`getDeviceCompositionChanges`（HWComposer.cpp:506）** 是 SF 每帧调用的入口，实现了快路径：

```cpp
// 是否可跳过 validate：
// 1. 上一帧尚未 present，或已过最早 present 时间（否则可能过早 present）
// 2. 无 client composition（否则必须先渲染 client target buffer）
const bool canSkipValidate = [&] {
    if (frameUsesClientComposition) return false;          // 有 CLIENT 层必须 validate
    if (!earliestPresentTime) return true;                 // 支持期望 present 时间 → 可跳过
    return std::chrono::steady_clock::now() >= *earliestPresentTime;
}();

if (canSkipValidate) {
    // presentOrValidate：HWC 尝试直接 present（state==1 表示 Present Succeeded）
    error = hwcDisplay->presentOrValidate(expectedPresentTime, frameInterval.getPeriodNsecs(),
                                          &numTypes, &numRequests, &outPresentFence, &state);
    if (state == 1) {
        getReleaseFences(&releaseFences);
        displayData.lastPresentFence = outPresentFence;
        displayData.validateWasSkipped = true;   // 跳过 validate 成功
        return NO_ERROR;
    }
    // Present failed but Validate ran → 落到慢路径
} else {
    error = hwcDisplay->validate(expectedPresentTime, frameInterval.getPeriodNsecs(),
                                 &numTypes, &numRequests);
}
ALOGV("SkipValidate failed, Falling back to SLOW validate/present");
// 慢路径：getChangedCompositionTypes 取被拒层 → SF 改 CLIENT → setClientTarget → acceptChanges
```

**`presentAndGetReleaseFences`（HWComposer.cpp:627）** 是 present 出口：

```cpp
if (displayData.validateWasSkipped) {
    // 跳过 validate 时命令缓冲未冲刷，这里显式 flush
    mComposer->executeCommands(hwcDisplay->getId());
    return NO_ERROR;
}
auto error = hwcDisplay->present(&displayData.lastPresentFence);   // 真正上屏
hwcDisplay->getReleaseFences(&releaseFences);                      // 拿 release fence
displayData.releaseFences = std::move(releaseFences);
```

关键点：**命令不是逐条 IPC 发送的**——`ComposerHal` 把 `setLayer*` 等命令编码进共享内存的 **command-buffer**（`ComposerClientWriter`），`present`/`executeCommands` 时才 flush 给 HAL，减少 binder 事务次数。

---

## 五、fence 与 buffer 生命周期（同步关键）

HWC 体系用 **fence**（`sync_fence`）做跨 CPU/GPU/显示硬件的同步：
- **release fence**：消费者（HWC）读完后才释放 buffer → 生产者才能再 dequeue 写入。
- **present fence**：信号帧真正上屏的垂直同步点，SF 据此计算帧时间戳、判断卡顿（jank）。
- HWC 正确处理 fence 是**不撕裂（tearing）、不丢帧（jank）**的基石。

本 checkout 证据（HWComposer.cpp）：
- `getLayerReleaseFence`（:616）— 按 layer 查 release fence，`Fence::NO_FENCE` 兜底。
- `getPresentFence`（:606）/ `getPresentTimestamp`（:611）— SF 帧统计与 jank 判断的数据源。
- `setVsyncEnabled`（:471）— 内部 `vsyncEnabledLock` 去重后调 HWC，SFTRACE 打点 `HW_VSYNC_ON_<id>`。

---

## 六、SurfaceFlinger 侧封装逐文件说明

| 文件 | 职责 |
|------|------|
| `HWComposer.h/.cpp` | SF 主入口：构造时 `mComposer->registerCallback(callback)`（:115）；每帧 `getDeviceCompositionChanges` → `presentAndGetReleaseFences`；`setClientTarget`（:494，slot+target+acquireFence+dataspace+hdrSdrRatio）；`setPowerMode`（:669，OFF 先禁 vsync，DOZE 需 `supportsDoze` 查询）；`setActiveColorMode`（:457）；vsync 使能 |
| `HWC2.h/.cpp` | HIDL 时代接口命名保留：`HWC2::Display` 抽象（validate/present/acceptChanges/getChangedCompositionTypes/setClientTarget/setColorMode/setColorTransform/setPowerMode/setVsyncEnabled/presentOrValidate 等）+ `impl::Display`；`ComposerCallback` 回调接口 |
| `ComposerHal.h/.cpp` | HAL 抽象基类；`Composer::create(serviceName)` 按厂商注册的 vintf 服务选择 HIDL 2.x 或 AIDL composer3 实现 |
| `AidlComposerHal.h/.cpp` | composer3 实现：持 `ComposerClientWriter/Reader`，把 SF 高层调用编码为 command-buffer 批量命令，`executeCommands()` 显式冲刷 |
| `HidlComposerHal.h` | 2.x HIDL 实现（同一 Composer 接口的兼容通路） |
| `VirtualDisplaySurface.h` / `FramebufferSurface.h` | 虚拟显示与 framebuffer target 的 buffer 管理 |

> 旧版 HWC1 兼容适配层（`hwc2on1adapter`、`hwc2onfbadapter`）在 android_hardware 仓库中，本 checkout 未包含。

---

## 七、合成策略与省电逻辑

SF 每帧做的决策（目标：**尽可能多走 DEVICE，最小化 GPU 开销**）：
- **全 DEVICE**：所有层 HWC 硬件合成，GPU 完全空闲 → 最省电（如看视频、息屏 AOD 常显）。
- **部分 CLIENT**：部分层（如不透明动画、特效）需 GPU 合成。
- **全 CLIENT**：复杂场景（大量缩放/模糊/特效）HWC 能力不足，全部 GPU 合成进 client target。

HWC 还常做：**layer 合并（merging）**、带宽管理、**display power mode**（ON/OFF/DOZE/DOZE_SUSPEND）、**color mode 切换**（`setActiveConfig`、`setColorTransform`）、HDR 元数据透传、可变刷新率（VRR，`setActiveConfigWithConstraints`）等——后者在本 checkout `HWC2.h` 接口中都有对应方法。

---

## 八、HWC1 vs HWC2 vs Composer HAL（演进）

| 维度 | HWC1 | HWC2 | Composer HAL (HIDL/AIDL) |
|------|------|------|--------------------------|
| 接口 | `hw_module_t` 传统 HAL | C 函数指针 vtable | HIDL（2.1~2.4）/ AIDL（composer3） |
| 层模型 | 固定层上限，prepare/set | 动态 `createLayer` | 动态 layer + command-buffer 批量命令 |
| 合成类型 | `HWC_OVERLAY`/`HWC_FRAMEBUFFER` | CLIENT/DEVICE/SOLID_COLOR/CURSOR/SIDEBAND | 同 HWC2 概念（AIDL `Composition` 枚举） |
| 同步 | retire fence | release/present fence | 同 HWC2 + 更细粒度（含 VRR 时序） |
| 现状 | 已废弃 | 过渡 | 现代设备标准（A14+ 逐步 AIDL 化） |

---

## 九、一句话总结

HWC 是 Android **把"合成"从 GPU 卸载到显示硬件** 的关键 HAL——通过 validate/present 两阶段协议，SF 每帧与 HWC 协商每层由谁合成，用 fence 同步 buffer 生命周期，在"省电（纯硬件合成）"与"灵活（GPU 兜底）"之间做权衡。SF 侧封装在本 checkout 的 `platform_frameworks_native/services/surfaceflinger/DisplayHardware/`（HWComposer.cpp + HWC2.h + ComposerHal 双实现），现代契约走 `android.hardware.graphics.composer3`（AIDL）。

---

## 十、学习路径衔接

- **上游**：`AOSP 图形显示链路 - WMS·BLAST·SurfaceFlinger·HWC.md`（全链路一条线）→ 本笔记深入 HWC 本体。
- **旁支**：`SurfaceFlinger体系化深度分析.md`、`SurfaceFlinger-android10.md`、`Android 显示系统概述.md`。
- **实战工具**：`Android Systrace 基础知识 - Vsync 解读`、`SurfaceFlinger 解读`（systrace 上 `HW_VSYNC_ON_*`、present fence、jank 特征）。
- **调试命令**：`adb shell dumpsys SurfaceFlinger --display-id`、`dumpsys SurfaceFlinger`（看 layer 合成类型分配）、`adb shell dumpsys gfxinfo`。
