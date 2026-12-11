# obsidian

#### 介绍
个人文档资料 —— Android / AOSP / 系统开发知识笔记库，以 Obsidian 组织，按模块分类归档文档与资料。

这是一个链接 [菜鸟教程](https://flybigpig.github.io/obsidian)

#### 软件架构

仓库按「一级编号模块 + 二级主题目录」组织，每个二级目录下为该主题的 Markdown 笔记、图片与源码附件。

#### 目录结构（1–2 级）

```text
obsidian/
├── 00_Android开发高手课/
│   └── docs/
├── 01_AndroidFramework/
│   ├── 01_启动流程/
│   ├── 02_Binder与IPC/
│   ├── 03_系统服务/
│   ├── 04_输入系统/
│   ├── 05_图形与显示/
│   ├── 06_界面与Launcher/
│   ├── 07_框架基础/
│   ├── 08_源码与实战/
│   └── 09_面试与专题/
├── 02_应用开发/
│   ├── 01_AdvancedAndroid/
│   ├── 03_性能优化/
│   └── App开发笔记/
├── 03_AOSP与系统构建/
│   ├── 01_AndroidFrameworkTutorial/
│   ├── 02_编译与构建/
│   └── 03_SELinux权限配置/
├── 04_基础技术/
│   ├── 01_C++与JVM/
│   ├── 02_Linux与内核/
│   └── 03_HAL/
├── 05_车载与鸿蒙/
│   ├── 01_车载/
│   └── 02_鸿蒙/
├── 06_实操工程/
│   ├── drives/
│   └── wslproject/
├── 07_AI与算法/
│   ├── Ai_Guide/
│   ├── agent/
│   └── algo/
├── 08_资料与杂记/
│   ├── Android开发高手课(极客时间)/
│   ├── 个人合集/
│   ├── 其他/
│   ├── 日记/
│   ├── 资料库/
│   └── 随笔杂记/
├── 09_资源与附件/
│   ├── assest/
│   ├── pdf/
│   └── pic/
├── 101_target-developer/
│   ├── 00-总览/
│   ├── 01-安全-TrustChain/
│   ├── 02-存储-Storage/
│   ├── 03-SystemOS/
│   ├── 04-虚拟化-Virtualization/
│   ├── 05-Display-SF与Weston/
│   ├── 06-Connectivity/
│   ├── 07-TBOX-车联网/
│   ├── 08-HWC与GPU/
│   ├── 09-Camera-Driver/
│   ├── 10-Audio-Driver/
│   ├── 11-EVS/
│   ├── 12-Performance-系统性能/
│   ├── 13-Memory-内存/
│   ├── 14-Power/
│   ├── 15-Android-Framework/
│   └── 99-附录/
├── 10_Target_Developer/
│   ├── 00_总纲/
│   ├── 01_框架核心/
│   ├── 02_图形显示/
│   ├── 03_系统底座/
│   ├── 04_车载专项/
│   ├── 05_媒体驱动/
│   └── 99_面试题库/
└── Excalidraw/
```

#### 模块说明

| 一级目录 | 说明 |
|------|------|
| 00_Android开发高手课 | 极客时间《Android开发高手课》全文笔记，含 `mkdocs.yml` 站点配置 |
| 01_AndroidFramework | Framework 机制主线：启动流程、Binder/IPC、系统服务、输入系统、图形显示、界面与 Launcher、面试专题 |
| 02_应用开发 | 应用层：AdvancedAndroid、性能优化、App 开发笔记 |
| 03_AOSP与系统构建 | AndroidFrameworkTutorial（JNI/AOSP/Binder/HAL）、编译与构建、SELinux 权限配置 |
| 04_基础技术 | C++ 与 JVM、Linux 与内核、HAL |
| 05_车载与鸿蒙 | 车载、鸿蒙（HiCar 等） |
| 06_实操工程 | 驱动示例、WSL C/C++ 工程 |
| 07_AI与算法 | AI 指南、Agent、算法 |
| 08_资料与杂记 | 课程资料、个人合集、资料库（OpenGL/ffmpeg/音视频/美颜）、日记随笔 |
| 09_资源与附件 | apk 示例、服务示例、app 源码、HTML 附件、PDF、图片 |
| 101_target-developer | Target Developer 体系（总览、安全、存储、虚拟化、显示、Connectivity、TBOX、GPU、Camera、Audio、EVS、性能、内存、电源、Framework） |
| 10_Target_Developer | Target Developer 体系（总纲、框架核心、图形显示、系统底座、车载专项、媒体驱动、面试题库） |
| Excalidraw | Excalidraw 绘图附件 |

#### 使用说明

1.  使用 Obsidian 打开本仓库根目录作为 Vault。
2.  `00_Android开发高手课` 为独立 MKDocs 站点，可通过 `mkdocs.yml` 配置并 `mkdocs serve` 本地预览 / `mkdocs build` 发布。
3.  各模块按主题目录归档 Markdown 笔记、图片与源码附件。

#### 参与贡献

1.  Fork 本仓库
2.  新建 Feat_xxx 分支
3.  提交代码
4.  新建 Pull Request
