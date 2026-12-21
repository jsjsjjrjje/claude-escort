#!/bin/bash
# 双击运行：检查订阅里每个节点的名字和实际出口对不对（不需要密码，不改你的 Clash，不访问 Claude）
cd "$(dirname "$0")/程序文件" || exit 1
rd() { IFS= read -r -p "$1" "$2" || { echo; exit 0; }; }
clear; echo "检查订阅靠不靠谱"; echo
python3 setup-check.py --audit
echo; rd "按回车关闭窗口" _
