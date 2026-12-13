#!/usr/bin/env bash
# Linux VPS toolbox. Permanent public keys: /etc/lts-tool/root_authorized_keys.


set -Eeuo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C
umask 077
VERSION=1.1.1
UPDATE_REPO=https://git.ssrr2.cc/ops/lts-tool.git
BASE=/var/lib/linux-server-tool
SELF=/usr/local/sbin/lts-tool
KEY_CONFIG=/etc/lts-tool/root_authorized_keys
TEMP_PREFIX_CONFIG=/etc/lts-tool/temp-key-prefix
CONF=/etc/ssh/sshd_config
BEGIN='# BEGIN LINUX-SERVER-TOOL'
END='# END LINUX-SERVER-TOOL'
HEALTH_STATE=/run/lts-tool-health
BBR_SYSCTL=/etc/sysctl.d/99-lts-tool-bbr.conf
BBR_MODULES=/etc/modules-load.d/lts-tool-bbr.conf
BBR_SERVICE=/etc/systemd/system/lts-tool-bbr.service
NETWORKD_CONFIG=/etc/systemd/network
SYSTEMD_CONFIG=/etc/systemd/system
OPT_STATE=$BASE/optimization
OPT_RUN=/run/lts-tool-optimization
OPT_UNIT=$SYSTEMD_CONFIG/lts-tool-optimize.service
OPT_NET=/etc/sysctl.d/99-lts-tool-network.conf
OPT_MPTCP=/etc/sysctl.d/99-disable-mptcp.conf
OPT_LOG=/etc/systemd/journald.conf.d/90-lts-tool.conf
OPT_LIMITS=/etc/security/limits.d/90-lts-tool-nofile.conf
ZSWAP=/sys/module/zswap/parameters/enabled

bbr_status() {
    say "当前 TCP 拥塞控制：$(sysctl -n net.ipv4.tcp_congestion_control)"
    say "默认队列：$(sysctl -n net.core.default_qdisc)"
    say "可用算法：$(sysctl -n net.ipv4.tcp_available_congestion_control)"
    if systemctl is-enabled --quiet lts-tool-bbr.service; then
        say 'BBR 开机应用服务：已启用'
    else say 'BBR 开机应用服务：未启用'; fi
    say "持久配置：$BBR_SYSCTL"
    if systemctl is-enabled --quiet lts-tool-optimize.service 2>/dev/null; then say "一键优化开机应用已启用：$OPT_NET"; fi
    say '默认算法作用于新 TCP 连接；现有连接及接口队列不会强制重建。'
}
bbr_require() {
    need sysctl; need modprobe
    # Check support before writing persistent settings. Built-in BBR needs no load.
    if [[ " $(sysctl -n net.ipv4.tcp_available_congestion_control) " != *' bbr '* ]]; then
        modprobe tcp_bbr || die '当前 VPS 内核无法加载 tcp_bbr；请检查宿主机限制或内核模块。'
    fi
    [[ " $(sysctl -n net.ipv4.tcp_available_congestion_control) " == *' bbr '* ]] || die '当前内核不支持 BBR。'
    modprobe sch_fq || die '当前内核无法加载 fq 队列模块。'
}
bbr_enable() {
    bbr_require
    local file
    for file in "$BBR_SYSCTL" "$BBR_MODULES" "$BBR_SERVICE"; do
        [[ ! -L $file && ( ! -e $file || -f $file ) ]] || die "配置路径不是普通文件：$file"
    done
    # Validate write permission (including restricted VPS containers) before saving.
    sysctl -w net.core.default_qdisc=fq net.ipv4.tcp_congestion_control=bbr || die '无法应用 BBR，未写入持久配置。'
    install -d -m 755 "${BBR_SYSCTL%/*}" "${BBR_MODULES%/*}" "${BBR_SERVICE%/*}"
    printf 'net.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n' > "$BBR_SYSCTL"
    printf 'tcp_bbr\nsch_fq\n' > "$BBR_MODULES"
    # Apply after Ubuntu/procps and systemd sysctl loaders, including sysctl.conf.
    # This avoids older conflicting tuning settings winning during boot.
    cat > "$BBR_SERVICE" <<EOF
[Unit]
Description=Apply persistent lts-tool BBR settings
After=systemd-modules-load.service systemd-sysctl.service procps.service
Before=network-pre.target
Wants=network-pre.target
[Service]
Type=oneshot
ExecStart=/usr/sbin/sysctl -p $BBR_SYSCTL
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$BBR_SYSCTL" "$BBR_MODULES" "$BBR_SERVICE"
    systemctl daemon-reload
    systemctl enable lts-tool-bbr.service
    systemctl restart lts-tool-bbr.service
    systemctl is-enabled --quiet lts-tool-bbr.service || die 'BBR 开机服务未成功启用。'
    [[ $(sysctl -n net.ipv4.tcp_congestion_control) == bbr && $(sysctl -n net.core.default_qdisc) == fq ]] || die 'BBR 生效验证失败，请检查配置。'
    # Only a verified standalone enable takes these two keys out of menu 6 rollback.
    if [[ -f $OPT_STATE/network-applied ]]; then
        sed -i '/^net\.core\.default_qdisc /d; /^net\.ipv4\.tcp_congestion_control /d' "$OPT_STATE/before"
    fi
    say '谷歌 BBR 已立即启用，并配置为每次开机自动应用（bbr + fq）。'
    bbr_status
}
opt_swap_cap() { awk '/^CapEff:/ {print $2}' /proc/self/status; }
opt_swap_check() {
    local cap
    cap=$(opt_swap_cap)
    (( (16#${cap:-0} & (1 << 21)) != 0 )) || die '没有 Swap 权限（缺少 CAP_SYS_ADMIN），已退出优化。'
    need swapon; need swapoff; need mkswap
}
opt_memory_mb() { awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo; }
opt_free_mb() { df -Pm "$OPT_STATE" | awk 'NR==2 {print $4}'; }
opt_swap_active() { awk -v dev="$1" '$1 == dev {found=1} END {exit !found}' /proc/swaps; }
opt_check_file() {
    local file=$OPT_STATE/swapfile
    [[ -f $file && ! -L $file && -f $OPT_STATE/inode && $(stat -c %i "$file") == "$(<"$OPT_STATE/inode")" ]] || die 'Swap 文件已变更，保留现场。'
}

opt_swap_start() {
    local dir=$OPT_STATE ram uuid mode dev='' file=$OPT_STATE/swapfile
    opt_swap_check
    [[ ! -e $OPT_RUN ]] || die '上次 Swap 尚未停止，请先回滚。'
    mkdir -m 700 "$OPT_RUN"
    ram=$(opt_memory_mb)
    [[ $ram =~ ^[1-9][0-9]*$ ]] || die '无法读取内存容量。'
    # Only remember the device allocated by this invocation, never assume zram0.
    if command -v zramctl >/dev/null; then
        modprobe zram 2>/dev/null || true
        dev=$(zramctl --find --size "$((ram / 2))M" 2>/dev/null) || dev=''
    fi
    if [[ -n $dev ]]; then
        [[ $dev =~ ^/dev/zram[0-9]+$ ]] || die 'zram 设备名异常。'
        uuid=$(cat /proc/sys/kernel/random/uuid)
        mkswap -U "$uuid" "$dev" || { zramctl --reset "$dev"; die 'zram 初始化失败。'; }
        echo "$dev $uuid" > "$OPT_RUN/device"
        swapon -p 100 "$dev" || die '无法启用 zram Swap，请检查 VPS 的 Swap 权限。'
        mode="zram $((ram / 2)) MiB"
    else
        if [[ -w $ZSWAP ]]; then
            local zswap
            read -r zswap < "$ZSWAP"
            if [[ $zswap == N ]]; then
                echo N > "$OPT_RUN/zswap"
                echo Y > "$ZSWAP"
            fi
            mode=zswap
        else
            mode='zram、zswap 均不可用，仅使用磁盘 Swap'
        fi
    fi
    # Small VMs need a lower-priority disk reserve even with compressed RAM.
    if [[ -z $dev ]] || (( ram <= 640 )); then
        if [[ ! -e $file && ! -L $file ]]; then
            (( $(opt_free_mb) >= 1280 )) || die 'Swap 文件需要至少 1280 MiB 可用空间（含预留）。'
            dd if=/dev/zero of="$dir/swap.new" bs=1M count=1024 status=none conv=excl
            chmod 600 "$dir/swap.new"
            mkswap "$dir/swap.new"
            mv "$dir/swap.new" "$file"
            stat -c %i "$file" > "$dir/inode"
        fi
        opt_check_file
        swapon -p 10 "$file" || die '无法启用磁盘 Swap，请检查权限与文件系统。'
        mode+=' + 1 GiB swapfile'
    fi
    echo "$mode" > "$dir/mode"
}
opt_swap_stop() {
    local dir=$OPT_STATE dev file=$OPT_STATE/swapfile
    local uuid
    if [[ -f $OPT_RUN/device ]]; then
        read -r dev uuid < "$OPT_RUN/device"
        [[ $dev =~ ^/dev/zram[0-9]+$ && -n $uuid && $(blkid -p -s UUID -o value "$dev") == "$uuid" ]] || die 'zram 身份已变，停止回滚。'
        if opt_swap_active "$dev"; then swapoff "$dev" || die '无法停用 zram，请释放内存后重试。'; fi
        zramctl --reset "$dev"
        rm "$OPT_RUN/device"
    fi
    if [[ -f $dir/inode ]] && opt_swap_active "$file"; then
        opt_check_file
        swapoff "$file" || die '无法停用 swapfile，请释放内存后重试。'
    fi
    if [[ -f $OPT_RUN/zswap ]]; then
        local zswap
        read -r zswap < "$ZSWAP"
        if [[ $zswap == Y ]]; then cat "$OPT_RUN/zswap" > "$ZSWAP"; fi
        rm "$OPT_RUN/zswap"
    fi
    if [[ -d $OPT_RUN ]]; then rmdir "$OPT_RUN"; fi
}

opt_start() {
    opt_swap_start
    bbr_require
    # Set the leaf default only. Never replace an interface's mq root.
    touch "$OPT_STATE/network-applied"
    sysctl -p "$OPT_NET"
    sysctl -e -p "$OPT_MPTCP"
    [[ $(sysctl -n net.ipv4.tcp_congestion_control) == bbr && $(sysctl -n net.core.default_qdisc) == fq ]] || die 'BBR 生效验证失败。'
}

opt_forward_snapshot() {
    # Changing ip_forward also resets the default and per-interface forwarding flags.
    local path
    for path in /proc/sys/net/ipv4/conf/{all/accept_redirects,*/forwarding}; do
        [[ $path != */all/forwarding && -f $path ]] || continue
        echo "${path#/proc/sys/} = $(<"$path")"
    done
}

opt_rollback() {
    local dir=$OPT_STATE file name key before target current
    [[ -d $dir ]] || { say '没有本工具的一键优化记录。'; return 0; }
    if [[ -e $dir/swapfile || -L $dir/swapfile ]]; then
        opt_check_file
    fi
    for file in "$OPT_UNIT" "$OPT_NET" "$OPT_MPTCP" "$OPT_LOG" "$OPT_LIMITS"; do
        name=${file##*/}
        [[ -f $dir/wrote-$name ]] || continue
        [[ ! -L $file ]] && { [[ ! -e $file ]] || cmp -s "$dir/$name" "$file" || cmp -s "$dir/old-$name" "$file"; } || die "配置已变更，保留现场：$file"
    done
    # A successful systemctl stop does not guarantee ExecStopPost freed swap.
    opt_swap_stop
    if [[ -f $dir/unit-loaded ]]; then
        systemctl stop lts-tool-optimize.service
        systemctl disable lts-tool-optimize.service
    fi
    if [[ -f $dir/network-applied ]]; then
        while read -r key before target; do
            current=$(sysctl -n "$key")
            if [[ $current == "$target" && $target != "$before" ]]; then
                if [[ $key == net.ipv4.ip_forward ]]; then
                    # Enabling forwarding sets forwarding flags to 1 and accept_redirects to 0.
                    # Preserve later overrides before the global write resets both again.
                    opt_forward_snapshot | awk '
                        FILENAME != "-" { saved[$1]=$3; next }
                        $3 != ($1 ~ /accept_redirects$/ ? 0 : 1) { print; next }
                        $1 in saved { print $1, "=", saved[$1] }
                    ' "$dir/forward" - > "$dir/forward-restore"
                fi
                sysctl -w "$key=$before"
                if [[ $key == net.ipv4.ip_forward ]]; then sysctl -e -p "$dir/forward-restore"; fi
            fi
        done < "$dir/before"
    fi
    for file in "$OPT_UNIT" "$OPT_NET" "$OPT_MPTCP" "$OPT_LOG" "$OPT_LIMITS"; do
        name=${file##*/}
        [[ -f $dir/wrote-$name ]] || continue
        if [[ -f $dir/old-$name ]]; then cp -a "$dir/old-$name" "$file"; else rm -f "$file"; fi
    done
    if [[ -f $dir/unit-loaded ]]; then
        systemctl daemon-reload
        systemctl reset-failed lts-tool-optimize.service 2>/dev/null || true
    fi
    if [[ -f $dir/journal ]]; then systemctl restart systemd-journald.service; fi
    rm -f -- "$dir"/{before,forward,forward-restore,network-applied,unit-loaded,journal,mode,inode,swap.new,swapfile}
    for file in "$OPT_UNIT" "$OPT_NET" "$OPT_MPTCP" "$OPT_LOG" "$OPT_LIMITS"; do
        name=${file##*/}
        rm -f -- "$dir/$name" "$dir/old-$name" "$dir/wrote-$name"
    done
    rmdir "$dir"
    say '系统与网络优化已回滚。'
}

opt_apply() (
    local dir=$OPT_STATE file name key value target
    opt_swap_check
    [[ ! -e $dir && ! -e $OPT_RUN ]] || die '已有优化记录，请先回滚再重新优化。'
    [[ ! -e $OPT_UNIT ]] && ! unit_exists lts-tool-optimize.service || die '已存在同名单元，未接管。'
    for file in "$OPT_UNIT" "$OPT_NET" "$OPT_MPTCP" "$OPT_LOG" "$OPT_LIMITS"; do
        [[ ! -L $file && ( ! -e $file || -f $file ) ]] || die "配置路径不是普通文件：$file"
    done
    bbr_require
    mkdir -m 700 "$dir"
    trap 'rc=$?; trap - EXIT; say "优化失败，尝试回滚。"; opt_rollback; exit "$rc"' EXIT
    {
        if [[ $1 == yes ]]; then echo 'net.ipv4.ip_forward = 1'; fi
        echo 'net.ipv4.tcp_notsent_lowat = 131072'
        echo 'net.core.default_qdisc = fq'
        echo 'net.ipv4.tcp_congestion_control = bbr'
    } > "$dir/${OPT_NET##*/}"
    echo 'net.mptcp.enabled = 0' > "$dir/${OPT_MPTCP##*/}"
    while read -r key _ target; do
        if ! value=$(sysctl -n "$key" 2>/dev/null); then
            [[ $key == net.mptcp.enabled ]] && continue
            die "无法读取内核参数：$key"
        fi
        echo "$key $value $target" >> "$dir/before"
        if [[ $key == net.ipv4.ip_forward && $value != "$target" ]]; then opt_forward_snapshot > "$dir/forward"; fi
    done < <(cat "$dir/${OPT_NET##*/}" "$dir/${OPT_MPTCP##*/}")
    printf '[Journal]\nSystemMaxUse=64M\nRuntimeMaxUse=16M\n' > "$dir/${OPT_LOG##*/}"
    printf '* - nofile 65536\nroot - nofile 65536\n' > "$dir/${OPT_LIMITS##*/}"
    cat > "$dir/${OPT_UNIT##*/}" <<EOF
[Unit]
Description=lts-tool swap and network settings
After=systemd-sysctl.service procps.service lts-tool-bbr.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/bash $SELF --internal-opt-start
ExecStopPost=/bin/bash $SELF --internal-opt-stop
[Install]
WantedBy=multi-user.target
EOF
    for file in "$OPT_UNIT" "$OPT_NET" "$OPT_MPTCP" "$OPT_LOG" "$OPT_LIMITS"; do
        name=${file##*/}
        if [[ -f $file ]]; then cp -a "$file" "$dir/old-$name"; fi
        touch "$dir/wrote-$name"
        install -D -m 644 "$dir/$name" "$file"
    done
    systemctl daemon-reload
    touch "$dir/unit-loaded"
    systemctl enable --now lts-tool-optimize.service || die 'Swap 或网络应用失败，请检查 VPS 的 Swap 权限和单元日志。'
    touch "$dir/journal"
    systemctl restart systemd-journald.service
    trap - EXIT
    say "优化完成：$(<"$dir/mode")，BBR + fq，日志限额已应用。nofile 在新登录时生效。"
)
opt_upgrade() {
    need apt-get
    apt-get update
    apt-get dist-upgrade
    say '升级命令已完成。若安装了新内核，请自行安排重启。'
}
opt_menu() {
    local c answer forward
    while true; do
        say $'\n系统与网络优化（Ubuntu 22.04 / 24.04）\n1) 一键优化（含 BBR）\n2) 查看 BBR 状态\n3) 回滚一键优化\n4) 系统/内核升级\n0) 返回'
        read -r -p '请选择：' c
        case $c in
            1) ask '将配置 Swap（可能占用 1 GiB 磁盘）、网络、日志和 nofile。继续？' || continue
               read -r -p '开启 IPv4 转发？请确认防火墙转发规则 [Y/n] ' answer
               case $answer in ''|y|Y) forward=yes;; n|N) forward=no;; *) say '已取消。'; continue;; esac
               bash "$SELF" --internal-opt-apply "$forward" || say '优化未完成，请查看上方提示。';;
            2) bash "$SELF" --bbr-status || say '无法读取 BBR 状态。';;
            3) ask '将停用工具创建的 Swap，请确认可用内存充足。继续？' || continue
               bash "$SELF" --internal-opt-rollback || say '回滚未完成，已保留记录。';;
            4) ask '将更新软件源索引并升级系统及内核包，可能移除包或重启服务。继续？' || continue
               bash "$SELF" --internal-opt-upgrade || say '系统升级未完成。';;
            0) return;; *) say '无效选择。';;
        esac
    done
}

# Local liveness probes only: no external host or control-plane reachability test.
health_probe_tailscale() {
    local output
    output=$(timeout --kill-after=2s 8s tailscale status --json 2>/dev/null) || return 1
    # NeedsLogin/Stopped are responsive states, not reasons to restart.
    [[ $output =~ \"BackendState\"[[:space:]]*:[[:space:]]*\"[^\"]+\" ]]
}
health_probe_ssh() {
    local config endpoint host port count=0
    config=$(timeout --kill-after=2s 8s /usr/sbin/sshd -T 2>/dev/null) || return 2
    while read -r endpoint; do
        [[ -n $endpoint ]] || continue
        ((count+=1))
        ((count <= 16)) || return 2
        port=${endpoint##*:}; host=${endpoint%:*}
        host=${host#\[}; host=${host%\]}
        case $host in 0.0.0.0) host=127.0.0.1;; ::) host=::1;; esac
        [[ -n $host && $port =~ ^[0-9]+$ ]] || return 2
        # A key exchange, not merely an open TCP port. No login/private key used.
        timeout --kill-after=2s 8s ssh-keyscan -T 5 -p "$port" "$host" >/dev/null 2>&1 || return 1
    done < <(printf '%s\n' "$config" | awk '$1 == "listenaddress" {print $2}')
    ((count > 0)) || return 2
}
health_check_unit() {
    local unit=$1 probe=$2 now=$3 count=0 last=0 rc state
    # Respect deliberate stops; service crash/start retries remain systemd's job.
    state=$(systemctl show "$unit" -p ActiveState --value) || return 0
    if [[ -f $HEALTH_STATE/$unit.state ]]; then
        read -r count last < "$HEALTH_STATE/$unit.state" || true
        [[ $count =~ ^[0-9]{1,3}$ && $last =~ ^[0-9]{1,12}$ ]] || { count=0; last=0; }
    fi
    if [[ $state != active ]]; then
        printf '0 %s\n' "$last" > "$HEALTH_STATE/$unit.state"
        return 0
    fi
    if "$probe"; then rc=0; else rc=$?; fi
    if ((rc == 0)); then
        count=0
    elif ((rc == 2)); then
        count=0
        say "Health: $unit probe unavailable (check configuration); no restart."
    else
        ((count+=1))
        ((count <= 3)) || count=3
        say "Health: $unit local probe failed ($count/3)."
        if ((count >= 3 && (last == 0 || now - last >= 600))); then
            # Record before dispatch, so even a failed restart has a cooldown.
            last=$now; count=0
            printf '%s %s\n' "$count" "$last" > "$HEALTH_STATE/$unit.state"
            say "Health: requesting restart of $unit; cooldown 600 seconds."
            systemctl --no-block restart "$unit" || say "Health: restart request failed for $unit."
        fi
    fi
    printf '%s %s\n' "$count" "$last" > "$HEALTH_STATE/$unit.state"
}
health_check() {
    local uptime unit
    # The caller holds the tool lock; skip any unconfirmed SSH transaction.
    [[ ! -f $BASE/pending ]] || return 0
    read -r uptime _ < /proc/uptime
    uptime=${uptime%%.*}
    ((uptime >= 180)) || return 0
    install -d -m 700 "$HEALTH_STATE"
    if command -v tailscale >/dev/null && unit_exists tailscaled.service; then
        health_check_unit tailscaled.service health_probe_tailscale "$uptime"
    fi
    unit=$(ssh_unit) || return 0
    health_check_unit "$unit" health_probe_ssh "$uptime"
}
health_enable() {
    no_pending
    need timeout; need ssh-keyscan
    local unit ssh
    ssh=$(ssh_unit)
    for unit in "$ssh" tailscaled.service; do
        unit_exists "$unit" || continue
        install -d "/etc/systemd/system/$unit.d"
        cat > "/etc/systemd/system/$unit.d/91-lts-health.conf" <<'EOF'
[Service]
TimeoutStopSec=20s
SendSIGKILL=yes
EOF
    done
    cat > /etc/systemd/system/lts-tool-health.service <<EOF
[Unit]
Description=Check local SSH and Tailscale responsiveness
[Service]
Type=oneshot
ExecStart=/bin/bash $SELF --health-check
TimeoutStartSec=180s
UMask=0077
EOF
    cat > /etc/systemd/system/lts-tool-health.timer <<'EOF'
[Unit]
Description=Check local SSH and Tailscale every minute
[Timer]
OnBootSec=180s
OnUnitInactiveSec=60s
AccuracySec=5s
[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload || return $?
    systemctl enable --now lts-tool-health.timer || return $?
    printf '%s\n' "$VERSION" > "$BASE/health-default-version"
    say '健康守护已启用：连续失败 3 次后重启，重启冷却时间 10 分钟。SSH 连接策略保持不变。'
}
health_default_enable() {
    # Old updaters source the new program and call only this hook.
    temp_key_expiry_enable || return 1
    if [[ ${1:-} != force && -f $BASE/health-default-version ]] &&
        [[ $(cat "$BASE/health-default-version") == "$VERSION" ]]; then
        return 0
    fi
    say '正在启用本版本默认健康守护……'
    health_enable
}
activate_updated_tool() {
    # Source the verified new version in a child while retaining our existing lock.
    # Running main again here would wait for the lock held by this process.
    bash -c 'set -Eeuo pipefail; source "$1"; temp_key_expiry_enable; health_default_enable force' _ "$SELF"
}
health_disable() {
    systemctl disable --now lts-tool-health.timer
    systemctl stop lts-tool-health.service || true
    local unit
    for unit in ssh.service sshd.service tailscaled.service; do
        rm -f -- "/etc/systemd/system/$unit.d/91-lts-health.conf"
    done
    systemctl daemon-reload
    printf '%s\n' "$VERSION" > "$BASE/health-default-version"
    say '健康守护已关闭。SSH 连接策略保持不变；下次安装或升级将默认重新启用。'
}
health_status() {
    systemctl status lts-tool-health.timer --no-pager || true
    journalctl -u lts-tool-health.service -n 20 --no-pager || true
}
health_menu() {
    local c
    while true; do
        say $'\n健康守护：\n1) 启用健康守护\n2) 关闭健康守护\n3) 查看状态和日志\n0) 返回'
        read -r -p '请选择：' c
        case $c in
            1) bash "$SELF" --health-enable || say '启用失败，请查看上方错误。';;
            2) bash "$SELF" --health-disable || say '关闭失败，请查看上方错误。';;
            3) health_status;; 0) return;;
        esac
    done
}

say() { printf '%s\n' "$*"; }
die() { say "错误：$*" >&2; exit 1; }
ask() { local answer; read -r -p "$* [y/N] " answer; [[ $answer == y || $answer == Y ]]; }
need() { command -v "$1" >/dev/null || die "缺少命令：$1"; }
root_check() {
    [[ $EUID == 0 ]] || die '请使用 sudo bash linux-server-tool.sh。'
    [[ -d /run/systemd/system ]] || die '本脚本需要以 systemd 管理服务的 Linux。'
    install -d -m 700 "$BASE"
}
unit_exists() { [[ $(systemctl show -p LoadState --value "$1") == loaded ]]; }
ssh_unit() {
    if unit_exists ssh.service; then echo ssh.service
    elif unit_exists sshd.service; then echo sshd.service
    else die '未找到 OpenSSH 服务，请先安装 openssh-server。'; fi
}
ensure_sshd_runtime() {
    # /run is volatile, and stopping ssh.service may remove RuntimeDirectory.
    [[ ! -L /run/sshd ]] || die '/run/sshd must not be a symbolic link.'
    install -d -m 0755 -o root -g root /run/sshd
}
validate_sshd() {
    ensure_sshd_runtime
    sshd -t
}
install_self() {
    local src
    src=$(readlink -f "${BASH_SOURCE[0]}")
    if [[ $src != "$SELF" ]]; then
        no_pending
        local staged
        staged=$(mktemp "${SELF}.XXXXXXXX")
        install -m 700 "$src" "$staged"
        mv -f -- "$staged" "$SELF"
    fi
}
update_tool() (
    no_pending
    need git; need sha256sum
    local stage staged='' expected filename revision ls_out sha ref extra
    if [[ $EUID == 0 && ! -r ${HOME:-}/.netrc && -r /root/.netrc ]]; then
        export HOME=/root
    fi
    say "当前版本：$VERSION；正在解析最新版本并下载校验……"
    ls_out=$(GIT_TERMINAL_PROMPT=0 git -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=60 \
        ls-remote "$UPDATE_REPO" refs/heads/main) || die '无法连接私有仓库，请确认已配置 ~/.netrc（权限 600）与网络后重试，保留当前版本。'
    revision=''
    while read -r sha ref extra; do
        [[ $ref == refs/heads/main && -z $extra ]] || continue
        revision=$sha
        break
    done <<< "$ls_out"
    [[ $revision =~ ^[0-9a-f]{40}$ ]] || die '无法获取有效版本编号，保留当前版本。'
    stage=$(mktemp -d "$BASE/update.XXXXXXXX") || return $?
    trap 'rm -rf -- "$stage"; [[ -z $staged ]] || rm -f -- "$staged"' EXIT
    GIT_TERMINAL_PROMPT=0 git -c core.hooksPath=/dev/null -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=60 \
        clone -q --depth 1 --branch main --single-branch --no-checkout "$UPDATE_REPO" "$stage/repo" || die '无法从私有仓库拉取更新，保留当前版本。'
    git -C "$stage/repo" show "$revision:linux-server-tool.sh" > "$stage/linux-server-tool.sh" || die '读取新版脚本失败，保留当前版本。'
    git -C "$stage/repo" show "$revision:linux-server-tool.sh.sha256" > "$stage/checksum" || die '读取校验清单失败，保留当前版本。'
    read -r expected filename < "$stage/checksum" || return $?
    [[ $expected =~ ^[0-9a-f]{64}$ && $filename == linux-server-tool.sh ]] || die '下载校验清单格式不正确，保留当前版本。'
    printf '%s  %s\n' "$expected" "$stage/linux-server-tool.sh" | sha256sum --check --status || die '下载校验失败，保留当前版本；请稍后重试。'
    bash -n "$stage/linux-server-tool.sh" || die '新版语法检查失败，保留当前版本。'
    if cmp -s "$SELF" "$stage/linux-server-tool.sh"; then
        activate_updated_tool || { say '程序已是最新版，但健康守护启用失败，请在菜单第 5 项重试。'; return 1; }
        say '已经是仓库最新版本，无需更新。'
        return 0
    fi
    # Replace only the executable; never invoke --install under our held lock.
    # Keep the previous executable for manual recovery, but no config snapshots.
    cp -p -- "$SELF" "$stage/previous" || return $?
    chmod 700 "$stage/previous" || return $?
    mv -f -- "$stage/previous" "$BASE/lts-tool.previous" || return $?
    staged=$(mktemp "${SELF}.XXXXXXXX") || return $?
    install -m 700 "$stage/linux-server-tool.sh" "$staged" || return $?
    mv -f -- "$staged" "$SELF" || return $?
    staged=''
    activate_updated_tool || { say '新版程序已安装，但健康守护启用失败，请在菜单第 5 项重试。'; return 1; }
    say '工具更新完成，长期公钥配置、SSH 授权和临时密钥记录均已保留。'
    say "上一版工具备份：$BASE/lts-tool.previous"
    say '执行 lts-tool 即可使用新版。'
)
update_menu() {
    local c
    while true; do
        say "当前工具版本：$VERSION"
        say $'\n更新工具：\n1) 一键更新到仓库最新版本\n2) 查看当前版本及更新来源\n0) 返回'
        read -r -p '请选择：' c
        case $c in
            1) if bash "$SELF" --update; then
                   exec bash "$SELF"
               else say '更新未完成，当前版本仍可继续使用。'; fi;;
            2) say "版本：$VERSION"; say "来源：${UPDATE_REPO}（main 分支）";;
            0) return;; *) say '无效选择。';;
        esac
    done
}
init_key_config() (
    local parent=${KEY_CONFIG%/*} staged line probe count=0
    [[ ! -L $parent && ! -L $KEY_CONFIG ]] || die '长期公钥配置不能是符号链接。'
    [[ ! -e $KEY_CONFIG || -f $KEY_CONFIG ]] || die '长期公钥配置不是普通文件。'
    [[ ! -f $KEY_CONFIG ]] || return 0
    mkdir -p "$parent"
    chmod 700 "$parent"
    staged=$(mktemp "$parent/.keys.XXXXXXXX")
    probe=$(mktemp "$parent/.validate.XXXXXXXX")
    trap 'rm -f -- "$staged" "$probe"' EXIT
    printf '# lts-tool permanent ROOT public keys. One complete public key per line.\n# Never put private keys here. Updates preserve this file.\n' > "$staged"
    # Read legacy heredoc as data, NEVER source/evaluate an installed old script.
    if [[ -f $SELF ]]; then
        while IFS= read -r line; do
            line=${line%$'\r'}
            [[ $line == ssh-* || $line == ecdsa-* || $line == sk-* ]] || continue
            need ssh-keygen
            printf '%s\n' "$line" > "$probe"
            if ssh-keygen -lf "$probe" >/dev/null 2>&1; then
                printf '%s\n' "$line" >> "$staged"
                ((count+=1))
            fi
        done < <(awk '/^ROOT_PUBLIC_KEYS=\$\(cat / && /KEYS/ {p=1;next} p && /^KEYS\r?$/ {exit} p {print}' "$SELF")
    fi
    chmod 600 "$staged"
    mv -n -- "$staged" "$KEY_CONFIG"
    say "长期公钥配置：$KEY_CONFIG（已迁移 $count 把旧版公钥）。"
)
edit_key_config() {
    init_key_config
    if command -v nano >/dev/null; then nano "$KEY_CONFIG"
    elif command -v vi >/dev/null; then vi "$KEY_CONFIG"
    else die "请用文本编辑器修改 $KEY_CONFIG，每行一把完整公钥。"; fi
    say '配置已编辑；选择 SSH 菜单第 1 项可验证并追加导入。'
}
no_pending() { [[ ! -f $BASE/pending ]] || die "存在待确认修改。请先新开 SSH 连接确认，或执行 $SELF --rollback。"; }
run_action() (
    exec 9>"$BASE/lock"
    flock -n 9 || die '另一个操作正在执行。'
    case $1 in rollback|status|rescue_public_ssh|temp_key_list|temp_key_revoke|temp_key_revoke_all) ;; *) no_pending;; esac
    "$@"
)

# One transaction at a time; timer and confirmation share the same flock.
backup_absolute_file() {
    local source=$1 destination=$2 target
    [[ $source == /* && $source != */../* && $source != */./* ]] || return 1
    target=$destination/${source#/}
    install -d -m 700 "${target%/*}" || return 1
    cp -a -- "$source" "$target"
}
service_diagnostics() {
    local unit=$1
    say "服务操作失败：$unit；以下为本次启动的状态和日志。" >&2
    systemctl status "$unit" --no-pager --full >&2 || true
    journalctl -b -u "$unit" -n 40 --no-pager >&2 || true
}
ssh_cleanup_orphan_listeners() {
    local unit=$1 state group
    state=$(systemctl show "$unit" -p ActiveState --value) || return 1
    [[ $state == inactive || $state == failed ]] || { say 'SSH 服务尚未停止，不清理监听进程。' >&2; return 1; }
    group=$(systemctl show "$unit" -p ControlGroup --value) || return 1
    [[ -n $group ]] || return 0
    [[ $group == /* && $group != / ]] || return 1
    /usr/bin/python3 - "$group" <<'PY'
import os, pathlib, re, select, signal, subprocess, sys
group = sys.argv[1]
listing = subprocess.check_output(['ss', '-H', '-lntp'], text=True)
for pid in sorted(set(map(int, re.findall(r'pid=(\d+)', listing)))):
    fd = None
    try:
        fd = os.pidfd_open(pid)
        p = pathlib.Path('/proc') / str(pid)
        exe = os.readlink(p / 'exe')
        cmd = (p / 'cmdline').read_bytes().replace(b'\0', b' ')
        groups = [line.split(':', 2)[2] for line in (p / 'cgroup').read_text().splitlines()]
        if exe != '/usr/sbin/sshd' or b'[listener]' not in cmd or group not in groups:
            continue
        print(f'Removing orphan SSH listener PID {pid}; login sessions are not targeted.', flush=True)
        signal.pidfd_send_signal(fd, signal.SIGTERM)
        poll = select.poll()
        poll.register(fd, select.POLLIN)
        if not poll.poll(5000):
            raise RuntimeError(f'SSH listener {pid} did not exit; no forced kill performed')
    except ProcessLookupError:
        pass
    finally:
        if fd is not None:
            os.close(fd)
PY
}
ssh_socket_files() {
    printf '%s\n' "$SYSTEMD_CONFIG/ssh.service.d/00-socket.conf" "$SYSTEMD_CONFIG/ssh.socket.d/addresses.conf"
}
ssh_save_activation() {
    local backup=$1 file
    install -d -m 700 "$backup" || return 1
    while IFS= read -r file; do
        if [[ -e $file || -L $file ]]; then
            backup_absolute_file "$file" "$backup/activation" || return 1
        fi
    done < <(ssh_socket_files)
    touch "$backup/activation.saved"
}
ssh_disable_activation() {
    local file socket
    while IFS= read -r file; do
        rm -f -- "$file" || return 1
    done < <(ssh_socket_files)
    systemctl daemon-reload || return 1
    for socket in ssh.socket sshd.socket; do
        if unit_exists "$socket"; then
            systemctl disable --now "$socket" || { service_diagnostics "$socket"; return 1; }
        fi
    done
    # Disabling a socket does not remove Requires/Wants edges from other files.
    local deps
    deps=$(systemctl show "$SSH_UNIT" -p Requires -p Wants --value) || return 1
    if grep -Eq '(^|[[:space:]])sshd?\.socket([[:space:]]|$)' <<< "$deps"; then
        say '仍有自定义 SSH socket 依赖，请检查服务配置；未强制清除其他依赖。' >&2
        return 1
    fi
}
ssh_restore_activation() {
    local backup=$1 file saved
    [[ -f $backup/activation.saved ]] || return 0
    while IFS= read -r file; do
        saved=$backup/activation/${file#/}
        if [[ -e $saved || -L $saved ]]; then
            install -d "${file%/*}" || return 1
            cp -a -- "$saved" "$file" || return 1
        else rm -f -- "$file" || return 1; fi
    done < <(ssh_socket_files)
}
begin_change() {
    no_pending
    SSH_UNIT=$(ssh_unit)
    need sshd; need systemd-run
    validate_sshd
    TX=$(date +%s)-$RANDOM
    BACKUP=$BASE/backup-$TX
    install -d "$BACKUP/files"
    local f
    while IFS= read -r -d '' f; do
        backup_absolute_file "$f" "$BACKUP/files" || die "SSH 配置备份失败：$f"
    done < <(find /etc/ssh -maxdepth 1 -type f -name sshd_config -print0;
             find /etc/ssh/sshd_config.d -maxdepth 1 -type f -name '*.conf' -print0 2>/dev/null || true)
    [[ ! -L $CONF ]] || die 'sshd_config 是符号链接，请先改为常规文件。'
    ssh_save_activation "$BACKUP" || die 'SSH socket 配置备份失败，停止修改。'
    printf '%s\n' "$SSH_UNIT" > "$BACKUP/unit"
    if [[ -f /etc/systemd/system/$SSH_UNIT.d/90-linux-server-tool.conf ]]; then
        cp -a "/etc/systemd/system/$SSH_UNIT.d/90-linux-server-tool.conf" "$BACKUP/ssh-dropin"
    fi
    for f in ssh.socket sshd.socket; do
        systemctl is-enabled "$f" > "$BACKUP/$f.enabled" 2>/dev/null || true
        systemctl is-active "$f" > "$BACKUP/$f.active" 2>/dev/null || true
    done
    printf '%s\n' "${SSH_CONNECTION:-console}" > "$BACKUP/origin"
    if [[ ${1:-normal} == rescue ]]; then
        say "Recovery backup: $BACKUP (no automatic rollback)."
        return 0
    fi
    cat > "$BASE/rollback.service" <<EOF
[Unit]
Description=Rollback unconfirmed SSH toolbox change
[Service]
Type=oneshot
ExecStart=/bin/bash $SELF --rollback
EOF
    install -m 644 "$BASE/rollback.service" /etc/systemd/system/linux-server-tool-rollback.service
    cat > /etc/systemd/system/linux-server-tool-rollback.timer <<'EOF'
[Unit]
Description=Rollback SSH change after three minutes (also after reboot)
[Timer]
OnActiveSec=180
Unit=linux-server-tool-rollback.service
[Install]
WantedBy=timers.target
EOF
    printf '%s\n' "$TX" > "$BASE/pending"
    systemctl daemon-reload
    systemctl enable --now linux-server-tool-rollback.timer
    say "已备份到 $BACKUP；3 分钟内未确认将自动回退。"
}
rollback() {
    [[ -f $BASE/pending ]] || { say '没有待回退的修改。'; return; }
    local token dir unit socket
    token=$(cat "$BASE/pending"); dir=$BASE/backup-$token
    [[ -d $dir/files/etc/ssh ]] || die '备份不存在，停止回退。'
    unit=$(cat "$dir/unit")
    # Release both listeners before restoring socket activation; leave session
    # child processes alone, never pkill all sshd processes.
    systemctl stop "$unit" || { service_diagnostics "$unit"; return 1; }
    ssh_cleanup_orphan_listeners "$unit" || return 1
    for socket in ssh.socket sshd.socket; do
        if unit_exists "$socket"; then systemctl stop "$socket" || return 1; fi
    done
    cp -a "$dir/files/etc/ssh/." /etc/ssh/
    if [[ -f $dir/ssh-dropin ]]; then
        cp -a "$dir/ssh-dropin" "/etc/systemd/system/$unit.d/90-linux-server-tool.conf"
    else
        rm -f "/etc/systemd/system/$unit.d/90-linux-server-tool.conf"
    fi
    validate_sshd
    ssh_restore_activation "$dir" || return 1
    systemctl daemon-reload
    for socket in ssh.socket sshd.socket; do
        if grep -qx enabled "$dir/$socket.enabled"; then systemctl enable "$socket"; fi
        if grep -qx active "$dir/$socket.active"; then
            systemctl start "$socket" || { service_diagnostics "$socket"; return 1; }
        fi
    done
    ensure_sshd_runtime
    systemctl reset-failed "$unit" || true
    systemctl start "$unit" || { service_diagnostics "$unit"; return 1; }
    rm -f "$BASE/pending"
    systemctl disable --now linux-server-tool-rollback.timer || true
    say '已恢复修改前的 SSH 配置。'
}
confirm_change() {
    [[ -f $BASE/pending ]] || die '没有待确认修改。'
    local token origin
    token=$(cat "$BASE/pending")
    [[ ${1:-} == "$token" ]] || die '确认码不正确。'
    origin=$(cat "$BASE/backup-$token/origin")
    if [[ -z ${SSH_CONNECTION:-} || ${SSH_CONNECTION:-} == "$origin" ]]; then
        die '请在新建立的 SSH 连接中执行确认命令；sudo 用户请用 sudo --preserve-env=SSH_CONNECTION。'
    fi
    systemctl stop linux-server-tool-rollback.timer
    rm -f "$BASE/pending"
    systemctl disable linux-server-tool-rollback.timer
    say '新连接已确认，修改已保留。'
}
finish_change() {
    validate_sshd
    ssh_disable_activation || return 1
    keep_ssh_alive
    ensure_sshd_runtime
    systemctl reset-failed "$SSH_UNIT" || true
    systemctl stop "$SSH_UNIT" || { service_diagnostics "$SSH_UNIT"; return 1; }
    ssh_cleanup_orphan_listeners "$SSH_UNIT" || return 1
    systemctl enable "$SSH_UNIT"
    systemctl start "$SSH_UNIT" || { service_diagnostics "$SSH_UNIT"; return 1; }
    systemctl is-active --quiet "$SSH_UNIT" || { service_diagnostics "$SSH_UNIT"; return 1; }
    if [[ ${1:-normal} == rescue ]]; then
        say 'Public SSH listening restored. No automatic rollback is scheduled.'
        say 'SSH port and authentication policy are unchanged. Check firewall/security-group access.'
        sshd -T | awk '$1 ~ /^(port|listenaddress)$/ {print}'
        return 0
    fi
    say '请保留当前会话，新开 SSH 连接测试，并在新连接中执行：'
    say "  $SELF --confirm $TX"
    say "立即回退：$SELF --rollback"
    sshd -T | awk '$1 ~ /^(port|listenaddress|permitrootlogin|passwordauthentication|pubkeyauthentication|authenticationmethods)$/ {print}'
}

# Put our single-value settings first; OpenSSH uses first obtained values.
managed_set() {
    local key=$1 value=$2 tmp block
    tmp=$(mktemp); block=$(mktemp)
    awk -v b="$BEGIN" -v e="$END" '$0==b {p=1;next} $0==e {p=0;next} p' "$CONF" |
        awk -v k="$key" 'tolower($1)!=tolower(k)' > "$block"
    printf '%s %s\n' "$key" "$value" >> "$block"
    { echo "$BEGIN"; cat "$block"; echo "$END"
      awk -v b="$BEGIN" -v e="$END" '$0==b {p=1;next} $0==e {p=0;next} !p' "$CONF"; } > "$tmp"
    cat "$tmp" > "$CONF"
    rm -f "$tmp" "$block"
}
ssh_files() {
    printf '%s\n' "$CONF"
    find /etc/ssh/sshd_config.d -maxdepth 1 -type f -name '*.conf' -print 2>/dev/null || true
}
simple_config_check() {
    local f line pattern
    [[ ! -L $CONF && ! -L /etc/ssh/sshd_config.d ]] || die '暂不支持 SSH 配置路径为符号链接。'
    if [[ -d /etc/ssh/sshd_config.d ]] && [[ -n $(find /etc/ssh/sshd_config.d -maxdepth 1 -type l -name '*.conf' -print -quit) ]]; then
        die '暂不支持符号链接形式的 SSH 配置片段。'
    fi
    while IFS= read -r f; do
        [[ ! -L $f ]] || die "暂不支持符号链接配置：$f"
        if grep -Eiq '^[[:space:]]*Match[[:space:]]' "$f"; then
            die "检测到 Match 条件配置：$f。为避免覆盖条件权限，请人工整合后再运行。"
        fi
        while IFS= read -r line; do
            pattern=$(echo "$line" | awk '{print $2}')
            [[ $pattern == '/etc/ssh/sshd_config.d/*.conf' ]] || die "存在非标准 Include：$line，请人工整合后运行。"
            [[ $(echo "$line" | awk '{print NF}') == 2 ]] || die '暂不支持多路径 Include。'
        done < <(grep -Ei '^[[:space:]]*Include[[:space:]]' "$f" || true)
    done < <(ssh_files)
    if systemctl show "$(ssh_unit)" -p ExecStart --value | grep -Eq -- ' -[fop]([ =]|/)'; then
        die 'SSH 服务带有自定义配置/端口启动参数，请先人工整合。'
    fi
}
remove_directive() {
    local key=$1 f
    while IFS= read -r f; do
        sed -i -E "/^[[:space:]]*${key}[[:space:]]/Id" "$f"
    done < <(ssh_files)
}
ssh_service_override() {
    cat <<'EOF'
[Unit]
StartLimitIntervalSec=0
Wants=tailscaled.service
After=tailscaled.service
[Service]
Restart=on-failure
RestartSec=5s
# Debian/Ubuntu can otherwise suppress retries for bind failure (exit 255).
RestartPreventExitStatus=
RuntimeDirectory=sshd
RuntimeDirectoryMode=0755
RuntimeDirectoryPreserve=restart
EOF
}
keep_ssh_alive() {
    local unit
    unit=$(ssh_unit)
    install -d "/etc/systemd/system/$unit.d"
    ssh_service_override > "/etc/systemd/system/$unit.d/90-linux-server-tool.conf"
    systemctl daemon-reload
}
connection_mode() {
    local mode=$1 ip4 ip6 addresses
    simple_config_check
    if [[ $mode == private ]]; then
        need tailscale
        systemctl is-active --quiet tailscaled || die 'Tailscale 服务未运行。'
        ip4=$(tailscale ip -4); ip6=$(tailscale ip -6)
        [[ $ip4 =~ ^100\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die '尚未获得 Tailscale IPv4 地址。'
        ip link show tailscale0 >/dev/null || die '没有 tailscale0 接口，不支持 userspace networking 模式。'
        addresses=$ip4
        [[ -z $ip6 ]] || addresses+=$'\n'"ListenAddress $ip6"
        say '仅在 Tailscale IP 上监听 SSH。Tailscale 离线时请用 VNC 执行 --public-ssh。'
    else
        addresses=0.0.0.0
        [[ ! -s /proc/net/if_inet6 ]] || addresses+=$'\nListenAddress ::'
        say 'SSH 将监听公网及私网地址；云安全组和已有防火墙仍需允许 SSH 端口。'
    fi
    begin_change "${2:-normal}"
    keep_ssh_alive
    remove_directive ListenAddress
    managed_set ListenAddress "$addresses"
    finish_change "${2:-normal}"
}
rescue_public_ssh() {
    # Explicit emergency action: never restore a broken private listener first.
    # Retain all previous snapshots, but cancel the pending timeout rollback.
    simple_config_check
    validate_sshd
    systemctl disable --now linux-server-tool-rollback.timer || true
    if [[ -f $BASE/pending ]]; then
        mv -- "$BASE/pending" "$BASE/cancelled-pending-$(date +%s)-$RANDOM"
    fi
    connection_mode public rescue
}
ensure_key_config() (
    init_key_config
    # Comments and whitespace do not count as a configured public key.
    if grep -qEv '^[[:space:]]*(#|$)' "$KEY_CONFIG"; then return 0; fi
    local line staged probe
    need ssh-keygen
    staged=$(mktemp "${KEY_CONFIG%/*}/.keys.XXXXXXXX")
    probe=$(mktemp "${KEY_CONFIG%/*}/.validate.XXXXXXXX")
    trap 'rm -f -- "$staged" "$probe"' EXIT
    say '长期公钥配置为空。请粘贴一整行 SSH 公钥（不是私钥），留空取消。'
    while true; do
        read -r -p '长期公钥：' line || return 1
        line=${line%$'\r'}
        [[ ! $line =~ ^[[:space:]]*$ ]] || return 1
        if [[ $line == ssh-* || $line == ecdsa-* || $line == sk-* ]]; then
            printf '%s\n' "$line" > "$probe"
            if ssh-keygen -lf "$probe" >/dev/null 2>&1; then break; fi
        fi
        say '公钥无效，请重新粘贴完整公钥；留空取消。'
    done
    cp -- "$KEY_CONFIG" "$staged" || die '无法准备长期公钥配置。'
    printf '\n%s\n' "$line" >> "$staged" || die '无法保存长期公钥。'
    chmod 600 "$staged" || die '无法设置长期公钥配置权限。'
    mv -f -- "$staged" "$KEY_CONFIG" || die '无法保存长期公钥配置。'
    say '长期公钥已验证并保存，继续安装。'
)
install_keys() {
    local line tmp count=0 root_home
    init_key_config
    root_home=$(getent passwd root | cut -d: -f6)
    [[ $root_home == /root ]] || die '本版本要求 root 主目录为 /root。'
    tmp=$(mktemp)
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%$'\r'}
        [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
        [[ $line == ssh-* || $line == ecdsa-* || $line == sk-* ]] || die '公钥格式不正确（不支持带前置选项的公钥）。'
        printf '%s\n' "$line" > "$tmp"
        ssh-keygen -lf "$tmp" >/dev/null || die "公钥校验失败，请修改 $KEY_CONFIG。"
        ((count+=1))
    done < "$KEY_CONFIG"
    rm -f "$tmp"
    ((count > 0)) || die "请先在 SSH 菜单第 8 项编辑 $KEY_CONFIG，每行填写一把完整公钥。"
    install -d -m 700 -o root -g root /root/.ssh
    [[ ! -L /root/.ssh/authorized_keys ]] || die 'authorized_keys 为符号链接，停止修改。'
    [[ ! -f /root/.ssh/authorized_keys ]] || cp -a /root/.ssh/authorized_keys "$BASE/authorized_keys-$(date +%s).bak"
    touch /root/.ssh/authorized_keys
    # Separate an existing final line that has no newline.
    printf '\n' >> /root/.ssh/authorized_keys
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%$'\r'}
        [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
        grep -qxF "$line" /root/.ssh/authorized_keys || printf '%s\n' "$line" >> /root/.ssh/authorized_keys
    done < "$KEY_CONFIG"
    chown root:root /root/.ssh /root/.ssh/authorized_keys
    chmod 700 /root/.ssh; chmod 600 /root/.ssh/authorized_keys
    command -v restorecon >/dev/null && restorecon -RF /root/.ssh || true
}
key_login() {
    simple_config_check
    if ! ensure_key_config; then say '已取消安装 root 公钥。'; return 0; fi
    install_keys
    begin_change
    managed_set PubkeyAuthentication yes
    managed_set AuthorizedKeysFile .ssh/authorized_keys
    managed_set PermitRootLogin yes
    managed_set PasswordAuthentication yes
    managed_set AuthenticationMethods any
    finish_change
    say '公钥为追加写入；回退 SSH 配置时不会删除已添加的公钥。'
}
disable_password_login() {
    simple_config_check
    say '请使用已经配置好的公钥新建连接，确认本次修改；未确认将在 3 分钟后回退。'
    begin_change
    managed_set PubkeyAuthentication yes
    managed_set PasswordAuthentication no
    managed_set KbdInteractiveAuthentication no
    managed_set ChallengeResponseAuthentication no
    managed_set AuthenticationMethods publickey
    finish_change
    say '已关闭所有用户密码/交互式登录；已有公钥和公钥文件路径保持不变。'
}
# Temporary keys have their own registry. Existing authorized keys are never
# restored from a snapshot: additions/removals operate on the current file.
temp_key_paths() {
    [[ $(getent passwd root | cut -d: -f6) == /root ]] || die '本版本要求 root 主目录为 /root。'
    TEMP_ROOT=$BASE/temporary-keys
    TEMP_AUTH=/root/.ssh/authorized_keys
    [[ ! -L /root/.ssh && ! -L $TEMP_AUTH && ! -L $TEMP_ROOT ]] || die '临时密钥路径不能是符号链接。'
    [[ ! -e $TEMP_AUTH || -f $TEMP_AUTH ]] || die 'authorized_keys 不是普通文件。'
    install -d -m 700 -o root -g root /root/.ssh "$TEMP_ROOT"
}
temp_key_preflight() {
    need ssh-keygen; need sshd
    simple_config_check
    validate_sshd
    local effective methods
    effective=$(sshd -T)
    grep -qx 'pubkeyauthentication yes' <<< "$effective" || die '请先在 SSH 菜单启用公钥登录。'
    grep -Eq '^permitrootlogin (yes|prohibit-password|without-password)$' <<< "$effective" || die '请先在 SSH 菜单启用 root 公钥登录。'
    awk '$1=="authorizedkeysfile" {for(i=2;i<=NF;i++) if($i==".ssh/authorized_keys" || $i=="/root/.ssh/authorized_keys" || $i=="%h/.ssh/authorized_keys") ok=1} END {exit !ok}' <<< "$effective" || die 'SSH 未读取 /root/.ssh/authorized_keys，请先在 SSH 菜单配置公钥登录。'
    methods=$(awk '$1=="authenticationmethods" {$1=""; print}' <<< "$effective")
    [[ " $methods " =~ [[:space:]](any|publickey)[[:space:]] ]] || die '当前 SSH 要求额外认证，不能仅凭临时私钥登录；请先调整 SSH 登录方式。'
}
temp_key_publish() {
    local staged=$1
    chmod 600 "$staged"
    chown root:root "$staged"
    if command -v restorecon >/dev/null; then restorecon -F "$staged"; fi
    mv -f -- "$staged" "$TEMP_AUTH"
}
temp_key_file() {
    local dir=$1 id=${1##*/}
    if [[ -e $dir/key-name || -L $dir/key-name ]]; then
        local name
        [[ -f $dir/key-name && ! -L $dir/key-name ]] || die '密钥文件名记录不正确。'
        name=$(cat "$dir/key-name")
        [[ $id =~ ^key-[a-zA-Z0-9]{8}$ && $name =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,31}-[a-zA-Z0-9]{8}$ && $name == *-"${id#key-}" ]] || die '密钥文件名记录不正确。'
        printf '%s/%s\n' "$dir" "$name"
        return
    fi
    if [[ $id =~ ^key-[a-zA-Z0-9]{8}$ ]]; then
        printf '%s/lts-%s\n' "$dir" "${id#key-}"
    elif [[ $id =~ ^key-[0-9]{8}T[0-9]{6}Z-[a-zA-Z0-9]{24}$ ]]; then
        printf '%s/lts-%s\n' "$dir" "$id"
    else
        printf '%s/id_ed25519\n' "$dir"
    fi
}
_lts_key_cwd() {
    local cwd=$PWD host=${HOSTNAME:-server}
    host=${host//[^a-zA-Z0-9_.-]/_}
    cwd=${cwd//\\/\\\\}
    cwd=${cwd//;/\\x3b}
    # Electerm uses OSC 633 Cwd; Xshell/Xftp use the terminal title.
    printf '\033]0;root@%s:%s\007' "$host" "$PWD"
    printf '\033]633;P;Cwd=%s\007\033]633;A\007' "$cwd"
}
temp_key_open_dir() (
    local dir=$1 origin=$PWD
    cd -- "$dir" || return $?
    # Do not hold the operation lock while the user downloads files.
    flock -u 9 2>/dev/null || true
    exec 9>&-
    say "已进入密钥目录：$PWD"
    say '请在客户端启用 SFTP 跟随终端目录，然后切换到 SFTP 下载私钥。'
    say '下载后输入 exit 返回工具菜单；关闭此临时 Shell 不会撤销密钥。'
    export -f _lts_key_cwd
    export PROMPT_COMMAND='_lts_key_cwd'
    export PS1='\u@\h:\w\$ \[\e]633;B\a\]'
    _lts_key_cwd
    bash --noprofile --norc -i || true
    cd -- "$origin" || return 1
    _lts_key_cwd
)
temp_key_edit_prefix() (
    local prefix staged parent=${TEMP_PREFIX_CONFIG%/*}
    [[ ! -L $parent && ! -L $TEMP_PREFIX_CONFIG && ( ! -e $TEMP_PREFIX_CONFIG || -f $TEMP_PREFIX_CONFIG ) ]] || die '密钥抬头配置路径不正确。'
    say '设置临时密钥文件抬头，例如 hk01、aliyun01；生成文件为 抬头-随机编号。'
    say '支持 1–32 位字母、数字、点、下划线和短横线，以字母或数字开头。留空取消。'
    while true; do
        read -r -p '自定义抬头：' prefix || return 1
        [[ -n $prefix ]] || return 1
        [[ $prefix =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,31}$ ]] && break
        say '抬头格式不正确，请重新输入。'
    done
    install -d -m 700 "$parent" || return 1
    staged=$(mktemp "$parent/.prefix.XXXXXXXX") || return 1
    trap 'rm -f -- "$staged"' EXIT
    printf '%s\n' "$prefix" > "$staged" || return 1
    chmod 600 "$staged" || return 1
    mv -f -- "$staged" "$TEMP_PREFIX_CONFIG" || return 1
    say "抬头已保存：$prefix；仅用于之后生成的密钥，已有密钥名称保留。"
)
temp_key_read_days() {
    local days
    while true; do
        read -r -p '临时密钥有效期（天，默认 3，范围 1–36500）：' days || days=''
        days=${days:-3}
        if [[ $days =~ ^[0-9]{1,5}$ ]] && ((10#$days >= 1 && 10#$days <= 36500)); then
            printf '%s\n' "$((10#$days))"; return 0
        fi
        say '请输入 1–36500 的整数天数。' >&2
    done
}
temp_key_create() (
    temp_key_paths
    temp_key_preflight
    local dir id keyfile prefix days staged=''
    if [[ ! -f $TEMP_PREFIX_CONFIG ]]; then
        temp_key_edit_prefix || { say '已取消生成临时密钥。'; return 1; }
    fi
    [[ ! -L $TEMP_PREFIX_CONFIG ]] || die '密钥抬头配置不能是符号链接。'
    prefix=$(cat "$TEMP_PREFIX_CONFIG")
    [[ $prefix =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,31}$ ]] || die '密钥抬头配置无效，请在菜单第 5 项重新设置。'
    days=$(temp_key_read_days) || return 1
    dir=$(mktemp -d "$TEMP_ROOT/key-XXXXXXXX")
    id=${dir##*/}
    printf '%s-%s\n' "$prefix" "${id#key-}" > "$dir/key-name"
    keyfile=$(temp_key_file "$dir")
    # Keep the registry on failures so any already-published key remains revocable.
    trap '[[ -z $staged ]] || rm -f -- "$staged"' EXIT
    ssh-keygen -q -t ed25519 -N '' -C "lts-tool-temp:$id" -f "$keyfile"
    chmod 600 "$keyfile" "$keyfile.pub"
    date -u +%Y-%m-%dT%H:%M:%SZ > "$dir/created-at"
    printf '%s\n' "$days" > "$dir/valid-days"
    staged=$(mktemp "${TEMP_AUTH%/*}/.lts-key.XXXXXXXX")
    if [[ -f $TEMP_AUTH ]]; then
        cp --preserve=all -- "$TEMP_AUTH" "$staged"
        if [[ -s $staged && $(tail -c 1 "$staged" | wc -l) == 0 ]]; then printf '\n' >> "$staged"; fi
    fi
    cat "$keyfile.pub" >> "$staged"
    temp_key_publish "$staged"
    staged=''
    say "临时 root 密钥已生成并添加。编号：$id"
    say "私钥文件（在这台服务器上）：$keyfile"
    say "公钥指纹：$(ssh-keygen -lf "$keyfile.pub")"
    say '私钥无口令，文件权限为 600；请通过现有可信连接下载到执行维护的电脑。'
    say '客户端示例（替换私钥本地路径、服务器地址及端口）：'
    say "  ssh -o IdentitiesOnly=yes -i /本地路径/${keyfile##*/} -p SSH端口 root@服务器地址"
    say "维护结束后撤销：$SELF --temp-key-revoke $id"
    say "这是完整 root 权限。有效期 $days 天，到期自动撤销并删除；维护结束后也可提前撤销。"
    if [[ -t 0 && -t 1 ]]; then
        temp_key_open_dir "$dir"
    else
        say "密钥目录：$dir（非交互运行，不打开 Shell）"
    fi
)
temp_key_list() {
    temp_key_paths
    local dir id keyfile found=0
    TEMP_KEY_IDS=()
    for dir in "$TEMP_ROOT"/key-*; do
        [[ -d $dir && ! -L $dir ]] || continue
        keyfile=$(temp_key_file "$dir")
        # Keep incomplete cleanup selectable, but hide completed revocations.
        if [[ -f $dir/revoked-at && ! -e $keyfile && ! -L $keyfile && ! -e $keyfile.pub && ! -L $keyfile.pub ]]; then
            continue
        fi
        found=1; id=${dir##*/}
        TEMP_KEY_IDS+=("$id")
        say "${#TEMP_KEY_IDS[@]}) $id"
        if [[ -f $dir/revoked-at ]]; then
            say "$id  已撤销，密钥文件清理未完成；可选择该编号继续清理。"
        elif [[ -f $keyfile.pub ]]; then
            say "$id  未撤销（授权是否可用以实际 SSH 登录为准）"
            say "  私钥：$keyfile"
            say "  有效期：$(cat "$dir/valid-days" 2>/dev/null || echo 1) 天（从创建时计算）"
            ssh-keygen -lf "$keyfile.pub"
        else
            say "$id  生成未完成；未添加公钥，可选择该编号清理。"
        fi
    done
    ((found)) || say '没有临时维护密钥。'
}
temp_key_revoke() (
    temp_key_paths
    local id=${1:-} dir keyfile type blob comment selection staged=''
    if [[ -z $id ]]; then
        temp_key_list
        ((${#TEMP_KEY_IDS[@]} > 0)) || return 0
        read -r -p '输入上方数字序号（留空返回）：' selection
        [[ -n $selection ]] || return 0
        [[ $selection =~ ^[0-9]{1,9}$ ]] || die '请输入列表中的数字序号。'
        selection=$((10#$selection))
        ((selection >= 1 && selection <= ${#TEMP_KEY_IDS[@]})) || die '序号不在列表范围内。'
        id=${TEMP_KEY_IDS[selection-1]}
    fi
    [[ $id =~ ^key-([a-zA-Z0-9]{8}|[0-9]{8}T[0-9]{6}Z-([a-zA-Z0-9]{8}|[a-zA-Z0-9]{24}))$ ]] || die '密钥编号格式不正确。'
    dir=$TEMP_ROOT/$id
    [[ -d $dir && ! -L $dir ]] || die '找不到该临时密钥。'
    keyfile=$(temp_key_file "$dir")
    [[ ! -L $keyfile.pub ]] || die '公钥记录不能是符号链接。'
    trap '[[ -z $staged ]] || rm -f -- "$staged"' EXIT
    if [[ -f $keyfile.pub ]]; then
        read -r type blob comment < "$keyfile.pub"
        [[ $type == ssh-ed25519 && -n $blob ]] || die '公钥记录损坏，停止撤销。'
        ssh-keygen -lf "$keyfile.pub" >/dev/null
        if [[ -f $TEMP_AUTH ]]; then
            staged=$(mktemp "${TEMP_AUTH%/*}/.lts-key.XXXXXXXX")
            cp --preserve=all -- "$TEMP_AUTH" "$staged"
            # Match key material, not comments; preserve every unrelated line.
            awk -v t="$type" -v b="$blob" '!($1==t && $2==b)' "$TEMP_AUTH" > "$staged"
            if grep -qF -- "$blob" "$staged"; then
                die '该公钥可能被手工添加了选项或复制到其他行；未修改授权，请先人工检查对应公钥。'
            fi
            temp_key_publish "$staged"
            # Expiry calls this action from a conditional; enforce failure
            # explicitly rather than relying on errexit in that context.
            [[ ! -e $staged ]] || die '公钥授权移除失败，保留密钥文件。'
            staged=''
        fi
    elif [[ -f $dir/created-at && ! -f $dir/revoked-at ]]; then
        die '已生成密钥的公钥记录丢失，不能确认撤销；请人工检查 authorized_keys。'
    fi
    # Record completed authorization removal before deleting the public record,
    # so retries after an interrupted cleanup remain safe and idempotent.
    [[ -f $dir/revoked-at ]] || date -u +%Y-%m-%dT%H:%M:%SZ > "$dir/revoked-at" || die '无法记录撤销时间。'
    rm -f -- "$keyfile" "$keyfile.pub" || die '密钥文件删除失败。'
    say "已撤销 $id：对应公钥授权已移除，服务器上的公钥和私钥文件已删除。"
    say '已有 SSH 会话不会被断开；请结束维护会话并删除下载到其他电脑的私钥副本。'
)
temp_key_revoke_all() {
    temp_key_paths
    local dir
    for dir in "$TEMP_ROOT"/key-*; do
        [[ -d $dir && ! -L $dir ]] || continue
        temp_key_revoke "${dir##*/}"
    done
    say '本工具登记的临时密钥已全部撤销，对应公钥和私钥文件已删除，其他密钥保留。'
}
temp_key_expire() {
    temp_key_paths
    local now=${1:-$(date +%s)} dir stamp epoch keyfile days failed=0
    for dir in "$TEMP_ROOT"/key-*; do
        [[ -d $dir && ! -L $dir ]] || continue
        keyfile=$(temp_key_file "$dir")
        if [[ -f $dir/revoked-at ]]; then
            [[ -e $keyfile || -e $keyfile.pub ]] || continue
        else
            days=1 # Existing keys retain their original 24-hour policy.
            if [[ -e $dir/valid-days || -L $dir/valid-days ]]; then
                if [[ ! -f $dir/valid-days || -L $dir/valid-days ]]; then
                    say "有效期记录不正确：${dir##*/}"; failed=1; continue
                fi
                days=$(cat "$dir/valid-days")
                if [[ ! $days =~ ^[0-9]{1,5}$ ]] || ((10#$days < 1 || 10#$days > 36500)); then
                    say "有效期记录不正确：${dir##*/}"; failed=1; continue
                fi
                days=$((10#$days))
            fi
            epoch=''
            if [[ -f $dir/created-at && ! -L $dir/created-at ]]; then
                stamp=$(cat "$dir/created-at")
                if [[ $stamp =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
                    epoch=$(date -u -d "$stamp" +%s 2>/dev/null) || epoch=''
                fi
            fi
            # Old interrupted registrations may lack created-at; use key mtime.
            if [[ -z $epoch && -f $keyfile.pub && ! -L $keyfile.pub ]]; then
                epoch=$(stat -c %Y "$keyfile.pub") || epoch=''
            fi
            if [[ -n $epoch && $epoch =~ ^[0-9]+$ && $now -lt $((epoch + days * 86400)) ]]; then continue; fi
        fi
        # Reuse authorization-first revocation; never delete a key while its
        # authorization removal failed. Continue cleaning other registrations.
        if ! (set -e; temp_key_revoke "${dir##*/}"); then
            say "自动过期清理失败：${dir##*/}，下次重试。"; failed=1
        fi
    done
    return "$failed"
}
temp_key_expiry_enable() {
    if [[ ! -f $BASE/temp-key-expiry-version ]] || [[ $(cat "$BASE/temp-key-expiry-version") != "$VERSION" ]]; then
        cat > /etc/systemd/system/lts-tool-key-expiry.service <<EOF
[Unit]
Description=Revoke expired lts-tool temporary SSH keys
[Service]
Type=oneshot
ExecStart=/bin/bash $SELF --temp-key-expire
EOF
        cat > /etc/systemd/system/lts-tool-key-expiry.timer <<'EOF'
[Unit]
Description=Check temporary SSH key expiry every minute
[Timer]
OnBootSec=30s
OnUnitActiveSec=60s
AccuracySec=1s
[Install]
WantedBy=timers.target
EOF
        systemctl daemon-reload || return 1
        systemctl enable --now lts-tool-key-expiry.timer || return 1
        printf '%s\n' "$VERSION" > "$BASE/temp-key-expiry-version"
    fi
    temp_key_expire
}
temp_key_menu() {
    local c
    while true; do
        say $'\n临时维护密钥（root）：\n1) 一键生成并添加临时密钥\n2) 查看密钥列表及私钥路径\n3) 按数字序号撤销临时密钥并删除公钥和私钥\n4) 撤销全部临时密钥并删除公钥和私钥\n5) 编辑自定义密钥抬头\n0) 返回'
        read -r -p '请选择：' c
        case $c in
            1) run_action temp_key_create;; 2) run_action temp_key_list;;
            3) run_action temp_key_revoke;; 4) run_action temp_key_revoke_all;;
            5) run_action temp_key_edit_prefix || say '抬头设置未完成。';;
            0) return;; *) say '无效选择。';;
        esac
    done
}
change_port() {
    local port effective
    read -r -p '新 SSH 端口（1-65535）：' port
    [[ $port =~ ^[0-9]{1,5}$ ]] || die '端口必须是数字。'
    port=$((10#$port)); ((port >= 1 && port <= 65535)) || die '端口超出范围。'
    if ss -H -ltn | awk '{print $4}' | grep -Eq ":$port$"; then die '该端口已有监听服务，请换一个端口。'; fi
    simple_config_check
    local f
    while IFS= read -r f; do
        if grep -Eiq '^[[:space:]]*ListenAddress[[:space:]]+(\[[^]]+\]|[0-9.]+):[0-9]+' "$f"; then
            die 'ListenAddress 中指定了独立端口，请先通过连接模式菜单统一监听地址，再修改端口。'
        fi
    done < <(ssh_files)
    say "请先在云安全组和本机防火墙放行 TCP $port；脚本不修改已有防火墙。"
    ask '已完成放行，继续修改？' || return
    if command -v getenforce >/dev/null && [[ $(getenforce) == Enforcing ]]; then
        need semanage
        semanage port -a -t ssh_port_t -p tcp "$port" || die 'SELinux 端口添加失败，请检查端口标签。'
    fi
    begin_change
    remove_directive Port
    managed_set Port "$port"
    effective=$(sshd -T | awk '$1=="port" {print $2}')
    [[ $effective == "$port" ]] || die '实际 SSH 端口不符合预期，等待自动回退。'
    finish_change
}

dns_addresses() {
    { awk '$1=="nameserver" {print $2}' /etc/resolv.conf
      if command -v resolvectl >/dev/null; then resolvectl dns 2>/dev/null || true; fi
      if command -v nmcli >/dev/null; then nmcli -g IP4.DNS,IP6.DNS device show 2>/dev/null || true; fi
    } | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' | sort -u || true
}
dns_check() {
    local addr second conflict=0
    say '检测到的 IPv4 DNS（含上游 DNS）：'
    dns_addresses
    while IFS= read -r addr; do
        [[ $addr == 100.* ]] || continue
        if [[ $addr == 100.100.100.100 ]] && systemctl is-active --quiet tailscaled; then
            say "$addr：可能是 Tailscale MagicDNS，本身不是云厂商 DNS 冲突。"
            continue
        fi
        second=${addr#100.}; second=${second%%.*}
        if ((10#$second >= 64 && 10#$second <= 127)); then
            say "$addr：位于 Tailscale 的 100.64.0.0/10，存在冲突风险。"; conflict=1
        else
            say "$addr：属于 100.*，但不在 Tailscale 的冲突网段。"
        fi
    done < <(dns_addresses)
    if ((conflict)); then dns_menu; fi
}
dns_has_conflict() {
    local addr second addresses upstream=0
    addresses=$(dns_addresses) || return 2
    [[ -n $addresses ]] || return 2
    while IFS= read -r addr; do
        [[ $addr == 127.* || $addr == 0.0.0.0 ]] || upstream=1
        [[ $addr == 100.* ]] || continue
        [[ $addr != 100.100.100.100 ]] || ! systemctl is-active --quiet tailscaled || continue
        second=${addr#100.}; second=${second%%.*}
        if ((10#$second >= 64 && 10#$second <= 127)); then return 0; fi
    done <<< "$addresses"
    ((upstream)) || return 2
    return 1
}
dns_verify_safe() {
    local rc
    if dns_has_conflict; then
        say '仍检测到冲突内网 DNS，验证失败。'; return 1
    else rc=$?; fi
    [[ $rc == 1 ]] || { say '无法读取有效 DNS，验证失败。'; return 1; }
    timeout 20 getent ahosts tailscale.com >/dev/null || return 1
    timeout 20 getent ahosts pkgs.tailscale.com >/dev/null || return 1
}
dns_wait_safe() {
    local attempt rc
    # networkd/resolved update link DNS asynchronously after reconfiguration.
    for ((attempt=0; attempt<15; attempt++)); do
        if dns_has_conflict; then rc=0; else rc=$?; fi
        if [[ $rc == 1 ]]; then dns_verify_safe; return $?; fi
        sleep 2
    done
    dns_verify_safe
}
networkd_dns_override() {
    local dev=$1 servers=$2 backup=$3 file name cfg old addr
    file=$(networkctl status "$dev" --no-pager --full | awk '$1=="Network" && $2=="File:" {print $3}') || return 1
    name=${file##*/}
    [[ $file == /run/systemd/network/* && $name == *netplan*.network && $name =~ ^[a-zA-Z0-9_.:-]+$ ]] || {
        say "无法确认 $dev 加载的 Netplan 文件：$file"; return 1;
    }
    cfg=$NETWORKD_CONFIG/$name.d/90-lts-tool-dns.conf
    [[ ! -L ${cfg%/*} && ! -L $cfg ]] || return 1
    old=$backup/$name.dns-original
    if [[ -f $cfg ]]; then
        cp -a "$cfg" "$old" || return 1
        printf 'cp -a %q %q\n' "$old" "$cfg" >> "$backup/restore.sh"
    else printf 'rm -f %q\n' "$cfg" >> "$backup/restore.sh"; fi
    printf 'resolvectl revert %q\nnetworkctl reload\nnetworkctl reconfigure %q\n' "$dev" "$dev" >> "$backup/restore.sh"
    install -d -m 755 "${cfg%/*}" || return 1
    {
        printf '[Network]\nDNS=\n'
        for addr in $servers; do printf 'DNS=%s\n' "$addr"; done
        printf '\n[DHCP]\nUseDNS=false\n\n[DHCPv4]\nUseDNS=false\n\n[DHCPv6]\nUseDNS=false\n'
    } > "$cfg" || return 1
    chmod 644 "$cfg"
}
netplan_apply_dns() {
    local servers=$1 backup=$2 dev found=0 uplinks
    uplinks=$(ip -o route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | sort -u) || return 1
    if systemctl is-active --quiet systemd-networkd; then
        # Apply DNS to the currently loaded file without running Netplan's
        # link rename/rebind steps; those unnecessarily disrupt DHCP on ECS.
        need resolvectl
        while IFS= read -r dev; do
            [[ -n $dev && $dev != tailscale0 && $dev != lo && $dev != docker* && $dev != veth* && $dev != br-* ]] || continue
            networkd_dns_override "$dev" "$servers" "$backup" || return 1
        done <<< "$uplinks"
        # Reload generated .network files before explicitly refreshing uplinks.
        timeout 10 networkctl reload || return 1
        while IFS= read -r dev; do
            [[ -n $dev && $dev != tailscale0 && $dev != lo && $dev != docker* && $dev != veth* && $dev != br-* ]] || continue
            timeout 15 networkctl reconfigure "$dev" || return 1
            local -a dns_servers
            read -r -a dns_servers <<< "$servers"
            timeout 10 resolvectl dns "$dev" "${dns_servers[@]}" || return 1
            found=1
        done <<< "$uplinks"
        ((found)) || { say '未找到可重新配置的默认路由网卡。'; return 1; }
    else
        (umask 022; timeout --kill-after=5s 60s netplan apply) || return 1
    fi
    dns_wait_safe
}
# Edit only DNS fields; retain DHCP, addresses, routes, matches and interface names.
netplan_generate() (
    # The toolbox's private-file umask must not make generated network files
    # unreadable by the unprivileged systemd-network service account.
    umask 022
    netplan generate || return 1
    local file root=${NETPLAN_RUNTIME:-/run/systemd/network}
    [[ ! -L $root ]] || return 1
    [[ ! -d $root ]] || chmod 755 "$root" || return 1
    for file in "$root"/*netplan*.network "$root"/*netplan*.link; do
        [[ -e $file ]] || continue
        [[ -f $file && ! -L $file ]] || return 1
        chown root:systemd-network "$file" || return 1
        chmod 640 "$file" || return 1
        if command -v runuser >/dev/null; then
            runuser -u systemd-network -- test -r "$file" || {
                say "networkd 无法读取生成配置：$file"; return 1;
            }
        fi
    done
)
netplan_write_dns() {
    /usr/bin/python3 - "$1" "$2" <<'PY'
import pathlib, sys, yaml, os
root, servers = pathlib.Path(sys.argv[1]), sys.argv[2].split()
updates = []
for path in sorted(root.glob('*.yaml')):
    if path.is_symlink():
        raise SystemExit('Netplan symlinks are unsupported')
    data = yaml.safe_load(path.read_text())
    if not isinstance(data, dict) or not isinstance(data.get('network'), dict):
        raise SystemExit('Invalid Netplan configuration')
    changed = False
    for kind in ('ethernets', 'wifis', 'bridges', 'bonds', 'vlans'):
        for name, cfg in (data['network'].get(kind) or {}).items():
            if name == 'tailscale0':
                continue
            if not isinstance(cfg, dict):
                raise SystemExit('Invalid interface configuration')
            cfg.setdefault('nameservers', {})['addresses'] = servers
            # Matching DHCP4/6 overrides also satisfy networkd dual-stack rules.
            for version in (4, 6):
                cfg.setdefault(f'dhcp{version}-overrides', {})['use-dns'] = False
            changed = True
    if changed:
        updates.append((path, yaml.safe_dump(data, sort_keys=False)))
if not updates:
    raise SystemExit('No configurable Netplan interfaces found')
for path, content in updates:
    staged = path.with_name(path.name + '.lts-tmp')
    staged.write_text(content)
    staged.chmod(0o600)
    os.replace(staged, path)
PY
}
change_netplan_dns() {
    local servers=$1 backup=$2 cfg=/etc/cloud/cloud.cfg.d/99-lts-tool-network.cfg timer
    need netplan; need systemd-run
    /usr/bin/python3 -c 'import yaml' || return 1
    [[ ! -L /etc/netplan && ! -L $cfg ]] || return 1
    # Runtime/vendor overlays may override /etc; do not claim persistence there.
    local overlay
    for overlay in /run/netplan/*.yaml /lib/netplan/*.yaml; do
        [[ ! -e $overlay ]] || { say "存在其他 Netplan 配置来源：$overlay；请先人工整理。"; return 1; }
    done
    cp -a /etc/netplan "$backup/netplan" || return 1
    printf 'cp -a %q/. /etc/netplan/\n' "$backup/netplan" >> "$backup/restore.sh"
    install -d -m 755 /etc/cloud/cloud.cfg.d
    if [[ -e $cfg ]]; then
        cp -a "$cfg" "$backup/cloud-network.cfg" || return 1
        printf 'cp -a %q %q\n' "$backup/cloud-network.cfg" "$cfg" >> "$backup/restore.sh"
    else printf 'rm -f %q\n' "$cfg" >> "$backup/restore.sh"; fi
    if systemctl is-active --quiet systemd-networkd; then
        printf '/bin/bash %q --netplan-generate\nnetworkctl reload\n' "$SELF" >> "$backup/restore.sh"
    else printf '/bin/bash %q --netplan-generate\n(umask 022; netplan apply)\n' "$SELF" >> "$backup/restore.sh"; fi
    chmod 700 "$backup/restore.sh"
    timer=lts-dns-rollback-${backup##*/}
    # Restore even if applying the network configuration disconnects this shell.
    systemd-run --unit="$timer" --on-active=180s /bin/bash "$backup/restore.sh" || return 1
    if netplan_write_dns /etc/netplan "$servers" &&
       printf 'network: {config: disabled}\n' > "$cfg" &&
       chmod 600 "$cfg" && netplan_generate && netplan_apply_dns "$servers" "$backup"; then
        systemctl stop "$timer.timer" || return 1
    else
        bash "$backup/restore.sh" || return 1
        systemctl stop "$timer.timer" || true
        return 1
    fi
}
change_dns() (
    local servers=$1 backup uuid dev
    backup=$BASE/dns-$(date +%s)-$RANDOM
    install -d "$backup"
    cp -a /etc/resolv.conf "$backup/resolv.conf"
    printf '#!/usr/bin/env bash\nset -eu\n' > "$backup/restore.sh"
    say "DNS 备份：$backup；恢复命令：bash $backup/restore.sh"
    trap 'rc=$?; trap - ERR; say "DNS 修改失败，尝试恢复原配置。"; bash "$backup/restore.sh" || true; exit "$rc"' ERR
    if command -v netplan >/dev/null && [[ -d /etc/netplan ]]; then
        if ! change_netplan_dns "$servers" "$backup"; then
            say 'Netplan DNS 修改失败，恢复原配置。'
            bash "$backup/restore.sh" || true
            return 1
        fi
    elif systemctl is-active --quiet NetworkManager; then
        need nmcli
        while IFS=: read -r uuid dev; do
            [[ -n $dev && $dev != lo && $dev != tailscale0 ]] || continue
            local prop old
            for prop in ipv4.dns ipv6.dns ipv4.ignore-auto-dns ipv6.ignore-auto-dns; do
                old=$(nmcli -g "$prop" connection show "$uuid")
                printf 'nmcli connection modify %q %q %q\n' "$uuid" "$prop" "$old" >> "$backup/restore.sh"
            done
            printf 'nmcli device reapply %q\n' "$dev" >> "$backup/restore.sh"
            nmcli connection modify "$uuid" ipv4.dns "$servers" ipv4.ignore-auto-dns yes ipv6.dns '' ipv6.ignore-auto-dns yes
            nmcli device reapply "$dev"
        done < <(nmcli -t -f UUID,DEVICE connection show --active)
    elif systemctl is-active --quiet systemd-resolved; then
        local cfg=/etc/systemd/resolved.conf.d/90-linux-server-tool.conf
        install -d /etc/systemd/resolved.conf.d
        if [[ -f $cfg ]]; then
            cp -a "$cfg" "$backup/resolved.conf"
            printf 'cp -a %q %q\n' "$backup/resolved.conf" "$cfg" >> "$backup/restore.sh"
        else printf 'rm -f %q\n' "$cfg" >> "$backup/restore.sh"; fi
        printf 'rm -f /etc/resolv.conf\ncp -a %q /etc/resolv.conf\nsystemctl restart systemd-resolved\n' "$backup/resolv.conf" >> "$backup/restore.sh"
        printf '[Resolve]\nDNS=%s\nFallbackDNS=\nDomains=~.\n' "$servers" > "$cfg"
        ln -sfn /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
        systemctl restart systemd-resolved
    else
        say '未使用 NetworkManager/systemd-resolved，不能可靠持久化 DNS；未修改。'
        say '请先在当前网络管理器中修改 DNS，再重新安装。'
        return 1
    fi
    chmod 700 "$backup/restore.sh"
    if ! dns_verify_safe; then
        say 'DNS 验证失败，恢复原配置。'
        bash "$backup/restore.sh"
        return 1
    fi
    say "DNS 已修改。恢复命令：bash $backup/restore.sh"
    say '公共 DNS 无法解析云厂商专用内部域名；如依赖这些域名，请恢复原配置并另配分流。'
)
netplan_auto_dns() {
    /usr/bin/python3 - "$1" <<'PY'
import pathlib, sys, yaml, os
updates = []
count = 0
for path in sorted(pathlib.Path(sys.argv[1]).glob('*.yaml')):
    if path.is_symlink():
        raise SystemExit('Netplan symlinks are unsupported')
    data = yaml.safe_load(path.read_text())
    for kind in ('ethernets', 'wifis', 'bridges', 'bonds', 'vlans'):
        for name, cfg in (data.get('network', {}).get(kind) or {}).items():
            if name == 'tailscale0' or not (cfg.get('dhcp4') or cfg.get('dhcp6')):
                continue
            count += 1
            if 'nameservers' in cfg:
                cfg['nameservers'].pop('addresses', None)
            for version in (4, 6):
                cfg.setdefault(f'dhcp{version}-overrides', {})['use-dns'] = True
    updates.append((path, yaml.safe_dump(data, sort_keys=False)))
if not count:
    raise SystemExit('No DHCP-enabled interface; static IP configuration was not changed')
for path, content in updates:
    staged = path.with_name(path.name + '.lts-tmp')
    staged.write_text(content)
    staged.chmod(0o600)
    os.replace(staged, path)
PY
}
dhcp_dns_verified() {
    local dev=$1 index expected actual lease_root=${2:-/run/systemd/netif/leases} sys_root=${3:-/sys/class/net}
    [[ $dev =~ ^[a-zA-Z0-9_.:-]+$ ]] || return 1
    read -r index < "$sys_root/$dev/ifindex" || return 1
    [[ $index =~ ^[0-9]+$ ]] || return 1
    [[ -r $lease_root/$index ]] || return 1
    expected=$(awk -F= '$1=="DNS" {print $2}' "$lease_root/$index" | tr ' ' '\n' | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' | sort -u) || return 1
    [[ -n $expected ]] || return 1
    actual=$(resolvectl dns "$dev" | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' | sort -u) || return 1
    [[ $actual == "$expected" ]]
}
dhcp_dns_refresh() {
    local dev=$1 index values lease_root=${2:-/run/systemd/netif/leases} sys_root=${3:-/sys/class/net}
    local -a servers
    [[ $dev =~ ^[a-zA-Z0-9_.:-]+$ ]] || return 1
    read -r index < "$sys_root/$dev/ifindex" || return 1
    [[ $index =~ ^[0-9]+$ && -r $lease_root/$index ]] || return 1
    values=$(awk -F= '$1=="DNS" {print $2}' "$lease_root/$index")
    read -r -a servers <<< "$values"
    ((${#servers[@]})) || return 1
    local server
    for server in "${servers[@]}"; do
        [[ $server =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    done
    timeout 10 resolvectl dns "$dev" "${servers[@]}"
}
dhcp_dns_conflicts() {
    local dev=$1 index addr second values lease_root=${2:-/run/systemd/netif/leases} sys_root=${3:-/sys/class/net}
    [[ $dev =~ ^[a-zA-Z0-9_.:-]+$ ]] || return 1
    read -r index < "$sys_root/$dev/ifindex" || return 1
    [[ $index =~ ^[0-9]+$ && -r $lease_root/$index ]] || return 1
    values=$(awk -F= '$1=="DNS" {print $2}' "$lease_root/$index")
    for addr in $values; do
        [[ $addr =~ ^100\.([0-9]{1,3})\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || continue
        second=${BASH_REMATCH[1]}
        if ((10#$second >= 64 && 10#$second <= 127)); then return 0; fi
    done
    return 1
}
dns_restore_default() (
    need netplan; need networkctl; need resolvectl; need systemd-run
    systemctl is-active --quiet systemd-networkd || die '此功能当前支持 Ubuntu Netplan/networkd 的云平台 DHCP DNS。'
    /usr/bin/python3 -c 'import yaml' || die '缺少系统 PyYAML。'
    local backup=$BASE/dns-default-$(date +%s)-$RANDOM timer dev file rel attempt addresses verified
    local uplinks
    uplinks=$(ip -o route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | sort -u)
    [[ -n $uplinks ]] || die '没有默认路由网卡。'
    if systemctl is-active --quiet tailscaled.service; then
        while IFS= read -r dev; do
            if dhcp_dns_conflicts "$dev"; then
                die 'DHCP 默认 DNS 与运行中的 Tailscale 地址段冲突，未修改 DNS。请通过公网 SSH 或 VNC 停止 Tailscale 后再恢复；不要在仅靠 Tailscale 的连接中停服务。'
            fi
        done <<< "$uplinks"
    fi
    install -d -m 700 "$backup"
    cp -a /etc/netplan "$backup/netplan"
    printf '#!/bin/bash\nset -eu\ncp -a %q/. /etc/netplan/\n' "$backup/netplan" > "$backup/restore.sh"
    local -a overrides=()
    for file in /etc/cloud/cloud.cfg.d/99-lts-tool-network.cfg /etc/systemd/resolved.conf.d/90-linux-server-tool.conf /run/systemd/resolved.conf.d/99-temporary-dns.conf "$NETWORKD_CONFIG"/*netplan*.network.d/90-lts-tool-dns.conf; do
        [[ -e $file || -L $file ]] || continue
        [[ -f $file && ! -L $file ]] || die "配置路径不支持：$file"
        rel=${file#/}
        backup_absolute_file "$file" "$backup" || die "DNS 配置备份失败：$file"
        printf 'cp -a %q %q\n' "$backup/$rel" "$file" >> "$backup/restore.sh"
        overrides+=("$file")
    done
    printf '/bin/bash %q --netplan-generate\nnetworkctl reload\nsystemctl restart systemd-resolved\n' "$SELF" >> "$backup/restore.sh"
    while IFS= read -r dev; do
        [[ $dev != tailscale0 && $dev != docker* && $dev != br-* && $dev != veth* ]] || die '默认路由来自虚拟网卡，请人工配置。'
        printf 'resolvectl revert %q\nnetworkctl reconfigure %q\n' "$dev" "$dev" >> "$backup/restore.sh"
    done <<< "$uplinks"
    chmod 700 "$backup/restore.sh"
    say "恢复前备份：$backup；撤销本次操作：bash $backup/restore.sh"
    timer=lts-dns-default-${backup##*/}
    systemd-run --unit="$timer" --on-active=180s /bin/bash "$backup/restore.sh"
    trap 'rc=$?; trap - EXIT; if ((rc)); then bash "$backup/restore.sh" && systemctl stop "$timer.timer" || true; fi' EXIT
    netplan_auto_dns /etc/netplan || exit 1
    ((${#overrides[@]} == 0)) || rm -f -- "${overrides[@]}"
    netplan_generate || exit 1
    networkctl reload || exit 1
    systemctl restart systemd-resolved || exit 1
    while IFS= read -r dev; do
        timeout 10 resolvectl revert "$dev" || exit 1
        timeout 15 networkctl reconfigure "$dev" || exit 1
        timeout 15 networkctl renew "$dev" || exit 1
    done <<< "$uplinks"
    for ((attempt=0; attempt<15; attempt++)); do
        addresses=$(dns_addresses)
        verified=1
        while IFS= read -r dev; do
            if ! dhcp_dns_verified "$dev"; then
                dhcp_dns_refresh "$dev" || true
                dhcp_dns_verified "$dev" || verified=0
            fi
        done <<< "$uplinks"
        if ((verified)); then
            # Test the restored link, not a global public resolver or cache.
            resolvectl flush-caches || exit 1
            while IFS= read -r dev; do
                if ! timeout 12 resolvectl query --interface="$dev" --type=A aliyun.com >/dev/null; then
                    say "$dev 的 DHCP DNS 已恢复，但通过该网卡解析 aliyun.com 失败；恢复操作前配置。"
                    say '请检查内网 DNS 的 UDP/TCP 53 可达性、安全组及本机防火墙。'
                    exit 1
                fi
            done <<< "$uplinks"
            systemctl stop "$timer.timer" || exit 1
            say '已恢复 DHCP 自动下发 DNS，移除本工具覆盖及 99-temporary-dns.conf 临时 DNS 覆盖。'
            while IFS= read -r dev; do resolvectl dns "$dev"; done <<< "$uplinks"
            say '其他来源的 resolved 全局 DNS 设置不自动删除，可用 resolvectl dns 查看。'
            say '若其他文件也禁用了 cloud-init 网络配置，该设置仍保留。'
            if dns_has_conflict; then say '默认 DNS 与 Tailscale 地址段重叠，后续安装仍会阻止，需重新选择公共 DNS。'; fi
            exit 0
        fi
        sleep 2
    done
    say '实际网卡 DNS 未与 DHCP 租约一致，或无法读取租约；不判定为成功。'
    while IFS= read -r dev; do resolvectl dns "$dev" || true; done <<< "$uplinks"
    say '默认 DNS 恢复验证失败，恢复操作前配置。'
    exit 1
)
dns_menu() {
    local choice
    say 'DNS：1) 谷歌  2) 阿里云  3) 腾讯云  4) 恢复云平台默认内网 DNS（DHCP）  0) 不修改'
    read -r -p '请选择：' choice
    case $choice in
        1) change_dns '8.8.8.8 8.8.4.4';;
        2) change_dns '223.5.5.5 223.6.6.6';;
        3) change_dns '119.29.29.29';;
        4) dns_restore_default;;
        0) say '保留当前 DNS。';;
        *) die '无效选择。';;
    esac
}
tailscale_persist() {
    install -d /etc/systemd/system/tailscaled.service.d
    cat > /etc/systemd/system/tailscaled.service.d/90-linux-server-tool.conf <<'EOF'
[Unit]
StartLimitIntervalSec=0
[Service]
Restart=always
RestartSec=5s
EOF
    systemctl daemon-reload
    systemctl enable --now tailscaled.service
    systemctl restart tailscaled.service
    systemctl is-active --quiet tailscaled.service
}
read_tailscale_hostname() {
    local name
    read -r -p 'Tailscale 主机名（留空保留）：' name
    [[ -n $name ]] || return 0
    [[ ${#name} -le 63 && $name =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ ]] || die '主机名须为 1-63 位字母、数字、短横线，首尾不能是短横线。'
    printf '%s' "$name"
}
rename_host() {
    local name
    name=$(read_tailscale_hostname)
    [[ -n $name ]] || return 0
    tailscale set --hostname="$name"
    say "Tailscale 名称已设为 $name（Linux 系统 hostname 保持原值）。"
}
tailscale_install_login() {
    local name
    local -a flags=(--accept-dns=false --ssh=false)
    name=$(read_tailscale_hostname) || return $?
    [[ -z $name ]] || flags+=("--hostname=$name")
    say '请打开接下来显示的链接完成授权；授权完成后会应用主机名。'
    say '默认不接管服务器 DNS、不启用 Tailscale SSH；通过普通 OpenSSH 公钥登录。'
    # Carry the chosen name into initial registration. A pre-login `set` can
    # belong to a different/empty profile and be lost when authorization finishes.
    tailscale up "${flags[@]}" || return $?
    # Reapply to the now-authorized profile. Never announce success before this.
    tailscale set --accept-dns=false --ssh=false || return $?
    if [[ -n $name ]]; then
        tailscale set --hostname="$name" || return $?
        say "授权已完成，Tailscale 名称已设为 $name（Linux 系统 hostname 保持原值）。"
    fi
}
tailscale_install() {
    dns_check || die 'DNS 检测或修改失败，已停止安装 Tailscale。'
    dns_verify_safe || die 'DNS 前置验证失败，已停止安装 Tailscale；请先修复 DNS。'
    if ! command -v curl >/dev/null; then
        if command -v apt-get >/dev/null; then
            apt-get update
            apt-get install -y curl ca-certificates
        elif command -v dnf >/dev/null; then dnf install -y curl ca-certificates
        elif command -v yum >/dev/null; then yum install -y curl ca-certificates
        else die '请先通过系统包管理器安装 curl 和 ca-certificates。'; fi
    fi
    local installer
    installer=$(mktemp)
    curl --proto '=https' --tlsv1.2 --fail --show-error --location https://tailscale.com/install.sh -o "$installer"
    # Official installer selects the stable repository for the detected distro.
    env -u TAILSCALE_VERSION sh "$installer"
    rm -f "$installer"
    tailscale_persist
    say '安装成功；填写 Tailscale 主机名后完成登录授权。'
    tailscale_install_login
    tailscale status
    say '可在子菜单 4/5 中切换 SSH 私网/公网监听方式。'
}
status() {
    say '=== SSH ==='
    ensure_sshd_runtime
    sshd -T 2>/dev/null | awk '$1 ~ /^(port|listenaddress|permitrootlogin|passwordauthentication|authenticationmethods)$/ {print}' || true
    ss -ltnp || true
    say '=== Tailscale ==='
    if command -v tailscale >/dev/null; then tailscale status || true; fi
    systemctl show tailscaled -p ActiveState -p Restart -p RestartUSec -p UnitFileState || true
    [[ ! -f $BASE/pending ]] || say "待确认：$(cat "$BASE/pending")"
}
tailscale_session_address() {
    local addr=$1 second
    case $addr in
        fd7a:115c:a1e0:*) return 0;;
        100.*) second=${addr#100.}; second=${second%%.*}
            [[ $second =~ ^[0-9]{1,3}$ ]] && ((10#$second >= 64 && 10#$second <= 127));;
        *) return 1;;
    esac
}
tailscale_suggested_flags() {
    local log=$1 mode=$2 line arg force=no
    local -a parts
    grep -q 'non-default flags' "$log" || return 1
    line=$(sed -n -E '/^[[:space:]]*tailscale up --/ {p;q;}' "$log")
    read -r -a parts <<< "$line"
    [[ ${parts[0]:-} == tailscale && ${parts[1]:-} == up && ${#parts[@]} -gt 2 ]] || return 1
    for arg in "${parts[@]:2}"; do
        # Data-only argv parsing: no eval, shell expansion, quotes or commands.
        [[ $arg =~ ^--[a-z0-9-]+(=[a-zA-Z0-9_.,:/%+@=-]+)?$ ]] || return 1
        case $arg in --reset*|--auth-key*|--authkey*|--accept-risk*|--client-secret*) return 1;; esac
        [[ $arg != --force-reauth ]] || force=yes
    done
    [[ $mode == reauth && $force == yes || $mode == connect && $force == no ]] || return 1
    printf '%s\n' "${parts[@]:2}"
}
tailscale_auth() (
    local mode=$1 log rc=0 retry client client_port server server_port flags
    local -a args=()
    need tailscale; need timeout
    if [[ $mode == reauth ]]; then
        if [[ -n ${SSH_CONNECTION:-} ]]; then
            read -r client client_port server server_port <<< "$SSH_CONNECTION"
            if tailscale_session_address "$client" || tailscale_session_address "$server"; then
                say 'Re-authentication blocked: this SSH session may use Tailscale. Use VNC or public SSH.'
                return 1
            fi
        fi
        say '强制重新授权会中断 Tailscale 网络。请在 VNC 或已确认可用的公网 SSH 中操作。'
        ask '现在发起强制重新授权？' || { say '已取消，未修改登录状态。'; return 0; }
        args+=(--force-reauth)
    fi
    systemctl start tailscaled.service || return $?
    log=$(mktemp "$BASE/tailscale-auth.XXXXXXXX") || return $?
    trap 'rm -f -- "$log"' EXIT
    say 'Starting Tailscale authentication/connection (timeout: 180 seconds).'
    say '如需授权，下方会显示登录链接，请在浏览器中完成。'
    for retry in 0 1; do
        if timeout --foreground --kill-after=5s 180s tailscale up "${args[@]}" 2>&1 | tee "$log"; then
            say 'Tailscale 连接/授权命令已成功完成；已登录时普通连接不会生成新链接。'
            timeout --foreground --kill-after=5s 15s tailscale status || true
            say '若仅私网 SSH 且重新授权后节点 IP 改变，请在 VNC 中重新选择 SSH 仅私网。'
            return 0
        else
            rc=${PIPESTATUS[0]}
        fi
        if [[ $retry == 0 ]] && flags=$(tailscale_suggested_flags "$log" "$mode"); then
            mapfile -t args <<< "$flags"
            say '正在按 Tailscale 提示保留已有非默认配置并重试（不会使用 --reset）。'
            continue
        fi
        break
    done
    say "Tailscale 操作未完成，退出码：$rc。"
    [[ $rc != 124 && $rc != 137 ]] || say '等待授权/连接超时；请检查登录是否完成及服务器网络，稍后重试。'
    say '上方保留了原始错误；排查命令：tailscale status；journalctl -u tailscaled -n 50 --no-pager'
    return 1
)
tailscale_auth_menu() {
    local c
    while true; do
        say $'\nTailscale 登录：\n1) 正常登录/恢复连接（已登录则保留）\n2) 强制重新授权（请使用 VNC 或公网 SSH）\n0) 返回'
        read -r -p '请选择：' c
        case $c in
            1) if bash "$SELF" --tailscale-connect; then :; else say '连接未完成，请查看上方错误。'; fi;;
            2) if bash "$SELF" --tailscale-reauth; then :; else say '重新授权未完成，请查看上方错误。'; fi;;
            0) return;; *) say '无效选择。';;
        esac
    done
}
tailscale_menu() {
    local c
    while true; do
        say $'\nTailscale：\n1) 官方安装/更新最新稳定版\n2) 检测 DNS\n3) 修改公共 DNS\n4) SSH 仅私网\n5) SSH 私网+公网（VNC 恢复）\n6) 修改 Tailscale 主机名\n7) 修复服务自启/自动重启\n8) 状态\n9) 登录/重新授权\n0) 返回'
        read -r -p '请选择：' c
        case $c in
            1) run_action tailscale_install;; 2) run_action dns_check;; 3) run_action dns_menu;;
            4) run_action connection_mode private;; 5) run_action connection_mode public;;
            6) run_action rename_host;; 7) run_action tailscale_persist;; 8) run_action status;;
            9) tailscale_auth_menu;; 0) return;; *) say '无效选择。';;
        esac
    done
}
ssh_menu() {
    local c
    while true; do
        say $'\nSSH：\n1) 安装 root 公钥并启用公钥登录，允许密码登录\n2) 关闭所有用户密码/交互式登录\n3) 修改 SSH 端口\n4) SSH 仅私网\n5) SSH 私网+公网\n6) 查看状态\n7) 回退待确认修改\n8) 编辑长期公钥配置\n0) 返回'
        read -r -p '请选择：' c
        case $c in
            1) run_action key_login;; 2) run_action disable_password_login;; 3) run_action change_port;;
            4) run_action connection_mode private;; 5) run_action connection_mode public;;
            6) run_action status;; 7) run_action rollback;; 8) run_action edit_key_config;; 0) return;; *) say '无效选择。';;
        esac
    done
}
main() {
    if [[ ${1:-} == --version ]]; then say "lts-tool $VERSION"; return; fi
    if [[ ${1:-} == --netplan-generate ]]; then root_check; netplan_generate; return; fi
    if [[ ${1:-} == tailscale ]]; then
        (($# == 1)) || die '用法：lts-tool tailscale'
        need tailscale
        tailscale status
        return
    fi
    root_check
    # systemd starts/stops these helpers while the initiating menu owns the lock.
    case ${1:-} in
        --internal-opt-start) [[ -d $OPT_STATE ]] || die '缺少优化记录。'; opt_start; return;;
        --internal-opt-stop) opt_swap_stop; return;;
        --internal-opt-apply) run_action opt_apply "${2:-yes}"; return;;
        --internal-opt-rollback) run_action opt_rollback; return;;
        --internal-opt-upgrade) run_action opt_upgrade; return;;
    esac
    need flock
    exec 9>"$BASE/lock"
    if [[ ${1:-} == --health-check ]]; then
        flock -n 9 || return 0
        health_check
        return
    fi
    if [[ ${1:-} == --temp-key-expire ]]; then
        flock -n 9 || return 0
        temp_key_expire
        return
    fi
    flock 9
    # Recovery must work even when an older pending change blocks installation.
    if [[ ${1:-} == --rescue-ssh ]]; then rescue_public_ssh; return; fi
    if [[ ${1:-} == --rollback ]]; then rollback; return; fi
    # Do not hold the lock while an interactive menu waits for input.
    init_key_config
    install_self
    temp_key_expiry_enable
    case ${1:-} in
        --install) health_default_enable force; say "lts-tool 安装/更新完成，健康守护已默认启用。长期公钥配置保留在 $KEY_CONFIG。执行 sudo lts-tool 打开菜单。"; return;;
        --update) update_tool; return;;
        --health-enable) health_enable; return;;
        --health-disable) health_disable; return;;
        --health-status) health_status; return;;
        --bbr-enable) no_pending; bbr_enable; return;;
        --bbr-status) bbr_status; return;;
        --tailscale-connect) no_pending; tailscale_auth connect; return;;
        --tailscale-reauth) no_pending; tailscale_auth reauth; return;;
        --confirm) confirm_change "${2:-}"; return;;
        --rollback) rollback; return;;
        --public-ssh) [[ ! -f $BASE/pending ]] || rollback; connection_mode public; return;;
        --status) status; return;;
        --temp-key-create) no_pending; temp_key_create; return;;
        --temp-key-list) temp_key_list; return;;
        --temp-key-revoke) [[ -n ${2:-} ]] || die '请提供临时密钥编号。'; temp_key_revoke "$2"; return;;
        --temp-key-revoke-all) temp_key_revoke_all; return;;
        '') health_default_enable;;
        *) die '参数：--version | --update | --bbr-enable | --bbr-status | --health-enable | --health-disable | --health-status | --status | --tailscale-connect | --tailscale-reauth | --rescue-ssh | --public-ssh | --rollback | --confirm 确认码 | --temp-key-create | --temp-key-list | --temp-key-revoke 编号 | --temp-key-revoke-all';;
    esac
    flock -u 9
    local c
    while true; do
        say ""
        say "Linux 服务器工具（版本 $VERSION）"
        say $'1) Tailscale 管理\n2) SSH 管理\n3) 临时维护密钥（root）\n4) 更新工具\n5) 健康守护\n6) 系统与网络优化\n0) 退出'
        read -r -p '请选择：' c
        # Submenus run in a child, so errors return to the main menu.
        case $c in
            1) bash "$SELF" --internal-tailscale || say '操作中止。若已启动回退计时，计时仍会继续。';;
            2) bash "$SELF" --internal-ssh || say '操作中止。若已启动回退计时，计时仍会继续。';;
            3) bash "$SELF" --internal-temp-keys || say '临时密钥操作中止，请查看提示。';;
            4) update_menu;;
            5) health_menu;;
            6) opt_menu;;
            0) return;; *) say '无效选择。';;
        esac
    done
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    # Each selected operation gets its own process. No lock is held at a prompt.
    if [[ ${1:-} == --internal-tailscale || ${1:-} == --internal-ssh || ${1:-} == --internal-temp-keys ]]; then
        root_check
        case $1 in
            --internal-tailscale) tailscale_menu;;
            --internal-ssh) ssh_menu;;
            --internal-temp-keys) temp_key_menu;;
        esac
    else
        main "$@"
    fi
fi
