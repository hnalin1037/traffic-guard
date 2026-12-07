#!/usr/bin/env bash
#
# traffic-guard.sh — 通用 VPS 流量监控脚本
#
# 作用：监控本机月流量，到阈值告警、到停用阈值停掉指定服务（默认 sing-box）。
#
# 安全红线（写死在脚本里，配置改不了）：
#   1. 只停 STOP_SERVICES 里写的服务（systemctl stop），绝不碰网卡、防火墙、路由；
#   2. sshd / ssh / 网络服务 / VNC 永远不会被停，写进配置也会被拒绝；
#   3. SSH 和平台 VNC 走系统网络，不受代理服务启停影响。
#
# 用法：
#   traffic-guard.sh            检查一次（到达阈值会告警/停服务）
#   traffic-guard.sh --status   只看当前用量，不做任何动作、不写状态
#   traffic-guard.sh --dry-run  演练：算一遍并打印会做什么，但不改状态、不停服务
#   traffic-guard.sh --restore  手动恢复：启动被本脚本停掉的服务并清除停用标记
#
# 移植到另一台 VPS：把本脚本 + traffic-guard.conf 一起拷过去，改配置里的
# 套餐/流量/周期/阈值/服务名，再加一条 cron 每 6 小时跑一次即可。
# 建议 cron：0 */6 * * * /root/traffic-monitor/traffic-guard.sh >> /root/traffic-monitor/traffic-guard.log 2>&1
#
# 退出码：0 正常；1 本次触发告警；2 本次执行了停用；3 出错
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${TRAFFIC_GUARD_CONFIG:-$SCRIPT_DIR/traffic-guard.conf}"

# ---------- 默认配置（会被配置文件覆盖） ----------
PLAN_NAME="VPS"
ALLOWANCE_GB=1024        # 套餐流量，单位 GB
MEASURE_MODE="total"     # total=出+入合计（保守口径），out=只算出站
CYCLE_ANCHOR_DAY=1       # 每月账单周期锚日，如 23 表示每月 23 日到下月 23 日
ALERT_PCT=90             # 告警阈值（%）
STOP_PCT=95              # 停用阈值（%）
INTERFACE="auto"         # 网卡，auto 自动识别主网卡
STOP_SERVICES="sing-box" # 到停用阈值时停掉的服务（空格分隔），绝不能含 sshd/网络/VNC
STATE_DIR="$SCRIPT_DIR/state"
LOG_FILE="$SCRIPT_DIR/traffic-guard.log"
NOTIFY_CMD=""            # 可选：告警/动作时执行的命令，消息在环境变量 $TRAFFIC_GUARD_MSG 里

# 测试用覆盖（平时不用）：PROC_NET_DEV、PROC_STAT、FAKE_TODAY（YYYY-MM-DD）
PROC_NET_DEV="${PROC_NET_DEV:-/proc/net/dev}"
PROC_STAT="${PROC_STAT:-/proc/stat}"

# ---------- 加载配置 ----------
if [[ -f "$CONFIG_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
fi

# ---------- 小工具 ----------
say() { echo "$*"; }

log() {
  mkdir -p "$(dirname "$LOG_FILE")"
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"
}

die() { echo "错误：$*" >&2; exit 3; }

# 今天（可被 FAKE_TODAY 覆盖，方便测试）
today() { if [[ -n "${FAKE_TODAY:-}" ]]; then echo "$FAKE_TODAY"; else date +%F; fi; }

bytes_to_gb() { awk -v b="$1" 'BEGIN { printf "%.2f", b / 1073741824 }'; }

days_between() { echo $(( ($(date -d "$2" +%s) - $(date -d "$1" +%s)) / 86400 )); }

# 某年某月的锚日（超过当月天数时钳制到月底，如 31 日在 2 月算 28 日）
anchor_date() {
  local y=$1 m=$2 dim ad
  dim=$(date -d "$y-$m-01 +1 month -1 day" +%d)
  ad=$CYCLE_ANCHOR_DAY
  [[ "$ad" -gt "$dim" ]] && ad=$dim
  printf "%s-%02d-%02d" "$y" "$m" "$ad"
}

# 计算本周期起止（输出：开始 结束）
cycle_bounds() {
  local t y m this_anchor start end ny nm
  t=$(today); y=${t:0:4}; m=${t:5:2}
  this_anchor=$(anchor_date "$y" "$m")
  if [[ "$t" > "$this_anchor" ]] || [[ "$t" == "$this_anchor" ]]; then
    start=$this_anchor
    read -r ny nm < <(date -d "$y-$m-01 +1 month" +"%Y %m")
    end=$(anchor_date "$ny" "$nm")
  else
    end=$this_anchor
    read -r ny nm < <(date -d "$y-$m-01 -1 month" +"%Y %m")
    start=$(anchor_date "$ny" "$nm")
  fi
  echo "$start $end"
}

# 自动识别主网卡
detect_iface() {
  local dev
  dev=$(ip -o route get 1.1.1.1 2>/dev/null | awk '{ for (i=1; i<=NF; i++) if ($i=="dev") print $(i+1) }' || true)
  if [[ -z "$dev" ]]; then
    dev=$(awk -F: 'NR>2 { gsub(/ /,"",$1); if ($1 !="lo" && $1!~/^(docker|br-|veth)/) { print $1; exit } }' "$PROC_NET_DEV")
  fi
  echo "$dev"
}

# 读网卡收发字节（输出：rx tx）
read_counters() {
  local iface=$1
  awk -v i="$iface:" '$1==i { print $2, $10 }' "$PROC_NET_DEV"
}

# 受保护的服务名：永远不许停
is_protected() {
  case "$1" in
    sshd|sshd.service|ssh|ssh.service|network|networking|network.service|NetworkManager|NetworkManager.service|systemd-networkd|systemd-networkd.service|*vnc*|VNC*) return 0 ;;
    *) return 1 ;;
  esac
}

notify() {
  local msg="$1"
  log "通知：$msg"
  if [[ -n "$NOTIFY_CMD" ]]; then
    TRAFFIC_GUARD_MSG="$msg" bash -c "$NOTIFY_CMD" || log "提醒：NOTIFY_CMD 执行失败（不影响监控本身）"
  fi
}

# 实际会被停/启的服务（去掉受保护的 sshd/网络/VNC）
effective_services() {
  local svc out=""
  for svc in $STOP_SERVICES; do
    is_protected "$svc" || out="$out $svc"
  done
  echo "${out# }"
}

# 停服务（只停配置里的服务，跳过受保护的）
stop_services() {
local svc
for svc in $STOP_SERVICES; do
if is_protected "$svc"; then
log "拒绝：$svc 是受保护服务（SSH/网络/VNC），不会停用"
continue
fi
if command -v systemctl >/dev/null 2>&1; then
if systemctl stop "$svc" 2>/dev/null; then
log "已停用服务：$svc"
        ACTUALLY_STOPPED="$ACTUALLY_STOPPED $svc"
else
log "停用失败（服务可能不存在或无权限）：$svc"
fi
else
if service "$svc" stop 2>/dev/null; then
log "已停用服务：$svc"
        ACTUALLY_STOPPED="$ACTUALLY_STOPPED $svc"
else
log "停用失败（服务可能不存在或无权限）：$svc"
fi
fi
done
}

# 启服务
start_services() {
local svc
for svc in $STOP_SERVICES; do
if is_protected "$svc"; then
continue
fi
if command -v systemctl >/dev/null 2>&1; then
systemctl start "$svc" 2>/dev/null && log "已恢复服务：$svc" || log "恢复失败：$svc"
else
service "$svc" start 2>/dev/null && log "已恢复服务：$svc" || log "恢复失败：$svc"
fi
done
}

# ---------- 状态文件 ----------
STATE_FILE="$STATE_DIR/state"
# 状态字段：CYCLE_START / BASE_RX / BASE_TX / USED_RX / USED_TX / LAST_RX / LAST_TX / ALERTED / STOPPED
load_state() {
if [[ -f "$STATE_FILE" ]]; then
# shellcheck disable=SC1090
source "$STATE_FILE"
else
CYCLE_START=""; BASE_RX=0; BASE_TX=0; USED_RX=0; USED_TX=0
LAST_RX=0; LAST_TX=0; ALERTED=0; STOPPED=0
fi
}

save_state() {
mkdir -p "$STATE_DIR"
cat > "$STATE_FILE" <<EOF
CYCLE_START=$CYCLE_START
BASE_RX=$BASE_RX
BASE_TX=$BASE_TX
USED_RX=$USED_RX
USED_TX=$USED_TX
LAST_RX=$LAST_RX
LAST_TX=$LAST_TX
ALERTED=$ALERTED
STOPPED=$STOPPED
EOF
}

# ---------- 主流程 ----------
main() {
local mode="${1:-check}"
local dry_run=0
[[ "$mode" == "--dry-run" ]] && dry_run=1
[[ "$mode" == "--status" ]] && dry_run=1

# 配置校验
awk -v a="$ALLOWANCE_GB" 'BEGIN { exit !(a > 0) }' 2>/dev/null || die "ALLOWANCE_GB 必须是大于 0 的数字"
[[ "$ALERT_PCT" -lt "$STOP_PCT" ]] || die "ALERT_PCT 必须小于 STOP_PCT"
[[ "$STOP_PCT" -le 100 ]] || die "STOP_PCT 不能超过 100"
[[ "$CYCLE_ANCHOR_DAY" -ge 1 && "$CYCLE_ANCHOR_DAY" -le 31 ]] || die "CYCLE_ANCHOR_DAY 必须是 1-31"
[[ "$MEASURE_MODE" == "total" || "$MEASURE_MODE" == "out" ]] || die "MEASURE_MODE 只能是 total 或 out"

# 网卡与计数
local iface="$INTERFACE"
[[ "$iface" == "auto" ]] && iface=$(detect_iface)
[[ -n "$iface" ]] || die "识别不到主网卡，请在配置里写死 INTERFACE"
local cur_rx cur_tx
read -r cur_rx cur_tx < <(read_counters "$iface")
[[ -n "${cur_rx:-}" && -n "${cur_tx:-}" ]] || die "读不到网卡 $iface 的计数"

# 周期
local t start end cycle_days elapsed left
t=$(today)
read -r start end < <(cycle_bounds)
cycle_days=$(days_between "$start" "$end")
elapsed=$(days_between "$start" "$t"); [[ "$elapsed" -lt 1 ]] && elapsed=1
left=$(days_between "$t" "$end")

load_state

# 手动恢复
if [[ "$mode" == "--restore" ]]; then
if [[ "$STOPPED" == "1" ]]; then
start_services
STOPPED=0
save_state
notify "[$PLAN_NAME] 手动恢复：$(effective_services) 已重新启动"
say "已恢复：$(effective_services)"
else
say "本周期没有被本脚本停掉的服务，无需恢复"
fi
exit 0
fi

# 新周期：重置基线；上周期停掉的服务自动恢复（演练/只看状态时不碰服务、不写状态）
local is_new_cycle=0
if [[ "$CYCLE_START" != "$start" ]]; then
is_new_cycle=1
if [[ "$dry_run" == "0" && "$CYCLE_START" != "" && "$STOPPED" == "1" ]]; then
start_services
notify "[$PLAN_NAME] 新周期开始（$start）：$(effective_services) 已自动恢复"
fi
CYCLE_START=$start
USED_RX=0; USED_TX=0
ALERTED=0; STOPPED=0
# 基线怎么定：
# - 配了 INIT_BASE_RX/TX：用它（周期开始那一刻的网卡计数，可从商家面板或 vnstat 查）
# - 没配：如果机器开机时间在本周期开始之后，网卡计数就是本周期用量，基线为 0
# - 否则（开机早于周期开始）：从现在开始计，首轮会少算周期开始到安装前的部分
if [[ -n "${INIT_BASE_RX:-}" && -n "${INIT_BASE_TX:-}" ]]; then
BASE_RX=$INIT_BASE_RX; BASE_TX=$INIT_BASE_TX
else
local boot_date=""
boot_date=$(date -d "@$(awk '/^btime/{print $2}' "$PROC_STAT")" +%F 2>/dev/null || echo "")
if [[ -n "$boot_date" && "$boot_date" > "$start" ]] || [[ "$boot_date" == "$start" ]]; then
BASE_RX=0; BASE_TX=0
else
BASE_RX=$cur_rx; BASE_TX=$cur_tx
fi
fi
fi

# 重启检测：计数变小说明机器重启过，把上个计数周期已用的量固化到 USED 里
# （新周期刚重置过基线时不做这一步，避免把上周期用量算进来）
if [[ "$is_new_cycle" == "0" && ("$cur_rx" -lt "$LAST_RX" || "$cur_tx" -lt "$LAST_TX") ]]; then
USED_RX=$((USED_RX + LAST_RX - BASE_RX))
USED_TX=$((USED_TX + LAST_TX - BASE_TX))
BASE_RX=$cur_rx; BASE_TX=$cur_tx
log "检测到机器重启，计数已结转（本周期累计不受影响）"
fi

# 本周期用量
local used_rx used_tx used_bytes allow_bytes pct used_gb projected
used_rx=$((USED_RX + cur_rx - BASE_RX))
used_tx=$((USED_TX + cur_tx - BASE_TX))
if [[ "$MEASURE_MODE" == "out" ]]; then
used_bytes=$used_tx
else
used_bytes=$((used_rx + used_tx))
fi
allow_bytes=$(awk -v a="$ALLOWANCE_GB" 'BEGIN { printf "%.0f", a * 1073741824 }')
pct=$(awk -v u="$used_bytes" -v a="$allow_bytes" 'BEGIN { printf "%.2f", u / a * 100}')
used_gb=$(bytes_to_gb "$used_bytes")
projected=$(awk -v u="$used_gb" -v e="$elapsed" -v c="$cycle_days" 'BEGIN { printf "%.2f", u / e * c}')

local status_line="[$PLAN_NAME] 本周期 $start ~ $end（剩 ${left} 天）：已用 ${used_gb}GB / ${ALLOWANCE_GB}GB（${pct}%），按当前速度月底约 ${projected}GB"
if [[ "$STOPPED" == "1" ]]; then
status_line="$status_line；代理服务已停用（本周期），SSH/VNC 不受影响"
fi

# 只看状态：不写状态、不动作
if [[ "$mode" == "--status" ]]; then
if [[ ! -f "$STATE_FILE" ]]; then
say "$status_line"
say "提示：还没有状态基线（首次运行请先执行一次不带参数的检查）"
else
say "$status_line"
fi
exit 0
fi

# 演练：只打印，不写状态、不停服务
if [[ "$dry_run" == "1" ]]; then
say "演练模式：$status_line"
if awk -v p="$pct" -v s="$STOP_PCT" 'BEGIN { exit!(p >= s)}'; then
say "演练：将执行停用 $(effective_services)（已到 ${STOP_PCT}%），SSH/VNC 不受影响"
elif awk -v p="$pct" -v a="$ALERT_PCT" 'BEGIN { exit!(p >= a)}'; then
say "演练：将发送告警（已到 ${ALERT_PCT}%），不作停用"
else
say "演练：未到阈值，无动作"
fi
exit 0
fi

# 正常检查：写状态、到阈值就动作
LAST_RX=$cur_rx; LAST_TX=$cur_tx
local exit_code=0
ACTUALLY_STOPPED=""

if awk -v p="$pct" -v s="$STOP_PCT" 'BEGIN { exit!(p >= s)}'; then
if [[ "$STOPPED" != "1" ]]; then
log "$status_line"
stop_services
STOPPED=1
save_state
notify "[$PLAN_NAME] 流量已到 ${pct}%（${used_gb}GB/${ALLOWANCE_GB}GB），超过停用阈值 ${STOP_PCT}%，已停用${ACTUALLY_STOPPED:-（无，均受保护）}；SSH 和平台 VNC 不受影响，新周期开始后自动恢复"
exit 2
else
log "$status_line"
save_state
fi
elif awk -v p="$pct" -v a="$ALERT_PCT" 'BEGIN { exit!(p >= a)}'; then
if [[ "$ALERTED" != "1" ]]; then
ALERTED=1
log "$status_line"
save_state
notify "[$PLAN_NAME] 流量已到 ${pct}%（${used_gb}GB/${ALLOWANCE_GB}GB），超过告警阈值 ${ALERT_PCT}%，到 ${STOP_PCT}% 时将停用 ${STOP_SERVICES}"
exit_code=1
else
log "$status_line"
save_state
fi
else
ALERTED=0
log "$status_line"
save_state
fi

say "$status_line"
exit $exit_code
}

main "$@"
