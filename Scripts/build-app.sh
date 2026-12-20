#!/usr/bin/env bash
# 把 Swift Package 打包成可双击的 PhotoNest.app。
#
#   Scripts/build-app.sh            # release → dist/PhotoNest.app
#   Scripts/build-app.sh debug      # debug
#   Scripts/build-app.sh release --open
set -euo pipefail

cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
OPEN_AFTER="${2:-}"
APP="dist/PhotoNest.app"
EXECUTABLE="PhotoNest"

if [ "$CONFIG" = "release" ]; then
    swift build -c "$CONFIG" -Xswiftc -Osize --product PhotoNestApp
else
    swift build -c "$CONFIG" --product PhotoNestApp
fi
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/PhotoNestApp" "$APP/Contents/MacOS/$EXECUTABLE"
cp Scripts/PhotoNest.icns "$APP/Contents/Resources/PhotoNest.icns"

if [ "$CONFIG" = "release" ]; then
    strip -x "$APP/Contents/MacOS/$EXECUTABLE"
fi

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>PhotoNest</string>
    <key>CFBundleDisplayName</key>
    <string>PhotoNest</string>
    <key>CFBundleIdentifier</key>
    <string>com.sihai.photonest</string>
    <key>CFBundleExecutable</key>
    <string>PhotoNest</string>
    <key>CFBundleIconFile</key>
    <string>PhotoNest.icns</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.photography</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSDesktopFolderUsageDescription</key>
    <string>PhotoNest 需要读取桌面上的照片建立索引；只读，不会修改任何文件。</string>
    <key>NSDocumentsFolderUsageDescription</key>
    <string>PhotoNest 需要读取文稿里的照片建立索引；只读，不会修改任何文件。</string>
    <key>NSDownloadsFolderUsageDescription</key>
    <string>PhotoNest 需要读取下载目录里的照片建立索引；只读，不会修改任何文件。</string>
    <key>NSRemovableVolumesUsageDescription</key>
    <string>PhotoNest 需要读取外接磁盘上的照片建立索引；只读，不会修改任何文件。</string>
    <key>NSNetworkVolumesUsageDescription</key>
    <string>PhotoNest 需要读取网络卷上的照片建立索引；只读，不会修改任何文件。</string>
    <key>NSPhotoLibraryUsageDescription</key>
    <string>PhotoNest 需要读取「照片」图库来建立索引；只读，不会修改或删除任何照片。</string>
    <key>NSHumanReadableCopyright</key>
    <string>MIT</string>
</dict>
</plist>
PLIST

# 本地使用足够，不需要开发者证书。
# 必须显式指定 designated requirement：ad-hoc 签名默认把 cdhash 写进签名要求，
# 每次重新打包 cdhash 都会变，macOS 按它记录的隐私授权（照片等）会静默失效。
codesign --force --sign - \
    -r='designated => identifier "com.sihai.photonest"' \
    "$APP" >/dev/null 2>&1 || true

echo "built $APP"

if [ "$OPEN_AFTER" = "--open" ]; then
    open "$APP"
fi
