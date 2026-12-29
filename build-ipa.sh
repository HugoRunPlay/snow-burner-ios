#!/bin/zsh
# Build an unsigned SnowBurner.ipa for sideloading (the sideloading tool signs it). The watch app is
# embedded in Payload/SnowBurner.app/Watch/, so a sideloading tool that handles watch apps installs it
# on the paired watch too. SNOWBURNER_NO_WATCH=1 leaves it out.
set -euo pipefail
cd "${0:A:h}"

if [[ ! -d Models/Burn.mlpackage ]]; then
  mkdir -p Models
  uv run -q --no-project --python 3.12 --with coremltools --with numpy make_model.py
fi
if [[ -z ${SNOWBURNER_NO_WATCH:-} && ! -d Models/BurnWatch.mlpackage ]]; then
  uv run -q --no-project --python 3.12 --with coremltools --with numpy make_model.py 64 Models/BurnWatch.mlpackage
fi

xcodegen generate -q
mkdir -p build
app=build/dd/Build/Products/Release-iphoneos/SnowBurner.app
rm -rf "$app"
xcodebuild -project SnowBurner.xcodeproj -scheme SnowBurner -sdk iphoneos -destination "generic/platform=iOS" -configuration Release \
  -derivedDataPath build/dd CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  build > build/build.log 2>&1 || { grep -E "error:|BUILD" build/build.log; exit 1; }

if [[ -z ${SNOWBURNER_NO_WATCH:-} ]]; then
  watch=build/dd/Build/Products/Release-watchos/SnowBurnerWatch.app
  rm -rf "$watch"
  xcodebuild -project SnowBurner.xcodeproj -scheme SnowBurnerWatch -sdk watchos -destination "generic/platform=watchOS" -configuration Release \
    -derivedDataPath build/dd CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
    build > build/build-watch-ipa.log 2>&1 || { grep -E "error:|BUILD" build/build-watch-ipa.log; exit 1; }
  mkdir -p "$app/Watch"
  cp -R "$watch" "$app/Watch/"
  # Inside an iPhone app the watch app names its companion instead of being watch-only. Only this
  # copy changes; build-watch.sh still installs the watch-only app directly.
  wplist="$app/Watch/SnowBurnerWatch.app/Info.plist"
  plutil -remove WKWatchOnly "$wplist" 2>/dev/null || true
  plutil -replace WKCompanionAppBundleIdentifier -string co.carryai.snowburner "$wplist"
  plutil -replace WKRunsIndependentlyOfCompanionApp -bool YES "$wplist"
  # Carry the HealthKit entitlement so the sideloading tool asks for it in the watch app's profile.
  codesign --force --sign - --entitlements SnowBurnerWatch/SnowBurnerWatch.entitlements --generate-entitlement-der "$app/Watch/SnowBurnerWatch.app"
fi

# Ad-hoc sign with the TrollStore entitlements so the battery-wear read is unlocked when installed
# via TrollStore. TrollStore preserves embedded entitlements; a plain AltStore install re-signs and
# strips them (battery reading then just shows "读不到"). Harmless either way.
codesign --force --sign - --entitlements entitlements.plist --generate-entitlement-der "$app"
echo "--- embedded entitlements ---"
codesign -d --entitlements - --xml "$app" 2>/dev/null | plutil -p - 2>/dev/null | grep -E "batterydata|iokit|platform-application|applesmc|powersource|gasgauge" || true

rm -rf build/Payload build/SnowBurner.ipa
mkdir -p build/Payload
cp -R "$app" build/Payload/
(cd build && zip -qry SnowBurner.ipa Payload)
rm -rf build/Payload
ls -lh build/SnowBurner.ipa
