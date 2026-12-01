import '../../models/discovered_host.dart';
import '../../models/host.dart';
import '../../models/known_host.dart';

/// How a machine a scan found relates to a host that is already saved.
enum HostMatchKind {
  /// It is at the saved host's own address and port.
  sameAddress,

  /// It presents a key trusted for the saved host, from a different
  /// address: the saved host has moved.
  movedSameKey,
}

/// One saved host that a discovered machine corresponds to.
class HostMatch {
  const HostMatch(this.host, this.kind);

  final Host host;
  final HostMatchKind kind;
}

/// Every saved host [found] corresponds to. Empty for a machine the app has
/// never seen.
///
/// More than one is ordinary and not an error: two saved hosts can point at
/// one machine, and cloned VMs share host keys.
///
/// The shape is fixed by NETWORK_PLAN.md; stream B writes the body.
List<HostMatch> matchDiscovered(
  DiscoveredHost found, {
  required List<Host> saved,
  required List<KnownHostKey> trusted,
}) =>
    throw UnimplementedError('NETWORK_PLAN.md, stream B');
