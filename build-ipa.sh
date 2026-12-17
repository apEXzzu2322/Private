#!/usr/bin/env bash
# 在 Mac 上、源码仓库根目录运行：bash build-ipa.sh [版本号]
# 产出 dist/Coda-iOS-<版本>.ipa（未签名，用 AltStore/SideStore/自签安装）。
set -euo pipefail
VERSION="${1:-0.1.7}"
DD="$(mktemp -d)/ios-dd"
xcodebuild -workspace ios/CodaIOS.xcworkspace -scheme CodaIOS \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath "$DD" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  MARKETING_VERSION="$VERSION" build
APP="$DD/Build/Products/Release-iphoneos/CodaIOS.app"
mkdir -p dist Payload
cp -R "$APP" Payload/
zip -qry "dist/Coda-iOS-$VERSION.ipa" Payload
rm -rf Payload
echo "✅ dist/Coda-iOS-$VERSION.ipa"
