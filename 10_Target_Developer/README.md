# 10_Target_Developer · 索引

> 面向 **合肥 / 深圳** 车载系统岗位的开发者知识库
> 覆盖 15 个方向：安全、存储、system os、虚拟化、display（SF & Weston）、connectivity、TBOX、HWC/GPU、camera driver、audio driver、EVS、system 性能优化、内存、power、Android FW

## 怎么用这个库

```
先读  00_总纲/知识地图.md          ← 看清 15 个方向怎么串联、先学什么
再读  对应方向的 0. 概览与学习路线  ← 定位自己在该方向的位置
然后  1. 逐节教程 → 2. 源码拆解    ← 系统学习
最后 /99_面试题库/                 ← 按方向刷题
```

每个方向目录统一四件套：

| 文件 | 作用 |
|------|------|
| `0. 概览与学习路线.md` | 方向定位、能力模型、学习顺序、常见误区 |
| `1. 逐节教程.md` | 从零到能上手的连贯教程（分节，每节含要点+练习） |
| `2. 源码拆解.md` | 关键路径源码级走读（文件:行号、调用链、数据结构） |
| `3. 面试题.md` | 高频题 + 追问链 + 参考答案要点 |

## 目录结构

```
10_Target_Developer/
├── 00_总纲/
│   ├── 知识地图.md              ★ 跨方向依赖图、三条学习主线
│   ├── 岗位方向对照表.md         ★ 15 方向 ↔ 源码仓 ↔ 面试权重
│   └── 学习计划.md              ★ 8/12/16 周三种节奏的排期
├── 01_框架核心/                 最容易切入、跨行业可迁移
│   ├── 1.1_Android_FW/          软件工程地基
│   ├── 1.2_system_os/           设备能不能起来
│   └── 1.3_system性能优化/       横切能力
├── 02_图形显示/                 车载座舱核心、薪资高
│   ├── 2.1_display_SF与Weston/
│   ├── 2.2_HWC_GPU/
│   └── 2.3_EVS/
├── 03_系统底座/                 门槛高、竞争少
│   ├── 3.1_安全/
│   ├── 3.2_存储/
│   ├── 3.3_虚拟化/
│   ├── 3.4_内存/
│   └── 3.5_power/
├── 04_车载专项/                 行业绑定强
│   ├── 4.1_TBOX/
│   └── 4.2_connectivity/
├── 05_媒体驱动/                 偏驱动岗
│   ├── 5.1_camera_driver/
│   └── 5.2_audio_driver/
└── 99_面试题库/
    ├── 题库总集.md              ★ 全部题目汇总（按难度分级）
    └── 按方向索引.md
```

## 方向速查

| 编号 | 方向 | 难度 | 车载刚需 | 主要源码仓 |
|------|------|------|----------|-----------|
| 1.1 | Android FW | ★★ | ● | frameworks/base |
| 1.2 | system os | ★★ | ● | system/core/init |
| 1.3 | system 性能优化 | ★★★ | ● | 全栈（无单一仓） |
| 2.1 | display (SF/Weston) | ★★★★ | ●◎ | frameworks/native |
| 2.2 | HWC/GPU | ★★★★ | ●◎ | hardware/interfaces/graphics |
| 2.3 | EVS | ★★★ | ● | packages/services/Car |
| 3.1 | 安全 | ★★★ | ●◎ | system/sepolicy |
| 3.2 | 存储 | ★★★ | ○ | system/vold |
| 3.3 | 虚拟化 | ★★★★★ | ● | packages/modules/Virtualization |
| 3.4 | 内存 | ★★★ | ○ | system/memory/lmkd |
| 3.5 | power | ★★★ | ● | services/core/java/.../power |
| 4.1 | TBOX | ★★★ | ●◎ | CarService + 厂商 |
| 4.2 | connectivity | ★★★ | ● | packages/modules/Connectivity |
| 5.1 | camera driver | ★★★★ | ● | hardware/interfaces/camera + V4L2 |
| 5.2 | audio driver | ★★★★ | ● | frameworks/av + ALSA/ASoC |

> ● = 常规要求　◎ = 车载明显加权　○ = 加分项

## 与其他目录的关系

- 库内已有学习资料（Gityuan Binder/Input/SurfaceFlinger 系列、车载系列、面试题）保持原样，本目录**做系统化重组与补全**，不复制原文，用 `[[wikilink]]` 索引
- 想查具体实现细节 → 去 `01_AndroidFramework/`、`05_车载与鸿蒙/`
- 本目录解决的问题是：**"这个岗位要什么、我怎么按顺序学、面试会被问到哪一层"**
