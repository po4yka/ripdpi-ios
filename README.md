# RIPDPI for iOS

An iPhone client for the [RIPDPI packet engine](https://github.com/po4yka/RIPDPI/tree/0fafd61471d2bc05ca364c1bde0ce83288786764/apple/RipdpiKit). It requires iOS 17 or later. The app and both extensions use the same version in [Version.xcconfig](Version.xcconfig). [RipdpiKit.revision](RipdpiKit.revision) pins the engine source independently.

## Build and test

Use an Apple silicon Mac with Xcode, an iOS simulator, Git, Python 3 and rustup. The upstream toolchain file selects Rust 1.100.0. Install both Apple targets for that toolchain.

```sh
rustup target add --toolchain 1.100.0 aarch64-apple-ios aarch64-apple-ios-sim
scripts/bootstrap.sh
scripts/verify.sh
```

On a machine with a shared build gate, prefix each script with `build-gate --`. Bootstrap checks out the pinned engine and its network dependency under `.build`. It builds a release XCFramework and extracts the Swift package. Run it again when the revision changes. Verification checks the revision, builds the unsigned device app and runs the tests with a separate simulator bundle ID. Set `RIPDPI_IOS_SIMULATOR` to the UUID of an available iPhone simulator to select one.

The host uses `RipdpiConfiguration` to validate profiles. Only the packet tunnel extension links the Rust engine. CI checks the Apple dependency graph for security advisories and tests the release archive with local SOCKS5 and Trojan servers. To run the archive tests after bootstrap, use `bash .build/RIPDPI/scripts/native/ios-test.sh`.

Open `RIPDPI.xcodeproj`. The checked-in project builds without XcodeGen. To change targets or source membership, edit `project.yml` and regenerate with XcodeGen 2.49.1. For device builds set a unique `RIPDPI_BUNDLE_ID` and the same signing team for all three targets. Enable Packet Tunnel for the host and PacketTunnel. Register `group.<RIPDPI_BUNDLE_ID>.imports` for the host and ShareExtension only. Use the expanded base bundle ID in the group name. Enable Keychain Sharing for the host and PacketTunnel only. Keep each target's private group first and add `$(AppIdentifierPrefix)$(RIPDPI_BUNDLE_ID).sessions` second. Update the three provisioning profiles before installation. The simulator supports the profile library, settings and diagnostics. It cannot verify a system VPN connection. For the device procedure, see [Device acceptance](DEVICE-ACCEPTANCE.md).

## Profiles and data

The Release build connects to a SOCKS5 server with a DNS name, an IPv4 address or an IPv6 address. The server must support UDP without authentication. Set one to three DNS resolvers. The UDP relay must use the SOCKS5 server address. It can use a different port. SOCKS5 does not encrypt traffic. Use a trusted server and network. The provider requests default IPv4 and IPv6 routes and excludes the proxy address.

Add a profile manually or choose **Import profiles**. Enter a link, tap Paste, select a TXT, JSON or CONF file, scan a QR code or select a QR image. You can also share a link, text item or file to RIPDPI. Open the app within five minutes to review it. The share extension stores one pending item in a protected file excluded from backups. The next read consumes the file. The next read or write discards an expired item. The packet tunnel has no access to the import group. If the app stops while reading a shared item, share it again. The app does not replay a claimed item.

For an HTTPS subscription, check the host before you tap **Download**. The server receives your network address and the full URL, including any token. The preview omits the path and query. Review changes before you tap **Save**. Cancel leaves the library unchanged. Neither action starts the VPN. Refresh is manual by default.

### Daily subscription refresh

In **Profiles**, turn on **Refresh daily** for each trusted source and confirm the host.
This lets the source change or remove profiles and rotate passwords without a preview.
A refresh cannot start the VPN. Changes to an installed endpoint or its credentials
require removal of the VPN configuration. A change from Trojan to SOCKS5 needs a
manual review. An interrupted profile switch suspends automatic changes until recovery.

RIPDPI checks for updates 24 hours after the last successful download and save.
It checks when the app opens, while it is active and when iOS grants background time.
iOS selects the time. The library and credentials must be accessible. If the app
cannot schedule a background request, it still checks on the next open. A failed
request leaves the saved profiles intact. The running app waits one hour before a
retry. You can refresh manually at any time. Turn off **Refresh daily** to stop
automatic requests for that source. Builds before 7 cannot read a subscription
with daily refresh enabled.

### Server names and addresses

Use an ASCII DNS name with at least two labels. Use the ASCII (Punycode) form for
international names. RIPDPI stores the name in lowercase without a final dot.
Enter IPv6 addresses without brackets in the editor and JSON. Put brackets around
the address in a link, for example `socks5://[2001:db8::7]:1080`. A Trojan link
with an IPv6 address also needs a TLS name, for example `?sni=edge.example`.

### Encrypted DNS

Choose **DNS transport** in the profile editor or in Settings. Enter the
name on the resolver certificate and one to three IPv4 or IPv6 addresses
for that name. Do not enter a URL, credentials, a port or a path.

| DNS transport | Service | SOCKS5 profile | Trojan profile (Debug) |
|---|---|---|---|
| DoH | HTTPS on port 443 at `/dns-query` | Through SOCKS5 | Direct |
| DoT | TLS on port 853 | Through SOCKS5 | Direct |
| DoQ | QUIC on UDP port 853 | Direct | Direct |

For example, a test resolver can have the name `dns.example` and addresses
`192.0.2.53, 2001:db8::53`. Use the actual name and addresses of your
provider. A direct connection discloses your network IP address to the
resolver. You must enable **Allow DNS outside the VPN** in the review
before you save a direct profile. For a DoH or DoT import, select the
Trojan option only for a Trojan source. Import different transports
separately when they require different DNS routes.

The extension gives iOS a local DNS address, `10.77.0.2`. The Rust worker
accepts DNS over UDP and TCP there. It verifies the resolver certificate
and tries the supplied addresses within a five-second query budget.
It keeps the last working address until the worker restarts. A failed
exchange cannot select plain DNS or a different transport. The plain DNS
switch counter does not track bootstrap IP changes in this mode.

This setting applies to requests to the tunnel DNS server. Apps can use
their own DNS clients. The initial system lookup for a proxy name takes
place before tunnel setup. Use a numeric proxy address to avoid that lookup.

### Plain DNS

Enter one to three IPv4 or IPv6 addresses in priority order. Separate them
with commas. For example, a test profile can use `2001:db8::53, 192.0.2.53`.
Omit brackets, ports and zone IDs. The proxy must be able to reach each
resolver. The app rejects empty entries, duplicates and the proxy address,
including aliases under the well-known NAT64 prefix `64:ff9b::/96`.
Profiles with one resolver keep their existing format. A change in order
changes the profile revision. Subscription refresh keeps the order.

The VPN starts with the first address. With multiple resolvers, the extension
switches to the next address after a matching UDP SERVFAIL or REFUSED, or
after five seconds without a matching reply. It ignores NXDOMAIN and
truncated replies. It changes DNS settings for subsequent requests without
restarting the packet engine. iOS controls retries of the original request.
A switch can send subsequent queries to a different operator. Use only
resolvers you trust.

If the last resolver fails, the VPN returns to the first. After a full
cycle or a settings error, the next failure can trigger another switch
after 30 seconds. A rejected settings update leaves the current selection
unchanged. A path change keeps the installed resolver. A new VPN session
starts from the first entry.

At each tunnel start, iOS resolves the name before it sets the VPN routes.
The system resolver can see this request. RIPDPI filters duplicate and invalid
answers, all configured resolver addresses, loopback, link-local, multicast and tunnel subnets.
It checks the embedded IPv4 address under the well-known NAT64 prefix.
It keeps up to eight IPv4 and IPv6 addresses in system order and puts the first
address of the other family second.

For multiple candidates, the VPN and server check try TCP connections to the
configured port at 250 ms intervals. These probes send no password or application
data. The first ready connection selects the address. A successful TCP connection
does not prove that the server accepts SOCKS5 or Trojan. The VPN allows four
seconds for selection within a 12-second limit for lookup and selection.

Only the selected host route (IPv4 /32 or IPv6 /128) leaves the tunnel.
The engine uses that address until the tunnel stops, even after a network change.
Restart the tunnel to resolve the name again. The TLS identity and Keychain
binding stay with the saved profile.

### Import formats

Paste a link into **Import profiles** or use a QR code with the same text. For a list or an HTTPS subscription, put one link on each line. You can mix SOCKS5 and Trojan links. The importer also accepts Base64 and URL-safe Base64 lists. The JSON format accepts only an `outbounds` array of sing-box SOCKS5 entries. The maximum input is 512 KiB. The library holds up to 1,000 profiles.

These examples use documentation addresses and a test password.

```text
socks5://proxy.example:1080#Office
trojan://test%40value@relay.example:443#Home
trojan://test%40value@192.0.2.8:443?security=tls&type=tcp&sni=edge.example#Lab
```

Use a DNS name, an IPv4 address or an IPv6 address, an explicit port and one to three DNS resolvers distinct from the server. Percent-encode reserved characters in the password. The importer decodes the password once. Specify the TLS name with one of `sni`, `serverName` or `peer`. For IPv6, this name is mandatory. If you omit it for another server, the certificate must match the DNS name or IPv4 address in the link. Keep the link and QR code private. They contain the password even when encoded with Base64.

Trojan uses TCP with TLS and certificate verification. For compatibility the importer accepts `type=tcp`, `type=original` and `type=none`. It also accepts `security=tls`, `udp=true` or `udp=1`, and `insecure` or `allowInsecure` set to `false` or `0`. An unknown or repeated option, disabled UDP, a request to skip certificate verification or a duplicate endpoint rejects the entire list.

Both builds can import Trojan profiles. Only Debug can start them. The preview shows the transport and endpoint. Saving writes the password and TLS name to the session Keychain. The encrypted library stores only a reference. A subscription refresh can rename a profile without replacing its credentials. A change to the transport, TLS name or password increments the profile revision. Manual refresh shows a preview before saving. A failed download or invalid list preserves the previous profiles. Removing a subscription revokes its credentials.

The app reads version 1 and unversioned libraries into memory. The first confirmed change writes version 2 atomically. The app preserves profile IDs, order, selection and subscription membership. An older app cannot open a version 2 library. Changing the endpoint or DNS also changes the revision. An existing VPN configuration without a revision uses revision 1. Unsupported settings, including SOCKS5 credentials, block import. See the [compatibility examples](Tests/Fixtures/profile-capabilities.json).

The app encrypts profiles and subscription links with a device-only Keychain key. iOS retains the installed VPN configuration separately. Disconnect and remove it in Settings before editing or deleting its profile. A subscription can refresh while its profile is installed if the profile ID, revision, endpoint, DNS and credential reference stay the same. A connection or reconnection from the app applies the current sleep setting.

The app shows the profile installed in iOS separately from the next selection in RIPDPI. A selected profile does not replace a system configuration until the app saves it during connection. Only a connected configuration with a matching revision and endpoint has the **In use** label.

The library key stays in the private host group. A confirmed reset also removes credentials from the session service. The share extension has no access to these groups.

### Trojan and profile recovery in Debug builds

Use **Profiles → Add profile → Trojan** on a signed test build. Enter a DNS name, an IPv4 address or an IPv6 address, a port, a password and one to three DNS resolvers distinct from the server. Supply a TLS name for a numeric server or to override the DNS name. The client uses the bundled Mozilla roots. It does not accept a custom CA from the profile. The library and the VPN configuration contain an opaque reference. The TLS name and password are in a separate Keychain item bound to that reference, the profile ID, revision, server, port and ordered DNS list. Each worker must read the item again. A locked or revoked item stops startup. Delete the profile to revoke its credentials. To change credentials for a local profile, create a new profile.

The packet engine sends TCP, UDP and plain DNS over Trojan TLS. Encrypted DNS uses the direct route described above. It does not start a local listener. Neither engine readiness nor the VPN status confirms authentication. Release builds reject Trojan startup, including requests from iOS Settings.

To test a switch, connect profile A. In **Diagnostics → Check HTTPS response**, enter a controlled URL and its exact expected response, select B and confirm. The app checks A before disconnecting. It checks B after startup. If the second check or startup fails, the app tries to restore A and checks A again. Each check requires traffic in both directions on the same worker and a stable network path. The test server sees the request. A matching response and increased counters cannot prove the route. Traffic can leave the VPN during the switch.

**Stop switching** cancels the attempt. After an interruption, use **Restore previous profile** and confirm a new check. The app never restarts a VPN automatically on launch. The protected local recovery file stores profile IDs, revisions, sleep settings and a digest of each credential reference, if present. It contains no credentials, server addresses or test response. **Forget recovery** deletes the recovery file. It does not change the system VPN configuration.

If iOS cannot read the VPN configuration, reload it in Settings. Remove duplicate or invalid entries individually. If the profile key is missing or the encrypted file is damaged, you can disconnect and remove the VPN configuration from the recovery screen. A confirmed reset permanently deletes the unreadable library. The app does not offer a reset when the key is temporarily unavailable or the file needs a newer app version.

## Diagnostics and privacy

The system VPN status indicates the state of the tunnel. It does not guarantee internet access. **Check server** sends a SOCKS5 greeting. For encrypted DNS, the manual check stops after the greeting. For plain DNS, **Check DNS through SOCKS5** also asks the proxy to connect to the configured DNS server on TCP port 53 and sends a root SOA query through its UDP relay. If the UDP query fails, the check tries the next resolver. It stops after a valid answer. Results show the last attempt. This check does not change the active resolver. These checks do not test the system VPN route. The app discards results when the profile, session or network changes.

**Resolve server address** uses the system resolver after you tap Resolve. Select an address to inspect its host route when the resolver returns multiple candidates. This selection applies only to the diagnostic. It does not install a route or set a VPN preference.

**Check HTTPS response** downloads a user-selected test file only after confirmation. Use an HTTPS URL without credentials, query or fragment and a known UTF-8 response of 1 to 4,096 bytes. The check rejects redirects, partial responses and different content. It compares the body on this iPhone. A match does not identify the interface. The request can use the direct network if the VPN disconnects. The app discards the result when the network or session changes. These inputs and results are excluded from the shared report.

**Current tunnel failures** shows the time, latest reason and total count for each category since the last engine start. UDP reasons include a denied association, a relay address mismatch, setup timeout, other setup errors and loss of the control connection. A path change can restart the worker and reset these values.

The extension observes up to 128 outstanding single-question UDP requests to the active IPv4 or IPv6 resolver on port 53. It sends no probes. It uses a short-lived question hash to match replies. A timeout means no matching reply was observed within five seconds of the first accepted write for a list or the last accepted write for a single resolver. A local UDP failure can also cause this symptom. The extension reports SERVFAIL and REFUSED only for unambiguous replies with no answer or authority records and at most one EDNS(0) OPT record. It does not inspect encrypted DNS.

Packet counters measure local transfers. Queue drops refer to the current worker. The share sheet exports network type, connection state, available counters, resolver positions, measurements and fixed failure labels. It omits worker IDs, event times, profile names, addresses, DNS questions and subscription links. Open Settings to read the privacy policy and license offline.

## Packet and stream tests

After bootstrap, run `bash .build/RIPDPI/scripts/native/ios-test.sh` to test the packaged engine. The simulator tests DNS over UDP with IPv4 and IPv6 resolvers through both IPv4 and IPv6 SOCKS5 servers. It also sends an IP datagram through the Swift wrapper and the Rust packet engine to a local TLS server and UDP echo target. The network repository at `v0.5.13` tests TCP, UDP and a DNS response from a controlled TLS peer with `cargo test --locked -p ripdpi-tunnel-core --test trojan`.

### Isolated stream checks

After bootstrap, set `RIPDPI_IOS_SIMULATOR` to the test iPhone simulator UUID and run `scripts/verify-trojan.sh`. Use the build gate on a shared Mac. This separate check runs the pinned Rust tests, links the upstream proof for an unsigned device build and exercises TLS over loopback in the simulator. It also checks a wrong server name, a wrong password followed by a successful connection and eight independent open sessions. The proof does not run inside PacketTunnel. These checks do not verify UDP, DNS or system VPN routing.

## Upstream materials

RipdpiKit, the packet engine and the launcher artwork come from RIPDPI, copyright 2026 Nikita Pochaev. See the [upstream license text](Licenses/RIPDPI.txt) and [licensing terms](https://github.com/po4yka/RIPDPI/blob/0fafd61471d2bc05ca364c1bde0ce83288786764/LICENSING.md).
