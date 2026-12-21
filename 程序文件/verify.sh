#!/bin/bash
# 不需要密码：检查 Claude 保护是否正常工作。
# 只在“保护在运行、没暂停、TUN 在、最近判断是就绪”时才经 Clash 测一次出口；否则跳过，绝不用真实 IP 直连 Anthropic
DIR="$(cd "$(dirname "$0")" && pwd)"
CONF="/Library/Application Support/ClaudeGuard/config.json"
LOG=/Library/Logs/ClaudeGuard/guard.log
ok(){ printf "  ✅ %s\n" "$1"; }; bad(){ printf "  ❌ %s\n" "$1"; }; info(){ printf "  ·  %s\n" "$1"; }
[ -r "$CONF" ] || CONF="$DIR/config.json"     # 已安装的配置只有 root 能读，用文件夹里的同一份
cget(){ python3 -c "import json,sys;print(json.load(open(sys.argv[1])).get(sys.argv[2],''))" "$CONF" "$1" 2>/dev/null; }
DRY="$(cget dryRun)"; NODE="$(cget expectedNode)"; LOC="$(cget expectedLoc)"
# 保护程序自己写的当前状态（时间、状态、说明、节点、地区）：paused / ready / notready
SF="/Library/Application Support/ClaudeGuard/status.txt"
[ -r "$SF" ] && IFS=$'\t' read -r S_TIME S_STATE S_TEXT S_NODE S_LOC S_FW < "$SF"
[ -n "$S_NODE" ] && NODE="$S_NODE" && LOC="$S_LOC"
PAUSED=False; [ "$S_STATE" = "paused" ] && PAUSED=True

echo "1. 保护程序"
if [ -x /usr/local/libexec/claude-guard ]; then IV="$(/usr/local/libexec/claude-guard --version 2>/dev/null)"; IV="${IV:-1.0.0 之前的旧版}"; else IV="未安装"; fi
FV="$(cat "$DIR/VERSION" 2>/dev/null)"
P=$(pgrep -f "^/usr/local/libexec/claude-guard" | head -1)
[ -n "$P" ] && ok "在运行（pid $P，启动于 $(ps -o lstart= -p $P | xargs)）" || bad "没在运行 → 重新双击「1 开始安装.command」"
if [ "$IV" = "$FV" ]; then ok "版本 $IV（和文件夹里的一致）"
else bad "已安装 $IV，文件夹里是 $FV → 重新双击「1 开始安装.command」更新"; fi
[ -n "$NODE" ] && info "指定节点：$NODE（$LOC）"
if [ "$PAUSED" = "True" ]; then info "保护已暂停（不关 Claude、不拦截）→ 回来后双击「恢复保护.command」"
elif [ "$DRY" = "True" ]; then info "演练模式：只提醒，不关 Claude"; fi

echo "2. 当前判断"
READY=0
if [ -z "$P" ]; then bad "保护程序没在运行"
elif [ "$PAUSED" = "True" ]; then info "已暂停（$S_TIME 起）"
elif [ -z "$S_STATE" ]; then info "这个版本的保护程序不报告状态（更新后才有）"
elif [ "$S_STATE" = "ready" ]; then ok "就绪（$S_TIME 起）"; READY=1
else bad "未就绪（$S_TIME 起）：$S_TEXT"; fi
case "$S_FW" in
  on)       ok "防火墙：已启用（Clash 出问题时，直连 Anthropic 会被挡住）" ;;
  strict)   ok "防火墙：已启用，正在挡住经 Clash 访问 Claude（等检查通过）" ;;
  conflict) bad "防火墙：没启用（这台 Mac 上有别的软件在用 pf）。只剩“关闭 Claude”这一层保护" ;;
  disabled) bad "防火墙：在配置里被关掉了（firewall=false）。只剩“关闭 Claude”这一层保护" ;;
  off)      bad "防火墙：没加载上（详见 $LOG）。只剩“关闭 Claude”这一层保护" ;;
  paused)   info "防火墙：保护已暂停，拦截规则已移除" ;;
  "")       info "防火墙状态：这个版本的保护程序不报告（更新后才有）" ;;
esac
grep -E "防火墙：|已结束|出口检测" "$LOG" 2>/dev/null | tail -3 | sed 's/^/     /'

echo "3. 防火墙：从真实网卡连测试地址 192.0.2.123（应立刻被拒）"
if [ "$PAUSED" = "True" ]; then info "已暂停，防火墙拦截已移除，跳过"
else
  IF=$(netstat -rn -f inet | awk '$1=="default" && $NF !~ /utun/ {print $NF; exit}'); IF=${IF:-en0}
  T=$(curl --interface "$IF" -m 3 -s -o /dev/null -w "%{time_total}" http://192.0.2.123/ 2>/dev/null); RC=$?
  if [ $RC -eq 7 ] && awk "BEGIN{exit !($T<0.5)}"; then ok "经 $IF 立刻被拒（${T}s）"
  elif grep -q "其他软件设置的 pf 主规则" "$LOG" 2>/dev/null; then bad "防火墙没启用：这台 Mac 上有别的软件在用 pf（只剩“关闭 Claude”这一层保护）"
  else bad "没被拦（curl 退出码 $RC，用时 ${T}s）"; fi
fi

echo "4. Claude 经 Clash 的出口"
if [ "$PAUSED" = "True" ]; then info "已暂停：为了不用真实 IP 连 Anthropic，不检测"
elif [ $READY -ne 1 ]; then info "保护判断为未就绪：为了不用错误/真实的 IP 连 Anthropic，不检测"
else
  R="$(curl -s -m 10 https://claude.ai/cdn-cgi/trace | grep -E "^(ip|loc)=" | tr '\n' ' ')"
  if [ -z "$R" ]; then bad "没测到（节点不通，或保护刚切到未就绪被防火墙挡住）"
  elif echo "$R" | grep -q "loc=$LOC"; then ok "$R"; else bad "$R（应为 $LOC）"; fi
fi
echo "5. 拦截记录：~/Library/Logs/Claude/Claude 拦截记录/拦截记录.log（最新在最上面）"
