#!/usr/bin/env bash
# Install/update lts-tool without replacing host-local configuration or keys.
set -Eeuo pipefail
umask 077
[[ $EUID == 0 ]] || { echo '请使用 sudo bash 执行安装器。' >&2; exit 1; }
[[ -d /run/systemd/system ]] || { echo '需要运行 systemd 的 Linux。' >&2; exit 1; }
UPDATE_REPO=https://git.ssrr2.cc/ops/lts-tool.git
for cmd in git curl sha256sum ssh-keygen flock; do
    if ! command -v "$cmd" >/dev/null; then
        if command -v apt-get >/dev/null; then
            apt-get update
            apt-get install -y git curl ca-certificates openssh-client util-linux coreutils
        elif command -v dnf >/dev/null; then
            dnf install -y git curl ca-certificates openssh-clients util-linux coreutils
        elif command -v yum >/dev/null; then
            yum install -y git curl ca-certificates openssh-clients util-linux coreutils
        else
            echo "缺少 $cmd，请用系统包管理器安装后重试。" >&2
            exit 1
        fi
    fi
done
if [[ $EUID == 0 && ! -r ${HOME:-}/.netrc && -r /root/.netrc ]]; then
    export HOME=/root
fi
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
ls_out=$(GIT_TERMINAL_PROMPT=0 git -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=60 \
    ls-remote "$UPDATE_REPO" refs/heads/main) || { echo '无法连接私有仓库，请确认已配置 ~/.netrc（权限 600）与网络后重试。' >&2; exit 1; }
revision=''
while read -r sha ref extra; do
    [[ $ref == refs/heads/main && -z $extra ]] || continue
    revision=$sha
    break
done <<< "$ls_out"
[[ $revision =~ ^[0-9a-f]{40}$ ]] || { echo '无法获取有效版本编号，停止安装。' >&2; exit 1; }
GIT_TERMINAL_PROMPT=0 git -c core.hooksPath=/dev/null -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=60 \
    clone -q --depth 1 --branch main --single-branch --no-checkout "$UPDATE_REPO" "$stage/repo"
git -C "$stage/repo" show "$revision:linux-server-tool.sh" > "$stage/linux-server-tool.sh"
git -C "$stage/repo" show "$revision:linux-server-tool.sh.sha256" > "$stage/checksum"
read -r expected filename < "$stage/checksum"
[[ $expected =~ ^[0-9a-f]{64}$ && $filename == linux-server-tool.sh ]] || { echo '校验清单格式不正确。' >&2; exit 1; }
printf '%s  %s\n' "$expected" "$stage/linux-server-tool.sh" | sha256sum --check --status
bash -n "$stage/linux-server-tool.sh"
bash "$stage/linux-server-tool.sh" --install
