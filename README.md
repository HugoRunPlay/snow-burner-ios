# SnowBurner (雪地负载)

**来试试你的电池有多健康**

An iOS app that loads the CPU, GPU, Neural Engine, screen, flash and camera at full power, then logs battery level, heat and throughput to CSV.

- **Heat / drain**: full load to warm the phone in the cold or to measure average power draw.
- **Benchmark**: each unit runs alone at full load, scored in GFLOPS.
- **Aging (burn-in)**: charge to 90%, full load down below 10%, recharge to 90%, repeat (each round ≈ one full battery cycle). Logs thermal throttling and real battery wear (health %, cycle count) when the install allows it.
- **Charger control**: a smart plug cuts and restores the charger during aging. Options: generic HTTP plug (Shelly, Tasmota), Tuya cloud, or Tuya LAN (local protocol 3.5, no cloud or account).

## Build

```sh
./build-ipa.sh   # needs Xcode and xcodegen; writes build/SnowBurner.ipa (unsigned)
```

Sign and install with AltStore or TrollStore. Battery wear can only be read under TrollStore, which keeps the entitlements in `entitlements.plist`.

## Tests

```sh
swiftc -parse-as-library SnowBurner/Power.swift test/powertest.swift -o build/powertest && build/powertest
swiftc -O -wmo -parse-as-library SnowBurner/TuyaLocal.swift test/tuyalocal.swift -o build/tuyalocal
build/tuyalocal <local_key> [wrong_cached_ip] [cycle]   # against a real plug on this network
```
