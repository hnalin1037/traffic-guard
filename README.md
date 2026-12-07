# traffic-guard — 通用 VPS 流量监控

一台机器一个周期一块流量表：到告警阈值提醒，到停用阈值只停代理服务，
SSH 和平台 VNC 永远保留（脚本只 `systemctl stop` 配置里的服务，绝不碰网卡、防火墙、路由）。

## 文件

- `traffic-guard.sh` — 脚本本体（bash，无额外依赖，只用系统自带的 `awk`、`date`、`ip`、`systemctl`）
- `traffic-guard.conf` — 配置：套餐、流量、周期、阈值、要停的服务

## 装到一台新 VPS

```bash
mkdir -p /root/traffic-monitor
# 把 traffic-guard.sh 和 traffic-guard.conf 拷到 /root/traffic-monitor/
chmod +x /root/traffic-monitor/traffic-guard.sh
# 按那台机器改 traffic-guard.conf（套餐名、流量 GB、周期锚日、阈值、服务名）
# 首次运行一次建立基线：
/root/traffic-monitor/traffic-guard.sh
# 看一眼状态：
/root/traffic-monitor/traffic-guard.sh --status
# 加 cron，每 6 小时检查一次：
# 0 */6 * * * /root/traffic-monitor/traffic-guard.sh >> /root/traffic-monitor/traffic-guard.log 2>&1
```

## 用法

| 命令 | 作用 |
|---|---|
| `traffic-guard.sh` | 检查一次；到阈值告警/停服务；写状态 |
| `traffic-guard.sh --status` | 只看用量，不动作、不写状态 |
| `traffic-guard.sh --dry-run` | 演练：算一遍，打印会做什么，不改状态、不停服务 |
| `traffic-guard.sh --restore` | 手动恢复：启动被本脚本停掉的服务，清除停用标记 |

退出码：0 正常；1 本次触发告警；2 本次执行了停用；3 出错。

## 怎么算的

- 用量来源：`/proc/net/dev` 的主网卡收发计数，任何 Linux 机器都有。
- 周期：按配置的每月锚日算（如每月 23 日到下月 23 日），不是自然月。
- 重启不丢数：状态文件记着已用累计，机器重启后计数归零也能接上。
- 新周期自动恢复：周期一到，被停掉的服务自动启动，并通知一次。
- 告警/停用每个周期只做一次，不会每 6 小时重复发。

## 安全红线

- 只停 `STOP_SERVICES` 里的服务；`sshd`、`ssh`、网络服务、`VNC` 写进去也会被拒绝。
- 不执行任何 `iptables` / `ip link` / 防火墙 / 关机命令。
- 状态、日志都在脚本所在目录的 `state/` 和 `traffic-guard.log` 里，不写系统其他地方。
