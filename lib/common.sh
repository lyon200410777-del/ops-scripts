#!/usr/bin/env bash
source /opt/ecs-monitor/config/env.conf
mkdir -p "$LOCK_DIR" "$LOG_ROOT"
HOST_NAME=$(hostname)

# 1. 结构化写日志（写入对应域日志；ALERT 或 RECOVER 自动双写到 alert.log）
write_log() {
    local rel_path="$1" tag="$2" level="$3" msg="$4"
    local full_path="${LOG_ROOT}/${rel_path}"
    local line="[$(date '+%Y-%m-%d %H:%M:%S')] [${tag}] [${level}] ${msg}"

    mkdir -p "$(dirname "$full_path")"
    echo "$line" | tee -a "$full_path"
    if [[ "$level" == "ALERT" || "$level" == "RECOVER" ]]; then
        echo "$line" >> "${LOG_ROOT}/alert.log"
    fi
}

# 2. 发送飞书通知（保留 -4 走 IPv4 白名单 + jq 安全构造 + 校验 code == 0）
send_feishu() {
    local msg="$1"
    local payload resp code

    [ -z "${WEBHOOK_URL:-}" ] && return 1
    payload=$(jq -n --arg text "$msg" '{"msg_type":"text","content":{"text":$text}}')

    if ! resp=$(curl -4 -sS --connect-timeout 5 -m 10 -X POST "$WEBHOOK_URL" \
        -H "Content-Type: application/json; charset=utf-8" \
        -d "$payload" 2>&1); then
        write_log "system/error.log" "FEISHU" "ERROR" "curl_failed: ${resp}"
        return 1
    fi

    code=$(printf '%s' "$resp" | jq -r '.code // -1' 2>/dev/null || echo "-1")
    if [ "$code" != "0" ]; then
        write_log "system/error.log" "FEISHU" "ERROR" "api_rejected: ${resp}"
        return 1
    fi
    return 0
}

# 3. 触发告警（飞书确认接收后才写入/更新冷却锁）
trigger_alert() {
    local lock_id="$1" rel_path="$2" tag="$3" summary="$4"
    local detail="${5:-}" cooldown="${6:-$DEFAULT_COOLDOWN}"
    local lock_file="${LOCK_DIR}/${lock_id}.lock"
    local now_ts last_ts=0

    mkdir -p "$LOCK_DIR"
    now_ts=$(date +%s)

    if [ -f "$lock_file" ]; then
        last_ts=$(cat "$lock_file" 2>/dev/null || echo 0)
        [[ "$last_ts" =~ ^[0-9]+$ ]] || last_ts=0
        local elapsed=$((now_ts - last_ts))
        if [ "$elapsed" -lt "$cooldown" ]; then
            write_log "$rel_path" "$tag" "INFO" "冷却中(${elapsed}s/${cooldown}s)，跳过推送: ${summary}"
            return 0
        fi
    fi

    local msg
    msg=$(printf '【ECS告警】[%s]\n主机：%s\n时间：%s\n详情：%s' "$tag" "$HOST_NAME" "$(date '+%Y-%m-%d %H:%M:%S')" "$summary")
    if [ -n "$detail" ]; then
        msg=$(printf '%s\n%s' "$msg" "$detail")
    fi

    if send_feishu "$msg"; then
        echo "$now_ts" > "$lock_file"
        write_log "$rel_path" "$tag" "ALERT" "${summary} (已推送)"
    else
        write_log "$rel_path" "$tag" "ERROR" "${summary} (飞书推送失败，未写冷却锁，下轮重试)"
    fi
}

# 4. 恢复解除（飞书确认接收后再删锁，防止网络抖动丢恢复通知）
clear_alert() {
    local lock_id="$1" rel_path="$2" tag="$3" summary="$4"
    local lock_file="${LOCK_DIR}/${lock_id}.lock"

    [ ! -f "$lock_file" ] && return 0

    local msg
    msg=$(printf '【ECS告警解除】[%s]\n主机：%s\n时间：%s\n详情：%s' "$tag" "$HOST_NAME" "$(date '+%Y-%m-%d %H:%M:%S')" "$summary")
    if send_feishu "$msg"; then
        rm -f "$lock_file"
        write_log "$rel_path" "$tag" "RECOVER" "${summary} (已推送)"
    else
        write_log "$rel_path" "$tag" "ERROR" "${summary} (恢复通知推送失败，保留锁下轮重试)"
    fi
}
