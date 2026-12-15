#!/bin/bash
cd "$(dirname "$0")/程序文件" || exit 1
rd() { IFS= read -r -p "$1" "$2" || { echo; exit 0; }; }
clear; echo "卸载：删掉保护程序和防火墙规则。拦截记录和 Clash 里的规则会保留。"
echo
rd "确定卸载吗？[y/N] " A; [ "$A" = "y" ] || [ "$A" = "Y" ] || exit 0
sudo bash uninstall.sh; rd "按回车关闭窗口" _
