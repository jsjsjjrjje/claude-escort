#!/bin/bash
cd "$(dirname "$0")/程序文件" || exit 1
rd() { IFS= read -r -p "$1" "$2" || { echo; exit 0; }; }
clear; echo "恢复保护。需要开机密码。"
sudo bash set-mode.sh resume; sleep 6; echo; bash verify.sh; rd "按回车关闭窗口" _
