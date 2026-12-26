"""Check a signed device build before testing the VPN on an iPhone."""

import plistlib
import re
import subprocess
import sys
from pathlib import Path


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def check(bundle, revision):
    info = plistlib.loads((bundle / "Info.plist").read_bytes())
    require(info["CFBundleSupportedPlatforms"] == ["iPhoneOS"], "Expected a device build")
    require((bundle / "RipdpiKit.revision").read_bytes() == revision, "Unexpected engine revision")
    require(subprocess.run(["codesign", "--verify", "--strict", bundle]).returncode == 0,
            "Device signature check failed")
    details = subprocess.check_output(["codesign", "-dv", bundle], stderr=subprocess.STDOUT, text=True)
    signer = re.search(r"^TeamIdentifier=([A-Z0-9]{10})$", details, re.MULTILINE)
    require(signer and "Signature=adhoc" not in details, "Missing device signing identity")
    signed = subprocess.check_output(["codesign", "-d", "--entitlements", "-", "--xml", bundle])
    require(signed, "Missing signed entitlements")
    entitlements = plistlib.loads(signed)
    team = entitlements.get("com.apple.developer.team-identifier")
    require(team == signer.group(1), "Inconsistent signing team")
    identifier = info["CFBundleIdentifier"]
    prefix, _, bundle_id = entitlements.get("application-identifier", "").partition(".")
    require(prefix and bundle_id == identifier,
            "Signed application identifier does not match the bundle")
    require("packet-tunnel-provider" in entitlements.get("com.apple.developer.networking.networkextension", []),
            "Missing packet tunnel entitlement")
    return info, team


def main():
    require(len(sys.argv) == 2, "Usage: python3 scripts/verify-signed.py path/to/RIPDPI.app")
    app = Path(sys.argv[1]).resolve()
    root = Path(__file__).resolve().parents[1]
    revision = (root / "RipdpiKit.revision").read_bytes()
    host, team = check(app, revision)
    provider, provider_team = check(app / "PlugIns/PacketTunnel.appex", revision)
    require(team == provider_team, "Different signing teams")
    require(provider["CFBundleIdentifier"] == host["CFBundleIdentifier"] + ".PacketTunnel",
            "Unexpected provider identifier")
    require(provider["NSExtension"]["NSExtensionPointIdentifier"] == "com.apple.networkextension.packet-tunnel",
            "Unexpected extension type")
    settings = dict(line.split(" = ", 1) for line in (root / "Version.xcconfig").read_text().splitlines() if " = " in line)
    for key, setting in [("CFBundleShortVersionString", "MARKETING_VERSION"), ("CFBundleVersion", "CURRENT_PROJECT_VERSION")]:
        require(host[key] == provider[key] == settings[setting], f"Unexpected {key}")
    print("Signed device app and provider checks passed.")


if __name__ == "__main__":
    main()
