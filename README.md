# RIPDPI for iOS

An iPhone client for the [RIPDPI packet engine](https://github.com/po4yka/RIPDPI/tree/d08d2620c5bbd18610a792035d9710cf09ff32ed/apple/RipdpiKit). It requires iOS 17 or later. The app and packet tunnel extension use the same version in [Version.xcconfig](Version.xcconfig). [RipdpiKit.revision](RipdpiKit.revision) pins the engine source independently.

## Build and test

Use an Apple silicon Mac with Xcode, an iOS simulator, Git, Python 3 and rustup. The upstream toolchain file selects Rust 1.100.0. Install both Apple targets for that toolchain.

```sh
rustup target add --toolchain 1.100.0 aarch64-apple-ios aarch64-apple-ios-sim
scripts/bootstrap.sh
scripts/verify.sh
```

On a machine with a shared build gate, prefix each script with `build-gate --`. Bootstrap checks out the pinned engine and its network dependency under `.build`. It builds a release XCFramework and extracts the Swift package. Run it again when the revision changes. Verification checks the revision, builds the unsigned device app and runs the tests with a separate simulator bundle ID. Set `RIPDPI_IOS_SIMULATOR` to the UUID of an available iPhone simulator to select one.

The host uses `RipdpiConfiguration` to validate profiles. Only the packet tunnel extension links the Rust engine. CI checks the Apple dependency graph for security advisories and tests the release archive with a local SOCKS5 server. To run the archive tests after bootstrap, use `bash .build/RIPDPI/scripts/native/ios-test.sh`.

Open `RIPDPI.xcodeproj`. The checked-in project builds without XcodeGen. To change targets or source membership, edit `project.yml` and regenerate with XcodeGen 2.49.1. For device builds set a unique `RIPDPI_BUNDLE_ID` and a signing team for both targets. Both provisioning profiles need the packet tunnel capability. The simulator supports the profile library, settings and diagnostics. It cannot verify a system VPN connection. For the device procedure, see [Device acceptance](DEVICE-ACCEPTANCE.md).

## Profiles and data

The current engine accepts a numeric IPv4 SOCKS5 server with UDP support, no authentication and a separate IPv4 DNS resolver. The UDP relay must use the SOCKS5 server address. It can use a different port. SOCKS5 does not encrypt traffic. Use a trusted server and network. The provider requests default IPv4 and IPv6 routes and excludes the proxy address.

Add a profile manually or import an HTTPS subscription. The app fetches it on import and manual refresh. It accepts one `socks5://IPv4:port#Name` link per line, a Base64 encoding of such a list, or a JSON object with only an `outbounds` array of sing-box SOCKS5 entries. A failed refresh preserves the previous profiles. The maximum response is 512 KiB and the library holds up to 1,000 profiles.

The app encrypts profiles and subscription links with a device-only Keychain key. iOS retains the installed VPN configuration separately. Disconnect and remove it in Settings before editing or deleting its profile. A subscription can refresh while its profile is installed if the profile ID, server, port and DNS stay the same. A connection or reconnection from the app applies the current sleep setting.

If iOS cannot read the VPN configuration, reload it in Settings. Remove duplicate or invalid entries individually. If the profile key is missing or the encrypted file is damaged, you can disconnect and remove the VPN configuration from the recovery screen. A confirmed reset permanently deletes the unreadable library. The app does not offer a reset when the key is temporarily unavailable or the file needs a newer app version.

## Diagnostics and privacy

The system VPN status indicates the state of the tunnel. It does not guarantee internet access. **Check server** sends a SOCKS5 greeting. **Check DNS through SOCKS5** also asks the proxy to connect to the configured DNS server on TCP port 53 and sends a root SOA query through its UDP relay. The results apply to that proxy and resolver. These checks do not test the system VPN route. The app discards results when the profile, session or network changes.

**Current tunnel failures** shows the time, latest reason and total count for each category since the last engine start. UDP reasons include a denied association, a relay address mismatch, setup timeout, other setup errors and loss of the control connection. A path change can restart the worker and reset these values.

The extension observes up to 128 outstanding single-question UDP requests to the configured IPv4 resolver on port 53. It sends no probes. It uses a short-lived question hash to match replies. A timeout means no matching reply was observed within five seconds of the last accepted write. A local UDP failure can also cause this symptom. The extension reports SERVFAIL and REFUSED only for unambiguous replies with no answer or authority records and at most one EDNS(0) OPT record. It does not inspect encrypted DNS.

Packet counters measure local transfers. Queue drops refer to the current worker. The share sheet exports network type, connection state, available counters, measurements and fixed failure labels. It omits worker IDs, event times, profile names, addresses, DNS questions and subscription links. Open Settings to read the privacy policy and license offline.

## Upstream materials

RipdpiKit, the packet engine and the launcher artwork come from RIPDPI, copyright 2026 Nikita Pochaev. See the [upstream license text](Licenses/RIPDPI.txt) and [licensing terms](https://github.com/po4yka/RIPDPI/blob/d08d2620c5bbd18610a792035d9710cf09ff32ed/LICENSING.md).
