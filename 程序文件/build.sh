#!/bin/bash
# 用源代码编译保护程序。安装和更新时会自动运行（只编译本机芯片的版本），不附带编译好的程序。
# 需要 Xcode 命令行工具（安装向导会自动装）。
#   bash build.sh            编译本机芯片的版本
#   bash build.sh --universal 开发者用：同时编译苹果芯片和 Intel 版本
set -e
cd "$(dirname "$0")"; T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p build
if [ "$1" = "--universal" ]; then
  swiftc -O -swift-version 5 -target arm64-apple-macos12  -o "$T/arm" main.swift 2>"$T/err" || { grep error "$T/err"; exit 1; }
  swiftc -O -swift-version 5 -target x86_64-apple-macos13 -o "$T/x86" main.swift 2>"$T/err" || { grep error "$T/err"; exit 1; }   # Intel 版最低 macOS 13
  lipo -create "$T/arm" "$T/x86" -output "$T/out"
else
  swiftc -O -swift-version 5 -o "$T/out" main.swift 2>"$T/err" || { grep error "$T/err"; exit 1; }
fi
# 临时签名，标识固定为 local.claude-guard
codesign -f -s - --identifier local.claude-guard "$T/out" 2>/dev/null
mv -f "$T/out" build/claude-guard
lipo -info build/claude-guard
