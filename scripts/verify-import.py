"""Keep the iOS compatibility examples aligned with the pinned client and relay fixtures."""

import json
from pathlib import Path


root = Path(__file__).resolve().parents[1]
engine = root / ".build/RIPDPI"
client = engine / "core/data/src/test/resources/contract/client-import-bundle.golden.json"
relays = engine / "native/rust/network/contract-fixtures/relay_transport_descriptors.json"
examples = json.loads((root / "Tests/Fixtures/profile-capabilities.json").read_text())


def one(records, key, value):
    matches = [item for item in records if item[key] == value]
    if len(matches) != 1:
        raise SystemExit(f"Expected one contract entry for {value}")
    return matches[0]


xhttp = one(json.loads(client.read_text())["outbounds"], "tag", "p1-xhttp-example")
descriptors = json.loads(relays.read_text())
for name, reason in [("vless-xhttp-tls-auto", "xhttp"), ("shadowsocks-2022", "shadowsocks2022")]:
    example = one(examples, "id", name)
    outbound, = json.loads(example["input"])["outbounds"]
    if reason == "xhttp" and outbound != xhttp:
        raise SystemExit("The iOS xHTTP example differs from the Android import fixture")
    # A relay family can support UDP while this Apple adapter has no route to that relay.
    descriptor = one(descriptors, "kind_id", outbound["type"])
    if descriptor["tcp"] is not True or descriptor["udp"] is not True:
        raise SystemExit(f"Review the relay capabilities for {name}")
    if example["available"] or example["reason"] != reason:
        raise SystemExit(f"Review Apple adapter support for {name}")

print("Checked the Android import example and the Rust relay descriptors.")
