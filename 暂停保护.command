#!/bin/bash
cd "$(dirname "$0")/程序文件" || exit 1
rd() { IFS= read -r -p "$1" "$2" || { echo; exit 0; }; }
clear; echo "暂停后不再关 Claude、不再拦截（出国在当地直连时用）。需要开机密码。"
sudo bash set-mode.sh pause; echo "回来后双击「恢复保护.command」。"; rd "按回车关闭窗口" _
