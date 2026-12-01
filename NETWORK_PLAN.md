# Network tools and thin client — plan

Status: draft, 2026-12-02. Nothing is built. Target release: **1.6.0**.

- Remote desktop shipped in 1.5.0 and is the base for the thin-client parts.
- Work goes on an integration branch `feature/network-thin-client`, cut from
  `main`. Each stream below branches from it and merges back into it.
- Lines marked **to verify** are things read from documentation or reasoned
  out, not observed. Check them before relying on them.

## Goal

From one thin client (a phone, a tablet, an old laptop), reach every computer
you own, without those computers keeping a display on:

1. **Find servers.** Sweep a network for SSH servers, from this device or
   from a server you are connected to, and add what you find.
2. **Find a server again.** When a saved server's address changed, find it
   on the network by the host key you already trusted.
3. **One click to a desktop.** A saved host opens straight into its remote
   desktop.
4. **Desktops in tabs.** Several machines' desktops open at once, switched
   like session tabs, and side by side in the split workspace.
5. **No display needed.** Virtual desktops that keep running, and
   Wake-on-LAN for machines that are asleep.
6. **See a server's network.** Interfaces, routes, DNS, listening ports,
   neighbours and throughput, plus ping, traceroute, DNS, port and TLS
   checks.

## Decisions taken

| Question | Decision |
|---|---|
| "By default" | Built into the app, run only when asked. Nothing scans at start-up, at connect or in the background. |
| What the scanner is | A "find my SSH servers" tool with a short port list. Not a general port scanner. |
| How a moved server is recognised | By its SSH host key, never by name, MAC or address. |
| Where a desktop lives in the app | It is a third view of a session, beside Terminal and Files. No second tab system. |
| Platforms | Android, Linux, Windows and macOS together for the TCP sweep. mDNS comes later. |
| Order | Scanner first, then the thin-client parts, then the server panel and tools. |
| Privilege | Nothing on a server escalates. A command that needs root says so and points at the terminal, as today. |

## Open questions

1. **"One click to enable remote control."** This plan reads it two ways.
   The client side (one click from a host to its desktop) is Phase 4 and is
   in. The target side (one click on the computer being controlled that
   turns on its SSH server) is Phase 7 and is **optional until confirmed**.
2. **Windows with no monitor or nobody logged on.** Capture needs a logged-on
   session and a display output. Fixing that is CrossShell engine work (its
   open "SYSTEM service" item, plus a virtual display). Not in this plan.
3. **Finding a moved server without being asked.** Phase 2 does it on one
   tap. A per-host "find it automatically" switch is left out of 1.6.0.
4. **macOS.** There is no Mac. The local-network prompt and
   `NSLocalNetworkUsageDescription` are **to verify**.

## What works where

Scanning and tools, by where the connection is made from:

| From | Port sweep | SSH banner | Host key | Ping | Traceroute | DNS | TLS check |
|---|---|---|---|---|---|---|---|
| This device | TCP connect | yes | yes | TCP connect time only | no | forward and reverse | yes |
| A connected server | `direct-tcpip` channel; one exec if forwarding is off | yes | yes | `ping` | `traceroute` or `tracepath` | `getent`, `dig` or `nslookup` | `openssl` |

Dart has no raw sockets, so this device cannot send ICMP or ARP. Android has
hidden the ARP table since Android 10, so no MAC address or vendor is shown
from a phone.

Machines with no display:

| Target | Monitor off or unplugged | Nobody logged on |
|---|---|---|
| Linux, any | Virtual desktop (Xvfb), kept running. Works today. | Same: the virtual desktop is its own session. |
| Linux, real GNOME or X11 session | Works while the session is logged on. With no output connected: **to verify**. | Not reachable. The app offers a virtual desktop. |
| Windows | Needs a display output: a monitor, a dummy plug or a virtual display. **To verify.** | Not available. See open question 2. |
| macOS | Screen Sharing. **To verify**, no Mac. | **To verify.** |
| Any, asleep | Wake-on-LAN (Phase 4), when the machine and its network card allow it. | |

## Architecture

```
lib/models/
  discovered_host.dart          one machine a scan found
  host.dart                     + openAs, macAddress, desktopChoice

lib/services/network/           pure Dart, no Flutter imports
  address_range.dart            "192.168.1.0/24", "10.0.0.5-40", one address; private check; cap
  local_networks.dart           this device's interfaces -> ranges to offer
  port_prober.dart              PortProber + DevicePortProber (Socket.connect)
  tunnel_port_prober.dart       over TunnelCarrier.forwardLocal
  exec_port_prober.dart         one exec, when the server forbids forwarding
  ssh_banner.dart               "SSH-2.0-OpenSSH_9.6p1 Ubuntu-3ubuntu13" -> software, version
  network_scan.dart             range x ports x prober -> Stream<ScanEvent>
  host_matcher.dart             discovered <-> saved: by address, by host key
  host_relocator.dart           "find again": scan for one host's key, apply the move
  server_network_probe.dart     one exec, marker-separated, and its parsers
  net_diagnostics.dart          ping, traceroute, DNS, port, TLS: commands and parsers
  wake_on_lan.dart              the magic packet, and sending it
  local_network_access.dart     Dart half of the Android permission

lib/services/ssh_service.dart   + probeHostKey, SshUnreachableException
lib/services/session_manager.dart  + SessionView.desktop, ManagedSession.desktop

lib/screens/
  discover_screen.dart          "Find servers"
  server_network_screen.dart    "Network" on a session: Overview, Ports, Neighbours, Tools
  remote_desktop_screen.dart    split into an embeddable pane and its route

android/.../LocalNetworkBridge.kt   ACCESS_LOCAL_NETWORK: check and request
```

The dependency rule holds: screens and widgets depend on services, services
on models, and nothing in `models` or `services` imports Flutter.

### Contracts, fixed before any stream starts

Names may change in review. Shapes may not, because streams build against
them in parallel. They are committed as stubs, and the files are the
authority where this sketch and they differ: `port_prober.dart`,
`address_range.dart`, `network_scan.dart`, `host_matcher.dart`,
`host_relocator.dart`, `lib/models/discovered_host.dart`, and the two
additions to `ssh_service.dart`.

```dart
// lib/services/network/port_prober.dart
enum PortState { open, closed, noAnswer, unreachable, prohibited }

class ProbeResult {
  const ProbeResult(this.state, {this.elapsed, this.banner});
  final PortState state;
  final Duration? elapsed; // time to connect or to be refused
  final String? banner;    // the first line the server sent, when asked for
}

abstract interface class PortProber {
  String get vantage;      // "This device", or a host's label
  int get maxConcurrency;
  int get outstanding;     // probes the far side has not answered yet
  Future<ProbeResult> probe(String address, int port,
      {required Duration timeout, bool readBanner = false});
}

// lib/services/network/network_scan.dart
sealed class ScanEvent {}                    // ScanProgress | ScanFound | ScanFinished
class ScanRequest { AddressRange range; List<int> ports; bool readHostKeys; }
typedef HostKeyProber = Future<ObservedHostKey?> Function(String address, int port);
class NetworkScan {
  NetworkScan(PortProber prober, {HostKeyProber? hostKeys});
  Stream<ScanEvent> run(ScanRequest request);
  void cancel();
}

// lib/services/network/host_matcher.dart, host_relocator.dart
enum HostMatchKind { sameAddress, movedSameKey }
class HostMatch { final Host host; final HostMatchKind kind; }
List<HostMatch> matchDiscovered(DiscoveredHost found,
    {required List<Host> saved, required List<KnownHostKey> trusted});
class HostRelocator {
  Stream<ScanEvent> find(Host host, {required PortProber prober,
      required HostKeyProber hostKeys, required AddressRange range});
  Future<Host> applyMove(Host host, DiscoveredHost foundAt);
}

// lib/models/discovered_host.dart  (a model, so services may import it)
class ObservedHostKey { final String keyType; final String fingerprint; }
class DiscoveredHost { address, names, openPorts: {port: banner}, hostKeys: {port: key} }

// lib/services/ssh_service.dart, on SshService
Future<ObservedHostKey?> probeHostKey(String address, int port,
    {SSHSocket? via, bool legacyAlgorithms = false, Duration timeout});
class SshUnreachableException extends SshConnectionException {}

// lib/models/host.dart
enum HostOpenAs { terminal, files, desktop }  // json "openAs", absent = terminal
final String? macAddress;                      // json "mac", "aa:bb:cc:dd:ee:ff"
final DesktopChoice? desktopChoice;            // json "desktop", the remembered answer

// lib/services/session_manager.dart
enum SessionView { terminal, files, desktop }
class DesktopBinding { final RemoteScreenOpener opener; final String? title; }
// ManagedSession.desktop: DesktopBinding?  (null when no desktop is open)
```

## Phase 0: Android local network access

This is needed with or without the scanner.

- `android/app/build.gradle.kts` sets `targetSdk = maxOf(flutter.targetSdkVersion, 36)`,
  so the app moves to API 37 the day Flutter's default does.
- From Android 17, an app targeting 37 is blocked from the local network
  unless it holds `ACCESS_LOCAL_NETWORK`, a runtime permission in the Nearby
  devices group. A blocked TCP connect times out and UDP fails with `EPERM`.
  Ordinary SSH to `192.168.x.x`, Mosh, tunnels to LAN targets, scans and
  Wake-on-LAN would all fail. Source:
  <https://developer.android.com/privacy-and-security/local-network-permission>.
  Re-read that page before coding; the details here are **to verify**.

The work:

1. Declare the permission in the manifest by its string name, so the build
   does not depend on `compileSdk` 37.
2. `LocalNetworkBridge.kt` on its own channel: `isGranted`, `request`.
   Registered in `MainActivity` beside the other bridges.
3. `local_network_access.dart`: a seam with a fake, as
   `secure_storage_backend.dart` has. On other platforms it always answers
   granted.
4. Ask at the moment of need, once, with no rationale screen first:
   - before a scan, a Wake-on-LAN packet, or a device-side tool
   - before connecting to a host whose address is private, link-local or
     ends in `.local`
5. A refusal is not fatal. Public hosts still work. A private host that
   times out while the permission is refused says why, and offers to ask
   again.
6. Privacy policy and `store/play-data-safety.md` gain the permission and
   its reason. Whether Play wants a declaration for it is **to verify**.

## Phase 1: find servers

**Entry points.** A "Find servers" action on the host list, a button in the
empty host list, and a command-palette entry.

**The screen.**
- **Source:** This device, or any connected session, read from
  `SessionManager.sessions`.
- **Range:** filled in from `local_networks.dart` (this device) or from the
  server's own interfaces (a server), and editable.
- **Ports:** 22 always, plus up to eight more as chips.
- **Results**, as they arrive, in four groups:
  - new SSH servers
  - already saved
  - moved: the key matches a saved host at another address
  - answered, but no SSH
- **Row actions:** Add host, Connect once, Open desktop. Add host opens
  `host_edit_screen.dart` with the address and port filled in, and the jump
  host too when the source was a server.

**Rules the engine enforces, not the screen.**
- A scan starts only from a person's tap. No result is kept after the
  screen closes.
- Private IPv4 ranges only: `10/8`, `172.16/12`, `192.168/16`, `169.254/16`
  and `100.64/10`. A public range is refused. The same rule applies to the
  targets of a scan made through a server.
- At most 1024 addresses and 4096 probes per scan.
- TCP connect only. The banner is read only when the server speaks first.
  No credentials are ever sent, and `probeHostKey` stops before
  authentication.
- No IPv6 sweep. A /64 cannot be swept.

**This device.** `Socket.connect` with a 600 ms timeout, 64 at a time (32 on
Android). A refusal counts as "answered": it proves a machine is there.
Dart's `NetworkInterface` gives no netmask, so each private address is
offered as its /24.

**Through a server.** `TunnelCarrier.forwardLocal(address, port)`, the call
the tunnels and remote desktop already use (`_carrierOf` in
`remote_desktop_launch.dart` shows how to get a carrier from a session).
Nothing is installed and no command runs.
- **Outstanding opens are counted until the server answers**, not until our
  timeout. SSH has no way to cancel a channel open, and `sshd` holds a file
  descriptor for each pending connect. The prober keeps at most 16 in
  flight and at most 48 unanswered, and waits when it reaches either.
  The numbers are **to verify** against a real `sshd`.
- A channel that opens after its probe gave up is closed at once.
- "Administratively prohibited" means `AllowTcpForwarding no`. The scan
  then offers `exec_port_prober.dart`: one exec using `bash` `/dev/tcp` or
  `nc -z`, and the screen says a command will run on the server.
- The server's neighbour table (`ip neigh`, else `arp -an`) and
  `/etc/hosts` are shown first, before any sweep: machines the server
  already knows, found without sending anything.
- A one-line notice before the first sweep through each server: the
  connections come from that server's address, and a monitored network may
  notice.

**Done when.**
- A /24 with one port finishes in under five seconds on Wi-Fi.
- Stop takes effect within one timeout.
- A saved host shows as saved, and a moved one as moved.
- A through-server sweep of a /24 leaves the same session's shell
  responsive throughout.

## Phase 2: find a server again

**How a server is recognised.** `probeHostKey` runs the SSH handshake as far
as the host key and stops. It shares its algorithm lists with
`SshService.connect`, so the server offers the key type it offered before.
A candidate matches a saved host when its key type and fingerprint equal a
key stored in `KnownHostsService` for that host's name and port.

**Where it is offered.**
- On a failed connect. Socket-level failures (refused, timed out, no
  route, name not found) throw the new `SshUnreachableException`, and
  `_showConnectError` in `host_list_screen.dart` gains "Find on this
  network" beside Try again and Edit host.
- In the host's menu at any time.
- In Phase 1's results, as the "moved" group.

Only for hosts with a stored key, on a private address or a name that no
longer resolves.

**Outcomes.**

| Found | What happens |
|---|---|
| Exactly one match | "Found at 192.168.1.57. The key matches the one you trusted on <date>. Update the address and connect?" |
| None | Says so. Offers a different range, and Wake-on-LAN when the host has a MAC address. |
| More than one | Lists them and asks. Cloned VMs share host keys. |

**Applying a move.**
1. `Host.copyWith(hostname: …)`, saved through `HostStore.update`.
2. The matched key is stored for the new address, replacing any other key
   stored there.
3. The old address's keys are forgotten, unless another saved host still
   uses that address and port.
4. The app connects in the ordinary way.

**Why step 2 is safe.** The scan is only a hint. The connect in step 4 runs
the full handshake, and only the machine holding the private key can
complete it. An impostor that replays the public key is found by the scan
and then fails to connect. Trust was given to the key, and the key has not
changed.

**Through a jump host.** The same code with the tunnel prober. In 1.6.0 it
is offered only when the jump host is already connected.

## Phase 3: desktops in tabs

**Today.** `openRemoteDesktop` pushes a route holding `RemoteDesktopScreen`.
The screen's state owns the link (compositor, cursor, input) and lets go of
it on pop. So one desktop at a time, and leaving it ends it.

**Change.** The same lift Phase 12 made for sessions.

- `SessionView` gains `desktop`. `ManagedSession.desktop` holds the
  `DesktopBinding` while a desktop is open.
- `RemoteDesktopScreen` splits into `RemoteDesktopPane`, which can be
  embedded, and a thin route around it for callers that still push.
- `_SessionPage` in `session_screen.dart` builds the pane in its
  `IndexedStack` beside the terminal and the file browser. Its state then
  survives a tab switch, exactly as a terminal's does.
- The four openers in `remote_desktop_launch.dart` bind to the session
  through `SessionManager` instead of pushing.
- The tab strip shows which view each session is on, so a desktop tab reads
  as one.
- In the split workspace a pane shows its session's current view, so up to
  four desktops sit side by side with no further work.

**A hidden desktop is paused.** A pane that is not on screen withholds frame
acknowledgements, so the agent stops sending, and releases every held key
and button. `FrameCompositor` acknowledges on presentation, which is how a
backgrounded app pauses today. A hidden tab in a foreground app does not
pause by itself, so the pane has to stop presenting explicitly. It keeps
its last frame, so switching back is instant. For a Mac (RFB), pausing
means not asking for updates, and resuming asks for a full one: **to
verify**.

**Keyboard.** App shortcuts that switch tabs and panes keep working inside
a desktop, as they do inside a terminal. The key bar and toolbar gain "send
Ctrl+Tab" for the remote side.

**Closing.** The toolbar's Disconnect releases the desktop and returns the
session to its terminal. Closing the tab releases the desktop first, then
the session. A kept virtual desktop is only detached.

**Memory.** Each open desktop holds one framebuffer on the GPU: about 8 MB
at 1080p, 33 MB at 4K. Measure on a phone with four open, and drop the
frame of a long-hidden tab if it matters.

**Done when.**
- Two machines' desktops are open, and switching tabs disposes nothing and
  reconnects nothing.
- A hidden desktop receives no frames.
- A key held while switching away is not left held on the remote.

## Phase 4: one click, and waking a machine

**Open as.** Each host has "Open as: Terminal, Files or Remote desktop".
Connecting opens that view, through `SessionManager.open(connection,
initialView: …)`. The host row also gets a Remote desktop action that
opens the desktop whatever the setting.

**Skipping the chooser.** `Host.desktopChoice` remembers the answer.
With no remembered answer, the probe decides:

| The probe finds | The app does |
|---|---|
| A kept virtual desktop | Reattaches to it. |
| A logged-on desktop and nothing else | Shows it. |
| A headless Linux server with a remembered setup | Starts that virtual desktop. |
| Anything else | Shows the chooser, with "Remember for this host". |

The first time on each host, the app still explains what it uploads and
asks. One click is every time after that.

**The host form must carry the new fields.** `_buildHost` in
`host_edit_screen.dart` builds a `Host` field by field, so until stream G
adds `openAs`, `macAddress` and `desktopChoice` there, saving the form
drops them. `Host.withMacAddress(null)` and `Host.withDesktopChoice(null)`
are how a field is cleared; `copyWith` cannot.

**Desktops filter.** A "Desktops" chip on the host list shows only hosts
that open as a desktop.

**Wake-on-LAN.**
- `Host.macAddress`, typed in the host form or filled by "Read from
  server" while connected.
- "Wake" in the host's menu, and on a failed connect when the host has a
  MAC address.
- The packet is a UDP broadcast on port 9 from this device. Sending it
  through another connected server on the same network is a stretch goal.

## Phase 5: a server's network

"Network" in the session menu, beside Server stats. It follows
`server_probe.dart`: one exec per refresh, sections split by markers, the
first command that works wins, and every field nullable.

| Section | Commands, in order |
|---|---|
| Interfaces, addresses, MAC | `ip -o addr` and `ip -o link`, else `ifconfig -a` |
| Default route | `ip route show default`, else `netstat -rn` |
| DNS servers | `resolvectl dns`, else `/etc/resolv.conf` |
| Listening ports | `ss -H -tulnp`, else `netstat -tulnp`, else `netstat -an` |
| Neighbours | `ip neigh show`, else `arp -an` |
| Throughput | `/proc/net/dev`, sampled while the tab is open |

Actions:
- A port listening on loopback: "Forward this port", which opens
  `tunnel_edit_screen.dart` filled in.
- A neighbour: "Check for SSH", and "Add as a host through this server".
- An interface: "Save its MAC for Wake-on-LAN".

A process name hidden from an ordinary user shows as unknown. Windows
servers are out of scope for 1.6.0.

## Phase 6: tools

A Tools tab on the network screen, with a "from this device / from this
server" switch: port check, ping, traceroute, DNS lookup, and TLS
certificate dates. The table under "What works where" says which side can
do what. From this device, ping is labelled as connect time, not ICMP.
There is no HTTP check: the app has no HTTP code and does not gain any.

## Phase 7 (optional): set up this computer to be controlled

Built only if open question 1 is answered yes. In the Linux and Windows
desktop apps, a "Let other devices control this computer" screen:

- **Check:** is an SSH server installed, running and listening, and on
  which port.
- **Turn on, one click:** Linux through `pkexec`, using the package manager
  `packageManagerFor` already detects. Windows through one elevated
  PowerShell (`Add-WindowsCapability`, start the service, a firewall rule
  for the local subnet only). The operating system's own prompt asks for
  the password. Sandboxed builds (snap, Flatpak, MSIX) show the commands to
  copy instead.
- **Pair:** a code holding this computer's address, port, user and host-key
  fingerprint. Pasted into the thin client, it adds the host with the key
  already verified, so there is no blind first-use prompt.

This is the first time the app changes its own computer's settings. It
needs its own section in the privacy policy, and it never edits
`sshd_config`.

## Security and privacy

- **The promise changes, and the policy says so.** The policy states the
  app connects only to servers you set up. "Network connections the app
  makes" in `docs/privacy-policy.md` gains: finding servers, finding a
  moved server, the tools, and Wake-on-LAN. Each is started by a tap.
- **Nothing is collected or kept.** Scan results live in memory. The
  diagnostics log records counts, never addresses.
- **A scan is not an attack tool.** Connect scans only, private ranges
  only, capped and rate-limited. No stealth scans, no fingerprinting of
  operating systems, no password attempts.
- **Trust follows the key.** A moved server is accepted only after a full
  handshake against the key already trusted.
- **Nothing runs on a server unasked.** The network panel probes when it is
  opened, not at connect.

## Testing, and the isolation rule

**The isolation rule still holds.** Nothing captures or injects into a live
desktop without explicit OK. Desktop-tab tests use the LXD VM `snaptest`
and Xvfb.

- **Unit tests, no network:**
  - ranges: parsing, the private check, the caps
  - banner parsing
  - every parser in `server_network_probe.dart` and `net_diagnostics.dart`,
    against captured real output in `test/fixtures/network/` (Ubuntu 24.04,
    Debian, Alpine with BusyBox)
  - `NetworkScan` with a fake prober: the concurrency bound, cancel, the
    caps, and the outstanding count
  - matching and relocation: one match, none, clones, and which stored
    keys are replaced or forgotten
  - the magic packet's bytes
  - `Host` JSON with the new fields, old files still loading, and the
    backup round trip
- **Loopback:** `DevicePortProber` against a `ServerSocket`: open, refused,
  a banner, and a server that never speaks.
- **A real `sshd`,** opt-in as `test/local_sshd_test.dart` is
  (`SSGO_SSHD=1`), in a new `test/network_sshd_test.dart`:
  - the tunnel prober: open, closed, and `AllowTcpForwarding no`
  - `probeHostKey` returns what `ssh-keygen -lf` prints, and the server's
    log shows no authentication attempt
  - a move end to end: the server reappears on `127.0.0.2`, is found,
    the host is updated, and the connect asks nothing
- **Widget tests:** the discover screen's states; the network screen
  against `test/fake_exec_session.dart`; a desktop surviving a tab switch,
  pausing when hidden and releasing keys; a host that opens as a desktop.
- **Devices,** in a new `store/release-checklist-1.6.md`:
  - a phone scanning its own Wi-Fi
  - the permission prompt on Android 17
  - a VM whose address is changed and then found again
  - two desktops in tabs, on a phone and on Linux
  - a machine woken from sleep

## Work breakdown

Each stream owns its files strictly. A stream that needs a change outside
them asks the lead.

| Stream | Model | Phase | Owns |
|---|---|---|---|
| A. Scan engine and host-key probe | Opus | 1 | `lib/services/network/{address_range,local_networks,port_prober,tunnel_port_prober,exec_port_prober,ssh_banner,network_scan}.dart`, `lib/models/discovered_host.dart`, the two additions to `ssh_service.dart`, their tests |
| B. Matching and relocation | Opus | 2 | `host_matcher.dart`, `host_relocator.dart`, the re-key method in `known_hosts_service.dart`, their tests |
| C. Find-servers screen | Sonnet | 1, 2 | `lib/screens/discover_screen.dart`, `lib/widgets/network/**` |
| D. Server network probe | Sonnet | 5 | `server_network_probe.dart`, `test/fixtures/network/**`, its tests |
| E. Network screen and tools | Sonnet | 5, 6 | `lib/screens/server_network_screen.dart`, `net_diagnostics.dart`, one new optional "start from these values" parameter on `tunnel_edit_screen.dart`, their tests |
| F. Desktops as a session view | Opus | 3 | `session_manager.dart`, `session_screen.dart`, `remote_desktop_screen.dart`, `remote_desktop_launch.dart`, their tests |
| G. One click and Wake-on-LAN | Sonnet | 4 | `wake_on_lan.dart`, `lib/services/desktop_choice.dart`, the host form's new fields in `lib/widgets/host_advanced_section.dart` and `host_edit_screen.dart`, their tests |
| H. Android local network | Sonnet | 0 | `LocalNetworkBridge.kt` and its registration in `MainActivity.kt`, `local_network_access.dart`, the manifest line, its tests |
| T. Words and documents | Sonnet | all | the eight translated `.arb` files, `README.md`, `ARCHITECTURE.md`, `docs/privacy-policy.md`, `store/*.md`, `CHANGELOG.md` |
| V. Review and end-to-end | Opus | all | read-only review of every stream; `test/network_sshd_test.dart`; `store/release-checklist-1.6.md` |
| Lead | | | the contracts commit, `lib/models/host.dart` and the backup payload, `lib/main.dart`, entry points in `host_list_screen.dart`, `lib/widgets/host_list_presentation.dart` and the command palette, merges, the release |

Opus has the streams where a quiet mistake is a security or data-loss bug,
or where the work is a redesign: A, B, F and the review. Sonnet has the
streams that are parsers, screens and platform glue against a fixed
contract.

**Order.**

1. **Lead:** cut `feature/network-thin-client`, commit the contracts as
   stubs and the new `Host` fields.
2. **Wave 1, together:** A, D, F, H. They share no files but the `.arb`
   ones.
3. **Wave 2, together:** B and C (both need A), E (needs D), G (needs F).
4. **Lead:** wire the entry points. F must be merged before the lead
   touches `session_screen.dart`.
5. **T, then V.** T fixes the stale "Remote desktop (1.6)" heading in
   `ARCHITECTURE.md` while it is there.

**Rules for every stream.**
- Branch `feature/net-<letter>` from the integration branch, and open a
  pull request back into it.
- Done means: `flutter analyze` is clean, `flutter test` passes, the new
  tests are named in the pull request, and nothing outside "Owns" changed.
- Strings: add each key to `app_en.arb` with a stream prefix (`netScan…`,
  `netPanel…`, `netTools…`, `rdTabs…`, `wol…`), and copy the English text
  into the other eight files so `test/l10n_arb_test.dart` passes. Stream T
  translates at the end. Streams merge one at a time, so `.arb` conflicts
  are always "keep both".

## Release 1.6.0

Agents prepare each step. A person pushes the tag and uploads to the
stores.

1. **Version.** `1.6.0+16` in `pubspec.yaml` and `lib/app_version.dart`,
   `msix_version: 1.6.0.0`, `snap/snapcraft.yaml`, `debian/changelog`.
2. **Changelog.** A `## 1.6.0` entry in `CHANGELOG.md`, in the house style.
3. **Branch.** `release/1.6.0` from the integration branch, and a pull
   request to `main`. `desktop-builds.yml` analyses, tests, and builds
   Linux and Windows for x64 and arm64, macOS, the snaps, the distro
   packages and the Flatpak.
4. **Checklist.** Work through `store/release-checklist-1.6.md` on real
   devices.
5. **Tag.** Merge, then push `v1.6.0`. `desktop-builds.yml` attaches the
   desktop packages to the GitHub Release, and `store-msix.yml` builds the
   Store packages.
6. **By hand:**
   - Play: `flutter build appbundle --release`, upload, and update the
     listing and data-safety answers from `store/`.
   - Microsoft Store: upload the MSIX artifacts in Partner Center.
   - Snap Store: upload the snaps, per `packaging/SNAP.md`.
   - PPA: per `packaging/PPA.md`.

## Not in 1.6.0

- A general port scanner, public ranges, or an IPv6 sweep.
- mDNS discovery. On Android it goes through `NsdManager`, which the
  Android page above says needs no local-network permission.
- Packet capture, firewall views, per-process bandwidth: all need root.
- A speed test over the SSH link, reachability dots on the host list, and
  port checks across many hosts.
- Windows with no display or no logged-on user, and a headless GNOME
  session (`gnome-shell --headless --virtual-monitor`) as a virtual
  desktop: both are CrossShell work.
- Scanning in the background, or finding a moved server without a tap.
