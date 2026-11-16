#!/bin/bash
# 离线测试：SMTP、systemd 和系统检查命令用替身；不会连接 ECS 或发送邮件。
set -eu -o pipefail
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
for script in ops-send-mail ops-ssh-session-hook ops-ssh-notify ops-ecs-check; do
    [[ -f $root/bin/$script ]] || { printf 'FAIL: missing %s\n' "$script"; exit 1; }
    bash -n "$root/bin/$script"
done
work=$(mktemp -d "$root/tests/.run.XXXXXX")
cleanup() { [[ $work == "$root/tests/.run."* ]] && rm -rf -- "$work"; }
trap cleanup EXIT
mkdir "$work/bin" "$work/fakes"
cp "$root"/bin/* "$work/bin/"
export CAPTURE="$work/message" ARGS="$work/args" HOOK_LOG="$work/hook-log"
export PATH="$work/fakes:$PATH"
export OPS_MAIL_CONFIG="$work/mail.conf"
cat >"$OPS_MAIL_CONFIG" <<EOF
MAIL_TO='ops@example.test'
MSMTP_ACCOUNT='default'
MSMTP_CONFIG='$work/msmtprc'
EOF
touch "$work/msmtprc"
cat >"$work/fakes/msmtp" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" >"$ARGS"
cat >"$CAPTURE"
exit "${SMTP_RESULT:-0}"
EOF
chmod +x "$work/fakes/msmtp" "$work/bin/"*
passed=0
ok() { printf 'PASS: %s\n' "$1"; passed=$((passed + 1)); }
fail() { printf 'FAIL: %s\n' "$1"; exit 1; }
decode_subject() {
    sed -n '/^Subject:/,/^Date:/p' "$CAPTURE" |
        sed '1s/^Subject: //; /^Date:/d; s/^ //; s/^=?UTF-8?B?//; s/?=$//' |
        while IFS= read -r part; do printf '%s' "$part" | base64 -d; done
}
subject='SSH 登录通知：这是一段用于检验中文邮件主题折行的文字'
printf '测试正文\n第二行\n' | "$work/bin/ops-send-mail" "$subject"
[[ $(decode_subject) == "$subject" ]] || fail 'UTF-8 subject'
[[ $(sed '1,/^$/d' "$CAPTURE" | base64 -d) == $'测试正文\n第二行' ]] || fail 'UTF-8 body'
grep -qx -- '--file='"$work/msmtprc" "$ARGS" || fail 'explicit msmtp config'
ok '公共发信工具保留中文主题和正文，并使用指定 msmtp 配置'
rm "$CAPTURE"
if printf test | "$work/bin/ops-send-mail" $'subject\nBcc: bad@example.test' 2>/dev/null; then fail 'header injection accepted'; fi
[[ ! -e $CAPTURE ]] || fail 'mail sent for invalid subject'
ok '换行主题在调用 msmtp 前被拒绝'
if printf test | SMTP_RESULT=69 "$work/bin/ops-send-mail" test 2>/dev/null; then fail 'mail failure hidden'; fi
ok 'SMTP 失败返回非零'
"$work/bin/ops-ssh-notify" alice 203.0.113.7 '2026-11-16T10:00:00+08:00'
body=$(sed '1,/^$/d' "$CAPTURE" | base64 -d)
[[ $body == *alice* && $body == *203.0.113.7* && $body == *2026-11-16T10:00:00+08:00* ]] || fail 'login fields'
ok 'SSH 通知复用发信工具，正文包含本次用户、地址和时间'

# 仅替换两个系统命令的绝对路径；钩子过滤、参数构造、超时和环境清理仍由真实脚本执行。
cat >"$work/fakes/systemd-run" <<EOF
#!/bin/bash
printf '%s\\n' "\$@" >>'$work/dispatched'
[[ -z \${BASH_ENV:-} ]] || exit 90
exit 0
EOF
cat >"$work/fakes/logger" <<EOF
#!/bin/bash
printf '%s\\n' "\$@" >>'$work/hook-log'
EOF
chmod +x "$work/fakes/systemd-run" "$work/fakes/logger"
sed -e "s|/usr/bin/systemd-run|$work/fakes/systemd-run|g" \
    -e "s|/usr/bin/logger|$work/fakes/logger|g" \
    "$root/bin/ops-ssh-session-hook" >"$work/bin/ops-ssh-session-hook"
PAM_SERVICE=sshd PAM_TYPE=close_session bash -p "$work/bin/ops-ssh-session-hook"
PAM_SERVICE=sudo PAM_TYPE=open_session bash -p "$work/bin/ops-ssh-session-hook"
[[ ! -e $work/dispatched ]] || fail 'wrong PAM events dispatched'
ok '退出会话和非 sshd 事件不发通知'
printf 'touch "%s"\n' "$work/env-executed" >"$work/hostile-env"
for event in 1 2; do
    BASH_ENV="$work/hostile-env" PAM_SERVICE=sshd PAM_TYPE=open_session \
        PAM_USER='literal$HOME' PAM_RHOST=203.0.113.7 bash -p "$work/bin/ops-ssh-session-hook"
done
[[ ! -e $work/env-executed ]] || fail 'PAM startup environment executed'
[[ $(grep -c '^--unit=' "$work/dispatched") == 2 ]] || fail 'missing task per event'
[[ $(grep '^--unit=' "$work/dispatched" | sort -u | wc -l) == 2 ]] || fail 'task names collide'
grep -qx -- '--no-block' "$work/dispatched" || fail 'synchronous dispatch'
grep -qx -- '--expand-environment=no' "$work/dispatched" || fail 'systemd expansion enabled'
grep -qx 'literal\$HOME' "$work/dispatched" || fail 'PAM value changed'
ok '每次事件独立提交；PAM 环境不执行，事件参数保持原样'
printf '#!/bin/bash\nexit 1\n' >"$work/fakes/systemd-run"
PAM_SERVICE=sshd PAM_TYPE=open_session PAM_USER=alice bash -p "$work/bin/ops-ssh-session-hook"
[[ -s $HOOK_LOG ]] || fail 'dispatch failure unlogged'
ok 'systemd 提交失败只记日志，不让钩子阻断登录'

for tool in vmstat free df nginx systemctl ss; do
    printf '#!/bin/bash\nprintf "fixture: %%s\\n" "$0"\n' >"$work/fakes/$tool"
    chmod +x "$work/fakes/$tool"
done
printf '#!/bin/bash\nexit 3\n' >"$work/fakes/systemctl"
rm -f "$CAPTURE"
"$work/bin/ops-ecs-check" --no-mail >"$work/ecs-report" 2>&1
[[ ! -e $CAPTURE ]] || fail 'preview sent mail'
grep -q 'Nginx' "$work/ecs-report" || fail 'missing service report'
grep -q 'Certbot' "$work/ecs-report" || fail 'stopped after failure'
ok '巡检预览不发邮件，服务异常后继续生成其他部分'
"$work/bin/ops-ecs-check" >/dev/null 2>&1
[[ -s $CAPTURE ]] || fail 'ECS did not use sender'
ok 'ECS 独立报告通过同一个公共发信工具提交'

# 按实际使用方式修改测试副本中的域名；只替换网络边界，仍使用真实 GNU date 解析。
sed "s/^DOMAIN=''/DOMAIN='example.test'/" "$root/bin/ops-ecs-check" >"$work/bin/ops-ecs-check"
cat >"$work/fakes/curl" <<'EOF'
#!/bin/bash
exit 60
EOF
cat >"$work/fakes/openssl" <<'EOF'
#!/bin/bash
if [[ $1 == s_client ]]; then printf 'fixture certificate\n'
else cat >/dev/null; printf 'notAfter=%s\n' "$CERT_EXPIRY"; fi
EOF
chmod +x "$work/fakes/curl" "$work/fakes/openssl"
CERT_EXPIRY=$(date -u -d '1 hour ago' '+%b %d %T %Y GMT') "$work/bin/ops-ecs-check" --no-mail >"$work/ecs-report" 2>&1
grep -q '证书已经到期' "$work/ecs-report" || fail 'recent expiry missed'
grep -q 'HTTPS 验证失败' "$work/ecs-report" || fail 'curl failure missed'
ok '不足一天的过期证书仍报到期，HTTPS 验证失败进入报告'
CERT_EXPIRY='unparseable date' "$work/bin/ops-ecs-check" --no-mail >"$work/ecs-report" 2>&1
grep -q '无法获取或解析源站证书' "$work/ecs-report" || fail 'invalid cert date passed'
ok '证书日期无法解析时明确报告未检查'

# 发信超时应从正文已就绪开始，不能吞掉仍在采集的巡检报告。
cat >"$work/fakes/timeout" <<'EOF'
#!/bin/bash
shift 2
exec /usr/bin/timeout --kill-after=1s 0.2s "$@"
EOF
chmod +x "$work/fakes/timeout"
if ! { printf 'start\n'; sleep 0.5; printf 'finished\n'; } | "$work/bin/ops-send-mail" 'slow input' 2>"$work/slow-error"; then
    fail 'SMTP timeout included report collection time'
fi
[[ $(sed '1,/^$/d' "$CAPTURE" | base64 -d) == $'start\nfinished' ]] || fail 'report truncated'
ok '正文慢于 SMTP 超时仍完整发送，发送计时不包含采集'
printf '\n%d tests passed\n' "$passed"
