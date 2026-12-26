# RIPDPI for iOS

An iPhone client for the [RIPDPI packet engine](https://github.com/po4yka/RIPDPI/tree/dd62bf5afb03317c3d12f7cf1b129763813bf210/apple/RipdpiKit). It requires iOS 17 or later. The app and packet tunnel extension use the same version in [Version.xcconfig](Version.xcconfig). [RipdpiKit.revision](RipdpiKit.revision) pins the engine source independently.

## Build and test

Use an Apple silicon Mac with Xcode, an iOS simulator, Git, Python 3 and rustup. The upstream toolchain file selects Rust 1.100.0. Install both Apple targets for that toolchain.

```sh
rustup target add --toolchain 1.100.0 aarch64-apple-ios aarch64-apple-ios-sim
scripts/bootstrap.sh
scripts/verify.sh
```

On a machine with a shared build gate, prefix each script with `build-gate --`. Bootstrap checks out the pinned engine and its network dependency under `.build`. It builds a release XCFramework and extracts the Swift package. Run it again when the revision changes. Verification checks the revision, builds the unsigned device app and runs the tests with a separate simulator bundle ID. Set `RIPDPI_IOS_SIMULATOR` to the UUID of an available iPhone simulator to select one.

The host uses `RipdpiConfiguration` to validate profiles. Only the packet tunnel extension links the Rust engine. CI checks the Apple dependency graph for security advisories and tests the release archive with a local SOCKS5 server. To run the archive tests after bootstrap, use `bash .build/RIPDPI/scripts/native/ios-test.sh`.

Open `RIPDPI.xcodeproj`. The checked-in project builds without XcodeGen. To change targets or source membership, edit `project.yml` and regenerate with XcodeGen 2.49.1. For device builds set a unique `RIPDPI_BUNDLE_ID` and a signing team for both targets. Both provisioning profiles need the packet tunnel capability. The simulator supports the profile library, settings and diagnostics. It cannot verify a system VPN connection.

## Profiles and data

The current engine accepts a numeric IPv4 SOCKS5 server with UDP support, no authentication and a separate IPv4 DNS resolver. The UDP relay must use the SOCKS5 server address. It can use a different port. SOCKS5 does not encrypt traffic. Use a trusted server and network. The provider requests default IPv4 and IPv6 routes and excludes the proxy address.

Add a profile manually or import an HTTPS subscription. The app fetches it on import and manual refresh. It accepts one `socks5://IPv4:port#Name` link per line, a Base64 encoding of such a list, or a JSON object with only an `outbounds` array of sing-box SOCKS5 entries. A failed refresh preserves the previous profiles. The maximum response is 512 KiB and the library holds up to 1,000 profiles.

The app encrypts profiles and subscription links with a device-only Keychain key. iOS retains the installed VPN configuration separately. Disconnect and remove it in Settings before editing or deleting its profile. The server check sends a SOCKS5 greeting to the selected endpoint on request. The share sheet exports network type, connection state and available counters and measurements without profile names, addresses or subscription links.

## Upstream materials

RipdpiKit, the packet engine and the launcher artwork come from RIPDPI, copyright 2026 Nikita Pochaev. See the [upstream license text](Licenses/RIPDPI.txt) and [licensing terms](https://github.com/po4yka/RIPDPI/blob/dd62bf5afb03317c3d12f7cf1b129763813bf210/LICENSING.md).
