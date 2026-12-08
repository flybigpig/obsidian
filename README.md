# obsidian

#### 介绍
个人 Android / AOSP / 系统开发知识笔记库，以 Obsidian 组织，按模块分类归档文档与资料。

这是一个链接 [菜鸟教程](https://flybigpig.github.io/obsidian)

#### 模块结构

```
obsidian/
├── 00_Android开发高手课          # 极客时间《Android开发高手课》全文笔记（docs/ + mkdocs.yml）
├── 01_AndroidFramework          # Android Framework 源码与机制
│   ├── 01_启动流程
│   ├── 02_Binder与IPC
│   ├── 03_系统服务
│   ├── 04_输入系统
│   ├── 05_图形与显示
│   ├── 06_界面与Launcher
│   ├── 07_框架基础
│   ├── 08_源码与实战
│   └── 09_面试与专题
├── 02_应用开发                  # 应用层开发
│   ├── 01_AdvancedAndroid
│   ├── 03_性能优化
│   └── App开发笔记
├── 03_AOSP与系统构建            # AOSP 系统与构建
│   ├── 01_AndroidFrameworkTutorial
│   ├── 02_编译与构建
│   └── 03_SELinux权限配置
├── 04_基础技术                  # 底层基础
│   ├── 01_C++与JVM
│   ├── 02_Linux与内核
│   └── 03_HAL
├── 05_车载与鸿蒙                # 车载与鸿蒙
│   ├── 01_车载
│   └── 02_鸿蒙
├── 06_实操工程                  # 实操工程
│   ├── drives
│   └── wslproject
├── 07_AI与算法                  # AI 与算法
│   ├── Ai_Guide
│   ├── agent
│   └── algo
├── 08_资料与杂记                # 资料与杂记
│   ├── Android开发高手课(极客时间)
│   ├── 个人合集
│   ├── 其他
│   ├── 日记
│   ├── 资料库
│   └── 随笔杂记
├── 09_资源与附件                # 资源与附件
│   ├── assest
│   ├── pdf
│   └── pic
├── Excalidraw                   # 绘图附件
├── README.md
└── index.html
```

#### 使用说明

1.  使用 Obsidian 打开本仓库根目录作为 Vault。
2.  `00_Android开发高手课` 模块为独立 MKDocs 站点，可通过 `mkdocs.yml` 配置并 `mkdocs serve` 本地预览 / `mkdocs build` 发布。
3.  各模块按主题目录归档 Markdown 笔记、图片与源码附件。

#### 参与贡献

1.  Fork 本仓库
2.  新建 Feat_xxx 分支
3.  提交代码
4.  新建 Pull Request
