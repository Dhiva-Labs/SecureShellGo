import '../../models/discovered_host.dart';
import '../../models/host.dart';
import '../host_store.dart';
import '../known_hosts_service.dart';
import 'address_range.dart';
import 'network_scan.dart';
import 'port_prober.dart';

/// Finds a saved host whose address has changed, by the host key already
/// trusted for it, and moves the saved host to where it was found.
///
/// The scan is a hint and nothing more. A machine is offered because it
/// *presents* the trusted key, which anyone who has seen that key can do.
/// What makes the move safe is the ordinary connect that follows it: the
/// full handshake, which only the holder of the private key completes.
///
/// The shape is fixed by NETWORK_PLAN.md; stream B writes the body.
class HostRelocator {
  HostRelocator({required this.hosts, required this.knownHosts});

  final HostStore hosts;
  final KnownHostsService knownHosts;

  /// Sweeps [range] on [host]'s port for machines presenting a key trusted
  /// for [host]. Each [ScanFound] is a candidate; none means it was not
  /// found, and more than one is for the person to choose between.
  Stream<ScanEvent> find(
    Host host, {
    required PortProber prober,
    required HostKeyProber hostKeys,
    required AddressRange range,
  }) =>
      throw UnimplementedError('NETWORK_PLAN.md, stream B');

  /// Points [host] at [foundAt] and carries its trusted key to the new
  /// address, forgetting the old address's keys unless another saved host
  /// still uses it. Returns the host as saved.
  Future<Host> applyMove(Host host, DiscoveredHost foundAt) =>
      throw UnimplementedError('NETWORK_PLAN.md, stream B');
}
