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
    return info, team, entitlements


def check_access(host_id, info, entitlements, *, tunnel, inbox):
    group = f"group.{host_id}.imports"
    network = entitlements.get("com.apple.developer.networking.networkextension", [])
    groups = entitlements.get("com.apple.security.application-groups", [])
    require(network == (["packet-tunnel-provider"] if tunnel else []), "Unexpected VPN access")
    require(groups == ([group] if inbox else []), "Unexpected App Group access")
    require(info.get("ImportGroupIdentifier") == (group if inbox else None), "Incorrect import group")


def main():
    require(len(sys.argv) == 2, "Usage: python3 scripts/verify-signed.py path/to/RIPDPI.app")
    app = Path(sys.argv[1]).resolve()
    root = Path(__file__).resolve().parents[1]
    revision = (root / "RipdpiKit.revision").read_bytes()
    host, team, host_access = check(app, revision)
    provider, provider_team, provider_access = check(app / "PlugIns/PacketTunnel.appex", revision)
    share, share_team, share_access = check(app / "PlugIns/ShareExtension.appex", revision)
    identifier = host["CFBundleIdentifier"]
    check_access(identifier, host, host_access, tunnel=True, inbox=True)
    check_access(identifier, provider, provider_access, tunnel=True, inbox=False)
    check_access(identifier, share, share_access, tunnel=False, inbox=True)
    require(share["CFBundleIdentifier"] == identifier + ".ShareExtension", "Unexpected share identifier")
    require(share["NSExtension"]["NSExtensionPointIdentifier"] == "com.apple.share-services",
            "Unexpected share extension type")
    require(team == provider_team == share_team, "Different signing teams")
    require(provider["CFBundleIdentifier"] == host["CFBundleIdentifier"] + ".PacketTunnel",
            "Unexpected provider identifier")
    require(provider["NSExtension"]["NSExtensionPointIdentifier"] == "com.apple.networkextension.packet-tunnel",
            "Unexpected extension type")
    settings = dict(line.split(" = ", 1) for line in (root / "Version.xcconfig").read_text().splitlines() if " = " in line)
    for key, setting in [("CFBundleShortVersionString", "MARKETING_VERSION"), ("CFBundleVersion", "CURRENT_PROJECT_VERSION")]:
        require(host[key] == provider[key] == share[key] == settings[setting], f"Unexpected {key}")
    print("Signed device app and extension checks passed.")


if __name__ == "__main__":
    main()
