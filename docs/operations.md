# 安装、升级与故障恢复

[返回菜单指南](../README.md) · [配置与状态文件](architecture.md) · [验证清单](testing.md)

## 安装前

适用于使用 systemd 的常见 Linux VPS，优先 Debian / Ubuntu。需要 root、Bash、coreutils、util-linux（flock）、iproute2、OpenSSH 服务和客户端工具。先确认 `ssh.service` 或 `sshd.service` 已加载。工具默认启用健康守护，缺少 SSH 服务或 `ssh-keyscan` 会导致启用失败。临时授权和过期清理要求 root 主目录为 `/root`。

- 在线安装器与更新器通过 Git Smart HTTP 访问私有仓库 `https://git.ssrr2.cc/ops/lts-tool.git`（服务端仅放行 Git 协议，不开放 REST API 或 `/raw/*`），依赖 `git`、有效的 CA 证书以及当前用户（通常为 `/root/.netrc`，权限 `600`）中的只读凭据（`deploy-bot`）。若缺少安装器检查的基础命令，可能通过 apt-get、dnf 或 yum 安装软件包。它不会为你安装 OpenSSH 服务。
- SSH 切换和回退中的遗留监听清理可能使用 `/usr/bin/python3`、Linux pidfd、`ss` 和 `/proc`。Netplan DNS 还需要系统 Python 3 的 PyYAML。具体检查见[测试指南](testing.md)。
- 保留 VNC 或串口入口，先验证长期公钥能新建连接。确认没有待确认的 SSH 修改。**旧版临时密钥可能在升级时立即失效**，详见下文。不要把临时密钥作为升级期间唯一的登录途径。

## 获取与安装

### 在线安装最新版

在服务器上浅克隆安装器并核对后执行（需先配置 `git.ssrr2.cc` 的只读 `~/.netrc`，权限 `600`；若非 root 执行，请确保当前用户与 `/root/.netrc` 均有凭据或直接以 root 执行）。下面的命令将临时目录保留到子 Shell 退出。已登录 root 时可省略 sudo。

```bash
(
  set -e
  d=$(mktemp -d)
  trap 'rm -rf "$d"' EXIT
  GIT_TERMINAL_PROMPT=0 git clone -q --depth 1 https://git.ssrr2.cc/ops/lts-tool.git "$d"
  cat "$d/install.sh"
  read -r -p '已核对脚本，输入 INSTALL 继续：' answer
  [[ "$answer" == INSTALL ]] || exit 1
  sudo bash "$d/install.sh"
)
```

请在交互式 Bash 中执行，检查中发现异常时留空回车取消。安装器通过 `git ls-remote` 解析 `main` 的提交号，浅克隆（`--depth 1 --no-checkout`）后用 `git show` 从同一提交读取主脚本与 SHA-256 清单，检查文件名、摘要和 Bash 语法后运行 `--install`。同源校验可检测损坏与版本不一致，不能独立证明发布者身份。

### 指定版本或离线准备

从可信的本地仓库或提交历史确认所需版本及完整提交号。即使运行旧提交的 `install.sh`，它仍会查询 `main`。要固定版本，直接从私有仓库导出该提交的主脚本和清单。

在新建的空目录运行以下导出步骤。把占位符替换为核实过的完整提交号。

```bash
(
  set -e
  rev='替换为40位小写十六进制提交号'
  [[ "$rev" =~ ^[0-9a-f]{40}$ ]]
  d=$(mktemp -d)
  trap 'rm -rf "$d"' EXIT
  GIT_TERMINAL_PROMPT=0 git clone -q --no-checkout https://git.ssrr2.cc/ops/lts-tool.git "$d"
  git -C "$d" show "$rev:linux-server-tool.sh" > linux-server-tool.sh
  git -C "$d" show "$rev:linux-server-tool.sh.sha256" > linux-server-tool.sh.sha256
)
```

下载失败立即停止。离线场景通过可信方式把这两个文件传到目标机的独立目录，在目标机预装全部所需依赖。核对清单只含主脚本一项，先检查脚本来源与内容，再执行以下检查。

```bash
sha256sum --check linux-server-tool.sh.sha256 &&
  bash -n linux-server-tool.sh
```

先查看脚本入口，确认 `--version` 在初始化前返回且不写文件，才可运行 `bash linux-server-tool.sh --version`。以 root 查询 1.0.0 或 1.0.1 可能先覆盖现有程序再报错。对这两版或行为不明的版本，只核对可信提交、清单和脚本内容，切勿试跑。

检查通过、版本正确且确认支持 `--install` 后，再执行 `sudo bash linux-server-tool.sh --install`。后续使用 `--update` 会重新跟随 main。

### 安装后检查

```bash
sudo /usr/local/sbin/lts-tool --version
sudo systemctl status lts-tool-health.timer lts-tool-key-expiry.timer --no-pager
sudo /usr/local/sbin/lts-tool
```

两个计时器应处于活动状态。确认菜单版本后按 `0` 退出。仅安装工具不要求填写长期公钥，也不会自动安装或授权 Tailscale。需要登录管理时，在 SSH 第 8 项填写完整公钥，按[首次使用步骤](../README.md#安装与首次使用)另行导入和确认。

## 升级与程序回退

1. 检查长期登录路径和云控制台。旧记录缺少 `valid-days` 时按创建起 24 小时处理，时间不可用时尝试用公钥文件修改时间。新建记录默认 3 天。清理按周期执行，也可能在启动菜单、安装或更新时发生。
2. 从菜单 4 → 1 或执行 `sudo /usr/local/sbin/lts-tool --update`。成功后菜单会重开，命令行模式需自行再次启动。直接重跑在线安装器也会更新。
3. 用 `--version` 和计时器状态核对结果。连接、鉴权（`~/.netrc`）、拉取、摘要或语法检查失败时，更新器保留当前程序。若替换后的启用步骤失败，新脚本可能已经生效，应检查健康守护和过期清理两个服务的日志。
4. 长期公钥配置、有效授权、临时记录和 BBR 配置沿用。旧版内嵌公钥仅在缺少独立配置时作为文本验证并迁移。临时授权仍适用到期规则，切勿仅按文件存在判断能否登录。

`--update` 在校验通过且内容不同时，先将当前程序保存到 `lts-tool.previous`，再尝试替换程序。即使随后替换失败，旧备份也可能已被覆盖，此时备份可能与当前程序相同。直接用安装器、更新前置校验失败或内容相同时均不会刷新这份备份。在控制台核对备份与当前版本，确认备份符合回退目标、与现有服务参数兼容且没有待确认 SSH 修改后，才可恢复。

```bash
sudo bash -n /var/lib/linux-server-tool/lts-tool.previous &&
  sudo bash /var/lib/linux-server-tool/lts-tool.previous --version
```

回退前，核对目标版本能否识别在用临时 root 密钥的文件名和有效期。1.0.25 及更早版本可能找不到自定义前缀的公钥，导致撤销失败。1.0.24 至 1.0.26 按 24 小时清理，可能提前撤销多天授权。若不兼容，先用当前版本撤销受影响的授权并核实结果，或暂缓回退。勿用删除登记文件代替撤销。

确认无误后执行 `sudo install -m 700 /var/lib/linux-server-tool/lts-tool.previous /usr/local/sbin/lts-tool`，再核对版本。程序回退不恢复配置、计时器或已撤销的授权。跨越引入健康守护或过期清理的版本时，先安排兼容的服务管理和临时授权清理，避免旧程序无法处理已有定时任务。

<a id="ssh-rescue"></a>
## SSH 变更与紧急恢复

- 使用标准 `/etc/ssh/sshd_config` 和 `/etc/ssh/sshd_config.d/*.conf`。活动的 Match、非标准 Include、符号链接或某些自定义服务参数会阻止自动修改。额外的 PAM、账户锁定、AllowUsers/AllowGroups 等策略可能继续限制登录。
- SSH 第 1 项导入 root 公钥并允许密码认证。第 2 项仅调整认证，关闭所有用户密码与交互式登录，保留公钥路径和 PermitRootLogin 设置。先用新连接验证现有公钥。第 3 项修改端口前需放行网络策略。SELinux Enforcing 需要 semanage，新增的端口标签不会随回退撤销。
- 仅私网模式把所有用户的 OpenSSH 监听限制在当前 Tailscale 地址，需要运行中的 tailscaled、Tailscale IPv4 和 `tailscale0`。切换会处理 socket 激活和服务重启。重新注册导致地址变化时，在控制台重新选择私网模式。
- 普通变更一次一项。保留原会话，180 秒内在**新 SSH 连接**中执行脚本显示的 `/usr/local/sbin/lts-tool --confirm 实际确认码`。非 root 用户在命令前加 `sudo --preserve-env=SSH_CONNECTION`。需要放弃时执行 `sudo /usr/local/sbin/lts-tool --rollback`，或等待计时器。待确认期间不要手改 SSH 配置。重启后计时器重新计时，整机故障时无法保证恢复。

**失联后**，从云控制台以 root 执行 `/usr/local/sbin/lts-tool --rescue-ssh`。它尝试修复运行目录、取消待确认回退、保留备份，直接恢复公网和私网监听。此操作无需确认，不会自动切回私网。

救援不改 sshd 的 `Port` 和认证策略，但若原先由 `ListenAddress` 或 socket 单独指定端口，实际监听端口可能变化。在控制台核实实际监听端口及防火墙、云安全组的放行范围，再用该端口新建连接验证，按需收回公网监听。普通 `--public-ssh` 会先处理待回退项，再进行需要确认的正常切换。

旧版不支持救援时，按指定版本步骤取得并校验支持此参数的脚本，在控制台运行 `bash linux-server-tool.sh --rescue-ssh`。成功后再安装。服务失败时核对 `journalctl -b -u ssh.service -n 40 --no-pager`，使用 sshd 的系统将单元名替换为 `sshd.service`。

## Tailscale 与 DNS

主菜单 1 → 1 使用官方安装器的稳定源，启用并重启 tailscaled。节点名为 1–63 位字母、数字或短横线，首尾不能是短横线。首次安装登录默认关闭 Tailscale DNS 接管与 Tailscale SSH，继续使用系统 OpenSSH。仅靠此设置可能不能解析 MagicDNS 名称。

普通连接用 `sudo lts-tool --tailscale-connect`，已登录时可能没有新链接。`sudo lts-tool --tailscale-reauth` 会中断 Tailscale，优先在 VNC 使用。会话检测依赖 `SSH_CONNECTION`，代理或环境变量丢失时可能失效。每次尝试最多 180 秒，遇到可安全解析的非默认参数建议时最多重试一次，不自动重置现有偏好。

主菜单 1 → 3 可选 Google（8.8.8.8、8.8.4.4）、阿里云（223.5.5.5、223.6.6.6）、DNSPod（119.29.29.29）或恢复 DHCP。公共 DNS 可能无法解析云内专用域名。修改前记录屏幕显示的备份和 `restore.sh` 路径。需要撤销时先核对这次备份，再以 root 运行对应恢复脚本。

| 路径 | 变更与验证 |
| --- | --- |
| Netplan 公共 DNS | 备份后设置 180 秒恢复任务。修改 DNS 和 DHCP 的 DNS 选项，禁用 cloud-init 网络再生成。networkd 路径使用 generate、重载和网卡重新配置，保留地址和路由。验证成功取消定时任务 |
| NetworkManager 或 systemd-resolved 直接配置 | 无 Netplan 路径时按管理器选择。验证失败尝试执行恢复脚本。没有上述定时保护。resolved 的 `~.` 仍可能被更具体的分流域覆盖 |
| 恢复云平台 DHCP DNS | 限 Ubuntu Netplan/networkd 路径。备份并设置 180 秒恢复任务，移除指定覆盖，续租并比对网卡 DNS 与租约，再经对应网卡查询 aliyun.com。不会把静态地址改为 DHCP |

恢复默认 DNS 会处理 `/run/systemd/resolved.conf.d/99-temporary-dns.conf`，保留其他来源的全局 DNS 或 cloud-init 禁用设置。外部程序可能重建覆盖。若 DHCP DNS 落入 `100.64.0.0/10` 且 tailscaled 正运行，预检会阻止恢复。不要从唯一的 Tailscale 会话停服务。重新启动 Tailscale 后冲突可能重现。

安装前会确认有效上游、地址冲突和 tailscale.com、pkgs.tailscale.com 的解析。运行中的 Tailscale 使用 `100.100.100.100` 时按可能的 MagicDNS 处理。检查不通过会停止安装。

<a id="menu6"></a>

## 菜单 6 · 系统与网络优化

适用于 Ubuntu 22.04 / 24.04 个人 VPS。先确认 SSH 变更已完成，保留控制台。使用 `sudo lts-tool` 进入主菜单 6。

| 选择 | 执行内容与检查 |
| --- | --- |
| 1 一键优化 | 确认后执行。IPv4 转发默认选是，输入 `n` 保持现值。转发会影响接口和路由行为，先核对防火墙转发策略。无 Swap 权限时退出。不会升级软件包 |
| 2 查看 BBR | 等同 `sudo lts-tool --bbr-status`。查看拥塞算法、默认队列及开机服务。只需 BBR 时单独运行 `sudo lts-tool --bbr-enable`，不要求 Swap 权限 |
| 3 回滚优化 | 先确认物理内存及其他 Swap 足够接回数据，确认后仅撤销本次一键优化。不要用 SSH 专用的 `--rollback` |
| 4 系统/内核升级 | 单独确认后运行 `apt-get update` 和 `apt-get dist-upgrade`，核对 APT 列出的新增、升级与移除项。内核更新取决于当前软件源和已安装的内核包。服务可能重启，不自动重启主机，不支持用第 3 项撤销包升级 |

**内存与磁盘**。优先使用 `zramctl` 分配空闲设备，容量为物理内存的一半，优先级 100。检测到内存不超过 640 MiB 时另加 1 GiB 磁盘 Swap，优先级 10。缺少 zram 模块、设备或命令时尝试开启 zswap 并使用同样的磁盘文件。zswap 接口不可写时仅使用磁盘。创建文件前要求至少 1280 MiB 可用空间。文件系统须支持交换文件，不接管现有 Swap。

**生效范围**。默认启用 BBR + fq，保留现有接口的 mq 根队列，设置 `net.ipv4.tcp_notsent_lowat=131072`。在 `/etc/sysctl.d/99-disable-mptcp.conf` 写入 `net.mptcp.enabled=0`，缺少该内核参数时跳过运行时写入。journald 重启后，持久日志目标上限 64 MiB，运行时日志 16 MiB。PAM limits 为普通用户和 root 设置软硬 `nofile=65536`，重新登录后检查，不改现有进程或服务的独立限制。

```bash
sudo systemctl status lts-tool-optimize.service
sudo journalctl -u lts-tool-optimize.service -n 50 --no-pager
swapon --show
sysctl net.ipv4.ip_forward net.ipv4.tcp_notsent_lowat
sudo lts-tool --bbr-status
ulimit -Sn
ulimit -Hn
```

**回滚与重试**。第 3 项停用专属单元和本工具分配的 Swap，恢复原配置文件及仍为目标值的内核参数，重启 journald。既有独立 BBR、用户其他配置和 Swap 保留。已轮转删除的日志无法恢复。若工具写入的文件后来被编辑，先保留改动并比对 `/var/lib/linux-server-tool/optimization/` 里的同名样本。文件身份变化或停用 Swap 失败时保留记录，排除冲突或释放内存后再试。不要直接删除记录或正在使用的交换文件。回退到不支持菜单 6 优化的程序版本前，先用当前版本完成优化回滚。

## 服务、健康与日志

`lts-tool` 是交互程序。下表中的管理操作作用于各自的服务。计时器的 `.service` 执行完后显示 inactive 可能是正常现象，应同时检查计时器和最近日志。

| 目标 | 管理方式 | 检查要点 |
| --- | --- | --- |
| 健康守护 | `sudo lts-tool --health-enable`、`sudo lts-tool --health-disable`、`sudo lts-tool --health-status` | 手动关闭后，同版普通菜单不会重新开启。安装和更新会再次启用。关闭不会移除原服务的崩溃重启策略 |
| 临时密钥清理 | `sudo systemctl status lts-tool-key-expiry.timer` | 独立于健康守护。检查过期失败日志并及时处理，不要用停用计时器代替撤销 |
| Tailscale | 菜单 1 → 7 重设自启和重启策略并重启服务 | 用 `sudo lts-tool tailscale` 核对登录与节点地址。手动停止会断开私网 |
| BBR | `sudo lts-tool --bbr-enable`，用 `sudo lts-tool --bbr-status` 验证 | 需要内核支持 tcp_bbr、sch_fq，结果应为 bbr、fq 且启动服务启用。重启后复查。不更换内核或强制重建现有队列 |

例如，在确认不会中断唯一管理通道后，可按需单独运行 `sudo systemctl start tailscaled.service`、`sudo systemctl stop tailscaled.service` 或 `sudo systemctl restart tailscaled.service`。计时器需要重新调度时，对对应 `.timer` 使用 `systemctl restart`。不要手动启动 SSH 回退服务来查询状态。

```bash
sudo systemctl list-timers --all 'lts-tool-*' 'linux-server-tool-*'
sudo journalctl -u lts-tool-health.service -n 50 --no-pager
sudo journalctl -u lts-tool-key-expiry.service -n 50 --no-pager
sudo journalctl -u linux-server-tool-rollback.service -n 50 --no-pager
sudo journalctl -u lts-tool-bbr.service -n 50 --no-pager
```

健康守护仅验证本地服务响应。它不会自动开放公网、重新授权、修复密钥过期或保证端到端可达。服务重启可能短暂中断连接。
