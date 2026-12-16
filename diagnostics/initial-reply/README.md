# Compare the first Mirage reply from a paired Mac

This diagnostic asks whether the phone answers the same opening message when
the sender is a separate Mac. It does not import a pairing file, validate
credentials, create a tunnel, change settings, install an app, or send a
location. Xcode uses its existing pairing for the separate readiness check.
Run only on a private LAN with an iPhone you own or are authorized to test.

## Run

The distribution wrapper replaces the two template values in check.command
with the paired phone name and the SHA-256 of MacCheck.swift. These values
stay out of source control. The template is also usable locally by setting
those two values in a private copy. Xcode and the iPhone must already be paired.

Leave USB unplugged. Put both devices on the same private Wi-Fi network.
Open the check on the Mac. Use the iPhone’s Settings → Wi-Fi → ⓘ screen
to enter its current IPv4 address locally in the Mac dialog. The script uses
a temporary private folder for Xcode metadata and the local executable.
It removes the files on normal exit. Share just the final MAC code.

## What the control measures

The only TCP destination is the owner-entered on-link private address at
its single advertised Remote Pairing service port. There is no fixed fallback,
address sweep, PIN request, second write or coordinate. DNS-SD is discovery,
not identity verification. A load balancer, guest network, VPN or device
isolation may prevent a valid comparison.

The test compares the same 188-byte opening request with an initial reply.
The Mac also checks the reply header and dictionary shape. A successful
control does not prove authentication, developer image usability, or device
location output. The simulator and the Mac alone cannot prove standalone use.

| MAC | Interpretation |
| --- | --- |
| 100 | A valid opening reply arrived. With a phone result of 142 this narrows the failure to differences between the two paths. |
| 101–102 | A different frame header or an explicit reply error arrived. |
| 110–113 | Address or discovery prevented a comparison. |
| 130–137 | The initial TCP connection failed. |
| 141–142 | The connection closed or was reset before a reply. A matching 142 on both paths does not isolate the problem to calls originating on the phone. |
| 143–149 | Writing, access, partial reply, decoding, timeout, unexpected format, or another I/O error. |
| 1001–1010 | The Mac readiness check could not finish. |

The CI workflow builds both Swift variants, runs local socket-pair fixtures,
and tests the unmodified opening function in a disposable checkout against
the same JSON fixture. It does not contact an iPhone. No iOS source file
is changed on the branch.
