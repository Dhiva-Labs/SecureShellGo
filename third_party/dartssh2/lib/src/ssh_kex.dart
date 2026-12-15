import 'dart:typed_data';

/// Interface for a class that implements key exchange logic.
abstract class SSHKex {}

/// Interface for a class that implements ECDH key exchange.
abstract class SSHKexECDH implements SSHKex {
  /// Public key computed from the private key.
  Uint8List get publicKey;

  BigInt computeSecret(Uint8List remotePublicKey);
}

/// Interface for a post-quantum hybrid key exchange (a KEM combined with
/// X25519) whose single-string messages reuse the ECDH_INIT / ECDH_REPLY
/// numbers, and whose shared secret K is an SSH `string`, not an `mpint`.
/// (SecureShell Go.)
abstract class SSHKexHybrid implements SSHKex {
  /// C_INIT, the client's public value (Q_C in the exchange hash).
  Uint8List get clientInit;

  /// K from the server's S_REPLY, to be encoded as an SSH string. Throws
  /// `SSHHandshakeError` on a malformed reply.
  Uint8List computeSharedSecret(Uint8List serverReply);
}
