import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:secure_shell_go/models/app_settings.dart';
import 'package:secure_shell_go/screens/share_target_screen.dart';
import 'package:secure_shell_go/services/credential_store.dart';
import 'package:secure_shell_go/services/device_storage.dart';
import 'package:secure_shell_go/services/host_store.dart';
import 'package:secure_shell_go/services/known_hosts_service.dart';
import 'package:secure_shell_go/services/session_controller.dart';
import 'package:secure_shell_go/services/session_foreground.dart';
import 'package:secure_shell_go/services/session_manager.dart';
import 'package:secure_shell_go/services/settings_store.dart';
import 'package:secure_shell_go/services/ssh_service.dart';
import 'package:secure_shell_go/theme.dart';

import 'support/fake_transport.dart';

/// Nothing in these tests reads or writes device files.
class _NoStorage implements DeviceStorage {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _NoForeground implements SessionForegroundChannel {
  @override
  Future<void> start(String label) async {}

  @override
  Future<void> stop() async {}
}

class _NoopTimer implements Timer {
  var _cancelled = false;

  @override
  bool get isActive => !_cancelled;

  @override
  int get tick => 0;

  @override
  void cancel() => _cancelled = true;
}

class _EmptySecureStorageBackend implements SecureStorageBackend {
  @override
  Future<String?> read(String key) async => null;
  @override
  Future<void> write(String key, String value) async {}
  @override
  Future<void> delete(String key) async {}
}

void main() {
  late Directory dir;
  late SessionManager sessions;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('share_target_test');
    sessions = SessionManager(
      foreground: SessionForegroundController(channel: _NoForeground()),
      createController: (connection, resolve, resolveCreds) =>
          SessionController(
        connection: connection,
        storage: _NoStorage(),
        openFileSystem: () async => throw UnimplementedError(),
        resolveRemoteTarget: resolve,
        resolveDestinationCredentials: resolveCreds,
        keepaliveScheduler: (_, _) => _NoopTimer(),
      ),
    );
  });

  tearDown(() async {
    await sessions.dispose();
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  testWidgets('sharing to a host that is already open hands it the files '
      'and turns that session to its file browser', (tester) async {
    final transport = FakeTransportBase(
      host: FakeTransportBase.hostFor(id: 'h1', label: 'Alpha'),
    );
    // Seeded on disk and loaded for real, outside the fake clock: the
    // store's file I/O never completes inside it.
    final hostsFile = File('${dir.path}/hosts.json')
      ..writeAsStringSync(jsonEncode({
        'hosts': [transport.host.toJson()],
      }));
    final hostStore = HostStore(file: hostsFile);
    await tester.runAsync(hostStore.ensureLoaded);

    // Opened on its terminal, the way a session normally starts — and the
    // way a phone would bring it back if the share only selected it.
    final open = sessions.open(transport);
    expect(open.view, SessionView.terminal);

    const shared = [
      PickedLocalFile(path: '/tmp/photo.jpg', name: 'photo.jpg', size: 2048),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.themeFor(UiStyle.aurora, Brightness.dark),
        home: ShareTargetScreen(
          files: shared,
          hostStore: hostStore,
          credentialStore:
              CredentialStore(backend: _EmptySecureStorageBackend()),
          sshService: SshService(
            knownHosts: KnownHostsService(
              file: File('${dir.path}/known_hosts.json'),
            ),
          ),
          settingsStore:
              SettingsStore(file: File('${dir.path}/settings.json')),
          sessions: sessions,
        ),
      ),
    );
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Alpha'));
    await tester.pumpAndSettle();

    expect(sessions.activeId, open.id);
    expect(open.view, SessionView.files);
    expect(open.controller.pendingUpload?.count, 1);
  });
}
