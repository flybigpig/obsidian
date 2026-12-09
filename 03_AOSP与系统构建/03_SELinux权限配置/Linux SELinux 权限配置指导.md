---
tags:
  - Linux
  - SELinux
  - 权限配置
created: 2026-12-07
---

# Linux SELinux 权限配置指导

## 一、先定位：权限问题到底在哪一层

SELinux 拒绝的典型症状：服务启动失败 / 文件读不到 / 端口绑定失败，日志里是 `Permission denied`，但 `ls -l` 权限明明是对的。

```bash
getenforce                      # Enforcing / Permissive / Disabled
setenforce 0                    # 临时切 Permissive 验证（重启失效）
# 切到 Permissive 后问题消失 → 确认是 SELinux
setenforce 1                    # 记得切回来
```

> 不要直接 `SELINUX=disabled` 了事 —— 关掉的是整套安全机制，且重新启用后标签会大面积错乱。

## 二、三类最常见的「权限问题」和对应解法

SELinux 管的是**标签 + 策略**，不是 unix 权限位。90% 的问题属于下面三类。

### 场景 1：文件/目录标签不对（最常见）

比如把网站文件放到 `/data/www`，Nginx 读不了：

```bash
ls -Z /data/www                    # 看当前标签
# drwxr-xr-x. root root unconfined_u:object_r:default_t:s0  ← 错误，default_t

# 查策略认为这个路径应该是什么标签
semanage fcontext -l | grep -E '/var/www|/data'

# 方案 A：用标准路径的标签（推荐）
semanage fcontext -a -t httpd_sys_content_t '/data/www(/.*)?'
restorecon -Rv /data/www

# 方案 B：直接 chcon（不持久，semanage 重建时丢失，仅临时）
chcon -t httpd_sys_content_t -R /data/www
```

关键区别：

- `semanage fcontext -a` 改的是**策略里的规则**，`restorecon` 才生效，重启和策略重载都保留 → **应该用这个**
- `chcon` 直接改文件扩展属性，下次 `restorecon` 或 rpm 更新会被打回原形 → **只用于临时验证**

Nginx 常用标签：

| 标签 | 用途 |
|---|---|
| `httpd_sys_content_t` | 静态内容（只读） |
| `httpd_sys_rw_content_t` | 需要写的目录（上传/缓存） |
| `httpd_sys_script_exec_t` | CGI/脚本可执行 |
| `httpd_log_t` | 日志目录 |

### 场景 2：端口不在允许范围

绑定非标端口（如 Nginx 想监听 8080）被拒：

```bash
semanage port -l | grep http_port_t
# http_port_t   tcp   80, 81, 443, 488, 8008, 8009, 8443, 9000

semanage port -a -t http_port_t -p tcp 8080
# 已存在则用 -m 修改
semanage port -m -t http_port_t -p tcp 8080
```

### 场景 3：布尔值（Boolean）可一键放行

布尔值是官方预留的「开关」，比写策略安全得多：

```bash
semanage boolean -l
getsebool -a | grep httpd

setsebool -P httpd_enable_homedirs on      # -P = 永久（重启保留）

setsebool -P httpd_can_network_connect on          # httpd 主动发网络请求（反代/API）
setsebool -P httpd_can_network_connect_db on       # httpd 连数据库
setsebool -P httpd_use_nfs on                      # 访问 NFS
setsebool -P httpd_unified on                      # 统一读写所有 httpd 内容
```

## 三、排查拒绝的标准流程

```bash
# 1. 复现问题后，查 AVC 拒绝日志
ausearch -m avc -ts recent
grep -E 'denied|AVC' /var/log/audit/audit.log | tail -20

# 2. 用 audit2why 解释原因
ausearch -m avc -ts today | audit2why
```

`audit2why` 输出示例：

```
    Was caused by:
        The boolean httpd_can_network_connect was set incorrectly.
    Allow access by executing:
        # setsebool -P httpd_can_network_connect 1
```

**永远先看 `audit2why` 的建议** —— 能开布尔值就别写策略。

## 四、实在没有开关，才写策略模块

```bash
# 生成
ausearch -m avc -ts today | audit2allow -M mylocal -p
# 生成 mylocal.te / mylocal.pp

# 先看内容是否合理（警惕 allow * :* * 之类过宽规则）
cat mylocal.te

# 加载
semodule -i mylocal.pp
semodule -l | grep mylocal
```

原则：**audit2allow 生成的规则必须人工审查**，它只会照抄日志，不会考虑最小权限。

## 五、快速决策树

```
权限被拒
  ├─ ls -l 权限也对、属主也对 → 是 SELinux
  │   ├─ audit2why 建议布尔值 → setsebool -P xxx on
  │   ├─ audit2why 建议 TE 规则
  │   │   ├─ 文件路径 → semanage fcontext -a -t <类型> + restorecon
  │   │   ├─ 端口     → semanage port -a -t <类型> -p tcp <端口>
  │   │   └─ 进程间   → audit2allow 写模块（人工审查后加载）
  │   └─ 自定义类型 → semanage fcontext 定义 + 写 .te
  └─ ls -l 权限不对 → 先修 unix 权限，跟 SELinux 无关
```

## 六、三个容易踩的坑

1. **`chcon` 会被覆盖** —— 所有改动优先用 `semanage fcontext` + `restorecon`。
2. **复制文件丢失标签** —— `cp` 默认按目标路径继承标签；`cp -a` / `rsync -a` 保留源标签。跨机迁移后务必 `restorecon -Rv <目录>`。
3. **布尔值不加 `-P` 重启失效**，`-P` 的改动写在 `/etc/selinux/targeted/modules/active/booleans.local`。

## 七、参考

- [Red Hat: Creating and enforcing an SELinux policy for a custom application](https://docs.redhat.com/zh-cn/documentation/red_hat_enterprise_linux/10/html/using_selinux/creating-and-enforcing-an-selinux-policy-for-a-custom-application)
- [Gentoo Wiki: Creating your own policy module file](https://wiki.gentoo.org/wiki/SELinux/Tutorials/Creating_your_own_policy_module_file)
- [openSUSE: WritingPolicy](https://en.opensuse.org/Portal:SELinux/WritingPolicy)
