// Live end-to-end checks of the app's own service classes against real
// OpenSSH servers on 127.0.0.1. Skipped unless SSGO_E2E=1.
//
// Needs the demo lab running (web-01 22311, web-02 22312, db-01 22313,
// backup-01 22314; ~/ssgo-demo/lab/start-lab.sh) and the post-quantum servers
// (22331-22336; tool/pq_interop/start.sh), both accepting
// ~/ssgo-demo/servers/keys/demo-key for $USER. Port 22319 must be down.
//
//   bash tool/pq_interop/start.sh
//   SSGO_E2E=1 flutter test test/e2e/live_e2e_test.dart
//   bash tool/pq_interop/stop.sh
//
// Everything this writes locally goes under a temp dir; nothing touches the
// app's real data directory. Every file it puts on a server is removed again.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:secure_shell_go/models/host.dart';
import 'package:secure_shell_go/models/known_host.dart';
import 'package:secure_shell_go/models/tunnel_profile.dart';
import 'package:secure_shell_go/services/app_lock_passcode.dart';
import 'package:secure_shell_go/services/backup_crypto.dart';
import 'package:secure_shell_go/services/backup_service.dart';
import 'package:secure_shell_go/services/bookmark_store.dart';
import 'package:secure_shell_go/services/credential_store.dart';
import 'package:secure_shell_go/services/device_storage.dart';
import 'package:secure_shell_go/services/fleet_exec_service.dart';
import 'package:secure_shell_go/services/fleet_push_service.dart';
import 'package:secure_shell_go/services/headless_dialer.dart';
import 'package:secure_shell_go/services/host_store.dart';
import 'package:secure_shell_go/services/known_hosts_integrity.dart';
import 'package:secure_shell_go/services/known_hosts_service.dart';
import 'package:secure_shell_go/services/session_controller.dart';
import 'package:secure_shell_go/services/session_reconnect.dart';
import 'package:secure_shell_go/services/settings_store.dart';
import 'package:secure_shell_go/services/sftp_service.dart';
import 'package:secure_shell_go/services/snippet_store.dart';
import 'package:secure_shell_go/services/ssh_service.dart';
import 'package:secure_shell_go/services/tunnel_runtime.dart';
import 'package:secure_shell_go/services/tunnel_store.dart';

final _env = Platform.environment;
final _enabled = _env['SSGO_E2E'] == '1';
final _home = _env['HOME'] ?? '';
final _user = _env['USER'] ?? 'nobody';
final _keyPath =
    _env['SSGO_E2E_KEY'] ?? '$_home/ssgo-demo/servers/keys/demo-key';
final _labDir = '$_home/ssgo-demo/lab';
final _pqState = _env['SSGO_PQ_STATE'] ?? '/tmp/ssgo-pq-interop';

const _web01 = 22311;
const _web02 = 22312;
const _db01 = 22313;
const _backup01 = 22314;
const _offline = 22319;

// ---------------------------------------------------------------- helpers

class FakeKeyring implements SecureStorageBackend {
  final Map<String, String> data = {};

  @override
  Future<void> write(String key, String value) async => data[key] = value;

  @override
  Future<String?> read(String key) async => data[key];

  @override
  Future<void> delete(String key) async => data.remove(key);
}

class _UnusedStorage implements DeviceStorage {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('device storage is not used here');
}

String _pem() => File(_keyPath).readAsStringSync();

SshCredentials _keyCreds() => SshCredentials(privateKeyPem: _pem());

Host _host(
  String id,
  int port, {
  SshAuthMethod auth = SshAuthMethod.privateKey,
  String? jump,
  String? label,
}) => Host(
  id: id,
  label: label ?? id,
  hostname: '127.0.0.1',
  port: port,
  username: _user,
  authMethod: auth,
  jumpHostId: jump,
);

/// Everything stdout produced, decoded.
Future<String> _run(SessionTransport t, String command) async {
  final session = await t.execute(command);
  final out = await session.stdout
      .cast<List<int>>()
      .transform(utf8.decoder)
      .join();
  await session.stderr.drain<void>();
  await session.done;
  return out;
}

/// One "device": its own known-hosts file (sealed with an integrity key held
/// in a fake keyring) and an [SshService] over it.
class Rig {
  Rig(this.dir, {JumpHostResolver? jumpHosts}) {
    knownHostsFile = File('${dir.path}/known_hosts.json');
    final keyring = FakeKeyring();
    knownHosts = KnownHostsService(
      file: knownHostsFile,
      integrityKey: KnownHostsIntegrityKey(keyring, readOrThrow: keyring.read),
    );
    ssh = SshService(knownHosts: knownHosts, jumpHosts: jumpHosts);
  }

  final Directory dir;
  late final File knownHostsFile;
  late final KnownHostsService knownHosts;
  late final SshService ssh;

  /// What a person accepting every prompt would see.
  final List<HostKeyPrompt> prompts = [];

  Future<bool> _accept(HostKeyPrompt p) async {
    prompts.add(p);
    return true;
  }

  Future<SshConnection> connect(
    Host host, {
    SshCredentials? credentials,
    HostKeyVerifier? verify,
  }) => ssh.connect(
    host: host,
    credentials: credentials ?? signInCredentials(host, null) ?? _keyCreds(),
    verifyHostKey: verify ?? _accept,
    timeout: const Duration(seconds: 15),
  );

  /// The ordinary first connect from the host list: trusts the key.
  Future<void> trust(Host host) async {
    final c = await connect(host, credentials: _keyCreds());
    c.close();
  }
}

Future<void> _until(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 20),
  String what = 'condition',
}) async {
  final end = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(end)) throw TimeoutException('timed out: $what');
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

String _sha256(List<int> bytes) => sha256.convert(bytes).toString();

Future<String> _sha256File(File f) async =>
    (await sha256.bind(f.openRead()).first).toString();

void main() {
  final skip = _enabled ? false : 'set SSGO_E2E=1 to run (needs the lab)';

  late Directory tmp;
  late Rig rig;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('ssgo_e2e_');
    rig = Rig(tmp);
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  // ------------------------------------------------------------------ 1
  test(
    '1. connect + exec on web-01 negotiates mlkem768x25519-sha256',
    skip: skip,
    () async {
      final conn = await rig.connect(_host('web-01', _web01));
      addTearDown(conn.close);

      expect((await _run(conn, 'echo ok')).trim(), 'ok');
      final sec = conn.connectionSecurity;
      expect(sec, isNotNull);
      expect(sec!.kexName, 'mlkem768x25519-sha256');
      expect(sec.isPostQuantum, isTrue);
      expect(sec.hostKeyType, 'ssh-ed25519');
      expect(sec.hostKeyFingerprint, startsWith('SHA256:'));
      // First use: exactly one unknown-key prompt, then persisted.
      expect(rig.prompts.single.kind, HostKeyPromptKind.unknown);
      expect(
        (await rig.knownHosts.lookup(
          '127.0.0.1',
          _web01,
          'ssh-ed25519',
        ))?.fingerprint,
        sec.hostKeyFingerprint,
      );
    },
  );

  // ------------------------------------------------------------------ 2
  group('2. kex matrix', () {
    final cases = <(int, String, bool)>[
      (22331, 'mlkem768x25519-sha256', true),
      (22332, 'curve25519-sha256', false),
      (22334, 'sntrup761x25519-sha512', true),
      (22336, 'sntrup761x25519-sha512@openssh.com', true),
    ];
    for (final (port, kex, pq) in cases) {
      test('$port -> $kex (pq=$pq)', skip: skip, () async {
        final conn = await rig.connect(_host('pq-$port', port));
        addTearDown(conn.close);
        expect((await _run(conn, 'echo ok')).trim(), 'ok');
        expect(conn.connectionSecurity!.kexName, kex);
        expect(conn.connectionSecurity!.isPostQuantum, pq);
      });
    }
  });

  // ------------------------------------------------------------------ 3
  test(
    '3. SFTP list / upload 3 MB / download sha256 / rename / delete',
    skip: skip,
    () async {
      final conn = await rig.connect(_host('web-01', _web01));
      addTearDown(conn.close);
      final sftp = SftpService(await conn.openSftp());

      final home = await sftp.home();
      final before = (await sftp.list(home)).map((e) => e.name).toSet();
      expect(before, containsAll(['README.txt', 'sample-2MB.bin', 'logs']));

      final rnd = Random.secure();
      final data = Uint8List.fromList(
        List<int>.generate(3 * 1024 * 1024, (_) => rnd.nextInt(256)),
      );
      final local = File('${tmp.path}/up.bin')..writeAsBytesSync(data);
      final name = 'ssgo-e2e-${pid}_${DateTime.now().millisecondsSinceEpoch}';
      final remote = '$home/$name.bin';
      final renamed = '$home/$name.renamed.bin';

      try {
        final sw = Stopwatch()..start();
        final sent = await sftp.upload(local.path, remote);
        final upMs = sw.elapsedMilliseconds;
        expect(sent, data.length);
        expect(await sftp.exists(remote), isTrue);
        expect(await sftp.sizeOf(remote), data.length);
        expect(
          (await sftp.list(home)).map((e) => e.name),
          contains('$name.bin'),
        );
        // No half-written temp left beside it.
        expect(
          (await sftp.list(home)).where((e) => e.name.contains('.ssg-part-')),
          isEmpty,
        );

        final back = BytesBuilder();
        final got = await sftp.download(
          remote,
          write: (c) async => back.add(c),
        );
        // ignore: avoid_print
        print(
          'sftp 3 MB: upload $upMs ms, download ${sw.elapsedMilliseconds - upMs} ms',
        );
        expect(got, data.length);
        expect(_sha256(back.takeBytes()), _sha256(data));

        await sftp.rename(remote, renamed);
        expect(await sftp.exists(remote), isFalse);
        expect(await sftp.exists(renamed), isTrue);
        expect(await sftp.sizeOf(renamed), data.length);

        await sftp.remove(renamed);
        expect(await sftp.exists(renamed), isFalse);
      } finally {
        for (final p in [remote, renamed]) {
          try {
            if (await sftp.exists(p)) await sftp.remove(p);
          } catch (_) {}
        }
      }
      expect(
        (await sftp.list(home)).map((e) => e.name).toSet(),
        before,
        reason: 'the server files dir is left as it was found',
      );
    },
  );

  // ------------------------------------------------------------------ 4
  test(
    '4. fleet push: 3 hosts succeed, the offline one fails cleanly',
    skip: skip,
    () async {
      final hosts = [
        _host('web-01', _web01),
        _host('web-02', _web02),
        _host('db-01', _db01),
        _host('gone', _offline, label: 'offline'),
      ];
      for (final h in hosts.take(3)) {
        await rig.trust(h); // a key must be trusted before a headless dial
      }
      final creds = CredentialStore(backend: FakeKeyring());
      for (final h in hosts) {
        await creds.save(h.id, _keyCreds());
      }

      final content = Uint8List.fromList(
        utf8.encode(
          'fleet push e2e ${DateTime.now().toIso8601String()}\n' * 2000,
        ),
      );
      final fileName = 'ssgo-e2e-fleet-$pid.txt';
      final local = File('${tmp.path}/$fileName')..writeAsBytesSync(content);

      final dialer = HeadlessDialer(rig.ssh);
      final service = FleetPushService(
        request: FleetPushRequest(
          hosts: hosts,
          files: [
            FleetLocalFile(
              path: local.path,
              name: fileName,
              size: content.length,
            ),
          ],
          destinationDirectory: '~',
          overwritePolicy: FleetOverwritePolicy.failOnExisting,
        ),
        openSessionLookup: (_) => null,
        credentialLookup: creds.load,
        dialer: (host, c) async {
          final conn = await dialer.dial(host, c);
          return FleetDialedConnection(
            sftp: SftpService(await conn.openSftp()),
            close: conn.close,
          );
        },
      );
      addTearDown(service.dispose);

      service.start();
      await _until(() => !service.isRunning, what: 'fleet push to finish');
      await _until(
        () => service.hosts.every((h) => h.status.isTerminal),
        what: 'every host terminal',
      );

      final byId = {for (final h in service.hosts) h.hostId: h};
      try {
        for (final id in ['web-01', 'web-02', 'db-01']) {
          expect(
            byId[id]!.status,
            FleetHostStatus.done,
            reason: '$id: ${byId[id]!.error}',
          );
          expect(byId[id]!.files.single.status, FleetFileStatus.done);
        }
        expect(byId['gone']!.status, FleetHostStatus.failed);
        expect(
          byId['gone']!.failureReason,
          FleetHostFailureReason.connectFailed,
        );
        expect(byId['gone']!.error, isNotEmpty);
        expect(service.summary, '3 of 4 succeeded');

        // The bytes really arrived intact, on the lab's disks.
        for (final dir in ['web-01', 'web-02', 'db-01']) {
          final f = File('$_labDir/$dir/files/$fileName');
          if (f.existsSync()) {
            expect(await _sha256File(f), _sha256(content), reason: dir);
          }
        }
      } finally {
        // Clean up on the three hosts, over SFTP.
        for (final h in hosts.take(3)) {
          try {
            final c = await rig.connect(h, credentials: _keyCreds());
            final s = SftpService(await c.openSftp());
            final home = await s.home();
            for (final n in await s.list(home)) {
              if (n.name.contains(fileName)) await s.remove('$home/${n.name}');
            }
            expect(
              (await s.list(home)).where((e) => e.name.contains(fileName)),
              isEmpty,
              reason: '${h.id} cleaned up',
            );
            c.close();
          } catch (e) {
            // ignore: avoid_print
            print('cleanup on ${h.id} failed: $e');
          }
        }
      }
    },
  );

  // ------------------------------------------------------------------ 5
  test(
    '5. fleet run: hostname; echo \$SSH_CONNECTION across the group',
    skip: skip,
    () async {
      final hosts = [
        _host('web-01', _web01),
        _host('web-02', _web02),
        _host('db-01', _db01),
        _host('backup-01', _backup01),
        _host('gone', _offline, label: 'offline'),
      ];
      for (final h in hosts.where((h) => h.port != _offline)) {
        await rig.trust(h);
      }
      final creds = CredentialStore(backend: FakeKeyring());
      for (final h in hosts) {
        await creds.save(h.id, _keyCreds());
      }
      final dialer = HeadlessDialer(rig.ssh);
      final service = FleetExecService(
        hosts: hosts,
        command: r'hostname; echo $SSH_CONNECTION',
        openTransport: (_) => null,
        credentialLookup: creds.load,
        dialer: (h, c) => dialer.dial(h, c),
      );
      addTearDown(service.dispose);
      service.start();
      await service.done.timeout(const Duration(seconds: 60));

      final localHostname = (await Process.run(
        'hostname',
        [],
      )).stdout.toString().trim();
      for (final h in hosts.where((h) => h.port != _offline)) {
        final run = service.runFor(h.id)!;
        expect(
          run.status,
          FleetExecStatus.succeeded,
          reason: '${h.id}: ${run.message}',
        );
        expect(run.exitCode, 0);
        final lines = run.output.trim().split('\n');
        expect(lines.first, localHostname, reason: h.id);
        // "<client ip> <client port> <server ip> <server port>"
        final parts = lines.last.split(' ');
        expect(parts, hasLength(4), reason: '${h.id}: ${lines.last}');
        expect(parts[0], '127.0.0.1');
        expect(parts[2], '127.0.0.1');
        expect(parts[3], '${h.port}');
      }
      final dead = service.runFor('gone')!;
      expect(dead.status, FleetExecStatus.error);
      expect(dead.message, isNotEmpty);
      expect(service.countOf(FleetExecStatus.succeeded), 4);
      expect(service.summary, contains('4 succeeded'));
    },
  );

  // ------------------------------------------------------------------ 6
  test('6. jump host: db-01 reached through web-01', skip: skip, () async {
    final web = _host('web-01', _web01);
    final db = _host('db-01', _db01, jump: 'web-01');
    final byId = {web.id: web, db.id: db};
    final jumpRig = Rig(
      tmp,
      jumpHosts: JumpHostResolver(
        lookupHost: (id) async => byId[id],
        loadCredentials: (id) async => _keyCreds(),
      ),
    );

    final conn = await jumpRig.connect(db);
    addTearDown(conn.close);

    expect(conn.jumpLinks, hasLength(1));
    expect(conn.jumpLinks.single.host.id, 'web-01');
    expect((await _run(conn, 'echo ok')).trim(), 'ok');
    // db-01's sshd sees the connection arriving from web-01's forward.
    final sshConn = (await _run(
      conn,
      r'echo $SSH_CONNECTION',
    )).trim().split(' ');
    expect(sshConn[3], '$_db01');

    // Both hops went through the host-key policy, the hop first.
    expect(jumpRig.prompts.map((p) => p.port), [_web01, _db01]);
    final dbPrompt = jumpRig.prompts.last;
    final webPrompt = jumpRig.prompts.first;
    expect(dbPrompt.fingerprint, isNot(webPrompt.fingerprint));

    // connectionSecurity is the final hop's: db-01's key, not the bastion's.
    final sec = conn.connectionSecurity!;
    expect(sec.hostKeyFingerprint, dbPrompt.fingerprint);
    expect(sec.hostKeyFingerprint, isNot(webPrompt.fingerprint));
    expect(sec.kexName, 'mlkem768x25519-sha256');
    expect(sec.isPostQuantum, isTrue);

    // Closing the session also closes the bastion link.
    final jumpClient = conn.jumpLinks.single.client;
    conn.close();
    await jumpClient.done.timeout(
      const Duration(seconds: 10),
      onTimeout: () => fail('jump client stayed open after close'),
    );
  });

  // ------------------------------------------------------------------ 7
  test(
    '7. local port forward carries the SSH banner of 127.0.0.1:22312',
    skip: skip,
    () async {
      final web = _host('web-01', _web01);
      await rig.trust(web);
      final store = TunnelStore(file: File('${tmp.path}/tunnels.json'));
      await store.add(
        const TunnelProfile(
          id: 't1',
          name: 'to web-02',
          hostId: 'web-01',
          type: TunnelType.local,
          localPort: 0,
          remoteHost: '127.0.0.1',
          remotePort: _web02,
        ),
      );
      final runtime = TunnelRuntime(
        profiles: store,
        support: TunnelSupport(
          lookupHost: (id) async => id == 'web-01' ? web : null,
          loadCredentials: (_) async => _keyCreds(),
          connect:
              ({
                required host,
                required credentials,
                required verifyHostKey,
              }) async => SshTunnelCarrier.dedicated(
                await rig.ssh.connect(
                  host: host,
                  credentials: credentials,
                  verifyHostKey: verifyHostKey,
                ),
              ),
        ),
      );
      addTearDown(runtime.dispose);

      await runtime.start('t1');
      final status = runtime.statusFor('t1');
      expect(status.state, TunnelState.active, reason: status.message);
      expect(status.dedicated, isTrue);
      final port = status.boundPort!;
      expect(port, greaterThan(0));

      final socket = await Socket.connect('127.0.0.1', port);
      final banner = await socket
          .cast<List<int>>()
          .transform(latin1.decoder)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(seconds: 10));
      socket.destroy();
      expect(banner, startsWith('SSH-2.0-OpenSSH'));
      expect(runtime.statusFor('t1').totalConnections, 1);

      await runtime.stop('t1');
      expect(runtime.statusFor('t1').state, TunnelState.stopped);
      await expectLater(
        Socket.connect('127.0.0.1', port, timeout: const Duration(seconds: 2)),
        throwsA(isA<SocketException>()),
        reason: 'listener is gone after stop',
      );
    },
  );

  // ----------------------------------------------------------------- 8a
  test(
    '8a. a changed host key prompts as "changed" and declining aborts',
    skip: skip,
    () async {
      final web = _host('web-01', _web01);
      final backup = _host('backup-01', _backup01);

      // Trust web-01, then record its key as the one expected for backup-01's
      // entry: what a swapped or impersonated server looks like to the store.
      final c = await rig.connect(web);
      final trusted = c.connectionSecurity!.hostKeyFingerprint!;
      c.close();
      await rig.knownHosts.trust(
        KnownHostKey(
          hostname: '127.0.0.1',
          port: _backup01,
          keyType: 'ssh-ed25519',
          fingerprint: trusted,
          addedAt: DateTime.now(),
        ),
      );
      final before = rig.knownHostsFile.readAsStringSync();
      final log = File('$_labDir/backup-01/sshd.log');
      int accepted() => log.existsSync()
          ? RegExp(
              'Accepted publickey',
            ).allMatches(log.readAsStringSync()).length
          : 0;
      final acceptedBefore = accepted();

      final seen = <HostKeyPrompt>[];
      await expectLater(
        rig.connect(
          backup,
          credentials: _keyCreds(),
          verify: (p) async {
            seen.add(p);
            return false;
          },
        ),
        throwsA(isA<HostKeyRejectedException>()),
      );
      expect(seen, hasLength(1));
      expect(seen.single.kind, HostKeyPromptKind.changed);
      expect(seen.single.previous!.fingerprint, trusted);
      expect(seen.single.fingerprint, isNot(trusted));
      expect(seen.single.port, _backup01);

      // Declining wrote nothing: the stored (swapped) key is untouched.
      expect(rig.knownHostsFile.readAsStringSync(), before);
      expect(
        (await rig.knownHosts.lookup(
          '127.0.0.1',
          _backup01,
          'ssh-ed25519',
        ))!.fingerprint,
        trusted,
      );

      // The headless path (fleet/bridge) reports it as an alarm, not a chore.
      await expectLater(
        HeadlessDialer(rig.ssh).dial(backup, _keyCreds()),
        throwsA(
          isA<SshConnectionException>().having(
            (e) => e.message,
            'message',
            contains('CHANGED'),
          ),
        ),
      );

      // The server never completed a login on either attempt: no new
      // "Accepted publickey" lines in backup-01's sshd log (INFO level).
      if (log.existsSync()) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(
          accepted(),
          acceptedBefore,
          reason: 'no login reached backup-01',
        );
      }
    },
  );

  // ----------------------------------------------------------------- 8b
  test(
    '8b. pinned key types come first in the offered host-key list',
    skip: skip,
    () async {
      final host = _host('web-01', _web01);
      // Pin a fake RSA key for web-01 although it only ever served ed25519.
      await rig.knownHosts.trust(
        KnownHostKey(
          hostname: '127.0.0.1',
          port: _web01,
          keyType: 'ssh-rsa',
          fingerprint:
              'SHA256:${base64.encode(List<int>.filled(32, 7)).replaceAll('=', '')}',
          addedAt: DateTime.now(),
        ),
      );
      final pinned = await rig.knownHosts.keyTypesFor('127.0.0.1', _web01);
      expect(pinned, ['ssh-rsa']);

      final offered = sshAlgorithmsFor(host, pinnedKeyTypes: pinned).hostkey;
      expect(offered.take(2), [
        SSHHostkeyType.rsaSha512,
        SSHHostkeyType.rsaSha256,
      ]);
      expect(offered, contains(SSHHostkeyType.ed25519));
      expect(offered.toSet().length, offered.length);
      expect(
        sshAlgorithmsFor(host).hostkey.first,
        isNot(SSHHostkeyType.rsaSha512),
        reason: 'default order differs, so the pin really moved it',
      );

      // Live: the server only offers ed25519. The downgrade is not silent: it
      // surfaces as an unknown-type prompt flagged hostHasOtherKeys, and
      // declining it aborts.
      final seen = <HostKeyPrompt>[];
      await expectLater(
        rig.connect(
          host,
          credentials: _keyCreds(),
          verify: (p) async {
            seen.add(p);
            return false;
          },
        ),
        throwsA(isA<HostKeyRejectedException>()),
      );
      expect(seen.single.kind, HostKeyPromptKind.unknown);
      expect(seen.single.keyType, 'ssh-ed25519');
      expect(seen.single.hostHasOtherKeys, isTrue);
    },
  );

  // ------------------------------------------------------------------ 9
  test(
    '9. agent auth via SshAuthMethod.agent',
    skip: skip,
    () async {
      final sock = _env['SSH_AUTH_SOCK'];
      if (sock == null || sock.isEmpty) {
        markTestSkipped('SSH_AUTH_SOCK is not set');
        return;
      }
      final listed = await Process.run('ssh-add', ['-L']);
      final agentKeys = (listed.stdout as String)
          .split('\n')
          .map((l) => l.trim().split(' '))
          .where((p) => p.length >= 2 && p[0].startsWith('ssh-'))
          .map((p) => '${p[0]} ${p[1]}')
          .toSet();
      final authorized = File('$_labDir/authorized_keys').existsSync()
          ? File('$_labDir/authorized_keys')
                .readAsLinesSync()
                .map((l) => l.trim().split(' '))
                .where((p) => p.length >= 2)
                .map((p) => '${p[0]} ${p[1]}')
                .toSet()
          : <String>{};
      // The demo key is authorized too; only a key other than it proves the
      // agent signed.
      final demoPub = File('$_keyPath.pub').existsSync()
          ? File(
              '$_keyPath.pub',
            ).readAsStringSync().trim().split(' ').take(2).join(' ')
          : '';
      final usable = agentKeys.intersection(authorized);
      if (usable.isEmpty) {
        markTestSkipped('no agent key is listed in lab authorized_keys');
        return;
      }
      // ignore: avoid_print
      print(
        'agent keys usable: ${usable.length} (demo key among them: '
        '${usable.contains(demoPub)})',
      );

      final host = _host('web-01-agent', _web01, auth: SshAuthMethod.agent);
      final conn = await rig.connect(host);
      addTearDown(conn.close);
      expect((await _run(conn, 'echo ok')).trim(), 'ok');
      expect(conn.connectionSecurity!.isPostQuantum, isTrue);
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  // ----------------------------------------------------------------- 10
  group('10. credentials and backup', skip: skip, () {
    test('CredentialStore save / load / delete over a fake keyring', () async {
      final ring = FakeKeyring();
      final store = CredentialStore(backend: ring);
      expect(await store.load('h'), isNull);

      await store.save(
        'h',
        const SshCredentials(
          password: 'pw-1',
          privateKeyPem: 'PEM-BODY',
          passphrase: 'pp-1',
        ),
      );
      expect(await store.has('h'), isTrue);
      final loaded = (await store.load('h'))!;
      expect(loaded.password, 'pw-1');
      expect(loaded.privateKeyPem, 'PEM-BODY');
      expect(loaded.passphrase, 'pp-1');

      // Replacing drops fields that are no longer set.
      await store.save('h', const SshCredentials(password: 'pw-2'));
      final replaced = (await store.load('h'))!;
      expect(replaced.password, 'pw-2');
      expect(replaced.privateKeyPem, isNull);

      await store.delete('h');
      expect(await store.has('h'), isFalse);
      expect(await store.load('h'), isNull);
      expect(ring.data, isEmpty);
    });

    test(
      'backup export + import round trip with secrets and known hosts',
      () async {
        Future<(BackupService, HostStore, CredentialStore, KnownHostsService)>
        device(String name) async {
          final d = await Directory('${tmp.path}/$name').create();
          final ring = FakeKeyring();
          final kh = KnownHostsService(
            file: File('${d.path}/known_hosts.json'),
            integrityKey: KnownHostsIntegrityKey(ring, readOrThrow: ring.read),
          );
          final hosts = HostStore(file: File('${d.path}/hosts.json'));
          final cs = CredentialStore(backend: ring);
          return (
            BackupService(
              hostStore: hosts,
              snippetStore: SnippetStore(file: File('${d.path}/snippets.json')),
              tunnelStore: TunnelStore(file: File('${d.path}/tunnels.json')),
              bookmarkStore: BookmarkStore(
                file: File('${d.path}/bookmarks.json'),
              ),
              settingsStore: SettingsStore(
                file: File('${d.path}/settings.json'),
              ),
              credentialStore: cs,
              knownHosts: kh,
            ),
            hosts,
            cs,
            kh,
          );
        }

        final (src, srcHosts, srcCreds, srcKh) = await device('src');
        final web = _host('web-01', _web01, auth: SshAuthMethod.password);
        final db = _host('db-01', _db01, jump: 'web-01');
        await srcHosts.add(web);
        await srcHosts.add(db);
        await srcCreds.save(
          'web-01',
          const SshCredentials(password: 'S3cret-pw!'),
        );
        await srcCreds.save(
          'db-01',
          SshCredentials(privateKeyPem: _pem(), passphrase: 'key-passphrase-9'),
        );
        await srcKh.trust(
          KnownHostKey(
            hostname: '127.0.0.1',
            port: _web01,
            keyType: 'ssh-ed25519',
            fingerprint: 'SHA256:abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG',
            addedAt: DateTime.utc(2026, 1, 2),
          ),
        );
        const pass = 'correct horse battery staple';

        final file = await src.export(
          passphrase: pass,
          includeCredentials: true,
          includeKnownHosts: true,
          useIsolate: false,
        );
        // Ciphertext only: no secret or host name appears in the clear.
        final asText = latin1.decode(file);
        for (final needle in [
          'S3cret-pw!',
          'key-passphrase-9',
          'BEGIN OPENSSH',
          '127.0.0.1',
        ]) {
          expect(asText.contains(needle), isFalse, reason: 'leaked "$needle"');
        }

        // A wrong passphrase is refused.
        await expectLater(
          src.readBackup(
            file: file,
            passphrase: 'wrong passphrase',
            useIsolate: false,
          ),
          throwsA(anything),
        );

        final (dst, dstHosts, dstCreds, dstKh) = await device('dst');
        final payload = await dst.readBackup(
          file: file,
          passphrase: pass,
          useIsolate: false,
        );
        expect(payload.includesCredentials, isTrue);
        final result = await dst.apply(
          payload: payload,
          mode: ImportMode.replace,
          trustKnownHosts: true,
        );
        expect(result.hosts, 2);
        expect(result.credentialsRestored, 2);
        expect(result.knownHostsAdded, 1);

        expect(
          (await dstHosts.all()).map((h) => h.toJson()),
          (await srcHosts.all()).map((h) => h.toJson()),
        );
        expect((await dstCreds.load('web-01'))!.password, 'S3cret-pw!');
        final key = (await dstCreds.load('db-01'))!;
        expect(key.privateKeyPem, _pem());
        expect(key.passphrase, 'key-passphrase-9');
        expect(
          (await dstKh.lookup('127.0.0.1', _web01, 'ssh-ed25519'))!.fingerprint,
          'SHA256:abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG',
        );

        // Without credentials the secrets are left out of the file entirely.
        final bare = await src.export(
          passphrase: pass,
          includeCredentials: false,
          useIsolate: false,
        );
        final barePayload = await src.readBackup(
          file: bare,
          passphrase: pass,
          useIsolate: false,
        );
        expect(barePayload.includesCredentials, isFalse);
        expect(barePayload.credentials, isEmpty);

        // The restored credentials still sign in to a real server.
        final c = await rig.connect(
          _host('db-01', _db01),
          credentials: SshCredentials(privateKeyPem: key.privateKeyPem),
        );
        expect((await _run(c, 'echo ok')).trim(), 'ok');
        c.close();
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  });

  // ----------------------------------------------------------------- 11
  test(
    '11. app lock passcode: set, verify right / wrong, remove',
    skip: skip,
    () async {
      final storage = FakeKeyring();
      final store = AppLockPasscodeStore(
        storage: storage,
        params: const BackupKdfParams.argon2id(
          memoryKiB: 64,
          iterations: 1,
          lanes: 1,
        ),
        useIsolate: false,
      );
      expect(await store.exists(), isFalse);
      expect(await store.verify('anything'), PasscodeCheck.notSet);
      expect(AppLockPasscodeStore.isAcceptable('12345'), isFalse);
      await expectLater(store.set('12345'), throwsArgumentError);

      await store.set('open sesame 42');
      expect(await store.exists(), isTrue);
      expect(await store.verify('open sesame 42'), PasscodeCheck.match);
      expect(await store.verify('open sesame 43'), PasscodeCheck.mismatch);
      expect(await store.verify(''), PasscodeCheck.mismatch);
      // The passcode itself is never stored.
      expect(
        storage.data[AppLockPasscodeStore.storageKey],
        isNot(contains('open sesame')),
      );

      // A second store over the same storage (a restart) still verifies.
      final again = AppLockPasscodeStore(
        storage: storage,
        params: const BackupKdfParams.argon2id(
          memoryKiB: 64,
          iterations: 1,
          lanes: 1,
        ),
        useIsolate: false,
      );
      expect(await again.verify('open sesame 42'), PasscodeCheck.match);

      await store.remove();
      expect(await store.exists(), isFalse);
      expect(await store.verify('open sesame 42'), PasscodeCheck.notSet);
    },
  );

  // ----------------------------------------------------------------- 12
  group('12. reconnect', () {
    ReconnectSupport support(Rig r) => ReconnectSupport(
      loadCredentials: (_) async => _keyCreds(),
      connect:
          ({required host, required credentials, required verifyHostKey}) =>
              r.ssh.connect(
                host: host,
                credentials: credentials,
                verifyHostKey: verifyHostKey,
                timeout: const Duration(seconds: 10),
              ),
    );

    test(
      'SessionReconnector re-dials after the socket is dropped',
      skip: skip,
      () async {
        final host = _host('web-01', _web01);
        final first = await rig.connect(host); // trusts the key
        addTearDown(first.close);
        expect((await _run(first, 'echo ok')).trim(), 'ok');

        SessionTransport? adopted;
        final reconnector = SessionReconnector(
          host: host,
          support: support(rig),
          adopt: (t) async => adopted = t,
          policy: ReconnectPolicy(backoff: const [Duration(milliseconds: 200)]),
        );
        addTearDown(reconnector.cancel);

        first.socket.destroy();
        await first.done
            .timeout(const Duration(seconds: 10))
            .catchError((_) {});
        expect(first.isClosed, isTrue);

        reconnector.begin();
        await _until(
          () => reconnector.phase == ReconnectPhase.connected,
          what: 'reconnect',
        );
        expect(adopted, isNotNull);
        expect(adopted!.isClosed, isFalse);
        expect(reconnector.attempts, 1);
        expect((await _run(adopted!, 'echo back')).trim(), 'back');
        adopted!.close();
      },
    );

    test(
      'SessionController swaps in a fresh transport and shell',
      skip: skip,
      () async {
        final host = _host('web-01', _web01);
        final first = await rig.connect(host);
        final controller = SessionController(
          connection: first,
          storage: _UnusedStorage(),
          reconnect: support(rig),
          reconnectScheduler: (d, fire) =>
              Timer(const Duration(milliseconds: 200), fire),
        );
        addTearDown(controller.dispose);
        controller.terminal.resize(100, 30);
        await controller.ensureShell();
        expect(controller.isClosed, isFalse);

        first.socket.destroy();
        await _until(
          () => controller.isReconnecting || controller.reconnectAttempts > 0,
          what: 'reconnect to begin',
        );
        await _until(
          () =>
              !controller.isClosed && !identical(controller.connection, first),
          timeout: const Duration(seconds: 30),
          what: 'new transport adopted',
        );
        expect(controller.reconnectGaveUp, isFalse);
        expect(controller.connection.isClosed, isFalse);
        expect(
          (await _run(controller.connection, 'echo again')).trim(),
          'again',
        );
        expect(controller.connectionSecurity!.kexName, 'mlkem768x25519-sha256');
      },
    );
  });

  // Preconditions: the lab and the pq servers are up, 22319 is down.
  test('lab hosts are reachable (sanity)', skip: skip, () async {
    for (final p in [
      _web01,
      _web02,
      _db01,
      _backup01,
      22331,
      22332,
      22334,
      22336,
    ]) {
      final s = await Socket.connect(
        '127.0.0.1',
        p,
        timeout: const Duration(seconds: 2),
      );
      s.destroy();
    }
    await expectLater(
      Socket.connect(
        '127.0.0.1',
        _offline,
        timeout: const Duration(seconds: 2),
      ),
      throwsA(isA<SocketException>()),
      reason: 'port $_offline must be down',
    );
    expect(Directory(_pqState).existsSync(), isTrue, reason: 'pq state dir');
  });
}
