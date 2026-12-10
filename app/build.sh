#!/bin/bash
# 打包「股票哨兵.app」放到桌面，並把執行用的東西裝到
# ~/Library/Application Support/StockWatch/（程式、設定、資料都在那）。
# 用法：bash app/build.sh
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
PROJ="$(dirname "$HERE")"
SUPPORT="$HOME/Library/Application Support/StockWatch"
APP="$PROJ/build/股票哨兵.app"
DEST="$HOME/Desktop/股票哨兵.app"

# 1. 執行用的東西
mkdir -p "$SUPPORT/data"
cp "$PROJ/watch.py" "$SUPPORT/watch.py"
cp "$PROJ/signals.py" "$SUPPORT/signals.py"
[ -f "$SUPPORT/config.json" ] || cp "$PROJ/config.json" "$SUPPORT/config.json"
if [ ! -x "$SUPPORT/.venv/bin/python" ]; then
  "$(command -v python3)" -m venv "$SUPPORT/.venv"
  "$SUPPORT/.venv/bin/pip" install -q moomoo-api
fi
# app 裡也帶一份程式；這個記號讓 app 知道 Application Support 那份是不是它帶的這一版
STAMP="$(cat "$PROJ/watch.py" "$PROJ/signals.py" | shasum -a 256 | cut -c1-16)"
printf '%s' "$STAMP" > "$SUPPORT/.bundle-stamp"

# 2. 圖示
mkdir -p "$PROJ/build"
ICONSET="$PROJ/build/AppIcon.iconset"
if [ ! -f "$PROJ/build/AppIcon.icns" ] || [ "$HERE/make_icon.swift" -nt "$PROJ/build/AppIcon.icns" ]; then
  swift "$HERE/make_icon.swift" "$PROJ/build/icon-1024.png"
  rm -rf "$ICONSET"; mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$PROJ/build/icon-1024.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    d=$((s*2))
    sips -z $d $d "$PROJ/build/icon-1024.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$PROJ/build/AppIcon.icns"
fi

# 3. 編譯、組成 .app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
xcrun swiftc -swift-version 5 -O -parse-as-library -target arm64-apple-macos15.0 \
  "$HERE/StockWatch.swift" -o "$APP/Contents/MacOS/StockWatch"
cp "$HERE/Info.plist" "$APP/Contents/Info.plist"
cp "$PROJ/build/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
# 別台 Mac 下載這個 app 第一次打開時，它用這幾個檔把自己裝好
cp "$PROJ/watch.py" "$PROJ/signals.py" "$PROJ/config.json" "$APP/Contents/Resources/"
printf '%s' "$STAMP" > "$APP/Contents/Resources/runtime-stamp"
codesign --force --sign - "$APP" >/dev/null 2>&1

# 4. 放到桌面（開著的話先關掉）
osascript -e 'tell application id "com.lonny.stock-watch.app" to quit' >/dev/null 2>&1 || true
sleep 1
rm -rf "$DEST"
cp -R "$APP" "$DEST"
touch "$DEST"
echo "好了：$DEST"
