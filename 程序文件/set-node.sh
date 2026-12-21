#!/bin/bash
# 更换保护程序认定的节点（5 秒内生效）：sudo bash set-node.sh "新节点名"
# 只改保护程序的设置；Clash 里的规则要先改成指向同一个节点（「切换节点.command」会一起处理）
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "请用 sudo 运行"; exit 1; }
[ -n "${1:-}" ] || { echo "用法: sudo bash set-node.sh \"新节点名\""; exit 1; }
DIR="$(cd "$(dirname "$0")" && pwd)"
U="${SUDO_USER:-$(stat -f %Su /dev/console)}"
setnode() {   # 读出配置、改节点名，输出新内容
  python3 - "$1" "$2" <<'PY'
import json, sys
c = json.load(open(sys.argv[1], encoding="utf-8")); c["expectedNode"] = sys.argv[2]
print(json.dumps(c, ensure_ascii=False, indent=2))
PY
}
C="/Library/Application Support/ClaudeGuard/config.json"
[ -f "$C" ] && { T="$(setnode "$C" "$1")" && printf '%s\n' "$T" > "$C"; }     # 原地写回，保留文件所有者和权限
# 文件夹里那份以你的身份改（root 不往你能改的文件夹里写文件）
[ -f "$DIR/config.json" ] && { T="$(setnode "$DIR/config.json" "$1")" && printf '%s\n' "$T" | sudo -u "$U" tee "$DIR/config.json" >/dev/null; }
echo "保护程序的节点已改为「$1」，5 秒内生效（会先复测一次出口，通过后放行 Claude）。"
