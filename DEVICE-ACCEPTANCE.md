# Device acceptance for 0.3.0

Use a controlled network, a test DNS resolver and an unauthenticated SOCKS5 server that supports UDP. Keep the server private. Do not use production traffic. Test the oldest available supported iPhone and a current model. Include iOS 17 when available.

## Check the signed build

1. Build Release for the iPhone with a unique base bundle ID and the same signing team for all three targets. Enable Packet Tunnel for the host and provider. Enable the imports App Group for the host and share extension only. Add the sessions Keychain group to the host and provider only. Each target must keep its private group first.
2. Run `python3 scripts/verify-signed.py /path/to/RIPDPI.app` from this checkout. It checks the signatures, signed entitlements, identifiers, target platform, versions and engine revision. A pass does not prove that the device will accept the provisioning profiles.
3. Install on the device. Record the model, OS build, app version and build number, engine revision and test network type. Omit device IDs, network names, hosts and queries. Mark each result as passed, failed or untested. Record the observed result for each failure.

## Verify behavior

| Test | Expected result |
| --- | --- |
| Update with a v1 library, view a preview, cancel, then save | Cancel preserves the original file. Saving preserves order, selection and ownership after restart. Confirm that an installed profile still matches. |
| Scan a QR code, deny camera access, use a photo, paste and open a file | All inputs show the same profile. Denial leaves the other methods available. No request or write occurs before confirmation. |
| Share a link, a text item and a file, one at a time | Open RIPDPI. Check the preview, cancel and reopen. No item repeats. Check the App Group file protection while locked. A second item cannot overwrite an unexpired item. Expired data is discarded on the next access. |
| Add and refresh a controlled HTTPS subscription | Confirm with server logs that no request precedes Download. Check host redaction, retry after failure, cancellation, duplicate warnings and removal previews. Save only after review. |
| Select B while disconnected with A installed, then start A from iOS Settings | RIPDPI identifies A as active and B as the next selection in the app. During connection changes only the connected revision can show In use. |
| Resolve server names on two networks, including an IPv6-only network with DNS64 | Verify CNAME handling, multiple answers, expiry and stale result removal. A diagnostic address must not change system routes. |
| Download a controlled HTTPS response with and without VPN | Confirm the recipient and path at the server. Check a truncated response and a change of network during a transfer. Verify that the shared report contains no URL or body. |
| Run the session Keychain tests with a device signature | Confirm the access group, binding, revocation and private library isolation. Before enabling credentials, test a real provider read while unlocked, locked and before first unlock. Current loopback tests cannot verify this. |
| Clean install, deny VPN permission, retry and allow | No false connected state. The user can retry. |
| Update from 0.1.2, reload preferences, handle duplicates | The selected profile survives. Resolve duplicate configurations before connect. |
| Start in Settings, close the host, reopen, lock and unlock | Check both sleep settings. The displayed state agrees with Settings. Traffic follows the active tunnel while the host is closed. |
| Cancel immediately, stop during setup, reconnect and stop | The tunnel stops. A later start works. An unexpected startup failure retains its reason. |
| Controlled TCP, UDP, DNS A and AAAA, IPv4 and IPv6, MTU and fragments | Confirm traffic at the proxy and destination. Check the resolver independently. Record IPv6-only and NAT64 results separately. |
| Wi-Fi to cellular and back, another Wi-Fi network, airplane mode, captive portal | Check loss, recovery and Stop during recovery. Old observations disappear when the worker changes. Verify the actual route again. |
| Refuse CONNECT, reject UDP ASSOCIATE, change relay IP, stall setup, send an invalid reply, drop control | Check TCP and UDP separately. Compare the worker observation with server logs. No datagram goes to a rejected relay. |
| Drop the DNS reply, return SERVFAIL, REFUSED and NXDOMAIN, delay an old reply across restart | Check the five-second observation window. NXDOMAIN does not count as a failure. No old reply changes the new session. |
| Share after a manual check, after a failure and after Stop | Keep manual and tunnel results separate. Check that the export has no addresses, names, questions, timestamps or worker IDs. Check both locales with VoiceOver and large text. |

## Measure the baseline

Use the same device, route, payload and thermal conditions for comparison. Run 30 start/stop cycles, 20 network changes and 60 minutes of mixed TCP, UDP and DNS traffic. Measure time from each start or network change to the first successful controlled response. Record failures separately. Calculate p50 and p95 over successful samples and include the sample counts.

Use Instruments on the extension to measure idle and peak physical footprint, energy and open descriptors. Compare idle values before and after the run. Record queue drops per worker, discarded packets, failed stops and unexpected terminations. Measure throughput with a file of known size on a controlled HTTPS endpoint without redirects or compression. Divide payload bytes by elapsed seconds. Compare with the direct test on the same network.

Investigate crashes, sustained resource growth, lost Stop requests and unexpected routing before release. Set resource budgets from device measurements. Simulator process memory and loopback throughput cannot establish device limits. Remove only the test configuration when finished.

## Signed checks for build 12

Build 12 pins RIPDPI `420d20a2dda2c59f5dc681a6b46678db02c2560b`
and ripdpi-network `v0.5.17` (`5e959d985d76cc9775a4ab9d47f48379f468d31a`).
Repeat the build 11 checks with this engine.

On a controlled network, drop the last client handshake flight for DoQ.
Then drop an application packet after path MTU discovery. Check the UDP
payload lengths in a capture at the resolver. With the default minimum
MTU and a path that supports 1200 bytes, client retries must carry at
least 1200 bytes. Check that the lookup completes after each loss.

## Signed checks for build 11

1. Use a numeric proxy and a controlled resolver with a trusted certificate.
   Check A and AAAA questions, a truncated reply and its TCP retry.
   Confirm that the phone sends no plaintext DNS to the upstream network.
2. For SOCKS5, check CONNECT to the chosen IP on 443 for DoH and 853
   for DoT. Confirm the TLS name and the DoH path at the resolver.
   For DoQ, check direct UDP on 853 and the resolver's view of the source.
   Repeat each direct transport with Trojan in Debug.
3. Decline direct DNS in a manual profile and in an import. Check that
   neither can be saved. Return to editing and confirm the consent resets.
   Refresh a subscription and verify that the route and TLS name stay fixed.
4. Block the first address. Confirm a successful response from the next
   IP for the same TLS name. Block all IPs, then test a wrong TLS name
   and an untrusted certificate. Check for failure with no DNS downgrade,
   proxy bypass or new excluded route. Check that manual diagnostics do
   not contact port 53 for an encrypted profile.
5. Switch between plain and encrypted profiles, change networks, and stop
   with pending queries. Check that no previous worker can deliver a reply.
   Measure extension memory under concurrent UDP and TCP load.

## Local reference for build 11

Xcode 27.3 built the unsigned Release app and both extensions with RIPDPI
`0fafd61471d2bc05ca364c1bde0ce83288786764` and ripdpi-network
`9fcadb002386296f20e780cc79e7daae43a8330c`. On an iPhone 18 Pro simulator
with iOS 27.3, 49 package tests, 173 selected app tests and 8 UI tests
passed. The host Rust tests used local DNS, TLS, QUIC and SOCKS5 servers.
The simulator checked the DNS settings and the confirmation for a direct
connection. These checks did not install a signed system tunnel.

## Signed checks for build 10

1. Use three controlled resolvers. Mix IPv4 and IPv6. Confirm their order in
   Settings, the manual editor, an imported profile and a refreshed subscription.
   Check that an existing single-resolver profile still works.
2. Start the tunnel and close the app. Drop the first resolver’s UDP answers.
   Check that later queries reach the second resolver through the relay after
   five seconds. Record iOS retry behavior separately. Confirm that no query
   goes directly to a resolver and that the server route stays unchanged.
3. Return SERVFAIL at the second resolver and REFUSED at the third. Check
   the return to the first address and the 30-second pause. Repeat with
   NXDOMAIN and truncated replies. Neither should change the resolver.
4. Check the active position and count after reopening the app. Run the manual
   DNS check and confirm that it does not change the installed resolver.
   Verify that the exported report omits all addresses and DNS questions.
5. Change networks and stop the VPN during a switch. Check that a fresh start
   uses the first address. Repeat with Debug Trojan and check that the
   credential still matches after automatic failover.

## Local reference for build 10

Xcode 27.3 built the unsigned Release app and both extensions with RIPDPI
`0c2aea55a286393277052be203d28a384ae7970c` and ripdpi-network
`9fcadb002386296f20e780cc79e7daae43a8330c`. On an iPhone 18 Pro simulator
with iOS 27.3, 166 tests in the affected app suites, 7 UI tests and 46
archive tests passed. The local SOCKS5 server exercised timeout, SERVFAIL
and REFUSED with packets from the Rust engine. The tests recorded the
requested DNS changes without polling statistics and simulated the system
settings callback. They also checked rejection of a settings update,
worker replacement, repeated queries and delayed replies.

The manual check tried mixed IPv4 and IPv6 destinations through a local
SOCKS5 relay. The preview showed both addresses in order. Only a signed
device test can verify that iOS applies the new resolver and routes live
queries through it during a VPN session.

## Signed checks for build 9

1. Set an IPv6 resolver as the default. Save a profile, import a QR code and
   refresh a subscription. Check the resolver after restart and profile changes.
2. Test all four combinations of IPv4 and IPv6 servers and resolvers. Check
   SOCKS5 and Debug Trojan separately. Confirm that only the server has an
   excluded route. Check the source of DNS traffic at the controlled resolver.
3. Return the resolver address and a usable server in the same lookup. Repeat
   with a NAT64 alias. Verify that the tunnel excludes only the usable server.
4. Compare the manual SOCKS5 check with the relay logs. Check DNS timeouts,
   SERVFAIL and REFUSED inside the tunnel, then switch to an IPv4 resolver.
   Confirm that the new session has no observations from the previous one.

## Local reference for build 9

Xcode 27.3 built the unsigned Release app and both extensions with RIPDPI
`64b33c22224173387a1ad5f5b6a0fbc99a0c0001` and ripdpi-network
`9fcadb002386296f20e780cc79e7daae43a8330c`. On the iPhone 18 Pro simulator
with iOS 27.3, 158 distinct tests in the affected app suites, 7 UI tests and
42 archive tests passed. The Rust packet engine exchanged DNS packets with
local SOCKS5 test servers for all four server and resolver address family
combinations. The worker reported SERVFAIL from the IPv6 resolver.

In a separate local check on macOS, the Rust C API sent a DNS query for an
IPv6 destination through Trojan TLS on IPv4 and IPv6 loopback. The engine
discarded a reply from another IPv6 address and returned the expected answer.
Signed VPN routing and real network transitions still need device tests.

## Signed checks for build 8

1. Use controlled SOCKS5 and Debug Trojan servers on IPv4, IPv6 and mixed networks.
   Test literal addresses and names with A, AAAA and DNS64 answers. Verify TCP,
   UDP and an IPv4 DNS query through each server.
2. Make the first answer unreachable. Confirm that TCP checks carry no credentials.
   Verify that the selected address matches the engine and the only excluded route
   is its /32 or /128. Repeat with the families reversed and with duplicate answers.
3. Test Stop during selection, all candidates unavailable, a delayed DNS reply, and
   a path change after connection. Confirm that a new session makes a fresh choice.
4. Try a relay on a different IPv6 address, a scoped link-local server, and the
   configured resolver under the well-known NAT64 prefix. Confirm rejection.
5. Inspect multiple candidates in Diagnostics. Verify that changing the selection
   does not change the VPN and that a network change clears the result.

## Local reference for build 8

Xcode 27.3 built the unsigned Release app and both extensions with RIPDPI
`76ecb08805b3b38119c9c7ce74e57378cc0e7bc9` and ripdpi-network
`9fcadb002386296f20e780cc79e7daae43a8330c`. On an iPhone 18 Pro simulator
with iOS 27.3, 150 app tests in affected suites, 7 UI tests and 37 archive
tests passed. The archive tests used an IPv6 loopback SOCKS5 server for TCP
and DNS over UDP. They also checked fallback to an IPv6 listener and startup
with a long IPv6 Trojan address. The Trojan UDP test used an IPv4 server.
A separate macOS smoke test sent a UDP packet through the Rust C API, an
IPv6 loopback TCP forwarder and the Trojan TLS server. The reply matched.
Signed VPN routing, network transitions and IPv6 Trojan traffic on an iPhone
still need verification.

## Signed checks for build 7

Use controlled DNS, HTTPS and proxy servers. Keep private links and DNS answers out of reports.

1. Start SOCKS5 by name from the app and from Settings. Check that DNS runs before route installation. Confirm that the excluded address and the proxy connection use the same IPv4 answer.
2. Change the DNS answer, change networks, then stop and restart. Verify that only the new tunnel uses the new answer. Test an IPv6-only answer, an unreachable resolver, a delayed answer after Stop and a collision with the configured resolver.
3. In Debug, run Trojan with the default TLS name and an explicit override. Confirm that the same Keychain item works across changes of address. Check that Release refuses Trojan startup.
4. Save two HTTPS subscriptions. Enable daily refresh for one. Check the request count, profile changes and key rotation after 24 hours, on foreground return and during a system background launch. Check again while locked and with Background App Refresh disabled.
5. Cancel a running refresh, revoke consent, interrupt a profile switch and change the installed profile during a download. Check that stale changes do not commit. Confirm that a proposed change from Trojan to SOCKS5 requires manual review.

## Local reference for build 7

This build uses RIPDPI `09017e87c688082d8d1f1f9817a517de3c079c9b`
and network v0.5.12 (`73d61855a7ad1b1057ced150cdff010341d833f4`).
Xcode 27.3 built the unsigned Release app and both extensions for iPhone.
Only the host app declares background fetch and the subscription task.
On the iPhone 18 Pro simulator with iOS 27.3, 144 app tests in the affected
suites, 7 UI tests and 30 archive tests passed. They covered server name
validation, route selection, late DNS replies, refresh consent, password
rotation and interrupted profile switches. Signed VPN routing and system
background launches still need an iPhone.

## Signed import checks for build 6

Use a private test account. Do not attach links, QR images, tokens or passwords to the test report.

1. Import the same Trojan link from a camera scan, a photo, Paste and the share extension. Cancel each preview. Verify that the profile list and session Keychain do not change.
2. Save a mixed SOCKS5 and Trojan subscription. Check that only the host and PacketTunnel can read the session credentials. Check that the share extension cannot read them. Lock the phone and repeat the read.
3. Change a label, then change a password or TLS name. Keep the old VPN configuration installed. Verify that the rename succeeds and the credential change is blocked. Remove the VPN configuration and repeat the change. Check that the previous reference no longer works.
4. Interrupt a refresh before and after the library file changes. Reopen the app and check the retained credentials. Delete the subscription. Confirm that unrelated credentials still work.
5. Verify that Release can import and delete a Trojan profile. Confirm that it cannot start a Trojan connection from the app or iOS Settings.

## Local reference for build 6

This build uses RIPDPI `39fc3441709ead6436aad6c02db85dcfe94c2963`
and network v0.5.12 (`73d61855a7ad1b1057ced150cdff010341d833f4`).
Xcode 27.3 built the unsigned Release app and both extensions for iPhone.
On the iPhone 18 Pro simulator with iOS 27.3, 142 app tests, 7 UI tests
and 25 archive tests passed. The tests covered QR image decoding, mixed
subscriptions, interrupted credential changes, preview cancellation and
profile recovery. The signed import checks above are pending.

## Signed Debug checks for build 5

This section is pending. Use isolated test credentials and endpoints. Start with a working SOCKS5 profile A and a manual Trojan profile B. Use a trusted TLS certificate and a distinct numeric resolver. Capture server-side evidence. Do not store the password, hostnames, queries or raw packets in the report.

1. Connect B. Check TCP data, UDP replies and DNS answers at the controlled servers. Confirm that the resolver sees packets from the relay. Check for direct DNS traffic and for packets sent through A. Repeat after a Wi-Fi to cellular change.
2. Test an untrusted certificate, a wrong TLS name and a wrong password separately. Check for payload failure. Stop and start with a valid profile. Check the worker ID and the traffic counters.
3. Lock the phone before a new worker starts. Verify that the Keychain denies access. Unlock, reconnect and verify traffic. Remove the VPN configuration and delete B. A saved reference must fail after revocation.
4. Switch A to B in Diagnostics. Compare the exact HTTPS body and server observations. Repeat with failure before the save, during startup and after connection. Verify restoration of A and its sleep setting. Make both checks fail and verify the warning.
5. Stop during each transition, including rollback. Confirm that no late connection survives. Terminate the host after saving B. Reopen the app and confirm that only an explicit restore can start A. Check stale revisions and a missing profile.
6. Install Release and confirm that a Trojan configuration cannot start from the app or Settings. Verify that an unrelated SOCKS5 profile still works.

## Local reference for build 5

The unsigned 0.3.0 build uses RIPDPI `2a0fbc8299d6ed22e8e8799eae6b6a881a0f6bc8`
and network v0.5.11 (`c4a7ec99fec17ffd8c43345aa6c78f65bc6ab1b5`).
Xcode 27.3 built the app and both extensions for iPhone. Only PacketTunnel
linked the packet engine. On the iPhone 18 Pro simulator with iOS 27.3,
126 app tests, 6 UI tests and 25 archive tests passed.

The local TLS tests sent TCP, UDP and DNS packets through the Rust engine.
The simulator sent UDP through the Swift interface and checked that a restart
requires a new credential lookup. The 13 switch tests covered recovery,
cancellation and late start events. They did not run a system VPN.
The signed checks above remain open.

## Local reference for build 4

The unsigned 0.2.0 build uses RIPDPI `342630a9039b0230573b1b41670d16b424905bdb`
and network `ce31cc6a34e01c169b095423343cc3b57df896f8`. The Android library pin
remains `1c77f806d0bd72fc8356c093e90cdcff0191b402`. It is outside the Apple build.

All 22 archive tests passed on Xcode 27.3 with an iPhone 18 Pro simulator
(iOS 27.3). One UDP loopback sample took 0.57636 seconds for 1,024 packets
of 1,200 bytes. The test process reported a footprint of 26,642,640 bytes.
The Mac ran other builds during verification. These samples cannot establish
a performance trend. Signed App Group access, camera input, VPN routing and
device performance still require the tests above.

## Local reference for build 3

The Release build uses RIPDPI `d08d2620c5bbd18610a792035d9710cf09ff32ed`,
network `003935b7b931b466f80a8e664854c4ad36f2dbff` and Android libraries
`1c77f806d0bd72fc8356c093e90cdcff0191b402`. Only the network library enters the Apple build.

On Xcode 27.3 with an iPhone 18 Pro simulator (iOS 27.3), the archive test
sent 1,024 UDP packets of 1,200 payload bytes each over loopback. All replies
matched in 0.13034 seconds. The test process reported a physical footprint of
26,691,792 bytes. This is a single local sample. It includes the test harness.
The packet pump also completed 30 start/stop cycles and 20 worker replacements.

The device build was unsigned. Signed installation, system VPN routing, network
changes on a phone, sustained load, extension memory and energy remain untested.
