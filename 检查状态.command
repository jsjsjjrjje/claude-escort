#!/bin/bash
cd "$(dirname "$0")/程序文件" || exit 1
rd() { IFS= read -r -p "$1" "$2" || { echo; exit 0; }; }
clear; echo "== Claude 护航 · 状态检查（不需要密码）=="; echo
bash verify.sh; echo; rd "按回车关闭窗口" _
