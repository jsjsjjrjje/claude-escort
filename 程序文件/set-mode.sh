#!/bin/bash
# 切换模式（5 秒内生效）。重装后：正式/演练模式保持不变；“暂停”会被取消（重装即恢复保护）
#   sudo bash set-mode.sh enforce   正式模式（Clash 没就绪就关 Claude + 防火墙拦截）
#   sudo bash set-mode.sh dry-run   演练模式（只记录和提醒，不关 Claude；防火墙照常）
#   sudo bash set-mode.sh pause     暂停全部保护（比如出国在当地直连用 Claude）
#   sudo bash set-mode.sh resume    恢复保护
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "请用 sudo 运行"; exit 1; }
DIR="$(cd "$(dirname "$0")" && pwd)"
case "${1:-}" in
  enforce) E='s/"dryRun": (true|false)/"dryRun": false/' ;;
  dry-run) E='s/"dryRun": (true|false)/"dryRun": true/' ;;
  pause)   E='s/"paused": (true|false)/"paused": true/' ;;
  resume)  E='s/"paused": (true|false)/"paused": false/' ;;
  *) echo "用法: sudo bash set-mode.sh enforce|dry-run|pause|resume"; exit 1 ;;
esac
U="${SUDO_USER:-$(stat -f %Su /dev/console)}"
C="/Library/Application Support/ClaudeGuard/config.json"
[ -f "$C" ] && { T="$(sed -E "$E" "$C")" && printf '%s\n' "$T" > "$C"; }     # 原地写回，保留文件所有者和权限
# 文件夹里那份以你的身份改（root 不往你能改的文件夹里写文件）
[ -f "$DIR/config.json" ] && { T="$(sed -E "$E" "$DIR/config.json")" && printf '%s\n' "$T" | sudo -u "$U" tee "$DIR/config.json" >/dev/null; }
echo "已切换为 $1，5 秒内生效。"
