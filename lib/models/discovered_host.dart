/// A host key a server presented in a handshake that was stopped before
/// anything was verified or trusted.
///
/// Deliberately not `VerifiedHostKey`: that one has been through the trust
/// store, and this one has only been seen. It says which key a machine
/// claims to have, and proves nothing until a full handshake completes
/// against it — a public key can be replayed by anyone who has read it.
class ObservedHostKey {
  const ObservedHostKey({required this.keyType, required this.fingerprint});

  /// Canonical key type — see `KnownHostKey.canonicalKeyType`.
  final String keyType;

  /// OpenSSH-style `SHA256:...` fingerprint.
  final String fingerprint;

  @override
  bool operator ==(Object other) =>
      other is ObservedHostKey &&
      other.keyType == keyType &&
      other.fingerprint == fingerprint;

  @override
  int get hashCode => Object.hash(keyType, fingerprint);

  @override
  String toString() => '$keyType $fingerprint';
}

/// One machine a scan found: an address that answered, and what was learned
/// about it.
///
/// Immutable, and replaced whole as more comes in: a scan reports the same
/// address again when another port answers or its host key has been read,
/// each time carrying everything known so far.
class DiscoveredHost {
  const DiscoveredHost({
    required this.address,
    this.names = const [],
    this.openPorts = const {},
    this.hostKeys = const {},
  });

  /// The address that was probed, as text.
  final String address;

  /// Names this address goes by, best first: reverse DNS, a neighbour
  /// table's name, an `/etc/hosts` entry. Empty when none was found.
  final List<String> names;

  /// The ports that accepted a connection, each with the first line the
  /// server sent — or null when it sent none, or was not asked.
  ///
  /// Empty for a machine that answered only by refusing: something is at
  /// the address, with nothing open that the scan asked about.
  final Map<int, String?> openPorts;

  /// The host key presented on each SSH port it was read from. Per port,
  /// because one machine can run two SSH servers with different keys — its
  /// own, and a container's.
  final Map<int, ObservedHostKey> hostKeys;

  /// The open ports whose first line says SSH.
  List<int> get sshPorts => [
        for (final entry in openPorts.entries)
          if (entry.value?.startsWith('SSH-') ?? false) entry.key,
      ];

  bool get speaksSsh => sshPorts.isNotEmpty;
}
