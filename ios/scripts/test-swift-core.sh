#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Swift 原生壳本机验证：
#   1. ios/App/**/*.swift（含 UIKit / WebKit 宿主层）全部 swiftc -parse，零语法错误；
#   2. ios/App/Core/*.swift + ios/tests/swift-core-tests.swift 在当前 Mac 编译（-lz）并实跑全部断言。
# 本机可能并存多套 CommandLineTools SDK（如 MacOSX27.0.sdk 由更新的 Swift 构建而当前编译器无法加载），
# 因此先试 `xcrun --show-sdk-path`，不兼容时自动回退到其他可用 macOS SDK；也可用 HG_MACOS_SDK 显式指定。
set -euo pipefail

IOS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hg-swift-core.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

probe_sdk() {
  printf 'import Foundation\nimport Network\nimport CryptoKit\nimport CommonCrypto\nimport zlib\n' > "$WORK/probe.swift"
  xcrun swiftc -typecheck -sdk "$1" "$WORK/probe.swift" >/dev/null 2>&1
}

pick_sdk() {
  local candidates=()
  if [[ -n "${HG_MACOS_SDK:-}" ]]; then candidates+=("$HG_MACOS_SDK"); fi
  candidates+=("$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)" "$(xcrun --show-sdk-path 2>/dev/null || true)")
  local dir
  for dir in "$(xcrun --sdk macosx --show-sdk-platform-path 2>/dev/null || true)/Developer/SDKs" /Library/Developer/CommandLineTools/SDKs; do
    [[ -d "$dir" ]] || continue
    while IFS= read -r sdk; do candidates+=("$sdk"); done < <(ls -d "$dir"/MacOSX*.sdk 2>/dev/null | sort -rV)
  done
  local sdk real seen=" "
  for sdk in "${candidates[@]}"; do
    [[ -n "$sdk" && -d "$sdk" ]] || continue
    real="$(cd "$sdk" && pwd -P)"
    [[ "$seen" == *" $real "* ]] && continue
    seen+="$real "
    if probe_sdk "$real"; then echo "$real"; return 0; fi
    echo "跳过不兼容 SDK：$sdk" >&2
  done
  return 1
}

SDK="$(pick_sdk)" || { echo "未找到与当前 swiftc 兼容的 macOS SDK" >&2; exit 1; }
echo "swiftc：$(xcrun swiftc --version 2>&1 | head -1)"
echo "SDK：$SDK"

echo "== 1/2 swiftc -parse ios/App/**/*.swift =="
SOURCES=()
while IFS= read -r file; do SOURCES+=("$file"); done < <(find "$IOS_DIR/App" -name '*.swift' | sort)
[[ ${#SOURCES[@]} -gt 0 ]] || { echo "未找到 Swift 源文件" >&2; exit 1; }
xcrun swiftc -parse "${SOURCES[@]}"
echo "parse OK：${#SOURCES[@]} 个文件"

# 附加：SDK 带 iOSSupport（Mac Catalyst UIKit/WebKit）时，对整个 App 做 iOS 16 语义类型检查（远端 xcodebuild 前的本机兜底）。
IOS_SUPPORT="$SDK/System/iOSSupport/System/Library/Frameworks"
if [[ -d "$IOS_SUPPORT/UIKit.framework" && -d "$IOS_SUPPORT/WebKit.framework" ]]; then
  xcrun swiftc -typecheck -swift-version 5 -sdk "$SDK" -target "$(uname -m)-apple-ios16.0-macabi" -Fsystem "$IOS_SUPPORT" "${SOURCES[@]}"
  echo "typecheck OK（iOS 16 macabi，含 UIKit / WebKit 宿主层）"
else
  echo "跳过 macabi 类型检查：SDK 不含 iOSSupport"
fi

echo "== 2/2 Swift Core 编译并实跑 =="
if [[ ! -f "$IOS_DIR/build/ios-decrypt.js" ]]; then
  echo "缺少 ios/build/ios-decrypt.js，先执行 node ios/bundle.cjs" >&2
  node "$IOS_DIR/bundle.cjs"
fi
node "$IOS_DIR/tests/swift-core-fixtures.cjs" "$WORK/fixtures"
xcrun swiftc -sdk "$SDK" -swift-version 5 -parse-as-library -Onone \
  -module-name HongguoCoreTests -o "$WORK/swift-core-tests" \
  "$IOS_DIR"/App/Core/*.swift "$IOS_DIR/tests/swift-core-tests.swift" -lz
HG_SWIFT_FIXTURES="$WORK/fixtures" "$WORK/swift-core-tests"
