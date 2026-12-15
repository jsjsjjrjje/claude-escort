#!/bin/bash
# 只更新程序：保留现在的节点、国家、演练/正式模式、暂停状态、允许的 IP 等设置，不重新走安装向导。
# 一般不直接运行它，双击上一层的「更新.command」即可。没装过请用「1 开始安装.command」。
# 用法：sudo bash update.sh
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "请用 sudo 运行：sudo bash \"$0\""; exit 1; }
DIR="$(cd "$(dirname "$0")" && pwd)"
LABEL=local.claude-guard
CONF="/Library/Application Support/ClaudeGuard/config.json"
[ -x /usr/local/libexec/claude-guard ] && [ -f "$CONF" ] || { echo "还没安装过，请双击「1 开始安装.command」。"; exit 2; }
U="${SUDO_USER:-$(stat -f %Su /dev/console)}"
UHOME="$(dscl . -read "/Users/$U" NFSHomeDirectory | awk '{print $2}')"
UUID_="$(id -u "$U")"

# 1. 程序：没有或和本机芯片不符就现场编译
if [ ! -x "$DIR/build/claude-guard" ] || ! file "$DIR/build/claude-guard" | grep -q "$(uname -m)"; then
  echo "编译中……"
  sudo -u "$U" mkdir -p "$DIR/build"
  sudo -u "$U" swiftc -O -swift-version 5 -o "$DIR/build/claude-guard" "$DIR/main.swift" 2>&1 | grep -E "error" || true
  [ -x "$DIR/build/claude-guard" ] || { echo "编译失败：请先运行 xcode-select --install 安装命令行工具"; exit 1; }
fi

# 2. 配置：旧设置全部保留；新版本新增的设置项用默认值；Claude 的域名、网段、程序位置按新版清单更新
python3 - "$DIR" "$CONF" "$UHOME" "$UUID_" <<'PY'
import sys, json
d, conf, home, uid = sys.argv[1:]
old = json.load(open(conf, encoding="utf-8"))
esc = lambda x: json.dumps(x, ensure_ascii=False)[1:-1]
s = open(f"{d}/config.example.json", encoding="utf-8").read()
s = s.replace("{{HOME}}", esc(home)).replace("{{UID}}", uid)
s = s.replace("{{NODE}}", esc(old.get("expectedNode", ""))).replace("{{LOC}}", esc(old.get("expectedLoc", "")))
c = json.loads(s)
c.update(old)
L = json.load(open(f"{d}/claude-list.json", encoding="utf-8"))
c["blockCIDRs"] = [x["cidr"] for x in L["cidrs"]]
c["blockDomains"] = L["anthropicDomains"] + L["firewallExtraHosts"] + [x["domain"] for x in L["claudeThirdParty"] if x.get("firewall")]
c["claudePathPrefixes"] = [x["prefix"].replace("{{HOME}}", home) for x in L["claudePaths"]]
c["requiredHosts"] = [h for h, _, must in L["testHosts"] if must]
c["claudeArgSubstrings"] = L.get("claudeArgSubstrings", ["@anthropic-ai/claude-code"])
txt = json.dumps(c, ensure_ascii=False, indent=2)
open(f"{d}/config.json", "w", encoding="utf-8").write(txt)
open(conf, "w", encoding="utf-8").write(txt)
print(f"保留设置：节点「{c.get('expectedNode')}」，地区 {c.get('expectedLoc')}，{'演练' if c.get('dryRun') else '正式'}模式{'，已暂停' if c.get('paused') else ''}")
PY
chown "$U" "$DIR/config.json"
chown root:wheel "$CONF"; chmod 600 "$CONF"

# 3. 换程序：停掉旧版，装新版，再启动
launchctl bootout system/$LABEL 2>/dev/null || true
install -o root -g wheel -m 755 "$DIR/build/claude-guard" /usr/local/libexec/claude-guard
install -o root -g wheel -m 644 "$DIR/$LABEL.plist" /Library/LaunchDaemons/$LABEL.plist
launchctl bootstrap system /Library/LaunchDaemons/$LABEL.plist
launchctl enable system/$LABEL
sleep 4
echo "已更新到 $(/usr/local/libexec/claude-guard --version 2>/dev/null)。"
