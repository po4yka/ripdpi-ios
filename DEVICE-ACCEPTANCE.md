# Device acceptance for 0.1.2

Use a controlled network, a test DNS resolver and an unauthenticated SOCKS5 server that supports UDP. Keep the server private. Do not use production traffic. Test the oldest available supported iPhone and a current model. Include iOS 17 when available.

## Check the signed build

1. Build Release for the iPhone with a unique base bundle ID and the same signing team for the app and extension. Enable Packet Tunnel for both targets.
2. Run `python3 scripts/verify-signed.py /path/to/RIPDPI.app` from this checkout. It checks the signatures, signed entitlements, identifiers, target platform, versions and engine revision. A pass does not prove that the device will accept the provisioning profiles.
3. Install on the device. Record the model, OS build, app version and build number, engine revision and test network type. Omit device IDs, network names, hosts and queries. Mark each result as passed, failed or untested. Record the observed result for each failure.

## Verify behavior

| Test | Expected result |
| --- | --- |
| Clean install, deny VPN permission, retry and allow | No false connected state. The user can retry. |
| Update from 0.1.1, reload preferences, handle duplicates | The selected profile survives. Resolve duplicate configurations before connect. |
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
