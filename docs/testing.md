# 验证指南

[项目入口](../README.md) · [运行结构](architecture.md) · [CI 工作流](../.github/workflows/check.yml)

## 先选验证范围

- 只改说明文档时，核对相对链接、标题锚点、示例命令、版本和配置。将脚本、校验清单、测试及工作流与基线逐个比较，确认内容与文件模式不变。
- 脚本变更在独立 Linux 测试环境验证。下面的命令从仓库根目录运行，依赖 Bash、GNU coreutils、util-linux、OpenSSH 客户端、`/usr/bin/python3` 和系统 PyYAML 等。不要把 Git Bash 下的权限或模拟结果当作 Linux 集成证据。
- 以下是验证方法。是否通过需关联实际运行版本、环境、命令和结果。CI 工作流存在本身不能证明运行成功。

## 静态检查与普通回归

在 Linux 上逐文件解析 Bash，避免单条 `bash -n` 后的其他文件仅被当作位置参数。校验失败时先检查文件来源、换行及对应版本。

```bash
(
  set -e
  for script in install.sh linux-server-tool.sh test-*.sh; do
    bash -n "$script"
  done
  sha256sum --check linux-server-tool.sh.sha256
  bash linux-server-tool.sh --version
)
```

以下回归使用临时数据或模拟服务，按 [CI](../.github/workflows/check.yml) 顺序串行运行。请用非 root 用户执行。不运行容器专用脚本。

```bash
(
  set -e
  bash test-linux-server-tool.sh
  bash test-health.sh
  bash test-bbr.sh
  bash test-menu6.sh
  bash test-shortcut.sh
  bash test-dns.sh
  bash test-key-input.sh
  bash test-key-expiry.sh
  bash test-key-prefix.sh
  bash test-ubuntu24-compat.sh
  python3 test-ssh-orphan.py
)
```

| 测试文件 | 重点检查 |
| --- | --- |
| [主回归](../test-linux-server-tool.sh) | SSH 配置优先级、端口和地址，密钥生成与撤销，迁移、下载 Shell、更新失败、救援与授权 |
| [健康守护](../test-health.sh) | 探测失败阈值、冷却、停服和待确认跳过、默认启用 |
| [BBR](../test-bbr.sh) | 模拟内核、幂等写入、开机重放和权限失败 |
| [菜单 6](../test-menu6.sh) | 从菜单及 CLI 进入，模拟权限拒绝、SSH 待确认、zram 优先、小机双层 Swap、zswap 降级、启停、sysctl 与 mq 保护、journald 与 nofile、配置冲突和回滚重试、独立升级、两条 BBR CLI 及原配置保留 |
| [快捷查询](../test-shortcut.sh) | Tailscale 状态输出、退出码和提前返回 |
| [DNS](../test-dns.sh) | 冲突边界、Netplan 和 networkd、租约比对、接口刷新与配置权限 |
| [公钥输入](../test-key-input.sh) | 空配置、错误重试、取消、导入流程 |
| [临时有效期](../test-key-expiry.sh) | 旧记录 24 小时、新记录 3 天、输入校验和重复清理 |
| [临时前缀](../test-key-prefix.sh) | 首次设置、修改后保留旧文件名、撤销与路径拒绝 |
| [Ubuntu 24.04](../test-ubuntu24-compat.sh) | 备份相对工作目录无关性、socket 依赖移除与恢复、服务诊断 |
| [遗留监听](../test-ssh-orphan.py) | 模拟进程信息与信号调用，区分监听、登录会话和其他服务 |
| [OpenSSH 容器](../test-sshd-container.sh) | 真实 sshd、运行目录恢复、受限监听和恢复全地址后的登录、本地密钥交换 |

## 仅限一次性容器的检查

**切勿在业务主机或普通开发机直接执行 `test-sshd-container.sh`。** 它会更改容器内 root 账户和 SSH 配置。按工作流的 `sshd-integration` 在独立 Ubuntu 22.04 和 24.04 容器中执行。仓库只读挂载到 `/repo`，容器内设置 `LTS_SSHD_TEST_CONTAINER=1`。不要挂载宿主机的 SSH 目录。镜像下载和包安装需相应权限。

工作流在每个镜像中还会运行 Ubuntu 兼容性与监听筛选测试。这些测试不能证明 systemd 开机调度、真实云 DHCP、Tailscale 网络或登录会话跨重启可用。

## 需要独立 VPS 或虚拟机的场景

仅在已授权、可重建且有独立控制台的环境按[运维步骤](operations.md)操作。使用专用测试密钥。先保存基线和恢复方式，不使用生产数据。

1. **全新安装**。先核实指定版本和依赖，检查安装路径、版本、默认配置、两个计时器及日志。验证健康守护的关闭、重开菜单和再次启用。
2. **存量升级**。准备长期公钥、不同年龄的旧临时记录及自定义前缀。检查升级保留有效授权并清理到期项。分别核对前置校验失败、内容相同、备份后替换失败、成功替换时的当前程序和备份版本。验证程序回退与服务兼容性。
3. **SSH 恢复**。在保留控制台和已有会话的前提下，分别检查新连接确认、超时回退、待确认时重启、socket 状态恢复和紧急恢复。记录原连接与新连接各自结果。
4. **网络与启动**。按目标环境验证 DNS 失败恢复、DHCP 比对、Tailscale 登录与私网访问、BBR 重启后状态。缺少对应网络或内核能力时单列未验证项目。
5. **菜单 6**。隔离用例替代系统命令，未覆盖真实换页、systemd 启动顺序或软件包升级。仅在专门获准的可重建机器上按[菜单 6 运维步骤](operations.md#menu6)对照优化前、重启后和回滚后的 Swap、队列、内核参数、日志限制与新登录会话。系统升级另行验证。
