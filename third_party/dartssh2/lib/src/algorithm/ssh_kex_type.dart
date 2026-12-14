import 'package:dartssh2/src/ssh_algorithm.dart';
import 'package:pointycastle/export.dart';

class SSHKexType extends SSHAlgorithm {
  /// Post-quantum hybrid of ML-KEM-768 and X25519
  /// (draft-ietf-sshm-mlkem-hybrid-kex), OpenSSH's default since 10.0. Its
  /// shared secret is encoded as a string rather than an mpint. Client side
  /// only. (SecureShell Go.)
  static const mlkem768x25519 = SSHKexType._(
    name: 'mlkem768x25519-sha256',
    digestFactory: digestSha256,
    isPostQuantum: true,
  );

  /// Post-quantum hybrid of Streamlined NTRU Prime sntrup761 and X25519
  /// (OpenSSH's kexsntrup761x25519.c), under the IANA name OpenSSH accepts
  /// since 9.9. SHA-512; the shared secret is encoded as a string. Client
  /// side only. (SecureShell Go.)
  static const sntrup761x25519 = SSHKexType._(
    name: 'sntrup761x25519-sha512',
    digestFactory: digestSha512,
    isPostQuantum: true,
  );

  /// The same exchange as [sntrup761x25519] under OpenSSH's vendor name, the
  /// only one OpenSSH 8.5 to 9.8 offer (their default from 9.0).
  /// (SecureShell Go.)
  static const sntrup761x25519OpenSSH = SSHKexType._(
    name: 'sntrup761x25519-sha512@openssh.com',
    digestFactory: digestSha512,
    isPostQuantum: true,
  );

  static const x25519 = SSHKexType._(
    name: 'curve25519-sha256@libssh.org',
    digestFactory: digestSha256,
  );

  /// RFC 8731 name for the same algorithm as [x25519]. Servers hardened to a
  /// single kex commonly offer only this spelling, and OpenSSH matches names
  /// literally — without it the handshake dies with "no matching key exchange
  /// method found".
  static const x25519Rfc = SSHKexType._(
    name: 'curve25519-sha256',
    digestFactory: digestSha256,
  );

  static const nistp256 = SSHKexType._(
    name: 'ecdh-sha2-nistp256',
    digestFactory: digestSha256,
  );

  static const nistp384 = SSHKexType._(
    name: 'ecdh-sha2-nistp384',
    digestFactory: digestSha384,
  );

  static const nistp521 = SSHKexType._(
    name: 'ecdh-sha2-nistp521',
    digestFactory: digestSha512,
  );

  static const dhGexSha256 = SSHKexType._(
    name: 'diffie-hellman-group-exchange-sha256',
    digestFactory: digestSha256,
    isGroupExchange: true,
  );

  static const dhGexSha1 = SSHKexType._(
    name: 'diffie-hellman-group-exchange-sha1',
    digestFactory: digestSha1,
    isGroupExchange: true,
  );

  static const dh14Sha1 = SSHKexType._(
    name: 'diffie-hellman-group14-sha1',
    digestFactory: digestSha1,
  );

  static const dh14Sha256 = SSHKexType._(
    name: 'diffie-hellman-group14-sha256',
    digestFactory: digestSha256,
  );

  static const dh1Sha1 = SSHKexType._(
    name: 'diffie-hellman-group1-sha1',
    digestFactory: digestSha1,
  );

  const SSHKexType._({
    required this.name,
    required this.digestFactory,
    this.isGroupExchange = false,
    this.isPostQuantum = false,
  });

  /// The name of the algorithm. For example, `"ecdh-sha2-nistp256"`.
  @override
  final String name;

  final Digest Function() digestFactory;

  final bool isGroupExchange;

  /// Whether the exchange resists a quantum adversary recording the session
  /// today (a "harvest now, decrypt later" attack). (SecureShell Go.)
  final bool isPostQuantum;

  Digest createDigest() => digestFactory();
}

Digest digestSha1() => SHA1Digest();
Digest digestSha256() => SHA256Digest();
Digest digestSha384() => SHA384Digest();
Digest digestSha512() => SHA512Digest();
