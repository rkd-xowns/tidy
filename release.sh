#!/bin/zsh
# 빌드 → 공증 → Tidy.zip 만들기. 먼저 notarytool store-credentials notary 가 돼 있어야 함
set -e
cd "${0:A:h}"
./build.sh
codesign -dvv build/Tidy.app 2>&1 | grep -q "Developer ID" || { echo "Developer ID 인증서 없음"; exit 1; }
rm -f Tidy.zip
ditto -c -k --keepParent build/Tidy.app Tidy.zip
xcrun notarytool submit Tidy.zip --keychain-profile notary --wait
xcrun stapler staple build/Tidy.app
rm Tidy.zip && ditto -c -k --keepParent build/Tidy.app Tidy.zip
spctl -a -vv build/Tidy.app
echo "공증 끝: Tidy.zip"
