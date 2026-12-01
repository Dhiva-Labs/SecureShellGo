import '../../models/discovered_host.dart';
import 'address_range.dart';
import 'port_prober.dart';

/// Something a running scan has to say.
sealed class ScanEvent {
  const ScanEvent();
}

/// How far the sweep has got, in probes.
final class ScanProgress extends ScanEvent {
  const ScanProgress({required this.done, required this.total});

  final int done;
  final int total;
}

/// A machine answered, or more was learned about one already reported.
///
/// Sent again for the same address as further ports and its host key come
/// in, each time carrying everything known so far — so a listener keeps the
/// latest one per [DiscoveredHost.address] and never has to merge.
final class ScanFound extends ScanEvent {
  const ScanFound(this.host);

  final DiscoveredHost host;
}

/// The sweep is over: it ran to the end, was cancelled, or could not go on.
/// Always the last event.
final class ScanFinished extends ScanEvent {
  const ScanFinished({
    required this.probes,
    required this.cancelled,
    this.prohibited = false,
  });

  /// How many probes were actually made.
  final int probes;

  final bool cancelled;

  /// The far side refused to make connections at all
  /// ([PortState.prohibited]), so the sweep stopped at the first probe
  /// rather than collecting the same refusal a thousand times.
  final bool prohibited;
}

/// What to scan.
class ScanRequest {
  const ScanRequest({
    required this.range,
    this.ports = const [22],
    this.readHostKeys = false,
  });

  /// The most probes (addresses × ports) one scan may make.
  static const int maxProbes = 4096;

  final AddressRange range;
  final List<int> ports;

  /// Whether to read the host key of each SSH server found, which costs a
  /// second connection to it. Needs [NetworkScan.hostKeys].
  final bool readHostKeys;
}

/// Reads the host key the server at an address presents, without trusting
/// it or signing in, or null when it could not be read. Bound to a vantage
/// by whoever builds it, like the [PortProber] it is paired with — see
/// `SshService.probeHostKey`.
typedef HostKeyProber = Future<ObservedHostKey?> Function(
  String address,
  int port,
);

/// One sweep: every address of a range, on every port asked for, through
/// one [PortProber].
///
/// The rules of NETWORK_PLAN.md are enforced here and not left to the
/// screen: a range that is not private or is too large is refused, at most
/// [PortProber.maxConcurrency] probes are in flight, and the sweep holds
/// back while [PortProber.outstanding] is high.
///
/// The shape is fixed by NETWORK_PLAN.md; stream A writes the body.
class NetworkScan {
  NetworkScan(this.prober, {this.hostKeys});

  final PortProber prober;
  final HostKeyProber? hostKeys;

  /// Starts the sweep. A single-subscription stream that ends after its
  /// [ScanFinished]; a request the rules refuse is an error on the stream.
  Stream<ScanEvent> run(ScanRequest request) =>
      throw UnimplementedError('NETWORK_PLAN.md, stream A');

  /// Stops making new probes. The stream still ends with a [ScanFinished],
  /// within one probe timeout.
  void cancel() => throw UnimplementedError('NETWORK_PLAN.md, stream A');
}
