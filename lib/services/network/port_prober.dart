/// What one connection attempt to one port found.
enum PortState {
  /// The connection was accepted.
  open,

  /// A machine answered and refused. Nothing listens on the port, but
  /// something is at the address — which a sweep counts as a machine found.
  closed,

  /// Nothing came back before the timeout: no machine, or a firewall that
  /// drops rather than refuses. The two cannot be told apart.
  noAnswer,

  /// The network itself said the address cannot be reached: no route, or
  /// the host is down.
  unreachable,

  /// The far side would not try at all — a server with
  /// `AllowTcpForwarding no`. Only from a prober that connects through a
  /// server, and it describes the server, not the target: every later probe
  /// through it will say the same.
  prohibited,
}

/// The outcome of one [PortProber.probe].
class ProbeResult {
  const ProbeResult(this.state, {this.elapsed, this.banner});

  final PortState state;

  /// How long the connection took to be accepted or refused. Null when
  /// nothing answered.
  final Duration? elapsed;

  /// The first line the server sent, when one was asked for and the server
  /// spoke first — an SSH server's `SSH-2.0-OpenSSH_9.6`. Never the answer
  /// to anything this side sent: a prober sends nothing.
  final String? banner;
}

/// Something that can try a TCP connection to an address and port, from one
/// place.
///
/// The seam a scan is written against. From this device it is a socket;
/// through a connected server it is a `direct-tcpip` channel, so the server
/// makes the connection; a test's is a table of answers. A scan is given
/// one and never learns which.
///
/// A prober only ever connects, reads at most one line, and closes. It
/// sends nothing, and it never authenticates.
abstract interface class PortProber {
  /// Where the connections are made from, for the screen to say: "This
  /// device", or a host's label.
  String get vantage;

  /// How many probes may be in flight at once from here.
  int get maxConcurrency;

  /// Probes whose timeout has passed here while the far side has still not
  /// answered.
  ///
  /// Always zero for a socket, which is closed when its probe gives up.
  /// Through a server it is not: SSH has no way to cancel a channel open,
  /// so a connection the server is still attempting goes on occupying it
  /// after this side has stopped waiting. A scan holds back while this is
  /// high rather than piling more onto the server.
  int get outstanding;

  /// Tries [address]:[port] and reports what happened. Never throws for
  /// anything the network did — that is a [PortState].
  ///
  /// With [readBanner], waits briefly after connecting for the server's
  /// first line.
  Future<ProbeResult> probe(
    String address,
    int port, {
    required Duration timeout,
    bool readBanner = false,
  });
}
