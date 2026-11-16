# ops-scripts

Personal Linux Operations Scripts。面向 Ubuntu 24.04 单机运维，使用 Bash 和已有的 msmtp。

每个业务独立触发、独立报告。这里只抽出公共发信工具；不引入 Python、队列或通知服务。

## 四个脚本

| 脚本 | 用途 |
| --- | --- |
| `bin/ops-send-mail` | 接收主题和标准输入正文，调用已有 msmtp |
| `bin/ops-ssh-session-hook` | 接收 SSH 的 PAM 会话开启事件，提交 systemd 临时任务 |
| `bin/ops-ssh-notify` | 生成本次用户、来源地址、时间的邮件正文 |
| `bin/ops-ecs-check` | 资源、Nginx、网页、错误日志、证书与 Certbot 状态报告 |

SSH 流程：`sshd → PAM → ops-ssh-session-hook → systemd → ops-ssh-notify → ops-send-mail → msmtp`。

ECS 流程：`手动或自己的定时任务 → ops-ecs-check → ops-send-mail → msmtp`。

MySQL 巡检和备份维护脚本以后按实际需要添加，继续调用同一个发信工具。

## 安装到服务器

先审查代码，在服务器上的仓库目录执行：

```bash
sudo install -d -o root -g root -m 755 /etc/ops-scripts
sudo install -o root -g root -m 755 bin/ops-* /usr/local/bin/

# 仅首次创建，已有配置时保留它。
if ! sudo test -e /etc/ops-scripts/mail.conf; then
    sudo install -o root -g root -m 600 config/mail.conf.example /etc/ops-scripts/mail.conf
fi
sudoedit /etc/ops-scripts/mail.conf
```

填写收件地址、msmtp 账户名和实际配置路径。现有 SMTP 密码继续留在原来的 msmtp 配置中，不复制进仓库。此配置通过 Shell 读取，必须由 root 管理。

SSH 通知任务使用 root 执行，因而需要 root 能读取并使用这份 msmtp 配置。如果账户使用 `passwordeval` 或用户密钥环，也要确认 root 下可以执行。不会自动创建凭据或改变你原有的 msmtp 配置。

公共接口：

```bash
# 这条命令会真实发出测试邮件。
# sudo 用于读取安装后的 root 专用配置。
printf '测试正文\n' | sudo /usr/local/bin/ops-send-mail '邮件测试'

# 在以合适权限运行的业务脚本内：
# /usr/local/bin/ops-send-mail '备份结果' < "$report_file"
```

发信工具支持一个收件地址，处理中文主题和正文，先在内存中收齐正文，再开始 SMTP 提交；适合通知和文本报告。发送总超时约 35 秒（30 秒后终止，再最多等待 5 秒），不包含调用方生成正文的时间。成功返回 0；失败返回非零并写入标准错误。成功仅表示 SMTP 接受提交，不等于收件箱送达。不会自动重试或存储邮件。

本地测试或其他执行用户可用 `OPS_MAIL_CONFIG=/绝对路径/mail.conf` 指定配置；PAM 提交的系统任务使用默认 `/etc/ops-scripts/mail.conf`。

## 接入 SSH 通知

先完成上面的独立发信测试，再检查 SSH 的 PAM 功能已开启：

```bash
sudo /usr/sbin/sshd -T | grep '^usepam '
```

应看到 `usepam yes`。备份现有 `/etc/pam.d/sshd`，在其中的 session 部分末尾加入以下一行，且只加入一次：

```text
session optional pam_exec.so quiet seteuid type=open_session /usr/local/bin/ops-ssh-session-hook
```

仓库中的 `config/sshd-pam.example` 只是这一行的示例，不能覆盖整个 PAM 配置文件。

`seteuid` 让钩子使用调用进程的有效 UID，默认行为则使用真实 UID。本方案要求调用时的有效 UID 为 root，才能提交系统级 `systemd-run` 任务；该选项本身不会把普通用户提升为 root。

保留当前 SSH 会话，另开一个新连接验证登录与邮件，再关闭旧连接。回退时只移除新增的这一行。当前交付不会替你修改服务器配置。

钩子最多等待约 4 秒提交任务，邮件由 systemd 在后台执行，最长运行 45 秒。每次事件有独立任务名；提交失败记日志，PAM 通知项和钩子返回值不会把发信失败当登录失败。查看日志：

```bash
sudo journalctl -u 'ops-ssh-notify-*' --since '1 hour ago' --no-pager
sudo journalctl -t ops-ssh-session-hook --since '1 hour ago' --no-pager
```

任务结束后自动回收临时单元，日志按系统 journal 的保留策略保存。任务成功入队不代表发送成功；发送错误在上述日志中查看。

**事件口径：** 邮件表示 sshd 进入 PAM 的 `open_session` 阶段，并不证明后续终端或命令一定启动成功。SFTP、远程命令等只要触发同类 PAM 会话，也会通知；退出会话和登录失败不会通知。邮件一封对应一次钩子事件，不承诺一封对应一条 TCP 连接。此方案没有持久队列，关机、断网或 SMTP 故障时可能漏报。

## ECS 巡检

修改 `/usr/local/bin/ops-ecs-check` 顶部的域名、Nginx 日志路径、监听端口及源站 TLS 地址，然后执行：

```bash
sudo /usr/local/bin/ops-ecs-check --no-mail  # 仅预览
sudo /usr/local/bin/ops-ecs-check            # 单独发送巡检报告
```

报告包括 CPU 短采样、RAM/swap、根分区容量与 inode、Nginx 状态/配置/端口、error 日志尾部、HTTPS 访问、源站证书剩余天数和既有 Certbot 调度/执行结果。定时安排由你配置。

这是最小报告版本：资源数值供人工查看，Nginx/网页失败和证书临近到期会在正文提示；退出码表示报告生成/邮件提交的执行结果，不是所有监控项的健康评级。本版不保存历史报告、不做告警去重，也不自动修复。

- 日志是最后 20 行，可能是历史错误，也可能包含 IP、路径或查询参数。
- `DOMAIN` 为空会明确跳过网页和证书检查；证书到期检查默认连接本机 443，网页按域名 DNS 访问。有 CDN 时这两个目标可能不同。
- curl 验证网页 HTTPS；源站 OpenSSL 部分仅提取到期时间，不声称完成源站证书信任链/域名校验，也不比较磁盘证书。
- CPU 是短采样；磁盘仅检查 `/`，云盘物理 SSD 寿命不在报告中。
- Certbot `success` 也可能只是无需续期，需结合完成时间和证书剩余天数。日志轮转、续期、更新等维护动作继续由已有系统任务执行。

## 依赖与验证

部署依赖：Ubuntu 24.04 的 Bash、GNU coreutils、awk、procps（vmstat/free）、iproute2（ss）、systemd、curl、OpenSSL、Nginx 和已配置的 msmtp。脚本安装路径是 `/usr/local/bin`；四个脚本保持在同一目录。

```bash
bash tests/smoke.sh
```

离线测试覆盖中文编码、邮件头换行拒绝、SMTP 失败、通知内容、PAM 事件过滤、环境隔离、逐事件提交和巡检预览；外部 SMTP、systemd 与系统状态使用测试替身，不会发真实邮件。尚未在你的 ECS 上做 PAM/systemd/SMTP 联合验收。

参考：[Ubuntu pam_exec](https://manpages.ubuntu.com/manpages/noble/man8/pam_exec.8.html)、[Ubuntu systemd-run](https://manpages.ubuntu.com/manpages/noble/man1/systemd-run.1.html)。
