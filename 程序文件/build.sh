#!/bin/bash
# 开发者用：重新编译通用版程序（苹果芯片 + Intel）。需要 Xcode 命令行工具。
set -e
cd "$(dirname "$0")"; T="$(mktemp -d)"
swiftc -O -swift-version 5 -target arm64-apple-macos12  -o "$T/arm" main.swift 2>/dev/null
swiftc -O -swift-version 5 -target x86_64-apple-macos13 -o "$T/x86" main.swift 2>/dev/null   # Intel 版最低 macOS 13
mkdir -p build && lipo -create "$T/arm" "$T/x86" -output build/claude-guard && rm -rf "$T"
# 合并后重新整体签名（临时签名）：否则 Intel 那一份完全没签名、苹果芯片那一份的标识是临时文件名
codesign -f -s - --identifier local.claude-guard build/claude-guard 2>/dev/null
lipo -info build/claude-guard
