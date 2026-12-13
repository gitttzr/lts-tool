#!/usr/bin/env bash
# Exercise the real menu, CLI and unit dispatch with private files and fake commands.
set -Eeuo pipefail
source "$(dirname "$0")/linux-server-tool.sh"
if (( $# == 0 )); then
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
else
    work=$1; shift
    [[ -f $work/mock-kernel ]] || exit 99
fi
BASE=$work
SELF=$work/lts-tool
OPT_STATE=$work/optimization
OPT_RUN=$work/run
OPT_UNIT=$work/systemd/lts-tool-optimize.service
OPT_NET=$work/sysctl/99-lts-tool-network.conf
OPT_MPTCP=$work/sysctl/99-disable-mptcp.conf
OPT_LOG=$work/journal/90-lts-tool.conf
OPT_LIMITS=$work/limits/90-lts-tool-nofile.conf
BBR_SERVICE=$work/systemd/lts-tool-bbr.service
BBR_MODULES=$work/modules/lts-tool-bbr.conf
BBR_SYSCTL=$work/sysctl/99-lts-tool-bbr.conf
ZSWAP=$work/zswap
root_check() { :; }
init_key_config() { :; }
install_self() { :; }
temp_key_expiry_enable() { :; }
health_default_enable() { :; }
opt_swap_cap() { cat "$work/cap"; }
opt_memory_mb() { cat "$work/ram"; }
opt_free_mb() { echo 2048; }
opt_forward_snapshot() {
    local key
    for key in all/accept_redirects default/forwarding eth0/forwarding; do
        echo "$key = $(<"$work/$key")"
    done
}
opt_swap_active() { grep -Fxq "$1" "$work/swaps"; }
modprobe() { [[ $1 != zram || ! -f $work/cloud ]]; }
zramctl() {
    echo "zramctl $*" >> "$work/events"
    if [[ $1 == --reset ]]; then
        [[ $2 == /dev/zram7 ]] && rm "$work/uuid"
    elif [[ ! -f $work/cloud ]]; then echo /dev/zram7
    else return 1; fi
}
dd() {
    [[ $2 == "of=$OPT_STATE/swap.new" && $4 == count=1024 ]]
    echo disk > "$OPT_STATE/swap.new"
}
mkswap() {
    if [[ $1 == -U ]]; then echo "$2" > "$work/uuid"; else [[ $1 == "$OPT_STATE/swap.new" ]]; fi
}
blkid() { cat "$work/uuid"; }
swapon() {
    echo "swapon $*" >> "$work/events"
    [[ ! -f $work/denied ]] || return 1
    echo "$3" >> "$work/swaps"
}
swapoff() {
    [[ ! -f $work/busy ]] || return 1
    grep -Fxv "$1" "$work/swaps" > "$work/remaining"
    mv "$work/remaining" "$work/swaps"
}
tc() { echo unsafe > "$work/tc"; return 1; }
apt-get() { echo "$*" >> "$work/apt"; }
sysctl() {
    local key value arg
    [[ $1 != -e ]] || shift
    case $1 in
        -n) cat "$work/$2";;
        -p) while read -r key _ value; do sysctl -w "$key=$value" || return 1; done < "$2";;
        -w) shift
            for arg in "$@"; do
                key=${arg%%=*}
                [[ -f $work/$key ]] || return 1
                echo "${arg#*=}" > "$work/$key"
                if [[ $key == net.ipv4.ip_forward ]]; then
                    value=${arg#*=}
                    echo "$((1 - value))" > "$work/all/accept_redirects"
                    echo "$value" > "$work/default/forwarding"
                    echo "$value" > "$work/eth0/forwarding"
                fi
            done;;
        *) return 1;;
    esac
}
# Re-enter via Bash to preserve errexit and the separate service process.
invoke() { command bash "$0" "$work" "$@"; }
bash() { [[ $1 == "$SELF" ]] || exit 98; shift; invoke "$@"; }
systemctl() {
    echo "systemctl $*" >> "$work/events"
    case $1 in
        show) echo not-found;;
        daemon-reload) :;;
        enable) touch "$work/${!#}"
            if [[ $2 == --now ]]; then invoke --internal-opt-start || { touch "$work/failed"; return 1; }; fi;;
        is-enabled) [[ -f $work/${!#} ]] || { echo "Missing unit: ${!#}" >&2; return 1; };;
        stop) invoke --internal-opt-stop || true;;
        reset-failed) [[ $2 == lts-tool-optimize.service && ! -e $OPT_UNIT ]] && rm -f "$work/failed";;
        disable) rm -f "$work/$2";;
        restart) [[ $2 == systemd-journald.service || ( $2 == lts-tool-bbr.service && ! -f $work/bbr-fail ) ]];;
        *) return 1;;
    esac
}
if (( $# )); then
    if [[ $1 == menu ]]; then main; else main "$@"; fi
    exit
fi
touch "$work/mock-kernel"
mkdir "$work/sysctl"
echo original > "$OPT_MPTCP"
echo user > "$work/sysctl/other.conf"
echo /dev/zram0 > "$work/swaps"
echo 'reno cubic bbr' > "$work/net.ipv4.tcp_available_congestion_control"
echo cubic > "$work/net.ipv4.tcp_congestion_control"
echo fq_codel > "$work/net.core.default_qdisc"
echo 0 > "$work/net.ipv4.ip_forward"
mkdir "$work"/{all,default,eth0}
echo 0 > "$work/all/accept_redirects"
echo 1 > "$work/default/forwarding"
echo 1 > "$work/eth0/forwarding"
echo 1 > "$work/net.mptcp.enabled"
echo 4294967295 > "$work/net.ipv4.tcp_notsent_lowat"
echo N > "$ZSWAP"
echo 2048 > "$work/ram"
echo 0 > "$work/cap"
clean() {
    [[ ! -e $OPT_STATE && ! -e $OPT_RUN && ! -e $OPT_NET && ! -e $OPT_UNIT && ! -e $OPT_LOG && ! -e $OPT_LIMITS ]]
    [[ ! -e $work/lts-tool-optimize.service && ! -e $work/uuid && ! -e $work/tc ]]
    [[ $(<"$OPT_MPTCP") == original && $(<"$work/sysctl/other.conf") == user && $(<"$work/swaps") == /dev/zram0 ]]
    [[ $(<"$work/net.ipv4.ip_forward") == 0 && $(<"$work/net.mptcp.enabled") == 1 && $(<"$ZSWAP") == N ]]
    [[ $(<"$work/net.ipv4.tcp_notsent_lowat") == 4294967295 && $(<"$work/net.core.default_qdisc") == fq_codel ]]
    [[ $(<"$work/net.ipv4.tcp_congestion_control") == cubic ]]
    [[ $(<"$work/all/accept_redirects") == 0 && $(<"$work/default/forwarding") == 1 && $(<"$work/eth0/forwarding") == 1 ]]
}
if invoke --internal-opt-apply yes > "$work/out" 2>&1; then exit 1; fi
grep -q '没有 Swap 权限' "$work/out"
[[ ! -e $work/events ]]
echo 00200000 > "$work/cap"
touch "$work/pending"
if invoke --internal-opt-apply yes 2>/dev/null; then exit 1; fi
rm "$work/pending"
touch "$work/denied"
if invoke --internal-opt-apply yes > "$work/out" 2>&1; then exit 1; fi
grep -q '无法启用 zram' "$work/out"
[[ ! -e $work/failed ]]
rm "$work/denied"
clean
echo 'PASS: capability and pending guards, rejected swapon unwinds changes'

invoke menu <<< $'6\n1\ny\n\n0\n0' > "$work/out"
grep -q '优化完成' "$work/out"
grep -qx 'zramctl --find --size 1024M' "$work/events"
grep -qx 'swapon -p 100 /dev/zram7' "$work/events"
grep -qx 'systemctl restart systemd-journald.service' "$work/events"
grep -qx "ExecStart=/bin/bash $SELF --internal-opt-start" "$OPT_UNIT"
grep -qx "ExecStopPost=/bin/bash $SELF --internal-opt-stop" "$OPT_UNIT"
[[ ! -e $OPT_STATE/swapfile && ! -e $work/apt && $(<"$ZSWAP") == N ]]
[[ $(<"$work/net.core.default_qdisc") == fq && $(<"$work/net.ipv4.tcp_congestion_control") == bbr ]]
[[ $(<"$work/net.ipv4.ip_forward") == 1 && $(<"$work/net.mptcp.enabled") == 0 && ! -e $work/tc ]]
[[ $(<"$work/net.ipv4.tcp_notsent_lowat") == 131072 ]]
grep -qx 'net.mptcp.enabled = 0' "$OPT_MPTCP"
grep -qx 'SystemMaxUse=64M' "$OPT_LOG"
grep -qx 'RuntimeMaxUse=16M' "$OPT_LOG"
grep -Fxq '* - nofile 65536' "$OPT_LIMITS"
grep -qx 'root - nofile 65536' "$OPT_LIMITS"
if invoke --internal-opt-apply yes 2>/dev/null; then exit 1; fi
echo custom >> "$OPT_LOG"
if invoke --internal-opt-rollback 2>/dev/null; then exit 1; fi
grep -qx custom "$OPT_LOG"
sed -i '$d' "$OPT_LOG"
invoke menu <<< $'6\n3\ny\n0\n0' >/dev/null
clean
echo 'PASS: menu defaults, zram first, BBR / mq, MPTCP, forwarding, lowat, journal, nofile, guarded rollback'

# M6-02: switching the global flag resets the interface, default and redirects.
invoke --internal-opt-apply yes >/dev/null
echo 0 > "$work/eth0/forwarding"
touch "$work/busy"
if invoke --internal-opt-rollback 2>/dev/null; then exit 1; fi
[[ $(<"$work/net.ipv4.ip_forward") == 1 && $(<"$work/eth0/forwarding") == 0 ]]
rm "$work/busy"
invoke --internal-opt-rollback >/dev/null
[[ $(<"$work/net.ipv4.ip_forward") == 0 && $(<"$work/eth0/forwarding") == 0 ]]
[[ $(<"$work/default/forwarding") == 1 && $(<"$work/all/accept_redirects") == 0 ]]
echo 1 > "$work/eth0/forwarding"
for choice in yes no; do
    invoke --internal-opt-apply "$choice" >/dev/null
    echo 0 > "$work/default/forwarding"
    echo 1 > "$work/all/accept_redirects"
    invoke --internal-opt-rollback >/dev/null
    [[ $(<"$work/default/forwarding") == 0 && $(<"$work/all/accept_redirects") == 1 ]]
    [[ $(<"$work/eth0/forwarding") == 1 ]]
    echo 1 > "$work/default/forwarding"
    echo 0 > "$work/all/accept_redirects"
done
invoke --internal-opt-apply yes >/dev/null
sysctl -w net.ipv4.ip_forward=0
invoke --internal-opt-rollback >/dev/null
[[ $(<"$work/eth0/forwarding") == 0 && $(<"$work/default/forwarding") == 0 && $(<"$work/all/accept_redirects") == 1 ]]
echo 1 > "$work/eth0/forwarding"
echo 1 > "$work/default/forwarding"
echo 0 > "$work/all/accept_redirects"
clean
echo 'PASS: M6-02 forwarding exceptions, later overrides, retry, opt-out and global changes'

echo 512 > "$work/ram"
invoke --internal-opt-apply no > "$work/out"
grep -Fq '优化完成：zram 256 MiB + 1 GiB swapfile，BBR + fq' "$work/out"
grep -qx 'zramctl --find --size 256M' "$work/events"
grep -Fxq "swapon -p 10 $OPT_STATE/swapfile" "$work/events"
[[ $(stat -c %a "$OPT_STATE/swapfile") == 600 && $(<"$work/net.ipv4.ip_forward") == 0 ]]
touch "$work/busy"
if invoke --internal-opt-rollback 2>/dev/null; then exit 1; fi
[[ -s $OPT_STATE/swapfile && -f $work/lts-tool-optimize.service ]]
rm "$work/busy"
invoke --internal-opt-rollback >/dev/null
clean
echo 2048 > "$work/ram"
touch "$work/cloud"
invoke --internal-opt-apply yes > "$work/out"
grep -Fq '优化完成：zswap + 1 GiB swapfile，BBR + fq' "$work/out"
[[ $(<"$ZSWAP") == Y && ! -e $work/uuid && -s $OPT_STATE/swapfile ]]
inode=$(stat -c %i "$OPT_STATE/swapfile")
invoke --internal-opt-stop
[[ $(<"$ZSWAP") == N ]]
invoke --internal-opt-start
[[ $(<"$ZSWAP") == Y && $(stat -c %i "$OPT_STATE/swapfile") == "$inode" ]]
invoke --internal-opt-rollback >/dev/null
clean
echo 'PASS: 512 MiB disk reserve, swapoff retry, zswap fallback, simulated stop/start and restore'

# M6-03: exercise both the systemd stop hook and direct rollback.
for action in --internal-opt-stop --internal-opt-rollback; do
    echo Y > "$ZSWAP"
    invoke --internal-opt-apply yes >/dev/null
    [[ ! -e $OPT_RUN/zswap ]]
    echo N > "$ZSWAP"
    invoke "$action" >/dev/null
    [[ $(<"$ZSWAP") == N ]]
    if [[ $action == --internal-opt-stop ]]; then invoke --internal-opt-rollback >/dev/null; fi
    clean
done
echo Y > "$ZSWAP"
invoke --internal-opt-apply yes >/dev/null
invoke --internal-opt-rollback >/dev/null
[[ $(<"$ZSWAP") == Y ]]
echo N > "$ZSWAP"
touch "$work/denied"
if invoke --internal-opt-apply yes >/dev/null 2>&1; then exit 1; fi
rm "$work/denied"
clean
invoke --internal-opt-apply yes >/dev/null
touch "$work/busy"
if invoke --internal-opt-rollback 2>/dev/null; then exit 1; fi
[[ $(<"$ZSWAP") == Y && -f $OPT_RUN/zswap && -s $OPT_STATE/swapfile ]]
rm "$work/busy"
invoke --internal-opt-rollback >/dev/null
clean
echo 'PASS: M6-03 zswap ownership on stop and rollback, rejected swapon and busy retry'

invoke menu <<< $'6\n4\ny\n0\n0' >/dev/null
[[ $(<"$work/apt") == $'update\ndist-upgrade' ]]
clean
echo 0 > "$work/cap"
invoke --bbr-enable >/dev/null
invoke --bbr-status > "$work/out" 2> "$work/err"
[[ ! -s $work/err ]]
grep -q '拥塞控制：bbr' "$work/out"
[[ -s $BBR_SYSCTL && -f $work/lts-tool-bbr.service && ! -d $OPT_STATE ]]
echo 00200000 > "$work/cap"
invoke --internal-opt-apply yes >/dev/null
invoke --internal-opt-rollback >/dev/null
[[ -s $BBR_SYSCTL && -f $work/lts-tool-bbr.service && $(<"$work/net.ipv4.tcp_congestion_control") == bbr ]]
[[ $(<"$work/net.core.default_qdisc") == fq ]]
echo 'PASS: independent upgrade, both BBR CLI commands and pre-existing BBR retained'

# M6-01: start from non-BBR defaults and fail late, then verify a successful handoff.
echo cubic > "$work/net.ipv4.tcp_congestion_control"
echo fq_codel > "$work/net.core.default_qdisc"
invoke --internal-opt-apply yes >/dev/null
touch "$work/bbr-fail"
if invoke --bbr-enable >/dev/null 2>&1; then exit 1; fi
rm "$work/bbr-fail"
invoke --internal-opt-rollback >/dev/null
clean
rm "$BBR_SYSCTL" "$BBR_MODULES" "$BBR_SERVICE" "$work/lts-tool-bbr.service"
invoke --internal-opt-apply yes >/dev/null
invoke --bbr-enable >/dev/null
echo 99999 > "$work/net.ipv4.tcp_notsent_lowat"
invoke --internal-opt-rollback >/dev/null
invoke --bbr-status > "$work/out"
grep -q '拥塞控制：bbr' "$work/out"
grep -q '默认队列：fq$' "$work/out"
[[ -s $BBR_SYSCTL && -s $BBR_MODULES && -s $BBR_SERVICE && -f $work/lts-tool-bbr.service ]]
[[ $(<"$work/net.ipv4.ip_forward") == 0 && ! -d $OPT_STATE ]]
[[ $(<"$work/net.ipv4.tcp_notsent_lowat") == 99999 && $(<"$work/net.mptcp.enabled") == 1 ]]
invoke --internal-opt-apply yes >/dev/null
invoke --bbr-enable >/dev/null
sysctl -w net.core.default_qdisc=fq_codel net.ipv4.tcp_congestion_control=reno
invoke --internal-opt-rollback >/dev/null
[[ $(<"$work/net.core.default_qdisc") == fq_codel && $(<"$work/net.ipv4.tcp_congestion_control") == reno ]]
echo 'PASS: M6-01 failed and successful BBR handoff, standalone files, status and later overrides'
