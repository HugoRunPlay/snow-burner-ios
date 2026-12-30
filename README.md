# SnowBurner (雪地负载)

**来试试你的电池有多健康**

An iOS app that loads the CPU, GPU, Neural Engine, screen, flash and camera at full power, then logs battery level, heat and throughput to CSV.

- **Heat / drain**: full load to warm the phone in the cold or to measure average power draw.
- **Benchmark**: each unit runs alone at full load, scored in GFLOPS.
- **Aging (burn-in)**: charge to 90%, full load down below 10%, recharge to 90%, repeat (each round ≈ one full battery cycle). Logs thermal throttling and real battery wear (health %, cycle count) when the install allows it.
- **Sensors**: GPS and compass, motion sensors at top rate, barometer, a continuous Bluetooth scan and the microphone level, for extra heat; missing ones are skipped (no GPS on Wi-Fi iPads). Readings are shown, not stored; the CSV logs readings per second.
- **Motor**: the vibration motor at full intensity, nonstop (Core Haptics on iPhone, back-to-back haptics on the watch). Off by default on iPhone, since a vibrating phone can walk off a desk. iOS plays haptics only in the foreground; iPads have no motor.
- **Charger control**: a smart plug cuts and restores the charger during aging. Options: generic HTTP plug (Shelly, Tasmota), Tuya cloud, or Tuya LAN (local protocol 3.5, no cloud or account).

## Build

```sh
./build-ipa.sh   # needs Xcode and xcodegen; writes build/SnowBurner.ipa (unsigned)
```

Sign and install with AltStore or TrollStore. Battery wear can only be read under TrollStore, which keeps the entitlements in `entitlements.plist`.

## Apple Watch

A separate watch-only app (`SnowBurnerWatch`, not inside the IPA) with heat and benchmark modes. It loads the CPU (plus the matrix unit) and the Neural Engine. The watch has no Metal and no camera, so there is no GPU or peripheral load. The benchmark score is the geometric mean of three units, not four, so it cannot be compared with a phone's score.

```sh
./build-watch.sh   # builds, signs with your Xcode account, installs on the paired watch
```

The IPA from `build-ipa.sh` also carries the watch app (`Payload/SnowBurner.app/Watch/`, with `WKCompanionAppBundleIdentifier` set in that copy only), so a sideloading tool that installs watch apps puts it on the paired watch. `SNOWBURNER_NO_WATCH=1 ./build-ipa.sh` leaves it out.

Or open `SnowBurner.xcodeproj`, choose the `SnowBurnerWatch` scheme and your team, and run it on the watch. Run `xcodegen generate` first, and pick the team again after each regenerate.

- Setup (Xcode 27): add an Apple ID in Xcode > Settings > Apple Accounts (a free one works, but the app expires after 7 days; open the team page there once so Xcode records the team ID). Pair the watch: Xcode > Open Developer Tool > Device Hub > + > Pair Nearby Device…, then on the watch Settings > Privacy & Security > Developer Mode. The watch must be on the same Wi-Fi as the Mac. It no longer shows up through the iPhone.
- With the screen dimmed (after about 1 minute untouched), watchOS treats the app as background and moves the load to the efficiency cores: on an Ultra 2 the CPU drops to about 1/3 and the Neural Engine to about 85 %. Tap the screen to get full load back. The background session is chosen in the app: a HealthKit workout session (default; kept running for 13.5 dimmed minutes in testing) or an extended runtime "physical therapy" session (load stopped about 1 minute after dimming and the app was killed after about 7 minutes). The 传感器 switch runs every sensor an app can reach at its top rate (GPS and compass, motion incl. 800 Hz batched during a workout, barometer, Bluetooth scan, microphone; heart rate from the workout session) for extra heat; readings are shown, not stored. Not reachable: water depth, wrist temperature, blood oxygen, ECG, ambient light. Each heat run writes a CSV (screen state, session, sensor readings per second and heart rate per 5 s row) to the app's Documents folder: `xcrun devicectl device copy from --device <watch> --domain-type appDataContainer --domain-identifier co.carryai.snowburner.watch --source "Documents/<file>.csv" --destination .`
- The watch uses `Models/BurnWatch.mlpackage` (`make_model.py 64 ...`, 14.5 GFLOP per run, a quarter of the phone model). Whether Core ML puts it on the watch's Neural Engine or its CPU can only be told on a real watch.

## Tests

```sh
swiftc -parse-as-library SnowBurner/Power.swift test/powertest.swift -o build/powertest && build/powertest
swiftc -O -wmo -parse-as-library SnowBurner/TuyaLocal.swift test/tuyalocal.swift -o build/tuyalocal
build/tuyalocal <local_key> [wrong_cached_ip] [cycle]   # against a real plug on this network
```

## License

GPL-3.0. See [LICENSE](LICENSE).
