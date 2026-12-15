import 'package:dartssh2/dartssh2.dart';

/// What a live connection negotiated, for the "Connection security" dialog.
///
/// Read-only and built from the final hop's client: through a jump host the
/// question is about the link to the destination, not the bastion.
class ConnectionSecurity {
  const ConnectionSecurity({
    required this.kexName,
    required this.isPostQuantum,
    required this.legacyAlgorithms,
    this.hostKeyType,
    this.hostKeyFingerprint,
  });

  /// Builds from the key exchange [kex] the client completed, or null while
  /// none has (nothing to report yet).
  static ConnectionSecurity? fromKex(
    SSHKexType? kex, {
    required bool legacyAlgorithms,
    String? hostKeyType,
    String? hostKeyFingerprint,
  }) {
    if (kex == null) return null;
    return ConnectionSecurity(
      kexName: kex.name,
      isPostQuantum: kex.isPostQuantum,
      legacyAlgorithms: legacyAlgorithms,
      hostKeyType: hostKeyType,
      hostKeyFingerprint: hostKeyFingerprint,
    );
  }

  /// The negotiated key exchange, e.g. `mlkem768x25519-sha256`.
  final String kexName;

  /// Whether the key exchange resists harvest-now-decrypt-later capture.
  final bool isPostQuantum;

  /// Whether the host is set to allow legacy algorithms.
  final bool legacyAlgorithms;

  /// The verified host key's canonical type, when the connection recorded it.
  final String? hostKeyType;

  /// The verified host key's `SHA256:...` fingerprint, when recorded.
  final String? hostKeyFingerprint;
}
