// Live interop of the vendored dartssh2's mlkem768x25519-sha256 against
// OpenSSH. Skipped unless SSGO_PQ_INTEROP=1, with the servers of
// tool/pq_interop/start.sh running:
//
//   SSGO_PQ_STATE=/tmp/ssgo-pq-interop tool/pq_interop/start.sh
//   SSGO_PQ_INTEROP=1 SSGO_PQ_STATE=/tmp/ssgo-pq-interop \
//       flutter test test/pq/interop_test.dart
//   SSGO_PQ_STATE=/tmp/ssgo-pq-interop tool/pq_interop/stop.sh
//
// Optional: SSGO_PQ_KEY (private key, default the demo key under
// ~/ssgo-demo), SSGO_PQ_RUNS (sequential handshakes, default 300).

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';

final _env = Platform.environment;
final _enabled = _env['SSGO_PQ_INTEROP'] == '1';
final _state = _env['SSGO_PQ_STATE'] ?? '/tmp/ssgo-pq-interop';
final _keyPath =
    _env['SSGO_PQ_KEY'] ?? '${_env['HOME']}/ssgo-demo/servers/keys/demo-key';
final _runs = int.tryParse(_env['SSGO_PQ_RUNS'] ?? '') ?? 300;
final _user = _env['USER'] ?? 'nobody';

const _mlkemPort = 22331;
const _curvePort = 22332;
const _rekeyPort = 22333;

File _log(int port) => File('$_state/sshd_$port.log');

/// Lines of [port]'s sshd log matching [pattern], from byte [from] on.
int _countLog(int port, Pattern pattern, {int from = 0}) {
  final bytes = _log(port).readAsBytesSync();
  final text = String.fromCharCodes(bytes.sublist(min(from, bytes.length)));
  return pattern.allMatches(text).length;
}

int _logSize(int port) => _log(port).lengthSync();

Future<SSHClient> _connect(
  int port, {
  void Function(String?)? printDebug,
}) async {
  final socket = await SSHSocket.connect(
    '127.0.0.1',
    port,
    timeout: const Duration(seconds: 10),
  );
  return SSHClient(
    socket,
    username: _user,
    identities: SSHKeyPair.fromPem(File(_keyPath).readAsStringSync()),
    printDebug: printDebug,
    handshakeTimeout: const Duration(seconds: 15),
  );
}

void main() {
  final skip = _enabled ? false : 'set SSGO_PQ_INTEROP=1 to run';

  test(
    'a+b) $_runs sequential connect, auth and exec against '
    'mlkem768x25519-sha256-only sshd',
    () async {
      final logFrom = _logSize(_mlkemPort);
      final failures = <String>[];
      var ok = 0;
      final sw = Stopwatch()..start();
      for (var i = 0; i < _runs; i++) {
        SSHClient? client;
        try {
          client = await _connect(_mlkemPort);
          final out = await client.run('echo ok');
          if (String.fromCharCodes(out).trim() != 'ok') {
            throw StateError('unexpected output ${String.fromCharCodes(out)}');
          }
          if (client.negotiatedKex != SSHKexType.mlkem768x25519) {
            throw StateError('negotiated ${client.negotiatedKex}');
          }
          ok++;
        } catch (e) {
          failures.add('run $i: $e');
        } finally {
          client?.close();
          await client?.done.catchError((_) {});
        }
      }
      sw.stop();
      // ignore: avoid_print
      print(
        '22331: $ok/$_runs ok in ${sw.elapsedMilliseconds} ms'
        '${failures.isEmpty ? '' : '\n${failures.take(10).join('\n')}'}',
      );
      expect(failures, isEmpty);
      expect(ok, _runs);

      // b) The server agrees: one mlkem768x25519-sha256 exchange and one
      // accepted login per connection, and no exchange with anything else.
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final kexLines = _countLog(
        _mlkemPort,
        'kex: algorithm: mlkem768x25519-sha256',
        from: logFrom,
      );
      final otherKex = _countLog(
        _mlkemPort,
        RegExp(r'kex: algorithm: (?!mlkem768x25519-sha256)'),
        from: logFrom,
      );
      final accepted = _countLog(
        _mlkemPort,
        'Accepted publickey',
        from: logFrom,
      );
      // ignore: avoid_print
      print(
        '22331 log: $kexLines mlkem kex lines, $otherKex other, '
        '$accepted accepted logins',
      );
      expect(kexLines, _runs);
      expect(otherKex, 0);
      expect(accepted, _runs);
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 30)),
  );

  test(
    'c) curve25519-sha256-only sshd still connects with curve25519',
    () async {
      final logFrom = _logSize(_curvePort);
      for (var i = 0; i < 20; i++) {
        final client = await _connect(_curvePort);
        expect(String.fromCharCodes(await client.run('echo ok')).trim(), 'ok');
        expect(client.negotiatedKex, SSHKexType.x25519Rfc);
        expect(client.negotiatedKex!.isPostQuantum, isFalse);
        client.close();
        await client.done.catchError((_) {});
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(
        _countLog(
          _curvePort,
          'kex: algorithm: curve25519-sha256',
          from: logFrom,
        ),
        20,
      );
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'd) >8 MB each way under RekeyLimit 1M: rekeys mid-session, data intact',
    () async {
      final logFrom = _logSize(_rekeyPort);
      final debug = <String>[];
      final client = await _connect(
        _rekeyPort,
        printDebug: (line) => debug.add(line ?? ''),
      );
      await client.authenticated;
      expect(client.negotiatedKex, SSHKexType.mlkem768x25519);

      // Upload: 10 MiB of random data into sha256sum on the server.
      final rnd = Random(20261215);
      final upload = Uint8List(10 * 1024 * 1024);
      for (var i = 0; i < upload.length; i++) {
        upload[i] = rnd.nextInt(256);
      }
      final session = await client.execute('sha256sum');
      final stdout = <int>[];
      final stdoutDone = session.stdout.listen(stdout.addAll).asFuture<void>();
      for (var off = 0; off < upload.length; off += 64 * 1024) {
        session.stdin.add(
          Uint8List.sublistView(
            upload,
            off,
            min(off + 64 * 1024, upload.length),
          ),
        );
      }
      await session.stdin.close();
      await stdoutDone;
      await session.done;
      final remoteHash = String.fromCharCodes(stdout).split(' ').first.trim();
      expect(remoteHash, sha256.convert(upload).toString());

      // Download: the 9 MiB blob start.sh wrote, over SFTP.
      final expected = File('$_state/files/blob.bin').readAsBytesSync();
      expect(expected.length, greaterThan(8 * 1024 * 1024));
      final sftp = await client.sftp();
      final file = await sftp.open('blob.bin');
      final downloaded = await file.readBytes();
      await file.close();
      expect(downloaded.length, expected.length);
      expect(sha256.convert(downloaded), sha256.convert(expected));

      // The session is still usable after all the rekeys.
      expect(String.fromCharCodes(await client.run('echo ok')).trim(), 'ok');
      expect(client.negotiatedKex, SSHKexType.mlkem768x25519);

      final clientKexInits = debug
          .where((l) => l == 'SSHTransport._handleMessageKexInit')
          .length;
      final clientKexTypes = debug
          .where((l) => l.startsWith('SSHTransport._kexType: '))
          .toSet();
      client.close();
      await client.done.catchError((_) {});

      await Future<void>.delayed(const Duration(milliseconds: 500));
      final serverKex = _countLog(
        _rekeyPort,
        'kex: algorithm: mlkem768x25519-sha256',
        from: logFrom,
      );
      // ignore: avoid_print
      print(
        '22333: $clientKexInits key exchanges seen by the client, '
        '$serverKex mlkem kex lines in the sshd log, types $clientKexTypes',
      );
      // The initial exchange plus at least one rekey, all of them hybrid.
      expect(clientKexInits, greaterThanOrEqualTo(2));
      expect(clientKexTypes, {
        'SSHTransport._kexType: SSHKexType(mlkem768x25519-sha256)',
      });
      expect(serverKex, clientKexInits);
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
