#!/bin/bash
# 双击运行：查 Claude 现在用的节点干不干净（不需要密码，不改任何东西）
cd "$(dirname "$0")/程序文件" || exit 1
rd() { IFS= read -r -p "$1" "$2" || { echo; exit 0; }; }
clear; echo "检查当前连接纯净度"; echo
SF="/Library/Application Support/ClaudeGuard/status.txt"
[ -r "$SF" ] && IFS=$'\t' read -r S_TIME S_STATE S_TEXT S_NODE S_LOC S_FW < "$SF"
# 只在保护程序确认“已就绪”时才去测：这时 Claude 的规则都指向正确节点，测试不会用真实 IP 直连 Anthropic
if ! pgrep -f "^/usr/local/libexec/claude-guard" >/dev/null || [ -z "$S_STATE" ]; then
  echo "  保护程序没在运行，没法确认测试会走节点，先不测。请先双击「1 开始安装.command」。"
elif [ "$S_STATE" = "paused" ]; then
  echo "  保护已暂停，测试可能不走节点，先不测。恢复保护后再来。"
elif [ "$S_STATE" != "ready" ]; then
  echo "  现在连接不对（$S_TEXT），先不测。改好后再来。"
else
  echo "  节点：$S_NODE"
  R="$(curl -s -m 10 https://claude.ai/cdn-cgi/trace)"
  IP="$(printf '%s\n' "$R" | sed -n 's/^ip=//p')"; LOC="$(printf '%s\n' "$R" | sed -n 's/^loc=//p')"
  if [ -z "$IP" ]; then echo "  连不上 claude.ai，节点可能不通。"
  elif [ "$LOC" != "$S_LOC" ]; then echo "  出口在 $LOC，不是 $S_LOC，先双击「检查状态.command」看看。"
  else python3 setup-check.py --purity "$IP" "$S_NODE"; fi
fi
echo; rd "按回车关闭窗口" _
