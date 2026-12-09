# SELinux 权限配置

> 本文件夹整理了 Linux 服务端与 AOSP 两套 SELinux 权限配置方法。

## 目录

- [[Linux SELinux 权限配置指导]] — 服务器 / 通用 Linux（RHEL、CentOS、Ubuntu 等）
- [[AOSP SELinux 权限配置指导]] — Android 源码树中的 sepolicy 定制

## 两套体系的根本差异

| 维度 | Linux 服务端 | AOSP |
|---|---|---|
| 策略位置 | `/etc/selinux/targeted/` | `system/sepolicy/` + `device/*/sepolicy/` |
| 修改方式 | 运行时 `semanage` / `semodule` | 改源码 → `m sepolicy` → 刷机 |
| 标签调整 | `semanage fcontext` + `restorecon` | 改 `file_contexts` → 重编 |
| 布尔值 | 大量可用，`setsebool -P` | 少量，Android 有 `permissive` 域 |
| neverallow | 少见 | 频繁触发，跨版本快照校验 |
| 兼容性 | 无 | `prebuilts/api/` 向前兼容校验 |

## 快速决策

```
权限被拒
  ├─ Linux 服务端
  │   ├─ audit2why → 布尔值 → setsebool -P
  │   ├─ 文件路径 → semanage fcontext + restorecon
  │   ├─ 端口 → semanage port
  │   └─ 进程间 → audit2allow 模块
  └─ AOSP
      ├─ 有源码 → 抓 AVC → 写 .te → m sepolicy → 刷机
      └─ 无源码 → 只能改分区/刷机，或 setenforce 0 临时
```
