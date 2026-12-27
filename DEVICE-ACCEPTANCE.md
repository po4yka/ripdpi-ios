# Device acceptance for 0.2.0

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
| Controlled TCP, UDP, DNS A and AAAA, IPv4 and IPv6, MTU and fragments | Confirm traffic at the proxy and destination. Check the resolver independently. Record IPv6-only and NAT64 results separately because the proxy address is numeric IPv4. |
| Wi-Fi to cellular and back, another Wi-Fi network, airplane mode, captive portal | Check loss, recovery and Stop during recovery. Old observations disappear when the worker changes. Verify the actual route again. |
| Refuse CONNECT, reject UDP ASSOCIATE, change relay IP, stall setup, send an invalid reply, drop control | Check TCP and UDP separately. Compare the worker observation with server logs. No datagram goes to a rejected relay. |
| Drop the DNS reply, return SERVFAIL, REFUSED and NXDOMAIN, delay an old reply across restart | Check the five-second observation window. NXDOMAIN does not count as a failure. No old reply changes the new session. |
| Share after a manual check, after a failure and after Stop | Keep manual and tunnel results separate. Check that the export has no addresses, names, questions, timestamps or worker IDs. Check both locales with VoiceOver and large text. |

## Measure the baseline

Use the same device, route, payload and thermal conditions for comparison. Run 30 start/stop cycles, 20 network changes and 60 minutes of mixed TCP, UDP and DNS traffic. Measure time from each start or network change to the first successful controlled response. Record failures separately. Calculate p50 and p95 over successful samples and include the sample counts.

Use Instruments on the extension to measure idle and peak physical footprint, energy and open descriptors. Compare idle values before and after the run. Record queue drops per worker, discarded packets, failed stops and unexpected terminations. Measure throughput with a file of known size on a controlled HTTPS endpoint without redirects or compression. Divide payload bytes by elapsed seconds. Compare with the direct test on the same network.

Investigate crashes, sustained resource growth, lost Stop requests and unexpected routing before release. Set resource budgets from device measurements. Simulator process memory and loopback throughput cannot establish device limits. Remove only the test configuration when finished.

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
