#!/bin/bash
# 安装 / 更新 Claude 护航（系统级守护进程，开机即运行）。覆盖安装：旧版会先被停掉、替换。
# 一般不直接运行它，双击上一层的「1 开始安装.command」即可。
# 用法：sudo bash install.sh [--country KR] [--skip-check] [--dry-run]
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "请用 sudo 运行：sudo bash \"$0\""; exit 1; }
DIR="$(cd "$(dirname "$0")" && pwd)"
LABEL=local.claude-guard
DRY=""; CC=""; SKIP=false
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=true ;; --skip-check) SKIP=true ;;
    --country) CC="$(echo "${2:-}" | tr a-z A-Z)"; shift ;;
  esac; shift
done
U="${SUDO_USER:-$(stat -f %Su /dev/console)}"
# 重装时沿用旧配置里的演练/正式模式和允许的出口 IP（没装过就是正式模式）
OLDCONF="/Library/Application Support/ClaudeGuard/config.json"
if [ -z "$DRY" ]; then
  DRY="$(python3 -c "import json,sys;print('true' if json.load(open(sys.argv[1])).get('dryRun') else 'false')" "$OLDCONF" 2>/dev/null || echo false)"
fi
UHOME="$(dscl . -read "/Users/$U" NFSHomeDirectory | awk '{print $2}')"
UUID_="$(id -u "$U")"

# 1. 用源代码现场编译（不附带编译好的程序：以管理员身份运行的，就是文件夹里这份公开的源代码）
echo "用源代码编译保护程序（约半分钟）……"
rm -f "$DIR/build/claude-guard"
sudo -u "$U" bash "$DIR/build.sh" >/dev/null || { echo "编译失败。如果提示缺少工具，请先在终端运行 xcode-select --install"; exit 1; }
[ -x "$DIR/build/claude-guard" ] || { echo "编译失败"; exit 1; }

# 2. 检查 Clash 设置（向导里已经检查过就跳过）
if [ -f "$DIR/config.json" ] && [ -z "$CC" ]; then CC="$(sed -n 's/.*"expectedLoc": *"\([A-Z][A-Z]\)".*/\1/p' "$DIR/config.json")"; fi
while true; do
  [ -n "$CC" ] || read -r -p "让 Claude 固定从哪个国家/地区出去（中文、英文或两位代码，推荐付款卡所在国家）：" CC
  CC="$(sudo -u "$U" python3 "$DIR/setup-check.py" --country "$CC" --validate)" && break
  CC=""
done
if [ "$SKIP" = false ] && ! sudo -u "$U" python3 "$DIR/setup-check.py" --country "$CC"; then
  echo; echo "⚠️  Clash 还没设对。现在装上，Claude 会一直被关掉，直到你按提示改好。"
  read -r -p "仍然继续安装吗？[y/N] " A; [ "$A" = "y" ] || [ "$A" = "Y" ] || { echo "已取消。"; exit 1; }
fi

# 3. 生成配置：节点 = Clash 里 Claude 规则（或全局模式下的全局节点）当前指向的节点
NODE="$(sudo -u "$U" python3 "$DIR/setup-check.py" --detect-node 2>/dev/null || true)"
echo; echo "保护程序将要求：Claude 走「${NODE:-?}」，出口国家 $CC"
read -r -p "确认？直接回车 = 是，或输入别的节点名：" IN; NODE="${IN:-$NODE}"
[ -n "$NODE" ] || { echo "节点名不能为空"; exit 1; }
CONFTXT="$(python3 - "$DIR" "$UHOME" "$UUID_" "$NODE" "$CC" "$OLDCONF" <<'PY'
import sys
d,home,uid,node,loc,old=sys.argv[1:]
import json
s=open(f"{d}/config.example.json",encoding="utf-8").read()
# 先按 JSON 规则转义再替换（用户名、节点名里有引号或反斜杠也不会生成坏文件）
esc=lambda x: json.dumps(x, ensure_ascii=False)[1:-1]
s=s.replace("{{HOME}}",esc(home)).replace("{{UID}}",uid).replace("{{NODE}}",esc(node)).replace("{{LOC}}",esc(loc))
c=json.loads(s)
c["expectedNode"]=node; c["expectedLoc"]=loc
try:   # 沿用旧配置里手填的允许出口 IP（同一国家才沿用）
    o=json.load(open(old,encoding="utf-8"))
    if o.get("expectedLoc")==loc and o.get("allowedIPs"): c["allowedIPs"]=o["allowedIPs"]
except Exception: pass
L=json.load(open(f"{d}/claude-list.json",encoding="utf-8"))   # 统一清单：拦截的域名/网段、Claude 程序位置
c["blockCIDRs"]=[x["cidr"] for x in L["cidrs"]]
c["blockDomains"]=L["anthropicDomains"]+L["firewallExtraHosts"]+[x["domain"] for x in L["claudeThirdParty"] if x.get("firewall")]
c["claudePathPrefixes"]=[x["prefix"].replace("{{HOME}}",home) for x in L["claudePaths"]]
c["requiredHosts"]=[h for h,_,must in L["testHosts"] if must]
c["claudeArgSubstrings"]=L.get("claudeArgSubstrings",["@anthropic-ai/claude-code"])
print(json.dumps(c,ensure_ascii=False,indent=2))
PY
)"
CONFTXT="$(printf '%s\n' "$CONFTXT" | sed -E "s/\"dryRun\": (true|false)/\"dryRun\": $DRY/")"
# 文件夹里这份以你的身份写（root 不往你能改的文件夹里写文件）；「检查状态」读的是它，和装进系统的保持一致
printf '%s\n' "$CONFTXT" | sudo -u "$U" tee "$DIR/config.json" >/dev/null

# 4. 先确认新程序和新配置能用，再停旧版、换新版。旧版留一份（.prev），新版起不来就自动换回
NEWBIN="$DIR/build/claude-guard"
LIB=/usr/local/libexec/claude-guard
SUP="/Library/Application Support/ClaudeGuard"
[ "$("$NEWBIN" --version 2>/dev/null)" = "$(cat "$DIR/VERSION")" ] || { echo "新编译的程序版本不对，没有安装（原来装的不受影响）"; exit 1; }
install -d -o root -g wheel -m 755 /usr/local/libexec "$SUP" /Library/Logs/ClaudeGuard
rm -f "$SUP/config.json.new"
( umask 077; printf '%s\n' "$CONFTXT" > "$SUP/config.json.new" ); chown root:wheel "$SUP/config.json.new"
"$NEWBIN" "$SUP/config.json.new" --check-config >/dev/null || { rm -f "$SUP/config.json.new"; echo "生成的配置读不出来，没有安装（原来装的不受影响）"; exit 1; }
install -o root -g wheel -m 755 "$NEWBIN" "$LIB.new"
launchctl bootout system/$LABEL 2>/dev/null || true
[ -f "$LIB" ] && cp -p "$LIB" "$LIB.prev"
[ -f "$SUP/config.json" ] && cp -p "$SUP/config.json" "$SUP/config.json.prev"
mv -f "$LIB.new" "$LIB"; mv -f "$SUP/config.json.new" "$SUP/config.json"
install -o root -g wheel -m 644 "$DIR/$LABEL.plist" /Library/LaunchDaemons/$LABEL.plist
launchctl bootstrap system /Library/LaunchDaemons/$LABEL.plist
launchctl enable system/$LABEL
sleep 4
if ! pgrep -f "^$LIB" >/dev/null; then
  if [ -f "$LIB.prev" ]; then
    launchctl bootout system/$LABEL 2>/dev/null || true
    mv -f "$LIB.prev" "$LIB"; [ -f "$SUP/config.json.prev" ] && mv -f "$SUP/config.json.prev" "$SUP/config.json"
    launchctl bootstrap system /Library/LaunchDaemons/$LABEL.plist; launchctl enable system/$LABEL
    echo "⚠️  新版没能启动，已换回原来的版本。详情见 /Library/Logs/ClaudeGuard/guard.log"
  else
    echo "⚠️  保护程序没能启动。详情见 /Library/Logs/ClaudeGuard/guard.log"
  fi
  exit 1
fi
echo; echo "已安装（$([ $DRY = true ] && echo 演练 || echo 正式)模式）。"
