#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
bash -n "$root/checks/01_host_resource.sh" "$root/lib/common.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/ops-scripts-smoke.XXXXXX")
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/checks" "$work/lib" "$work/config" "$work/bin" "$work/locks" "$work/logs"
sed "s|/opt/ecs-monitor|$work|g" "$root/lib/common.sh" >"$work/lib/common.sh"
sed "s|/opt/ecs-monitor|$work|g" "$root/checks/01_host_resource.sh" >"$work/checks/01_host_resource.sh"

cat >"$work/config/env.conf" <<EOF
WEBHOOK_URL="https://example.invalid/hook"
DEFAULT_THRESHOLD=80
DEFAULT_COOLDOWN=900
LOCK_DIR="$work/locks"
LOG_ROOT="$work/logs"
PING_TARGET="203.0.113.1"
EOF

passed=0
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
ok() { passed=$((passed + 1)); printf 'ok %d - %s\n' "$passed" "$1"; }

cat >"$work/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_CURL_ARGS"
if [ "${FAKE_CURL_FAIL:-0}" = "1" ]; then
    echo "network error" >&2
    exit 28
fi
default_resp='{"code":0}'
printf '%s' "${FAKE_CURL_RESP:-$default_resp}"
EOF
chmod +x "$work/bin/curl"

if ! command -v jq >/dev/null 2>&1; then
    echo "jq not found; skipping runtime mock checks after bash -n"
    exit 0
fi

export PATH="$work/bin:$PATH"
export FAKE_CURL_ARGS="$work/curl.log"

# 1. 普通 INFO 只写域日志，不写 alert.log
bash -c "source '$work/lib/common.sh'; write_log 'host/resource.log' 'HOST.CPU' 'INFO' 'status=OK'" >/dev/null
grep -q 'status=OK' "$work/logs/host/resource.log" || fail 'domain log missing'
[ ! -e "$work/logs/alert.log" ] || fail 'INFO written to alert.log'
ok 'INFO 日志仅写入域日志'

# 2. 飞书返回失败时不写冷却锁
FAKE_CURL_RESP='{"code":19021}' bash -c "source '$work/lib/common.sh'; trigger_alert 't1' 'host/resource.log' 'HOST.MEM' 'high mem'" >/dev/null
[ ! -e "$work/locks/t1.lock" ] || fail 'lock written on api error'
ok '飞书接口拒绝时不写冷却锁'

# 3. 飞书返回 code=0 后写锁，且双写 alert.log 并带上 -4
: >"$FAKE_CURL_ARGS"
FAKE_CURL_RESP='{"code":0}' bash -c "source '$work/lib/common.sh'; trigger_alert 't1' 'host/resource.log' 'HOST.MEM' 'high mem'" >/dev/null
[ -f "$work/locks/t1.lock" ] || fail 'lock missing on success'
grep -qE '(^|[[:space:]])-4([[:space:]]|$)' "$FAKE_CURL_ARGS" || fail 'curl missing -4'
grep -q '\[ALERT\]' "$work/logs/alert.log" || fail 'ALERT missing from alert.log'
ok '推送成功后写冷却锁并双写 alert.log'

# 4. 冷却期内跳过重复推送
calls_before=$(wc -l <"$FAKE_CURL_ARGS")
FAKE_CURL_RESP='{"code":0}' bash -c "source '$work/lib/common.sh'; trigger_alert 't1' 'host/resource.log' 'HOST.MEM' 'high mem' '' 900" >/dev/null
calls_after=$(wc -l <"$FAKE_CURL_ARGS")
[ "$calls_before" -eq "$calls_after" ] || fail 'alert sent during cooldown'
ok '冷却期内跳过重复推送'

# 5. 恢复通知失败保留锁，成功后删锁并写 RECOVER
FAKE_CURL_FAIL=1 bash -c "source '$work/lib/common.sh'; clear_alert 't1' 'host/resource.log' 'HOST.MEM' 'recovered'" >/dev/null
[ -f "$work/locks/t1.lock" ] || fail 'lock deleted on failed recovery'
FAKE_CURL_FAIL=0 FAKE_CURL_RESP='{"code":0}' bash -c "source '$work/lib/common.sh'; clear_alert 't1' 'host/resource.log' 'HOST.MEM' 'recovered'" >/dev/null
[ ! -e "$work/locks/t1.lock" ] || fail 'lock kept after recovery'
grep -q '\[RECOVER\]' "$work/logs/alert.log" || fail 'RECOVER missing from alert.log'
ok '恢复通知仅在推送成功后删锁并写入 alert.log'

printf '\n%d tests passed\n' "$passed"
