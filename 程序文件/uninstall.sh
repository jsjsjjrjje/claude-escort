#!/bin/bash
# 完全卸载 Claude 护航（程序、配置、开机启动项、防火墙规则）。日志保留。
set -uo pipefail
[ "$(id -u)" -eq 0 ] || { echo "请用 sudo 运行"; exit 1; }
launchctl bootout system/local.claude-guard 2>/dev/null
rm -f /Library/LaunchDaemons/local.claude-guard.plist
[ -x /usr/local/libexec/claude-guard ] && /usr/local/libexec/claude-guard "/Library/Application Support/ClaudeGuard/config.json" --cleanup
rm -f /usr/local/libexec/claude-guard /usr/local/libexec/claude-guard.prev /usr/local/libexec/claude-guard.new
rm -rf "/Library/Application Support/ClaudeGuard"
echo "已卸载。日志保留在 /Library/Logs/ClaudeGuard/ 和 ~/Library/Logs/Claude/Claude 拦截记录/（不需要可手动删除）。"
