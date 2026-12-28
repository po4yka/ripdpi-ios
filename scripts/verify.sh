#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ ! -d .build/RipdpiKit/build/CRipdpi.xcframework ]] ||
    ! cmp -s RipdpiKit.revision .build/RipdpiKit/.revision; then
    echo "Run scripts/bootstrap.sh to build RipdpiKit." >&2
    exit 1
fi

python3 scripts/verify-import.py
python3 scripts/verify-signed.py --check-project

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
share="$app/PlugIns/ShareExtension.appex"
test -x "$share/ShareExtension"
cmp RipdpiKit.revision "$share/RipdpiKit.revision"
test -n "$(plutil -extract NSCameraUsageDescription raw "$app/Info.plist")"
test "$(plutil -extract NSExtension.NSExtensionPointIdentifier raw "$share/Info.plist")" = com.apple.share-services
group="group.$(plutil -extract CFBundleIdentifier raw "$app/Info.plist").imports"
for bundle in "$app" "$share"; do
    test "$(plutil -extract ImportGroupIdentifier raw "$bundle/Info.plist")" = "$group"
done
test -x "$app/RIPDPI"
test -x "$extension/PacketTunnel"
cmp Licenses/RIPDPI.txt "$app/RIPDPI.txt"
cmp RipdpiKit.revision "$app/RipdpiKit.revision"
cmp RipdpiKit.revision "$extension/RipdpiKit.revision"
xcrun nm -gU "$app/RIPDPI" > .build/host-symbols
xcrun nm -gU "$share/ShareExtension" > .build/share-symbols
xcrun nm -gU "$extension/PacketTunnel" > .build/provider-symbols
for symbol in ripdpi_start ripdpi_start_trojan ripdpi_start_secure ripdpi_stop ripdpi_read ripdpi_write ripdpi_queue_drops ripdpi_udp_failure; do
    if grep -Eq " T _${symbol}$" .build/host-symbols .build/share-symbols; then
        echo "The host or share extension links the packet engine: $symbol" >&2
        exit 1
    fi
    grep -Eq " T _${symbol}$" .build/provider-symbols
done
plutil -lint "$share/PrivacyInfo.xcprivacy" "$app/PrivacyInfo.xcprivacy" "$extension/PrivacyInfo.xcprivacy"
for field in CFBundleVersion CFBundleShortVersionString; do
    test "$(plutil -extract "$field" raw "$app/Info.plist")" = "$(plutil -extract "$field" raw "$share/Info.plist")"
    test "$(plutil -extract "$field" raw "$app/Info.plist")" = "$(plutil -extract "$field" raw "$extension/Info.plist")"
done
"${build[@]}" -destination "platform=iOS Simulator,id=$device" -configuration Debug \
    -derivedDataPath .build/simulator -parallel-testing-enabled NO \
    RIPDPI_BUNDLE_ID=com.poyka.ripdpi.ios.check test | tee .build/tests.log
grep -q 'Test Suite .*RIPDPITests.xctest.* passed' .build/tests.log
grep -q 'Test Suite .*RIPDPIUITests.xctest.* passed' .build/tests.log
