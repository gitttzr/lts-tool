# lts-tool 开发指南

## 项目最高边界与开发原则

本项目是单机个人自用的轻量 Linux VPS 管理脚本。坚持“轻量简洁，保证功能完善的情况下最小开发”，避免过度抽象，不做超出任务范围的重构。

## 从哪里开始

1. 先读 [README](README.md) 和本次任务，确认影响的用户操作。
2. 在持久工作区按需读取 `temp/docs/current-handoff.md`，从该入口定位当前任务和验证记录。新克隆缺少本机记录属正常情况，未核实的进度保持未知。
3. 查阅 [架构](docs/architecture.md)、[运维](docs/operations.md)、[测试](docs/testing.md) 和 [变更记录](CHANGELOG.md) 中相关章节，核对实际实现。文档与实现冲突时说明差异。

## 目录与交付约定

- 从仓库根目录工作。`linux-server-tool.sh` 是独立运行的 Bash 程序。`install.sh` 和程序内更新器都从同一提交的根目录取得主脚本与 `linux-server-tool.sh.sha256`。
- 根目录的 `test-*.sh`、`test-ssh-orphan.py` 和 `.github/workflows/check.yml` 共同定义回归入口。变更路径时一起核对相对引用、容器挂载和外部安装命令。
- 保持 UTF-8、LF 和脚本执行位。主脚本内容变化后在根目录用 `sha256sum linux-server-tool.sh > linux-server-tool.sh.sha256` 更新清单。发布版本时核对 `VERSION` 与变更记录。
- 维护用户可见行为时同步相关说明。运行记录、阶段决定、候选版本和审查材料只放本机 `temp/docs/`。不要提交密钥、真实授权文件、备份、日志或内部连接信息。

## 修改与验证

- 保留用户已有改动。核对 Git 根、分支、差异及暂存范围，按任务授权操作，提交与推送分别处理。
- 保持 SSH 新连接确认、定时回退、密钥撤销顺序、DNS 恢复与操作锁的约束。涉及权限、认证、更新来源或数据保留的行为变化需有明确需求。
- 在适用的 Linux 环境逐文件运行 `bash -n`，再运行 `sha256sum --check linux-server-tool.sh.sha256` 和相关隔离测试。命令与前提见测试指南。纯文档改动核对链接、命令、配置与 Git 对象。
- 禁止在日常主机直接运行 `test-sshd-container.sh`。安装、升级、重启服务、切换 SSH 或更改 DNS 需明确的目标和操作许可。
- 分开记录静态检查、运行验证、独立审查、实际部署和用户验收。缺少环境或证据时写明影响范围。
