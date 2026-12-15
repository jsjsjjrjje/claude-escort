#!/bin/bash
# 双击运行：一步步检查代理设置和出口 IP，全部通过后安装 Claude 护航
cd "$(dirname "$0")/程序文件" || exit 1
# 读一行输入；输入流结束（窗口被关、管道结束）就直接退出，不会卡死
rd() { IFS= read -r -p "$1" "$2" || { echo; exit 0; }; }
# 从网上下载的文件带“隔离”标记，macOS 15 起每个都要去系统设置里点一次“仍要打开”。
# 这个文件已经被你允许打开了，顺手把同一文件夹里其余按钮和程序的标记去掉，省得再点 4 次
xattr -dr com.apple.quarantine "$(cd .. && pwd)" 2>/dev/null
clear
VER="$(cat VERSION 2>/dev/null)"
echo "==================== Claude 护航 v$VER · 安装向导 ===================="
cat <<'TXT'
Claude 没从你选的国家出去时，关掉 Claude、挡住直连，避免暴露真实 IP。

能防：断网、Clash 重启、TUN 掉线、规则或节点不对导致的暴露。
防不了：节点 IP 本身不干净、机场或订阅的问题、付款卡/手机号等账号信号。
在 Claude 不支持的地区使用本身违反条款，不保证不封号，风险自负。
=====================================================================
TXT

# 已经装过：默认只更新程序，设置不变
if [ -x /usr/local/libexec/claude-guard ] && [ -f "/Library/Application Support/ClaudeGuard/config.json" ]; then
  OLD="$(/usr/local/libexec/claude-guard --version 2>/dev/null)"
  echo
  echo "已安装 ${OLD:-旧版}。"
  echo "   1. 只更新程序（节点、国家、模式不变）"
  echo "   2. 重新设置（重新选国家、检查代理）"
  rd "选 1 或 2 [1]：" A
  if [ "$A" != "2" ]; then exec bash "../更新.command"; fi
fi

# ==================== ⓪ 准备环境：缺什么装什么 ====================
# 模拟测试用：CG_SIM_NO_CLT=1 假装没有命令行工具，CG_SIM_NO_CLASH=1 假装没有 Clash（只显示会做什么，不真装）
echo
echo "⓪ 准备环境"
ARCH="$(uname -m)"; OSV="$(sw_vers -productVersion)"; OSMAJ="${OSV%%.*}"
if [ "$ARCH" = "arm64" ]; then MINOS=12; CHIP="苹果芯片"; else MINOS=13; CHIP="Intel 芯片"; fi
if [ "$OSMAJ" -lt "$MINOS" ]; then
  echo "   ❌ 你的 macOS 是 $OSV，$CHIP 的 Mac 需要 macOS $MINOS 或更新。请先升级系统。"; rd "按回车关闭" _; exit 1
fi
echo "   ✅ macOS $OSV（$CHIP）"

# 1) Python 3：macOS 自带的 python3 需要“Xcode 命令行工具”，没有就自动装
have_clt() { [ -z "$CG_SIM_NO_CLT" ] && xcode-select -p >/dev/null 2>&1 && /usr/bin/python3 -c 1 >/dev/null 2>&1; }
if have_clt; then
  echo "   ✅ Python 3（Xcode 命令行工具已安装）"
else
  echo "   ·  缺 Python 3，现在安装苹果的「Xcode 命令行工具」（约 1 GB，需要开机密码）。"
  if [ -n "$CG_SIM_NO_CLT" ]; then
    echo "      （模拟：此处会执行 sudo softwareupdate -i \"Command Line Tools for Xcode-xx\"，装完继续）"
  else
    sudo -v || { echo "   没有密码无法安装，已退出。"; rd "按回车关闭" _; exit 1; }
    FLAG=/tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress
    sudo touch "$FLAG"
    LABEL="$(softwareupdate -l 2>/dev/null | grep -E '^\s*\* Label: Command Line Tools' | sed -E 's/^\s*\* Label: //' | sort -V | tail -1)"
    if [ -n "$LABEL" ]; then echo "      正在安装：$LABEL"; sudo softwareupdate -i "$LABEL" --verbose | grep -E "Downloading|Installing|Done" ; fi
    sudo rm -f "$FLAG"
    if ! have_clt; then
      echo "      后台安装没成功。请在弹出的窗口里点「安装」，装完会自动继续。"
      xcode-select --install 2>/dev/null
      until have_clt; do sleep 5; done
    fi
    echo "   ✅ Xcode 命令行工具已装好"
  fi
fi

# 2) Clash：没有任何 Clash 客户端就自动下载安装 Clash Verge Rev（免费开源）
clash_found() {
  [ -n "$CG_SIM_NO_CLASH" ] && return 1
  for a in "Clash Verge" "Mihomo Party" "ClashX Meta" "ClashX Pro" "ClashX" "FlClash" "Clash Nyanpasu"; do
    [ -d "/Applications/$a.app" ] || [ -d "$HOME/Applications/$a.app" ] && return 0
  done; return 1
}
if clash_found; then
  echo "   ✅ 已安装 Clash 客户端"
else
  echo "   ·  没找到 Clash（Shadowrocket 等不行）。"
  rd "      自动下载安装 Clash Verge Rev？[Y/n] " A
  if [ "$A" = "n" ] || [ "$A" = "N" ]; then echo "      已跳过。装好 Clash 后重新双击本文件。"; rd "按回车关闭" _; exit 0; fi
  PAT="aarch64"; [ "$ARCH" = "arm64" ] || PAT="x64"
  URL="$(curl -s -m 15 https://api.github.com/repos/clash-verge-rev/clash-verge-rev/releases/latest | /usr/bin/python3 -c "import sys,json;print(next((a['browser_download_url'] for a in json.load(sys.stdin).get('assets',[]) if a['name'].endswith('_$PAT.dmg')),''))" 2>/dev/null)"
  if [ -z "$URL" ]; then
    echo "      ❌ 连不上 GitHub。请手动下载："
    echo "         https://github.com/clash-verge-rev/clash-verge-rev/releases  （选 ${PAT}.dmg）"
    rd "      装好后按回车继续（输入 q 退出）：" A; [ "$A" = "q" ] && exit 0
  elif [ -n "$CG_SIM_NO_CLASH" ]; then
    echo "      （模拟：此处会下载 $URL 并装到「应用程序」）"
  else
    TMPD="$(mktemp -d)"; echo "      下载中：${URL##*/}"
    if curl -L --fail -# -o "$TMPD/cv.dmg" "$URL"; then
      MP="$(hdiutil attach -nobrowse -readonly "$TMPD/cv.dmg" | awk -F'\t' '/\/Volumes\//{print $NF}' | tail -1)"
      cp -R "$MP/Clash Verge.app" /Applications/ 2>/dev/null || sudo cp -R "$MP/Clash Verge.app" /Applications/
      hdiutil detach -quiet "$MP"; rm -rf "$TMPD"
      echo "   ✅ Clash Verge Rev 已安装并打开"
      open -a "Clash Verge"
    else
      echo "      ❌ 下载失败。请手动下载：https://github.com/clash-verge-rev/clash-verge-rev/releases"
    fi
  fi
  cat <<'TXT'

      在 Clash Verge 里做 3 件事：
        1. 订阅 → 粘贴机场的 Clash 订阅链接 → 导入，点一下让它生效
        2. 设置 → 安装「服务模式」
        3. 设置 → 打开「TUN 模式」
TXT
  rd "      做完后按回车继续（输入 q 退出）：" A; [ "$A" = "q" ] && exit 0
fi
echo
echo "① 选出口国家"
echo "   建议选付款卡所在的国家，选定后别再换。"
echo
python3 setup-check.py --list-countries
echo
while true; do
  rd "   输入国家（中文、英文或代码，如 韩国 / KR）：" IN
  CC="$(python3 setup-check.py --country "$IN" --validate 2>/tmp/cg-country.$$)"; RC=$?
  sed 's/^/   /' /tmp/cg-country.$$; rm -f /tmp/cg-country.$$
  [ $RC -eq 0 ] && [ -n "$CC" ] && break
done

while true; do
  echo; echo "② 检查代理设置和出口 IP……"; echo
  CG_WIZARD=1 python3 setup-check.py --country "$CC"; RC=$?
  [ $RC -eq 0 ] && break
  echo
  rd "   改好后按回车重新检测（输入 q 退出）：" A; [ "$A" = "q" ] && exit 0
done

echo; echo "③ 安装"
cat <<'TXT'
   会装两样东西：
   · 保护程序：开机自动运行，检查到 Clash 不对就强制关掉 Claude，好了才放行。
   · 防火墙规则（macOS 自带的 pf）：挡住没经过 Clash 直连 Anthropic 的连接；
     Clash 走错时，浏览器里的 Claude 也会断开。其他网站和 App 不受影响。
   卸载时会全部删掉。拦截记录在 ~/Library/Logs/Claude/Claude 拦截记录/

TXT
echo "   需要开机密码（输入时不显示，输完按回车）。"
rd "   按回车开始安装（输入 q 退出）：" A; [ "$A" = "q" ] && exit 0
sudo bash install.sh --country "$CC" --skip-check || { echo "安装没有完成。"; rd "按回车关闭" _; exit 1; }

echo; echo "④ 自检"; echo
bash verify.sh
echo
cat <<'TXT'
完成。以后：
· 检查状态：双击「检查状态.command」
· 查节点干不干净：「2 检查当前连接纯净度.command」
· 同国换节点：「切换节点.command」
· 出国直连：「暂停保护.command」，回来「恢复保护.command」
TXT
rd "按回车关闭窗口" _
