# ops-scripts

面向 Ubuntu 24.04 单机的轻量 Bash 监控脚本，通过飞书机器人发送告警与恢复通知。

## 目录结构

| 路径 | 说明 |
| --- | --- |
| `checks/01_host_resource.sh` | 巡检 5 分钟系统负载、内存与 Swap、根目录磁盘、磁盘 `iowait`、网络 `ping` 与 `TIME_WAIT` 连接数，超阈值时附带 Top 进程或 `D` 状态进程 |
| `lib/common.sh` | 公共库：结构化日志（`ALERT`/`RECOVER` 双写 `alert.log`）、飞书 Webhook 推送（`curl -4` + `jq` + 校验 `code == 0`）、冷却锁与恢复通知 |
| `config/env.conf.example` | 配置文件模板（阈值、冷却时间、锁与日志目录、飞书 Webhook） |
| `tests/smoke.sh` | 离线语法检查与锁/日志/飞书推送逻辑测试 |

调用链：`定时触发 → 01_host_resource.sh → common.sh（迟滞防抖 · 冷却锁 · 双写日志）→ 飞书机器人 & alert.log`

## 依赖

- `bash`、`awk`、`curl`、`jq`、`vmstat`、`ss`、`ping`（Ubuntu 24.04 补装 `jq`：`sudo apt-get install -y jq`）

## 部署到 `/opt/ecs-monitor`

```bash
sudo install -d -o root -g root -m 755 /opt/ecs-monitor/{checks,lib,config,locks,logs}
sudo install -o root -g root -m 755 checks/01_host_resource.sh /opt/ecs-monitor/checks/
sudo install -o root -g root -m 644 lib/common.sh /opt/ecs-monitor/lib/

if [ ! -e /opt/ecs-monitor/config/env.conf ]; then
    sudo install -o root -g root -m 600 config/env.conf.example /opt/ecs-monitor/config/env.conf
fi
sudoedit /opt/ecs-monitor/config/env.conf
```

在 cron 或 systemd timer 中定期执行：

```cron
*/5 * * * * /opt/ecs-monitor/checks/01_host_resource.sh >/dev/null 2>&1
```

## 告警防抖与锁机制

- **迟滞区间**：负载、内存、磁盘的恢复阈值为 `DEFAULT_THRESHOLD - 10`；`iowait` 为 `25%` 告警、`15%` 恢复；`TIME_WAIT` 为 `1000` 告警、`500` 恢复。处于中间区间记为 `status=BUFFER`，减少临界抖动。
- **确认后再写/删锁**：`trigger_alert` 与 `clear_alert` 都在 `send_feishu` 校验返回 `code == 0` 后才写入或删除冷却锁，推送失败时下一轮巡检继续重试。

## 校验

```bash
bash -n checks/01_host_resource.sh lib/common.sh
bash tests/smoke.sh
```
