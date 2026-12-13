# 运行结构与状态文件

[用户入口](../README.md) · [运维与恢复](operations.md) · [测试指南](testing.md)

## 从命令到操作

[安装器](../install.sh) 下载校验后的单文件 [linux-server-tool.sh](../linux-server-tool.sh)，执行 `--install`。已安装的 `/usr/local/sbin/lts-tool` 不依赖仓库目录或当前工作目录。主脚本末尾用 `BASH_SOURCE` 区分直接运行和测试加载，加载时仍会设置 shell 选项、PATH、语言环境和 umask。

1. `main` 先处理 `--version`、内部 Netplan 生成和 `tailscale` 快捷命令。版本和快捷命令在 root 初始化前返回。内部生成需要 root。
2. 常规管理路径经 `root_check` 确认 systemd 并准备状态目录。文件描述符 9 上的 `flock` 串行化写操作。健康探测、过期清理使用非阻塞锁，忙时跳过。救援和回退在配置初始化之前分派。
3. 菜单 6 的优化、回滚和升级通过内部参数在配置初始化前进入 `run_action`。其余常规命令依次调用 `init_key_config`、`install_self`、`temp_key_expiry_enable`。因此直接运行下载的脚本可能替换已安装版本，状态命令也可能清理到期授权。
4. 主菜单等待选择前解锁。部分子菜单由已安装程序的 `--internal-*` 分支打开，`run_action` 为操作重新取锁，拒绝冲突的待确认修改。临时下载 Shell 会主动释放锁。

## 功能与调用关系

| 模块 | 主要入口 | 可观察结果与约束 |
| --- | --- | --- |
| Tailscale | `tailscale_install` → `dns_verify_safe` → `tailscale_persist` → `tailscale_install_login` | 预检通过后安装，配置自启和退出重启。`tailscale_auth` 另行处理恢复连接和强制授权 |
| DNS | `dns_menu` → `change_dns` 或 `dns_restore_default` | 公共 DNS 按 Netplan、NetworkManager、resolved 的顺序选择。DHCP 恢复比对租约与网卡，再做指定接口查询 |
| SSH | `key_login`、`disable_password_login`、`change_port`、`connection_mode` | 正常变更走 `begin_change`、`finish_change`，再由新连接 `confirm_change` 或由 `rollback` 恢复 |
| 临时密钥 | `temp_key_create` → `temp_key_publish`，`temp_key_expire` → `temp_key_revoke` | 当前授权文件上追加或移除指定公钥。登记撤销后清理文件，残留可重试 |
| 更新 | `update_tool` → `activate_updated_tool` | 同一提交下载和校验，内容变化才备份并替换。子进程加载新版并激活计时任务，避免重复获取主锁 |
| 健康守护 | `health_check` → `health_check_unit` → 对应探针 | tailscaled 返回有效 BackendState 即视为响应。SSH 按生效监听地址用 ssh-keyscan 探测密钥交换 |
| BBR | `bbr_enable`、`bbr_status` | 检查内核支持，设置拥塞算法和默认队列，持久化并核验结果 |
| 系统与网络优化 | `opt_menu` → `opt_apply`、`opt_rollback`、`opt_upgrade` | 写操作取锁并检查 SSH 待确认状态。升级独立调用 APT。查询沿用 `--bbr-status`，`--bbr-enable` 只启用 BBR |

## 文件职责

以下 `BASE` 表示 `/var/lib/linux-server-tool`。不要把这些主机文件复制到仓库。

| 路径 | 何时读写 |
| --- | --- |
| `/etc/lts-tool/root_authorized_keys` | 长期公钥导入源。初始化创建时目录 700、文件 600，已有文件保留 |
| `/etc/lts-tool/temp-key-prefix` | 首次生成或菜单修改时保存，文件 600。每个编号另存自己的文件名 |
| `/root/.ssh/authorized_keys` | root 的实际授权文件。长期导入前已有文件备份为 `BASE/authorized_keys-*.bak`。临时密钥共用当前授权文件，撤销按密钥材料匹配 |
| `BASE/temporary-keys/key-*/` | 无口令私钥、公钥、`key-name`、`created-at`、`valid-days` 及撤销后的 `revoked-at`。旧文件名由 `temp_key_file` 兼容 |
| `BASE/lock`、`BASE/pending`、`BASE/backup-*` | 操作锁、单个待确认标记、SSH 配置与 socket 快照、原会话标识。备份含敏感数据 |
| `BASE/dns-*`、`BASE/dns-default-*` | DNS 变更和恢复默认前的快照与各自的 `restore.sh` |
| `BASE/lts-tool.previous` | 更新器实际替换前保存的程序，不含配置快照 |
| `BASE/health-default-version`、`BASE/temp-key-expiry-version` | 默认启用与清理任务安装的版本标记，实际运行状态应查 systemd |
| `/run/lts-tool-health/` | 各服务的连续失败计数与上次请求重启的开机时间秒数 |

清理旧记录时，创建时间无效会尝试读取公钥文件的修改时间。两者都不可用时会尝试撤销。损坏的有效期记录会报错并跳过，已生成但丢失公钥记录时可能需要人工核对授权文件。不要手动移动、复制或删除登记材料。

### SSH 的变更边界

`begin_change` 验证 sshd 并备份配置、受管服务片段和 socket 状态。`ssh_save_activation` 保存 `ssh.service.d/00-socket.conf` 和 `ssh.socket.d/addresses.conf`。普通变更写入待确认标记并启用回退计时器。导入长期公钥早于配置事务，回退不会删除新加的公钥。

`finish_change` 再次验证，移除已知的 socket 激活依赖，若还有未知依赖则停止。切换和回退均在停服务后检查遗留监听。`ssh_cleanup_orphan_listeners` 仅在服务 inactive 或 failed 时检查，结合监听 PID、可执行文件、监听标识和服务控制组筛选，使用 pidfd 发送 SIGTERM，等待超时不强杀。此筛选旨在排除登录进程，维护时仍需保留控制台。

`rollback` 恢复 SSH 配置及 socket 状态并启动服务。`rescue_public_ssh` 则保留已有快照，取消待确认回退并直接恢复全地址监听。两条路径的操作条件见[SSH 恢复说明](operations.md#ssh-rescue)。

### 系统配置与调度

- 服务单元和覆盖位于 `/etc/systemd/system/`。`90-linux-server-tool.conf` 管理对应服务的重启行为，`91-lts-health.conf` 设置停止超时与强制结束策略。
- `linux-server-tool-rollback.timer` 激活后 180 秒触发 `--rollback`。`lts-tool-key-expiry.timer` 开机约 30 秒首次调度，此后约每分钟请求 `--temp-key-expire`。锁忙、资料异常或服务失败都会影响实际清理时间。
- `lts-tool-health.timer` 开机约 180 秒首次调度，一轮结束约 60 秒后再检查。待确认 SSH 期间跳过。非 active 服务不会被主动启动。连续失败 3 次才请求重启，同一服务冷却 600 秒。读取 SSH 配置失败不计为服务无响应。
- Netplan 路径涉及 `/etc/netplan/`、`/etc/cloud/cloud.cfg.d/99-lts-tool-network.cfg` 和 networkd 实际加载文件对应的 `90-lts-tool-dns.conf`。resolved 直接配置使用 `/etc/systemd/resolved.conf.d/90-linux-server-tool.conf`。DNS 计时恢复与 SSH 确认互相独立。
- BBR 持久化使用 `/etc/sysctl.d/99-lts-tool-bbr.conf`、`/etc/modules-load.d/lts-tool-bbr.conf` 和 `lts-tool-bbr.service`。开机在系统 sysctl 后重新应用 `net.ipv4.tcp_congestion_control=bbr` 与 `net.core.default_qdisc=fq`。

### 菜单 6 的一键优化

1. `opt_apply` 检查 CAP_SYS_ADMIN、Swap 工具、目标路径和 BBR 支持。保留旧 BBR 文件及服务。首次写入时，`BASE/optimization/` 保存配置原件、写入样本和相关 sysctl 旧值。重复优化需先回滚。
2. `/etc/systemd/system/lts-tool-optimize.service` 为 oneshot，在系统参数及已有 BBR 服务之后运行。它通过已安装脚本调用 `opt_start` 和 `opt_swap_stop`，避免重复等待发起操作的锁。`/run/lts-tool-optimization/` 只记录本次启动的 zram 设备、UUID 或 zswap 原值。磁盘兜底文件在 `BASE/optimization/swapfile`，模式 600，按 inode 核对，不编辑 fstab。
3. `/etc/sysctl.d/99-lts-tool-network.conf` 管理 BBR、默认 fq、TCP 未发送阈值及可选 IPv4 转发。`/etc/sysctl.d/99-disable-mptcp.conf` 单独禁用 MPTCP。只设置[默认队列](https://docs.kernel.org/admin-guide/sysctl/net.html)，保留 mq 根队列。切换转发会连带改变[接口转发与重定向参数](https://github.com/torvalds/linux/blob/v5.15/net/ipv4/devinet.c#L2183-L2212)，因此切换前另存这些值。
4. `/etc/systemd/journald.conf.d/90-lts-tool.conf` 和 `/etc/security/limits.d/90-lts-tool-nofile.conf` 分别限制日志和登录会话句柄数。应用中途失败会尝试执行同一回滚流程，恢复范围见[运维指南](operations.md#menu6)。
