#!/bin/zsh
# Build an unsigned SnowBurner.ipa for sideloading (the sideloading tool signs it).
set -euo pipefail
cd "${0:A:h}"

if [[ ! -d Models/Burn.mlpackage ]]; then
  mkdir -p Models
  uv run -q --no-project --python 3.12 --with coremltools --with numpy make_model.py
fi

xcodegen generate -q
mkdir -p build
app=build/dd/Build/Products/Release-iphoneos/SnowBurner.app
rm -rf "$app"
xcodebuild -project SnowBurner.xcodeproj -scheme SnowBurner -sdk iphoneos -destination "generic/platform=iOS" -configuration Release \
  -derivedDataPath build/dd CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  build > build/build.log 2>&1 || { grep -E "error:|BUILD" build/build.log; exit 1; }

rm -rf build/Payload build/SnowBurner.ipa
mkdir -p build/Payload
cp -R "$app" build/Payload/
(cd build && zip -qry SnowBurner.ipa Payload)
rm -rf build/Payload
ls -lh build/SnowBurner.ipa
