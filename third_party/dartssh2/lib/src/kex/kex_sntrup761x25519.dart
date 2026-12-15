// sntrup761x25519-sha512 (and its older name
// sntrup761x25519-sha512@openssh.com): hybrid Streamlined NTRU Prime 761 +
// X25519 key exchange, as in OpenSSH's kexsntrup761x25519.c (offered since
// OpenSSH 8.5, its default from 9.0 to 9.8; the bare name since 9.9). Client
// side only. Added for SecureShell Go; see README.SSGO.md.

import 'dart:typed_data';

import 'package:dartssh2/src/kex/kex_x25519.dart';
import 'package:dartssh2/src/kex/sntrup761.dart';
import 'package:dartssh2/src/ssh_errors.dart';
import 'package:dartssh2/src/ssh_kex.dart';
import 'package:meta/meta.dart';
import 'package:pointycastle/export.dart';

/// The client half of sntrup761x25519-sha512.
///
/// The client sends C_INIT = sntrup761 public key || X25519 public key in
/// SSH_MSG_KEX_ECDH_INIT (30). The server answers with S_REPLY = sntrup761
/// ciphertext || X25519 public key in SSH_MSG_KEX_ECDH_REPLY (31), and both
/// sides take
///
///     K = SHA-512(sntrup761 shared secret || X25519 shared secret)
///
/// (64 bytes), which enters the exchange hash and the key derivation, both
/// SHA-512, as an SSH `string`, not an `mpint`.
class SSHKexSntrup761X25519 implements SSHKexHybrid {
  /// Length of C_INIT: sntrup761 public key plus X25519 key.
  static const clientInitLength = Sntrup761.publicKeyLength + 32; // 1190

  /// Length of S_REPLY: sntrup761 ciphertext plus X25519 key.
  static const serverReplyLength = Sntrup761.ciphertextLength + 32; // 1071

  final Sntrup761KeyPair _sntrup;

  final SSHKexX25519 _x25519;

  /// The negotiated name, for error messages.
  final String name;

  @override
  final Uint8List clientInit;

  /// A fresh exchange: new sntrup761 and X25519 key pairs from the secure
  /// random source.
  factory SSHKexSntrup761X25519({
    String name = 'sntrup761x25519-sha512',
  }) =>
      SSHKexSntrup761X25519.fromParts(
        Sntrup761.generateKeyPair(),
        SSHKexX25519(),
        name: name,
      );

  /// An exchange from given key pairs, for reproducible tests.
  @visibleForTesting
  SSHKexSntrup761X25519.fromParts(
    this._sntrup,
    this._x25519, {
    this.name = 'sntrup761x25519-sha512',
  }) : clientInit = Uint8List(clientInitLength)
          ..setRange(0, Sntrup761.publicKeyLength, _sntrup.publicKey)
          ..setRange(
              Sntrup761.publicKeyLength, clientInitLength, _x25519.publicKey);

  /// The 64-byte shared secret K from the server's S_REPLY ([serverReply]),
  /// to be encoded as an SSH string.
  ///
  /// Throws [SSHHandshakeError] if S_REPLY is not exactly
  /// [serverReplyLength] bytes or the X25519 half yields the all-zero
  /// secret. A ciphertext that fails sntrup761's re-encryption check does
  /// not throw: it yields an unrelated secret (implicit rejection), and the
  /// host key signature over the exchange hash then fails.
  @override
  Uint8List computeSharedSecret(Uint8List serverReply) {
    if (serverReply.length != serverReplyLength) {
      throw SSHHandshakeError(
        'Invalid $name exchange: server reply is '
        '${serverReply.length} bytes, expected $serverReplyLength',
      );
    }
    final ciphertext =
        Uint8List.sublistView(serverReply, 0, Sntrup761.ciphertextLength);
    final serverX25519 =
        Uint8List.sublistView(serverReply, Sntrup761.ciphertextLength);

    final x25519Secret = _x25519.computeSecretBytes(serverX25519);
    final kemSecret = Sntrup761.decapsulate(_sntrup.secretKey, ciphertext);

    final digest = SHA512Digest()
      ..update(kemSecret, 0, kemSecret.length)
      ..update(x25519Secret, 0, x25519Secret.length);
    final out = Uint8List(digest.digestSize);
    digest.doFinal(out, 0);
    return out;
  }
}
