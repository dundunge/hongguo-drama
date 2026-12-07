#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# 由桌面图标 build/icon.png 生成 iOS 资产目录（仓库不存重复图片）：
#   ios/build/Assets.xcassets/Contents.json
#   ios/build/Assets.xcassets/AppIcon.appiconset/{Contents.json,AppIcon-1024.png}
# 源图是带透明外边距的 macOS 圆角图标；iOS 会自行套圆角遮罩，因此先裁到圆角矩形的内接正方形
# （四角都落在不透明区域），放大到 1024×1024，再经 JPEG 往返彻底去掉 alpha 通道。只用 macOS 自带 sips。
set -euo pipefail

IOS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE="${1:-$IOS_DIR/../build/icon.png}"
CATALOG="$IOS_DIR/build/Assets.xcassets"
ICONSET="$CATALOG/AppIcon.appiconset"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hg-appicon.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

[[ -f "$SOURCE" ]] || { echo "缺少图标源文件：$SOURCE" >&2; exit 1; }
WIDTH="$(sips -g pixelWidth "$SOURCE" | awk '/pixelWidth/ {print $2}')"
HEIGHT="$(sips -g pixelHeight "$SOURCE" | awk '/pixelHeight/ {print $2}')"
[[ "$WIDTH" == "$HEIGHT" && "$WIDTH" -ge 512 ]] || { echo "图标源必须是 ≥512 的正方形（当前 ${WIDTH}×${HEIGHT}）" >&2; exit 1; }

# 1024 基准下圆角矩形为 [72, 952]、圆角半径约 200：内接裁切区 [142, 882]（740px），按源尺寸等比换算。
CROP=$(( WIDTH * 740 / 1024 ))
OFFSET=$(( WIDTH * 142 / 1024 ))
sips --cropToHeightWidth "$CROP" "$CROP" --cropOffset "$OFFSET" "$OFFSET" "$SOURCE" --out "$WORK/crop.png" >/dev/null
sips -z 1024 1024 "$WORK/crop.png" --out "$WORK/scaled.png" >/dev/null
sips -s format jpeg -s formatOptions 100 "$WORK/scaled.png" --out "$WORK/flat.jpg" >/dev/null
sips -s format png "$WORK/flat.jpg" --out "$WORK/AppIcon-1024.png" >/dev/null

rm -rf "$CATALOG"
mkdir -p "$ICONSET"
cp "$WORK/AppIcon-1024.png" "$ICONSET/AppIcon-1024.png"
cat > "$CATALOG/Contents.json" <<'JSON'
{
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
JSON
# Xcode 14+ 单尺寸 universal iOS 图标：actool 依此生成全部设备尺寸。
cat > "$ICONSET/Contents.json" <<'JSON'
{
  "images" : [
    {
      "filename" : "AppIcon-1024.png",
      "idiom" : "universal",
      "platform" : "ios",
      "size" : "1024x1024"
    }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
JSON

INFO="$(sips -g pixelWidth -g pixelHeight -g hasAlpha "$ICONSET/AppIcon-1024.png")"
echo "$INFO" | grep -q 'pixelWidth: 1024' && echo "$INFO" | grep -q 'pixelHeight: 1024' && echo "$INFO" | grep -q 'hasAlpha: no' \
  || { echo "生成的图标不合规：$INFO" >&2; exit 1; }
echo "AppIcon → $ICONSET/AppIcon-1024.png（1024×1024，无 alpha）"
