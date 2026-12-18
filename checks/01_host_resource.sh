#!/usr/bin/env bash
set -euo pipefail

source /opt/ecs-monitor/lib/common.sh

LOG_TARGET="host/resource.log"
ALERT_TH=$DEFAULT_THRESHOLD
RECOVER_TH=$((ALERT_TH - 10))
PING_TARGET="${PING_TARGET:-223.5.5.5}"

check_metric() {
    local lock=$1 tag=$2 val=$3 a_th=$4 r_th=$5 info=$6 a_msg=$7 r_msg=$8 detail=${9:-}
    if awk -v v="$val" -v t="$a_th" 'BEGIN {exit !(v >= t)}'; then
        trigger_alert "$lock" "$LOG_TARGET" "$tag" "$a_msg" "$detail" 900
    elif awk -v v="$val" -v t="$r_th" 'BEGIN {exit !(v < t)}'; then
        write_log "$LOG_TARGET" "$tag" "INFO" "$info status=OK"
        clear_alert "$lock" "$LOG_TARGET" "$tag" "$r_msg"
    else
        write_log "$LOG_TARGET" "$tag" "INFO" "$info status=BUFFER"
    fi
}

# 1. 系统负载（5分钟）
CORES=$(nproc)
LOAD=$(awk '{print $2}' /proc/loadavg)
L_ATH=$(awk -v c="$CORES" -v t="$ALERT_TH" 'BEGIN {printf "%.2f", c * t / 100}')
L_RTH=$(awk -v c="$CORES" -v t="$RECOVER_TH" 'BEGIN {printf "%.2f", c * t / 100}')
TOP_CPU=$(awk -v v="$LOAD" -v t="$L_ATH" 'BEGIN {exit !(v >= t)}' && ps -eo pid,pcpu,pmem,comm --sort=-pcpu | sed -n '1,4p' || true)
check_metric "host_cpu" "HOST.CPU" "$LOAD" "$L_ATH" "$L_RTH" "load5m=${LOAD}/${CORES}c" \
    "五分钟系统负载 ${LOAD} >= ${L_ATH}（${CORES}核）" "五分钟系统负载已回落至 ${LOAD}（低于 ${L_RTH}）" "$TOP_CPU"

# 2. 内存与 Swap
MEM_RAW=$(LC_ALL=C free -m)
MEM=$(echo "$MEM_RAW" | awk '$1 == "Mem:" {printf "%.0f", ($2 - $7) / $2 * 100}')
SWAP=$(echo "$MEM_RAW" | awk '$1 == "Swap:" {printf "%d/%dMiB", $3, $2}')
TOP_MEM=$([ "$MEM" -ge "$ALERT_TH" ] && ps -eo pid,pmem,pcpu,comm --sort=-pmem | sed -n '1,4p' || true)
check_metric "host_mem" "HOST.MEM" "$MEM" "$ALERT_TH" "$RECOVER_TH" "used=${MEM}% swap=${SWAP}" \
    "内存使用率 ${MEM}% >= ${ALERT_TH}%（Swap: ${SWAP}）" "内存使用率已回落至 ${MEM}%（低于 ${RECOVER_TH}%，Swap: ${SWAP}）" "$TOP_MEM"

# 3. 根目录磁盘 & 4. 磁盘 IO 等待
DISK=$(df -P / | awk 'NR==2 {print $5}' | tr -d '%')
check_metric "host_disk" "HOST.DISK" "$DISK" "$ALERT_TH" "$RECOVER_TH" "used=${DISK}%" \
    "根目录磁盘使用率 ${DISK}% >= ${ALERT_TH}%" "根目录磁盘使用率已回落至 ${DISK}%（低于 ${RECOVER_TH}%）"

IO=$(vmstat 1 2 | tail -n 1 | awk '{print $16}')
TOP_IO=$([ "$IO" -ge 25 ] && ps -eo pid,stat,comm --no-headers | awk '$2 ~ /D/' | sed -n '1,5p' || true)
check_metric "host_io" "HOST.IO" "$IO" 25 15 "iowait=${IO}%" \
    "磁盘IO等待 ${IO}% >= 25%" "磁盘IO等待已回落至 ${IO}%" "${TOP_IO:-无D状态阻塞进程}"

# 5. 网络连通性与 TIME_WAIT
TCP_ALL=$(ss -ant | tail -n +2 | wc -l)
TCP_TW=$(ss -ant state time-wait | tail -n +2 | wc -l)
if ping -c 2 -W 2 "$PING_TARGET" >/dev/null 2>&1; then
    write_log "$LOG_TARGET" "HOST.NET" "INFO" "ping=OK tcp_total=${TCP_ALL} time_wait=${TCP_TW}"
    clear_alert "host_net" "$LOG_TARGET" "HOST.NET" "基础链路探测已恢复正常"
else
    trigger_alert "host_net" "$LOG_TARGET" "HOST.NET" "基础链路探测(${PING_TARGET})丢包超时" "" 300
fi
[ "$TCP_TW" -ge 1000 ] && trigger_alert "host_tcp_tw" "$LOG_TARGET" "HOST.TCP" "TIME_WAIT连接堆积(${TCP_TW} >= 1000)" "" 900 || true
[ "$TCP_TW" -lt 500 ] && clear_alert "host_tcp_tw" "$LOG_TARGET" "HOST.TCP" "TIME_WAIT连接数已回落至 ${TCP_TW}" || true
