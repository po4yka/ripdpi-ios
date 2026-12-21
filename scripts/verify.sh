#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ ! -d .build/RipdpiKit/build/CRipdpi.xcframework ]]; then
    echo "Run scripts/bootstrap.sh to build RipdpiKit." >&2
    exit 1
fi

device="${RIPDPI_IOS_SIMULATOR:-}"
if [[ -z $device ]]; then
    device=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
phones = [d for runtime, devices in json.load(sys.stdin)["devices"].items()
          if ".iOS-" in runtime and int(runtime.split(".iOS-")[1].split("-")[0]) >= 17
          for d in devices if d["name"].startswith("iPhone")]
if not phones:
    sys.exit("Select an available iOS 17 or later iPhone simulator.")
print(min(phones, key=lambda d: d["state"] != "Booted")["udid"])')
fi

build=(xcodebuild -project RIPDPI.xcodeproj -scheme RIPDPI -jobs 4)
"${build[@]}" -destination 'generic/platform=iOS' -configuration Release \
    -derivedDataPath .build/device CODE_SIGNING_ALLOWED=NO build
app=.build/device/Build/Products/Release-iphoneos/RIPDPI.app
extension="$app/PlugIns/PacketTunnel.appex"
test -x "$app/RIPDPI"
test -x "$extension/PacketTunnel"
plutil -lint "$app/PrivacyInfo.xcprivacy" "$extension/PrivacyInfo.xcprivacy"
for field in CFBundleVersion CFBundleShortVersionString; do
    test "$(plutil -extract "$field" raw "$app/Info.plist")" = "$(plutil -extract "$field" raw "$extension/Info.plist")"
done
"${build[@]}" -destination "platform=iOS Simulator,id=$device" -configuration Debug \
    -derivedDataPath .build/simulator -parallel-testing-enabled NO \
    RIPDPI_BUNDLE_ID=com.poyka.ripdpi.ios.check test | tee .build/tests.log
grep -q 'Test Suite .*RIPDPITests.xctest.* passed' .build/tests.log
grep -q 'Test Suite .*RIPDPIUITests.xctest.* passed' .build/tests.log
