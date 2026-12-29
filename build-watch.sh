#!/bin/zsh
# Build the Apple Watch app, sign it with your Xcode account and install it on the paired watch.
# Needs an Apple ID in Xcode > Settings > Accounts (a free one works; the app then expires after 7 days)
# and the watch paired with this Mac (Xcode > Open Developer Tool > Device Hub > + > Pair Nearby Device)
# with Developer Mode on (watch: Settings > Privacy & Security > Developer Mode).
#   SNOWBURNER_TEAM=<team id> ./build-watch.sh   # found automatically once Xcode has shown the team
set -euo pipefail
cd "${0:A:h}"

if [[ ! -d Models/BurnWatch.mlpackage ]]; then
  mkdir -p Models
  uv run -q --no-project --python 3.12 --with coremltools --with numpy make_model.py 64 Models/BurnWatch.mlpackage
fi

team=${SNOWBURNER_TEAM:-$(defaults read com.apple.dt.Xcode IDEProvisioningTeamByIdentifier 2>/dev/null \
  | sed -nE 's/.*teamID = "?([A-Z0-9]{10})"?;.*/\1/p' | head -1)}
if [[ -z $team ]]; then
  echo "No signing team. Add your Apple ID in Xcode > Settings > Accounts, or set SNOWBURNER_TEAM." >&2
  exit 1
fi

mkdir -p build
xcrun devicectl list devices --json-output build/devices.json > /dev/null
watch=$(/usr/bin/python3 -I -c '
import json, sys
for d in json.load(open(sys.argv[1]))["result"]["devices"]:
    if d["hardwareProperties"].get("platform") == "watchOS" and d["hardwareProperties"].get("reality") == "physical":
        print(d["identifier"], d["hardwareProperties"]["udid"]); break
' build/devices.json)
udid=${watch#* }; watch=${watch%% *}
if [[ -z $watch ]]; then
  echo "No watch found. Pair it first: Xcode > Open Developer Tool > Device Hub > + > Pair Nearby Device," >&2
  echo "then on the watch Settings > Privacy & Security > Developer Mode. Keep the watch unlocked and on the same Wi-Fi." >&2
  exit 1
fi

# Build for this exact watch: that is what makes Xcode register it in the provisioning profile.
xcodegen generate -q
xcodebuild -project SnowBurner.xcodeproj -scheme SnowBurnerWatch -sdk watchos -destination "id=$udid" \
  -configuration Release -derivedDataPath build/ddw -allowProvisioningUpdates DEVELOPMENT_TEAM="$team" \
  build > build/watch.log 2>&1 || { grep -E "error:|BUILD" build/watch.log; exit 1; }
app=build/ddw/Build/Products/Release-watchos/SnowBurnerWatch.app
echo "built $app"

xcrun devicectl device install app --device "$watch" "$app"
xcrun devicectl device process launch --device "$watch" co.carryai.snowburner.watch || true
