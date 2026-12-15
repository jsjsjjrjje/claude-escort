#!/bin/bash
# 更换保护程序认定的节点（5 秒内生效）：sudo bash set-node.sh "新节点名"
# 只改保护程序的设置；Clash 里的规则要先改成指向同一个节点（「切换节点.command」会一起处理）
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "请用 sudo 运行"; exit 1; }
[ -n "${1:-}" ] || { echo "用法: sudo bash set-node.sh \"新节点名\""; exit 1; }
DIR="$(cd "$(dirname "$0")" && pwd)"
for C in "/Library/Application Support/ClaudeGuard/config.json" "$DIR/config.json"; do
  [ -f "$C" ] || continue
  python3 - "$C" "$1" <<'PY'
import json, sys, os
p, node = sys.argv[1], sys.argv[2]
st = os.stat(p)
c = json.load(open(p, encoding="utf-8")); c["expectedNode"] = node
with open(p, "w", encoding="utf-8") as f: f.write(json.dumps(c, ensure_ascii=False, indent=2))
os.chown(p, st.st_uid, st.st_gid)
PY
done
echo "保护程序的节点已改为「$1」，5 秒内生效（会先复测一次出口，通过后放行 Claude）。"
