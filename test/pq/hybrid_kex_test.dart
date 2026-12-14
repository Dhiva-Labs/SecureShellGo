// mlkem768x25519-sha256 in the vendored dartssh2 (third_party/dartssh2):
// the shared secret K, its string encoding, the default algorithm order,
// and a connection aborting on a malformed server reply. Live interop with
// OpenSSH is in interop_test.dart.

// ignore_for_file: implementation_imports

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/kex/kex_mlkem768x25519.dart';
import 'package:dartssh2/src/kex/kex_x25519.dart';
import 'package:dartssh2/src/kex/mlkem768.dart';
import 'package:dartssh2/src/ssh_kex_utils.dart';
import 'package:dartssh2/src/ssh_message.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pinenacl/tweetnacl.dart';
import 'package:pointycastle/export.dart';

/// A fixed 32-byte value per [tag]: SHA-256 of the tag's decimal digits.
Uint8List _seed(int tag) => _sha256([Uint8List.fromList('$tag'.codeUnits)]);

Uint8List _sha256(List<Uint8List> parts) {
  final d = SHA256Digest();
  for (final p in parts) {
    d.update(p, 0, p.length);
  }
  final out = Uint8List(32);
  d.doFinal(out, 0);
  return out;
}

Uint8List _x25519(Uint8List scalar, Uint8List point) {
  final out = Uint8List(32);
  TweetNaCl.crypto_scalarmult(out, scalar, point);
  return out;
}

Uint8List _x25519Base(Uint8List scalar) {
  final out = Uint8List(32);
  TweetNaCl.crypto_scalarmult_base(out, scalar);
  return out;
}

/// A fixed client exchange: ML-KEM key pair from fixed seeds and a fixed
/// X25519 private key.
SSHKexMlKem768X25519 _fixedClient() => SSHKexMlKem768X25519.fromParts(
  MlKem768.keyGenInternal(_seed(1), _seed(2)),
  SSHKexX25519.fromPrivateKey(_seed(3)),
);

void main() {
  group('SSHKexType.mlkem768x25519', () {
    test('has the OpenSSH name, SHA-256 and the post-quantum flag', () {
      expect(SSHKexType.mlkem768x25519.name, 'mlkem768x25519-sha256');
      expect(SSHKexType.mlkem768x25519.createDigest(), isA<SHA256Digest>());
      expect(SSHKexType.mlkem768x25519.isPostQuantum, isTrue);
      expect(SSHKexType.x25519Rfc.isPostQuantum, isFalse);
    });

    test('is first in the default kex list, classic ones unchanged after', () {
      const defaults = SSHAlgorithms();
      expect(defaults.kex.first, SSHKexType.mlkem768x25519);
      expect(defaults.kex.skip(1).toList(), [
        SSHKexType.x25519Rfc,
        SSHKexType.x25519,
        SSHKexType.nistp521,
        SSHKexType.nistp384,
        SSHKexType.nistp256,
        SSHKexType.dhGexSha256,
        SSHKexType.dh14Sha256,
      ]);
    });
  });

  group('SSHKexMlKem768X25519', () {
    test('C_INIT is ek || X25519 public key, 1216 bytes', () {
      final pair = MlKem768.keyGenInternal(_seed(1), _seed(2));
      final kex = _fixedClient();
      expect(kex.clientInit, hasLength(1216));
      expect(kex.clientInit.sublist(0, 1184), pair.ek);
      expect(kex.clientInit.sublist(1184), _x25519Base(_seed(3)));
    });

    test('K = SHA-256(ML-KEM secret || raw 32-byte X25519 secret), '
        'including an X25519 secret with a leading zero byte', () {
      final kex = _fixedClient();
      final ek = kex.clientInit.sublist(0, 1184);
      final clientX = kex.clientInit.sublist(1184);

      // Find a server X25519 key whose shared secret starts with 0x00: the
      // case an mpint encoding would shorten, about 1 handshake in 256.
      late Uint8List serverPriv;
      late Uint8List rawX;
      for (var tag = 100; tag < 100000; tag++) {
        serverPriv = _seed(tag);
        rawX = _x25519(serverPriv, clientX);
        if (rawX[0] == 0) break;
      }
      expect(rawX[0], 0, reason: 'no leading-zero secret found');

      final (mlkemSecret, ct) = MlKem768.encapsulateInternal(ek, _seed(9));
      final reply = Uint8List.fromList([...ct, ..._x25519Base(serverPriv)]);

      final k = kex.computeSharedSecret(reply);
      expect(k, _sha256([mlkemSecret, rawX]));
      expect(k, hasLength(32));
    });

    test('rejects a 1119-byte S_REPLY', () {
      expect(
        () => _fixedClient().computeSharedSecret(Uint8List(1119)),
        throwsA(
          isA<SSHHandshakeError>().having(
            (e) => e.message,
            'message',
            contains('1119 bytes, expected 1120'),
          ),
        ),
      );
    });

    test('rejects a 1121-byte S_REPLY', () {
      expect(
        () => _fixedClient().computeSharedSecret(Uint8List(1121)),
        throwsA(
          isA<SSHHandshakeError>().having(
            (e) => e.message,
            'message',
            contains('1121 bytes, expected 1120'),
          ),
        ),
      );
    });

    test('rejects an all-zero X25519 shared secret', () {
      // The zero point is of small order: any scalar maps it to zero.
      final reply = Uint8List(1120)..fillRange(0, 1088, 0x5a);
      expect(
        () => _fixedClient().computeSharedSecret(reply),
        throwsA(
          isA<SSHHandshakeError>().having(
            (e) => e.message,
            'message',
            contains('all-zero'),
          ),
        ),
      );
    });
  });

  group('shared secret encoding', () {
    final k = Uint8List.fromList(List.generate(32, (i) => i == 0 ? 0 : 0x80));
    final h = Uint8List.fromList(List.generate(32, (i) => i));

    Uint8List hashOf(Uint8List bytes) => _sha256([bytes]);

    test('exchange hash takes K as a string for the hybrid exchange', () {
      final writer = SSHMessageWriter()
        ..writeUtf8('V_C')
        ..writeUtf8('V_S')
        ..writeString(Uint8List.fromList([1]))
        ..writeString(Uint8List.fromList([2]))
        ..writeString(Uint8List.fromList([3]))
        ..writeString(Uint8List.fromList([4]))
        ..writeString(Uint8List.fromList([5]))
        ..writeString(k);
      final got = SSHKexUtils.computeExchangeHash(
        digest: SHA256Digest(),
        clientVersion: 'V_C',
        serverVersion: 'V_S',
        clientKexInit: Uint8List.fromList([1]),
        serverKexInit: Uint8List.fromList([2]),
        hostKey: Uint8List.fromList([3]),
        clientPublicKey: Uint8List.fromList([4]),
        serverPublicKey: Uint8List.fromList([5]),
        sharedSecretString: k,
      );
      expect(got, hashOf(writer.takeBytes()));
    });

    test('classic exchanges still take K as an mpint', () {
      final secret = BigInt.parse('00ff' * 16, radix: 16);
      final writer = SSHMessageWriter()
        ..writeUtf8('V_C')
        ..writeUtf8('V_S')
        ..writeString(Uint8List.fromList([1]))
        ..writeString(Uint8List.fromList([2]))
        ..writeString(Uint8List.fromList([3]))
        ..writeString(Uint8List.fromList([4]))
        ..writeString(Uint8List.fromList([5]))
        ..writeMpint(secret);
      final got = SSHKexUtils.computeExchangeHash(
        digest: SHA256Digest(),
        clientVersion: 'V_C',
        serverVersion: 'V_S',
        clientKexInit: Uint8List.fromList([1]),
        serverKexInit: Uint8List.fromList([2]),
        hostKey: Uint8List.fromList([3]),
        clientPublicKey: Uint8List.fromList([4]),
        serverPublicKey: Uint8List.fromList([5]),
        sharedSecret: secret,
      );
      expect(got, hashOf(writer.takeBytes()));
    });

    test('key derivation takes K as a string (RFC 4253 §7.2)', () {
      final sessionId = Uint8List.fromList(List.filled(32, 7));
      final first =
          (SSHMessageWriter()
                ..writeString(k)
                ..writeBytes(h)
                ..writeUint8('C'.codeUnitAt(0))
                ..writeBytes(sessionId))
              .takeBytes();
      final k1 = hashOf(first);
      final second =
          (SSHMessageWriter()
                ..writeString(k)
                ..writeBytes(h)
                ..writeBytes(k1))
              .takeBytes();
      final expected = Uint8List.fromList([...k1, ...hashOf(second)]);
      final got = SSHKexUtils.deriveKey(
        digest: SHA256Digest(),
        sharedSecretString: k,
        exchangeHash: h,
        keyType: SSHDeriveKeyType.clientKey,
        sessionId: sessionId,
        keySize: 48,
      );
      expect(got, expected.sublist(0, 48));
    });

    test('exactly one encoding must be given', () {
      expect(
        () => SSHKexUtils.deriveKey(
          digest: SHA256Digest(),
          exchangeHash: h,
          keyType: SSHDeriveKeyType.clientKey,
          sessionId: h,
          keySize: 32,
        ),
        throwsArgumentError,
      );
      expect(
        () => SSHKexUtils.deriveKey(
          digest: SHA256Digest(),
          sharedSecret: BigInt.one,
          sharedSecretString: k,
          exchangeHash: h,
          keyType: SSHDeriveKeyType.clientKey,
          sessionId: h,
          keySize: 32,
        ),
        throwsArgumentError,
      );
    });
  });

  group('connection aborts on a malformed hybrid reply', () {
    Future<void> expectAbort(Uint8List sReply, String messagePart) async {
      final server = _FakeHybridServer(sReply);
      final client = SSHClient(
        server.clientSocket,
        username: 'nobody',
        // Never reached; the exchange must fail before host key checks.
        onVerifyHostKey: (_, _) => fail('host key reached'),
      );

      Object? error;
      try {
        await client.authenticated.timeout(const Duration(seconds: 20));
      } catch (e) {
        error = e;
      }
      expect(error, isA<SSHAuthAbortError>());
      final reason = (error as SSHAuthAbortError).reason;
      expect(reason, isA<SSHHandshakeError>());
      expect((reason as SSHHandshakeError).message, contains(messagePart));
      expect(client.isClosed, isTrue);
      expect(client.negotiatedKex, isNull);
      expect(server.clientInitLength, 1216);
      await server.close();
    }

    test('S_REPLY of 1119 bytes', () async {
      await expectAbort(Uint8List(1119), 'server reply is 1119 bytes');
    });

    test('S_REPLY of 1121 bytes', () async {
      await expectAbort(Uint8List(1121), 'server reply is 1121 bytes');
    });

    test('all-zero X25519 shared secret', () async {
      final reply = Uint8List(1120)..fillRange(0, 1088, 0x5a);
      await expectAbort(reply, 'shared secret is all-zero');
    });
  });
}

/// Just enough of an SSH server to offer only mlkem768x25519-sha256, read the
/// client's C_INIT and answer with a chosen S_REPLY.
class _FakeHybridServer {
  _FakeHybridServer(this.sReply) {
    _fromClient.stream.listen(_onData);
    _send(utf8.encode('SSH-2.0-FakeHybrid_1.0\r\n'));
    _sendPacket(_kexInit());
  }

  final Uint8List sReply;
  final _toClient = StreamController<Uint8List>();
  final _fromClient = StreamController<List<int>>();
  final _buffer = BytesBuilder();
  var _versionRead = false;
  int? clientInitLength;

  late final SSHSocket clientSocket = _MemorySocket(this);

  void _send(List<int> bytes) {
    if (!_toClient.isClosed) _toClient.add(Uint8List.fromList(bytes));
  }

  void _sendPacket(Uint8List payload) {
    var padding = 8 - ((5 + payload.length) % 8);
    if (padding < 4) padding += 8;
    final w = SSHMessageWriter()
      ..writeUint32(1 + payload.length + padding)
      ..writeUint8(padding)
      ..writeBytes(payload)
      ..writeBytes(Uint8List(padding));
    _send(w.takeBytes());
  }

  Uint8List _kexInit() {
    return (SSHMessageWriter()
          ..writeUint8(20)
          ..writeBytes(Uint8List(16))
          ..writeNameList(['mlkem768x25519-sha256'])
          ..writeNameList(['ssh-ed25519'])
          ..writeNameList(['aes128-ctr'])
          ..writeNameList(['aes128-ctr'])
          ..writeNameList(['hmac-sha2-256'])
          ..writeNameList(['hmac-sha2-256'])
          ..writeNameList(['none'])
          ..writeNameList(['none'])
          ..writeNameList([])
          ..writeNameList([])
          ..writeBool(false)
          ..writeUint32(0))
        .takeBytes();
  }

  void _onData(List<int> data) {
    _buffer.add(data);
    var bytes = _buffer.takeBytes();
    if (!_versionRead) {
      final nl = bytes.indexOf(10);
      if (nl < 0) {
        _buffer.add(bytes);
        return;
      }
      _versionRead = true;
      bytes = bytes.sublist(nl + 1);
    }
    while (bytes.length >= 4) {
      final len = ByteData.sublistView(bytes).getUint32(0);
      if (bytes.length < 4 + len) break;
      final padding = bytes[4];
      final payload = bytes.sublist(5, 4 + len - padding);
      bytes = bytes.sublist(4 + len);
      _onPacket(payload);
    }
    _buffer.add(bytes);
  }

  void _onPacket(Uint8List payload) {
    if (payload[0] != 30) return;
    final reader = SSHMessageReader(payload)..skip(1);
    clientInitLength = reader.readString().length;
    final reply = SSHMessageWriter()
      ..writeUint8(31)
      ..writeString(utf8.encode('not a host key'))
      ..writeString(sReply)
      ..writeString(utf8.encode('not a signature'));
    _sendPacket(reply.takeBytes());
  }

  Future<void> close() async {
    await _toClient.close();
    await _fromClient.close();
  }
}

class _MemorySocket implements SSHSocket {
  _MemorySocket(this._server);

  final _FakeHybridServer _server;
  final _done = Completer<void>();

  @override
  Stream<Uint8List> get stream => _server._toClient.stream;

  @override
  StreamSink<List<int>> get sink => _server._fromClient.sink;

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> close() async {
    if (!_done.isCompleted) _done.complete();
  }

  @override
  void destroy() {
    if (!_done.isCompleted) _done.complete();
  }

  @override
  Future<void> flush() async {}
}
