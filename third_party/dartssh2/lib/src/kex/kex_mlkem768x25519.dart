// mlkem768x25519-sha256: hybrid ML-KEM-768 + X25519 key exchange
// (draft-ietf-sshm-mlkem-hybrid-kex; OpenSSH's default since 10.0). Client
// side only. Added for SecureShell Go; see README.SSGO.md.

import 'dart:typed_data';

import 'package:dartssh2/src/kex/kex_x25519.dart';
import 'package:dartssh2/src/kex/mlkem768.dart';
import 'package:dartssh2/src/ssh_errors.dart';
import 'package:dartssh2/src/ssh_kex.dart';
import 'package:meta/meta.dart';
import 'package:pointycastle/export.dart';

/// The client half of mlkem768x25519-sha256.
///
/// The client sends C_INIT = ek || X25519 public key in
/// SSH_MSG_KEX_HYBRID_INIT (the ECDH_INIT number, 30). The server answers
/// with S_REPLY = ML-KEM ciphertext || X25519 public key in
/// SSH_MSG_KEX_HYBRID_REPLY (31), and both sides take
///
///     K = SHA-256(ML-KEM shared secret || X25519 shared secret)
///
/// which, unlike every classic exchange, enters the exchange hash and the
/// key derivation as an SSH `string`, not an `mpint`.
///
/// Deliberately not an [SSHKexECDH]: that path encodes the secret as an
/// mpint.
class SSHKexMlKem768X25519 implements SSHKexHybrid {
  /// Length of C_INIT: ML-KEM-768 encapsulation key plus X25519 key.
  static const clientInitLength = MlKem768.encapsulationKeyLength + 32;

  /// Length of S_REPLY: ML-KEM-768 ciphertext plus X25519 key.
  static const serverReplyLength = MlKem768.ciphertextLength + 32;

  final MlKem768KeyPair _mlkem;

  final SSHKexX25519 _x25519;

  /// C_INIT, the client's public value (Q_C in the exchange hash).
  @override
  final Uint8List clientInit;

  factory SSHKexMlKem768X25519() => SSHKexMlKem768X25519.fromParts(
      MlKem768.generateKeyPair(), SSHKexX25519());

  /// An exchange from given key pairs, for reproducible tests.
  @visibleForTesting
  SSHKexMlKem768X25519.fromParts(this._mlkem, this._x25519)
      : clientInit = Uint8List(clientInitLength)
          ..setRange(0, MlKem768.encapsulationKeyLength, _mlkem.ek)
          ..setRange(MlKem768.encapsulationKeyLength, clientInitLength,
              _x25519.publicKey);

  /// The 32-byte shared secret K from the server's S_REPLY ([serverReply]),
  /// to be encoded as an SSH string.
  ///
  /// Throws [SSHHandshakeError] if S_REPLY is not exactly
  /// [serverReplyLength] bytes or the X25519 half yields the all-zero
  /// secret.
  @override
  Uint8List computeSharedSecret(Uint8List serverReply) {
    if (serverReply.length != serverReplyLength) {
      throw SSHHandshakeError(
        'Invalid mlkem768x25519-sha256 exchange: server reply is '
        '${serverReply.length} bytes, expected $serverReplyLength',
      );
    }
    final ciphertext =
        Uint8List.sublistView(serverReply, 0, MlKem768.ciphertextLength);
    final serverX25519 =
        Uint8List.sublistView(serverReply, MlKem768.ciphertextLength);

    final x25519Secret = _x25519.computeSecretBytes(serverX25519);
    final mlkemSecret = MlKem768.decapsulate(_mlkem.dk, ciphertext);

    final digest = SHA256Digest()
      ..update(mlkemSecret, 0, mlkemSecret.length)
      ..update(x25519Secret, 0, x25519Secret.length);
    final out = Uint8List(digest.digestSize);
    digest.doFinal(out, 0);
    return out;
  }
}
