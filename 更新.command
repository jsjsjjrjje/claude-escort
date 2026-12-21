#!/bin/bash
# 双击运行：已经装过的，直接更新程序，节点、国家、模式等设置保持不变
cd "$(dirname "$0")/程序文件" || exit 1
rd() { IFS= read -r -p "$1" "$2" || { echo; exit 0; }; }
# 只处理本项目自己的按钮（*.command）和「程序文件」文件夹，不碰同一位置的其他文件
xattr -d com.apple.quarantine ../*.command 2>/dev/null; xattr -dr com.apple.quarantine . 2>/dev/null
clear
NEW="$(cat VERSION 2>/dev/null)"
if [ ! -x /usr/local/libexec/claude-guard ]; then
  echo "还没安装过，请双击「1 开始安装.command」。"; rd "按回车关闭窗口" _; exit 0
fi
OLD="$(/usr/local/libexec/claude-guard --version 2>/dev/null)"; OLD="${OLD:-1.0.0 之前的旧版}"
echo "更新：$OLD → $NEW（节点、国家、模式等设置不变）"
if [ "$OLD" = "$NEW" ]; then
  echo "已经是最新版。"
  rd "仍要重新装一遍吗？[y/N] " A; [ "$A" = "y" ] || [ "$A" = "Y" ] || exit 0
fi
echo "需要开机密码（输入时不显示，输完按回车）。"
sudo bash update.sh || { echo "更新没有完成。"; rd "按回车关闭窗口" _; exit 1; }
echo; bash verify.sh
echo
echo "如果上面有 ❌（比如新版本要求的 Claude 规则不全），双击「1 开始安装.command」选 2 重新设置。"
rd "按回车关闭窗口" _
