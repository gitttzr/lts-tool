# Linux 服务器工具 · lts-tool

在运行 systemd 和 OpenSSH 的 Linux VPS 上，通过中文菜单管理 Tailscale、SSH、临时维护密钥、更新、健康守护和系统与网络优化。优先支持 Debian / Ubuntu，使用系统 OpenSSH。没有常驻的菜单进程。

[安装与恢复](docs/operations.md) · [架构与文件位置](docs/architecture.md) · [测试指南](docs/testing.md) · [变更记录](CHANGELOG.md)

> **从旧版升级前，请先验证另一条登录路径。** 工具会清理过期的临时 root 密钥。没有 `valid-days` 的旧记录按创建起 24 小时计算。新版安装、更新和进入菜单都可能立即撤销已到期的授权。请保留云控制台或已验证的长期公钥连接。

## 安装与首次使用

需要 root 权限、`git`、已在当前用户主目录（通常为 `/root/.netrc`，权限 `600`）配置私有仓库 `git.ssrr2.cc` 的只读凭据（`deploy-bot`）、运行中的 systemd 和已安装的 OpenSSH 服务。安装器通过 Git Smart HTTP 从 `https://git.ssrr2.cc/ops/lts-tool.git` 的 `main` 分支获取脚本并校验，可能调用包管理器补齐基础依赖。指定版本、离线准备和回退见[运维指南](docs/operations.md)。

```bash
(set -e; d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; GIT_TERMINAL_PROMPT=0 git clone -q --depth 1 https://git.ssrr2.cc/ops/lts-tool.git "$d"; sudo bash "$d/install.sh")
```

如果已是 root 且没有 sudo，将末尾的 `sudo bash "$d/install.sh"` 改为 `bash "$d/install.sh"`。若以非 root 用户执行，请确保当前用户和 root（`/root/.netrc`）均已配置只读凭据，或直接切换为 root 后执行。安装成功后运行 `sudo /usr/local/sbin/lts-tool`，主菜单标题会显示版本。下文的 `lts-tool` 指这个文件。

1. 保持当前连接，准备 VNC 或串口控制台。需要私网访问时先在主菜单 1 安装 Tailscale 并完成登录。下文用“主菜单 → 子菜单”标记选择顺序。
2. 在主菜单 2 的第 8 项填写长期公钥，再用第 1 项导入。配置为空时第 1 项也可直接粘贴公钥。**此项会允许 root 登录并启用密码认证**，不会设置密码或解锁账户。
3. 用长期密钥新建 SSH 连接，在新连接中执行屏幕给出的确认命令。若要关闭密码登录，再选 SSH 第 2 项并重新验证。
4. 需要仅私网访问时，先验证 Tailscale 地址能登录，再选 SSH 第 4 项。每次修改单独确认，避免叠加操作。

## 菜单与常用命令

| 主菜单 | 适用操作 | 常用命令 |
| --- | --- | --- |
| 1 · Tailscale | 安装或更新、DNS、监听范围、节点名称、服务和授权 | `sudo lts-tool tailscale`、`sudo lts-tool --tailscale-connect` |
| 2 · SSH | 导入公钥、关闭密码和交互式登录、端口、监听范围、回退 | `sudo lts-tool --status`、`sudo lts-tool --rollback` |
| 3 · 临时维护密钥 | 创建、列出、单独或全部撤销、修改文件名前缀 | `sudo lts-tool --temp-key-list` |
| 4 · 更新工具 | 查看版本与来源、通过 Git Smart HTTP 更新到私有仓库 `main`（需只读 `~/.netrc`），菜单更新成功后重开 | `sudo lts-tool --version`、`sudo lts-tool --update` |
| 5 · 健康守护 | 启用、关闭、查看状态与日志 | `sudo lts-tool --health-enable`、`--health-disable`、`--health-status` |
| 6 · 系统与网络优化 | 1 一键优化、2 查看 BBR、3 回滚优化、4 系统/内核升级 | 单独使用 BBR 仍可运行 `sudo lts-tool --bbr-enable`、`sudo lts-tool --bbr-status` |

菜单 6 面向 Ubuntu 22.04 / 24.04、1 核 0.5 GiB 至 2 核 4 GiB 的个人 VPS。优化前先检查 Swap 权限，优先用 zram，缺设备时尝试 zswap 配合 1 GiB 交换文件。小内存机器另有磁盘兜底。优化包含 BBR、禁用 MPTCP、日志限额和新登录会话的文件句柄限制。**默认建议开启 IPv4 转发**，请先检查防火墙规则，输入 `n` 可保持原状。系统升级单独确认，不在优化回滚范围内。详见[操作与回滚](docs/operations.md#menu6)。

`--version` 和 `tailscale` 直接返回，后者保留 `tailscale status` 的输出和退出码。执行文件权限通常为 `700`，非 root 用户需要 sudo。包括 `--status` 在内的常规管理命令可初始化配置并触发到期清理。安装与更新默认启用健康守护，即使已是最新版。

## 密钥与配置

| 操作 | 必要输入及默认行为 | 失败或撤销 |
| --- | --- | --- |
| 长期公钥 | `/etc/lts-tool/root_authorized_keys` 每行一把完整公钥，可留空行或写 `#` 注释。示例见 [root_authorized_keys.example](root_authorized_keys.example) | 空输入可取消。导入追加到 `/root/.ssh/authorized_keys`，删除导入源中的行不会撤销已有授权 |
| 临时文件名前缀 | 首次创建时必填。1–32 个 ASCII 字母、数字、点、下划线或短横线，首字符为字母或数字 | 留空取消。主菜单 3 → 5 可修改，仅对新文件生效 |
| 临时有效期 | 从创建时计算，输入 1–36500 的整数天数，留空默认 3 天 | 非法值重新输入。到期清理依赖计时器和撤销成功，可提前手动撤销 |
| SSH 端口 | 1–65535，先确认安全组和防火墙已放行 | 已占用或发现单独指定端口的监听配置时停止 |
| Tailscale 名称 | 可选，留空保留，设置节点名称不修改系统 hostname | 登录后核对节点状态，授权失败时重试普通连接 |

### 交付临时维护密钥

临时密钥授予**完整 root 权限**。要求 root 主目录为 `/root`，已启用公钥登录且 SSH 读取标准授权文件。待确认的 SSH 修改会阻止新建，仍可列出和撤销。

1. 运行 `sudo lts-tool --temp-key-create`。记下本次编号、指纹和服务器上的私钥路径。每次生成独立的 Ed25519 密钥对。示例编号 `key-A7k2m9Qx`，前缀为 `hk01` 时私钥名为 `hk01-A7k2m9Qx`。
2. 交互模式会打开临时 Bash。启用 SFTP 跟随目录后，Electerm 可接收目录通知，Xshell/Xftp 可使用终端标题。若客户端不跟随，按输出的绝对路径定位。非交互模式只显示路径等信息。
3. 服务器上的密钥目录归 root 所有，权限为 `700`，私钥为 `600`。普通 SFTP 不继承终端的 `sudo` 权限。仅通过已有读取权限的可信连接下载不带 `.pub` 后缀的私钥。生成时授权已生效，无法安全交付时立即按第 4 步撤销，勿放宽权限。
   妥善保管无口令私钥，不要把正文发到聊天或存进仓库。输入 `exit` 退出临时 Shell 不会撤销授权。从菜单创建时会回到临时密钥菜单，直接用 `--temp-key-create` 创建时会回到调用命令的终端。
4. 维护结束后在菜单 3 → 3 按当次序号撤销，或用 `sudo lts-tool --temp-key-revoke 实际密钥编号`。`sudo lts-tool --temp-key-revoke-all` 处理全部登记项。再次查看列表，若提示文件清理未完成，重新选择清理。

下载后可在本地 Linux 或 macOS 上连接。把示例中的路径、端口和地址替换为实际值。

```bash
chmod 600 /本地路径/hk01-A7k2m9Qx
ssh -o IdentitiesOnly=yes -i /本地路径/hk01-A7k2m9Qx -p SSH端口 root@服务器地址
```

撤销会先移除对应授权，再删除服务器上的密钥文件。不会终止已建立的连接，也不会删除下载副本或其他位置另行授予的权限。请结束维护会话并清理下载副本。

## 防止修改后失联

普通 SSH 修改有 **180 秒**确认窗口。保留原会话，在新 SSH 连接执行 `sudo --preserve-env=SSH_CONNECTION /usr/local/sbin/lts-tool --confirm 实际确认码`。root 可省略 sudo 及其选项。不要在原会话或控制台确认。超时由 systemd 尝试回退，新增公钥会保留。

如果已经失联，在云控制台查看[紧急恢复步骤](docs/operations.md#ssh-rescue)。`--rescue-ssh` 会恢复公网和私网监听，取消待确认回退，**不会自动切回私网**。使用前确认公网暴露范围。

## 兼容性与开发

- 不支持 Alpine/OpenRC、缺少 systemd 的容器或自定义 SSH 配置的自动改写。公网可达性还取决于安全组、防火墙和现有认证策略。
- DNS 修改、强制重新授权、BBR、健康探测和服务管理的前提与限制见[运维指南](docs/operations.md)。容器测试无法覆盖真实 VPS 重启及网络恢复。
- 开发请从 [AGENTS.md](AGENTS.md) 进入。测试文件与安装入口保持在仓库根目录。

## 官方参考

- [Tailscale Linux 安装](https://tailscale.com/docs/install/linux)
- [Tailscale 保留地址](https://tailscale.com/docs/reference/reserved-ip-addresses)
- [Tailscale 节点名称](https://tailscale.com/kb/1098/machine-names)
- [OpenSSH sshd_config](https://man.openbsd.org/sshd_config)
- [OpenSSH 密钥生成](https://man.openbsd.org/ssh-keygen)
- [Google Public DNS](https://developers.google.com/speed/public-dns/docs/using)
- [腾讯 DNSPod Public DNS](https://docs.dnspod.com/public-dns/public-dns-guide/)
- [阿里云 Ubuntu 自定义 DNS](https://help.aliyun.com/zh/ecs/ubuntu-system-configuration-custom-dns-server)
- [NetSarang 终端标题与目录同步](https://netsarang.atlassian.net/wiki/spaces/ENSUP/pages/1076133906)
