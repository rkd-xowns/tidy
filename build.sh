#!/bin/zsh
# 빌드해서 ~/Applications/Tidy.app 에 설치함
set -e
cd "${0:A:h}"
APP=build/Tidy.app
rm -rf build && mkdir -p $APP/Contents/MacOS $APP/Contents/Resources

swiftc -O -o $APP/Contents/MacOS/Tidy Tidy.swift 2>&1 | grep -v '^$' || true
[ -x $APP/Contents/MacOS/Tidy ] || { echo "빌드 실패"; exit 1; }
$APP/Contents/MacOS/Tidy --selftest

swift make-icon.swift build/icon.png
mkdir build/AppIcon.iconset
for n in 16 32 128 256 512; do
  sips -z $n $n build/icon.png --out build/AppIcon.iconset/icon_${n}x${n}.png >/dev/null
  sips -z $((n*2)) $((n*2)) build/icon.png --out build/AppIcon.iconset/icon_${n}x${n}@2x.png >/dev/null
done
iconutil -c icns build/AppIcon.iconset -o $APP/Contents/Resources/AppIcon.icns

cat > $APP/Contents/Info.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Tidy</string>
  <key>CFBundleDisplayName</key><string>Tidy</string>
  <key>CFBundleIdentifier</key><string>com.nadogaebal.tidy</string>
  <key>CFBundleExecutable</key><string>Tidy</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>NSHumanReadableCopyright</key><string>Copyright © 2026 nadogaebal. All rights reserved.</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>ko</string></array>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
EOF
# 한국어 맥에서는 이름이 "깨끄치"로 보임
mkdir -p $APP/Contents/Resources/ko.lproj
printf '"CFBundleDisplayName" = "깨끄치";\n"CFBundleName" = "깨끄치";\n' > $APP/Contents/Resources/ko.lproj/InfoPlist.strings
# Developer ID 인증서가 있으면 공증용 서명(하드닝 런타임), 없으면 임시 서명
ID=$(security find-identity -v -p codesigning | grep -o '"Developer ID Application[^"]*"' | head -1 | tr -d '"')
if [ -n "$ID" ]; then
  cat > build/ent.plist <<'ENT'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  
</dict></plist>
ENT
  codesign --force --options runtime --timestamp --entitlements build/ent.plist --sign "$ID" $APP
else
  codesign --force --sign - $APP
fi
mkdir -p ~/Applications
rm -rf ~/Applications/Tidy.app && cp -R $APP ~/Applications/
echo "설치됨: ~/Applications/Tidy.app"
