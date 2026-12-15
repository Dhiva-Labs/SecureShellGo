// Live interop of the vendored dartssh2's post-quantum hybrid exchanges,
// mlkem768x25519-sha256 and sntrup761x25519-sha512 (both names), against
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
const _sntrupPort = 22334;
const _sntrupRekeyPort = 22335;
const _sntrupAliasPort = 22336;

/// The sshd log line for one exchange of [kex], exactly that name (the bare
/// sntrup761 name is a prefix of its @openssh.com alias).
RegExp _kexLine(SSHKexType kex) =>
    RegExp('kex: algorithm: ${RegExp.escape(kex.name)}(?![@\\w.-])');

/// Any kex line naming something other than [kex].
RegExp _otherKexLine(SSHKexType kex) =>
    RegExp('kex: algorithm: (?!${RegExp.escape(kex.name)}(?![@\\w.-]))');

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

  /// [runs] sequential connect, auth and `echo ok` against [port], each
  /// negotiating [kex], and the sshd log agreeing: one [kex] exchange and
  /// one accepted login per connection, nothing else.
  Future<void> sequentialRuns(int port, SSHKexType kex, int runs) async {
    final logFrom = _logSize(port);
    final failures = <String>[];
    var ok = 0;
    final sw = Stopwatch()..start();
    for (var i = 0; i < runs; i++) {
      SSHClient? client;
      try {
        client = await _connect(port);
        final out = await client.run('echo ok');
        if (String.fromCharCodes(out).trim() != 'ok') {
          throw StateError('unexpected output ${String.fromCharCodes(out)}');
        }
        if (client.negotiatedKex != kex) {
          throw StateError('negotiated ${client.negotiatedKex}');
        }
        if (!client.negotiatedKex!.isPostQuantum) {
          throw StateError('not post-quantum');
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
      '$port (${kex.name}): $ok/$runs ok in ${sw.elapsedMilliseconds} ms'
      '${failures.isEmpty ? '' : '\n${failures.take(10).join('\n')}'}',
    );
    expect(failures, isEmpty);
    expect(ok, runs);

    await Future<void>.delayed(const Duration(milliseconds: 500));
    final kexLines = _countLog(port, _kexLine(kex), from: logFrom);
    final otherKex = _countLog(port, _otherKexLine(kex), from: logFrom);
    final accepted = _countLog(port, 'Accepted publickey', from: logFrom);
    // ignore: avoid_print
    print(
      '$port log: $kexLines ${kex.name} kex lines, $otherKex other, '
      '$accepted accepted logins',
    );
    expect(kexLines, runs);
    expect(otherKex, 0);
    expect(accepted, runs);
  }

  /// More than 8 MB each way through [port] (RekeyLimit 1M): an upload into
  /// sha256sum and an SFTP download, with every exchange, initial and rekey,
  /// being [kex] on both sides and the data intact.
  Future<void> rekeyTransfer(int port, SSHKexType kex) async {
    final logFrom = _logSize(port);
    final debug = <String>[];
    final client = await _connect(
      port,
      printDebug: (line) => debug.add(line ?? ''),
    );
    await client.authenticated;
    expect(client.negotiatedKex, kex);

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
        Uint8List.sublistView(upload, off, min(off + 64 * 1024, upload.length)),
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
    expect(client.negotiatedKex, kex);

    final clientKexInits =
        debug.where((l) => l == 'SSHTransport._handleMessageKexInit').length;
    final clientKexTypes =
        debug.where((l) => l.startsWith('SSHTransport._kexType: ')).toSet();
    client.close();
    await client.done.catchError((_) {});

    await Future<void>.delayed(const Duration(milliseconds: 500));
    final serverKex = _countLog(port, _kexLine(kex), from: logFrom);
    final otherKex = _countLog(port, _otherKexLine(kex), from: logFrom);
    // ignore: avoid_print
    print(
      '$port: $clientKexInits key exchanges seen by the client, '
      '$serverKex ${kex.name} kex lines in the sshd log, types '
      '$clientKexTypes',
    );
    // The initial exchange plus at least one rekey, all of them hybrid.
    expect(clientKexInits, greaterThanOrEqualTo(2));
    expect(clientKexTypes, {'SSHTransport._kexType: $kex'});
    expect(serverKex, clientKexInits);
    expect(otherKex, 0);
  }

  test(
    'a+b) $_runs sequential connect, auth and exec against '
    'mlkem768x25519-sha256-only sshd',
    () => sequentialRuns(_mlkemPort, SSHKexType.mlkem768x25519, _runs),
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
    () => rekeyTransfer(_rekeyPort, SSHKexType.mlkem768x25519),
    skip: skip,
    timeout: const Timeout(Duration(minutes: 10)),
  );

  test(
    'e) $_runs sequential connect, auth and exec against '
    'sntrup761x25519-sha512-only sshd',
    () => sequentialRuns(_sntrupPort, SSHKexType.sntrup761x25519, _runs),
    skip: skip,
    timeout: const Timeout(Duration(minutes: 30)),
  );

  test(
    'f) sntrup761x25519-sha512, >8 MB each way under RekeyLimit 1M: rekeys '
    'mid-session, data intact',
    () => rekeyTransfer(_sntrupRekeyPort, SSHKexType.sntrup761x25519),
    skip: skip,
    timeout: const Timeout(Duration(minutes: 10)),
  );

  test(
    'g) sntrup761x25519-sha512@openssh.com-only sshd (the OpenSSH 8.5-9.8 '
    'name) negotiates the alias',
    () => sequentialRuns(
      _sntrupAliasPort,
      SSHKexType.sntrup761x25519OpenSSH,
      50,
    ),
    skip: skip,
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
