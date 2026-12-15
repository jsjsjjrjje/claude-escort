#!/bin/bash
# 双击运行：在同一个国家里换一个节点（原节点坏了、太慢时用）。Clash 规则和保护程序一起改
cd "$(dirname "$0")/程序文件" || exit 1
rd() { IFS= read -r -p "$1" "$2" || { echo; exit 0; }; }
clear
echo "==================== 切换节点（同一个国家内）===================="
echo "换节点就是换出口 IP，别频繁换。切换过程中 Claude 会被关一下，正常。"
echo
# 保护程序自己报告的当前节点（所有人可读）；旧版本没有这个文件时，读文件夹里的配置
SF="/Library/Application Support/ClaudeGuard/status.txt"
if [ -r "$SF" ]; then IFS=$'\t' read -r _ _ _ OLD CC < "$SF"
elif [ -f config.json ]; then
  OLD="$(python3 -c 'import json;print(json.load(open("config.json"))["expectedNode"])')"
  CC="$(python3 -c 'import json;print(json.load(open("config.json"))["expectedLoc"])')"
fi
[ -n "$OLD" ] || { echo "还没安装保护程序。请先双击「1 开始安装.command」。"; rd "按回车关闭" _; exit 1; }
echo "现在的节点：$OLD（$CC）"
echo
LIST="$(python3 setup-check.py --list-nodes "$CC")"
[ -n "$LIST" ] || { echo "在 Clash 里没找到 $CC 的节点（Clash 没开？）。"; rd "按回车关闭" _; exit 1; }
echo "可以换成（同一个国家）："
printf '%s\n' "$LIST" | while IFS=$'\t' read -r i n note; do
  mark=""; [ "$n" = "$OLD" ] && mark="  ← 现在用的"; printf "   %2s. %s%s%s\n" "$i" "$n" "${note:+（$note）}" "$mark"
done
echo "   （换国家请用「1 开始安装.command」）"
echo
while :; do
  rd "输入序号（q 退出）：" K; [ "$K" = "q" ] && exit 0
  NEW="$(printf '%s\n' "$LIST" | awk -F'\t' -v k="$K" '$1==k{print $2}')"
  [ -n "$NEW" ] && [ "$NEW" != "$OLD" ] && break
  echo "   序号不对，或者就是现在用的节点。"
done
echo
echo "① 改 Clash 规则"
R="$(python3 setup-check.py --switch-rules "$OLD" "$NEW")"
case "$R" in
  OK*) echo "   ✅ 已改好（原文件已备份）"
       echo "   去 Clash Verge → 订阅 → 右键当前订阅 →「编辑规则」→「保存」，让它生效。" ;;
  *)   echo "   没能自动改。请在 Clash 里把指向「$OLD」的 Claude 规则改成「$NEW」，并让它生效。" ;;
esac
echo
while :; do
  rd "   改好并生效后按回车检查（q 退出）：" A; [ "$A" = "q" ] && exit 0
  D="$(python3 setup-check.py --detect-node)"
  [ "$D" = "$NEW" ] && { echo "   ✅ Clash 里 Claude 现在走「$NEW」"; break; }
  echo "   ❌ 还没生效，Claude 现在走的是「${D:-（读不到）}」"
done
echo
echo "② 改保护程序的设置（需要开机密码）"
sudo bash set-node.sh "$NEW" || { echo "没有改成。"; rd "按回车关闭" _; exit 1; }
sleep 8
echo
bash verify.sh
rd "按回车关闭窗口" _
