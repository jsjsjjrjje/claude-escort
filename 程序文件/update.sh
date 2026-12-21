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

# 1. 用源代码现场编译（不附带编译好的程序：以管理员身份运行的，就是文件夹里这份公开的源代码）
echo "用源代码编译保护程序（约半分钟）……"
rm -f "$DIR/build/claude-guard"
sudo -u "$U" bash "$DIR/build.sh" >/dev/null || { echo "编译失败。如果提示缺少工具，请先在终端运行 xcode-select --install"; exit 1; }
[ -x "$DIR/build/claude-guard" ] || { echo "编译失败"; exit 1; }

# 2. 配置：旧设置全部保留；新版本新增的设置项用默认值；Claude 的域名、网段、程序位置按新版清单更新
python3 - "$DIR" "$CONF" "$UHOME" "$UUID_" <<'PY'
import sys, json, os
d, conf, home, uid = sys.argv[1:]
old = json.load(open(conf, encoding="utf-8"))
esc = lambda x: json.dumps(x, ensure_ascii=False)[1:-1]
s = open(f"{d}/config.example.json", encoding="utf-8").read()
s = s.replace("{{HOME}}", esc(home)).replace("{{UID}}", uid)
s = s.replace("{{NODE}}", esc(old.get("expectedNode", ""))).replace("{{LOC}}", esc(old.get("expectedLoc", "")))
c = json.loads(s)
c.update(old)
# 1.2.5 起检查更勤：旧版默认的 5 秒、10 秒换成新默认值；自己改过的数值保留
for k, was in (("clashIntervalSec", 5), ("rulesIntervalSec", 10)):
    if old.get(k) == was: c[k] = json.loads(s)[k]
L = json.load(open(f"{d}/claude-list.json", encoding="utf-8"))
c["blockCIDRs"] = [x["cidr"] for x in L["cidrs"]]
c["blockDomains"] = L["anthropicDomains"] + L["firewallExtraHosts"] + [x["domain"] for x in L["claudeThirdParty"] if x.get("firewall")]
c["claudePathPrefixes"] = [x["prefix"].replace("{{HOME}}", home) for x in L["claudePaths"]]
c["requiredHosts"] = [h for h, _, must in L["testHosts"] if must]
c["claudeArgSubstrings"] = L.get("claudeArgSubstrings", ["@anthropic-ai/claude-code"])
txt = json.dumps(c, ensure_ascii=False, indent=2)
try: os.remove(conf + ".new")
except FileNotFoundError: pass
fd = os.open(conf + ".new", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)   # 先写成 .new，检查过再替换
with os.fdopen(fd, "w", encoding="utf-8") as f: f.write(txt + "\n")
print(f"保留设置：节点「{c.get('expectedNode')}」，地区 {c.get('expectedLoc')}，{'演练' if c.get('dryRun') else '正式'}模式{'，已暂停' if c.get('paused') else ''}")
PY
chown root:wheel "$CONF.new"; chmod 600 "$CONF.new"

# 3. 先确认新程序和新配置能用，再停旧版、换新版。旧版留一份（.prev），新版起不来就自动换回
NEWBIN="$DIR/build/claude-guard"; LIB=/usr/local/libexec/claude-guard
[ "$("$NEWBIN" --version 2>/dev/null)" = "$(cat "$DIR/VERSION")" ] || { rm -f "$CONF.new"; echo "新编译的程序版本不对，没有更新（原来装的不受影响）"; exit 1; }
"$NEWBIN" "$CONF.new" --check-config >/dev/null || { rm -f "$CONF.new"; echo "新配置读不出来，没有更新（原来装的不受影响）"; exit 1; }
# 文件夹里这份以你的身份写（root 不往你能改的文件夹里写文件）
sudo -u "$U" tee "$DIR/config.json" < "$CONF.new" >/dev/null
install -o root -g wheel -m 755 "$NEWBIN" "$LIB.new"
launchctl bootout system/$LABEL 2>/dev/null || true
cp -p "$LIB" "$LIB.prev"; cp -p "$CONF" "$CONF.prev"
mv -f "$LIB.new" "$LIB"; mv -f "$CONF.new" "$CONF"
install -o root -g wheel -m 644 "$DIR/$LABEL.plist" /Library/LaunchDaemons/$LABEL.plist
launchctl bootstrap system /Library/LaunchDaemons/$LABEL.plist
launchctl enable system/$LABEL
sleep 4
if ! pgrep -f "^$LIB" >/dev/null; then
  launchctl bootout system/$LABEL 2>/dev/null || true
  mv -f "$LIB.prev" "$LIB"; mv -f "$CONF.prev" "$CONF"
  launchctl bootstrap system /Library/LaunchDaemons/$LABEL.plist; launchctl enable system/$LABEL
  echo "⚠️  新版没能启动，已换回原来的版本（$("$LIB" --version 2>/dev/null)）。详情见 /Library/Logs/ClaudeGuard/guard.log"
  exit 1
fi
echo "已更新到 $("$LIB" --version 2>/dev/null)。"
