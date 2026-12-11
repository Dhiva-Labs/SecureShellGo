import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:secure_shell_go/models/app_settings.dart';
import 'package:secure_shell_go/models/host.dart';
import 'package:secure_shell_go/models/remote_entry.dart';
import 'package:secure_shell_go/screens/fleet_push_screen.dart';
import 'package:secure_shell_go/screens/host_list_screen.dart';
import 'package:secure_shell_go/screens/session_screen.dart';
import 'package:secure_shell_go/services/credential_store.dart';
import 'package:secure_shell_go/services/device_storage.dart';
import 'package:secure_shell_go/services/host_store.dart';
import 'package:secure_shell_go/services/input_profile.dart';
import 'package:secure_shell_go/services/known_hosts_service.dart';
import 'package:secure_shell_go/services/session_controller.dart';
import 'package:secure_shell_go/services/session_foreground.dart';
import 'package:secure_shell_go/services/session_manager.dart';
import 'package:secure_shell_go/services/settings_store.dart';
import 'package:secure_shell_go/services/sftp_service.dart';
import 'package:secure_shell_go/services/ssh_service.dart';
import 'package:secure_shell_go/theme.dart';

import 'support/link_transport.dart';
import 'support/scripted_ssh_peer.dart';

/// A group's "Connect all" and "Push files…", and a host's "Upload files…",
/// driven through the real host list with every connection faked.

class _MemoryBackend implements SecureStorageBackend {
  final Map<String, String> data = {};

  @override
  Future<void> write(String key, String value) async => data[key] = value;

  @override
  Future<String?> read(String key) async => data[key];

  @override
  Future<void> delete(String key) async => data.remove(key);
}

/// Connects every host it is asked to, in the order asked, except those
/// given a failure to throw. A host in [held] waits for its completer first,
/// so a test can look at the list while that one is still dialling.
class _ScriptedSsh extends SshService {
  _ScriptedSsh({required super.knownHosts});

  final List<String> dialled = [];
  final Map<String, Object> failures = {};
  final Map<String, Completer<void>> held = {};

  @override
  Future<SshConnection> connect({
    required Host host,
    required SshCredentials credentials,
    required HostKeyVerifier verifyHostKey,
    LoginPromptHandler? answerPrompts,
    ServerBannerHandler? onBanner,
    Duration timeout = SshService.defaultTimeout,
    bool agentForwarding = false,
  }) async {
    dialled.add(host.id);
    await held[host.id]?.future;
    final failure = failures[host.id];
    if (failure != null) throw failure;
    // A real client over a socket that never speaks: nothing reads it, as
    // the session manager below swaps in a fake transport for the session.
    final socket = ScriptedSshPeer().socket;
    return SshConnection(
      client: SSHClient(socket, username: host.username),
      host: host,
      socket: socket,
    );
  }
}

/// The picker behind "Upload files…": hands back [files], or throws
/// [error] when there is one.
class _PickingStorage implements DeviceStorage {
  _PickingStorage(this.files, {this.error});

  final List<PickedLocalFile> files;
  final DeviceStorageException? error;
  int picks = 0;

  @override
  Future<List<PickedLocalFile>> pickFiles() async {
    picks++;
    if (error case final error?) throw error;
    return files;
  }

  @override
  Future<bool> ensurePermission() async => true;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName} is not faked');
}

class _StubStorage implements DeviceStorage {
  @override
  Future<bool> ensurePermission() async => true;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName} is not faked');
}

class _EmptyFs implements RemoteFileSystem {
  @override
  Future<String> home() async => '/home/dev';

  @override
  Future<String> resolve(String path) async => path;

  @override
  Future<List<RemoteEntry>> list(String path) async => const [];

  @override
  Future<int?> sizeOf(String path) async => 0;

  @override
  Future<bool> exists(String path) async => false;

  @override
  Future<bool> isDirectory(String path) async => false;

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName} is not faked');
}

class _SilentForeground implements SessionForegroundChannel {
  @override
  Future<void> start(String label) async {}

  @override
  Future<void> stop() async {}
}

/// Every session runs over a [LinkTransport] for its host: a dialled
/// [SshConnection] is swapped for one, so no session ever touches SSH.
SessionManager _buildManager() => SessionManager(
      foreground: SessionForegroundController(channel: _SilentForeground()),
      createController: (connection, resolve, resolveCreds) =>
          SessionController(
        connection: connection is SshConnection
            ? LinkTransport(host: connection.host)
            : connection,
        storage: _StubStorage(),
        openFileSystem: () async => _EmptyFs(),
        resolveRemoteTarget: resolve,
        resolveDestinationCredentials: resolveCreds,
        keepaliveScheduler: (_, tick) => CrankTimer(tick),
      ),
    );

Host _host(String id, String label, {String? group = 'Work'}) => Host(
      id: id,
      label: label,
      hostname: '$id.example.test',
      port: 22,
      username: 'ops',
      authMethod: SshAuthMethod.password,
      group: group,
    );

final _alpha = _host('a', 'Alpha');
final _beta = _host('b', 'Beta');
final _gamma = _host('c', 'Gamma');
final _delta = _host('d', 'Delta');
final _echo = _host('e', 'Echo');
final _bastion = _host('j', 'Bastion', group: null);

const _picked = [
  PickedLocalFile(path: '/tmp/notes.txt', name: 'notes.txt', size: 12),
  PickedLocalFile(path: '/tmp/site.tar', name: 'site.tar', size: 2048),
];

void main() {
  late Directory dir;
  late SettingsStore settings;
  late HostStore hosts;
  late KnownHostsService knownHosts;
  late CredentialStore credentials;
  late _ScriptedSsh ssh;
  late SessionManager sessions;

  // Built here, outside the test's fake clock: a store made inside a
  // `testWidgets` body chains its writes on that clock, and `runAsync` then
  // waits on them for ever.
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('host_list_group_actions');
    settings = SettingsStore(
      file: File('${dir.path}/${SettingsStore.fileName}'),
    );
    hosts = HostStore(file: File('${dir.path}/${HostStore.fileName}'));
    knownHosts = KnownHostsService(
      file: File('${dir.path}/${KnownHostsService.fileName}'),
    );
    credentials = CredentialStore(backend: _MemoryBackend());
    ssh = _ScriptedSsh(knownHosts: knownHosts);
    sessions = _buildManager();
  });

  tearDown(() async {
    await sessions.dispose();
    settings.dispose();
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  /// Lets the stores' real file work finish. Not pumpAndSettle: the host
  /// list keeps a spinner turning while it has anything to wait on.
  Future<void> settle(WidgetTester tester, {int rounds = 20}) async {
    for (var i = 0; i < rounds; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 600));
  }

  /// The host list on a phone [size] wide, with [saved] stored, each but
  /// those in [withoutCredentials] given a password.
  Future<void> pumpHostList(
    WidgetTester tester, {
    required List<Host> saved,
    Set<String> withoutCredentials = const {},
    DeviceStorage? deviceStorage,
    Size size = const Size(400, 900),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      for (final host in saved) {
        await hosts.add(host);
        if (!withoutCredentials.contains(host.id)) {
          await credentials.save(host.id, const SshCredentials(password: 'pw'));
        }
      }
    });
    final profile = InputProfile()..notePointer(PointerDeviceKind.touch);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.themeFor(UiStyle.aurora, Brightness.dark),
        builder: (context, child) =>
            InputProfileScope(profile: profile, child: child!),
        home: HostListScreen(
          hostStore: hosts,
          credentialStore: credentials,
          knownHosts: knownHosts,
          sshService: ssh,
          settingsStore: settings,
          sessions: sessions,
          deviceStorage: deviceStorage,
        ),
      ),
    );
    await settle(tester);
  }

  /// An already-open session on [host].
  ManagedSession openSession(Host host) =>
      sessions.open(LinkTransport(host: host));

  Future<void> chooseFromGroupMenu(WidgetTester tester, String item) async {
    await tester.tap(find.byTooltip('Group actions'));
    await settle(tester);
    await tester.tap(find.text(item));
    await settle(tester);
  }

  group('Connect all', () {
    testWidgets(
      'passes over a host already open, signs in to the rest one by one, '
      'and reports only the ones that failed',
      (tester) async {
        final live = openSession(_alpha);
        ssh.failures['b'] = const SshConnectionException(
          'Connection refused.',
          details: 'SocketException: Connection refused (errno = 111)',
        );
        ssh.failures['c'] = const HostKeyRejectedException(
          'Host key rejected by user.',
        );
        await pumpHostList(
          tester,
          saved: [_alpha, _beta, _gamma, _delta, _echo],
          withoutCredentials: {'d'},
        );

        await chooseFromGroupMenu(tester, 'Connect all');

        // Alpha was open already, and Delta had nothing to sign in with. Echo
        // still had its turn after Gamma's key was turned down.
        expect(ssh.dialled, ['b', 'c', 'e']);
        // Never the one-host "switch or open another" question.
        expect(find.text('Already connected'), findsNothing);

        // One summary: Beta's refusal and Delta's missing password, each with
        // its detail, but not Gamma, whose key the user turned down themselves.
        expect(find.text('2 hosts did not connect'), findsOneWidget);
        final summary = find.byType(AlertDialog);
        for (final line in [
          'Beta',
          'Connection refused.',
          'SocketException: Connection refused (errno = 111)',
          'Delta',
          'No saved credentials for this host.',
          'Edit the host to enter its password or key again.',
        ]) {
          expect(
            find.descendant(of: summary, matching: find.text(line)),
            findsOneWidget,
            reason: line,
          );
        }
        expect(
          find.descendant(of: summary, matching: find.text('Gamma')),
          findsNothing,
        );
        expect(find.byType(SessionsScreen), findsNothing);

        await tester.tap(find.text('OK'));
        await settle(tester);

        // Then the sessions, once, with Echo's new one in front and Alpha's
        // left as it was.
        expect(find.byType(SessionsScreen), findsOneWidget);
        expect(sessions.length, 2);
        expect(sessions.active?.host.id, 'e');
        expect(sessions.liveForHost('a'), [live]);
        expect(sessions.liveForHost('e'), hasLength(1));
      },
    );

    testWidgets(
      'passes over a host whose jump host key was turned down, but reports '
      'a jump host that could not be reached',
      (tester) async {
        ssh.failures['b'] = JumpHostException(
          'The host key for the jump host "Bastion" was not trusted.',
          jumpHost: _bastion,
          phase: JumpHostPhase.hostKey,
        );
        ssh.failures['c'] = JumpHostException(
          'The jump host "Bastion" could not be used.',
          jumpHost: _bastion,
          phase: JumpHostPhase.unreachable,
        );
        await pumpHostList(tester, saved: [_beta, _gamma, _delta]);

        await chooseFromGroupMenu(tester, 'Connect all');

        expect(ssh.dialled, ['b', 'c', 'd']);
        expect(find.text('1 host did not connect'), findsOneWidget);
        final summary = find.byType(AlertDialog);
        expect(
          find.descendant(of: summary, matching: find.text('Gamma')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: summary, matching: find.text('Beta')),
          findsNothing,
        );

        await tester.tap(find.text('OK'));
        await settle(tester);

        expect(find.byType(SessionsScreen), findsOneWidget);
        expect(sessions.length, 1);
        expect(sessions.active?.host.id, 'd');
      },
    );

    testWidgets(
      'dials one host at a time, with that row spinning, and ignores a tap '
      'meanwhile',
      (tester) async {
        final betaHeld = Completer<void>();
        ssh.held['b'] = betaHeld;
        await pumpHostList(tester, saved: [_beta, _gamma]);

        await chooseFromGroupMenu(tester, 'Connect all');

        // Gamma waits its turn behind Beta.
        expect(ssh.dialled, ['b']);
        expect(find.byType(CircularProgressIndicator), findsOneWidget);

        // A tap on a host while the group is connecting does nothing.
        await tester.tap(find.text('Gamma'));
        await settle(tester);
        expect(ssh.dialled, ['b']);

        betaHeld.complete();
        await settle(tester);

        expect(ssh.dialled, ['b', 'c']);
        expect(find.text('Already connected'), findsNothing);
        expect(find.byType(SessionsScreen), findsOneWidget);
        // The first new session is in front, not the last.
        expect(sessions.length, 2);
        expect(sessions.active?.host.id, 'b');
      },
    );

    testWidgets(
      'says which host it is on, counting only the hosts it dials, even '
      'with the group collapsed',
      (tester) async {
        openSession(_alpha);
        final betaHeld = Completer<void>();
        final gammaHeld = Completer<void>();
        ssh.held['b'] = betaHeld;
        ssh.held['c'] = gammaHeld;
        await tester.runAsync(
          () => settings.update((s) => s.copyWith(collapsedGroups: {'Work'})),
        );
        await pumpHostList(tester, saved: [_alpha, _beta, _gamma, _delta]);

        await chooseFromGroupMenu(tester, 'Connect all');

        // Collapsed, the group has no rows, so no row spinner either: the
        // strip is the only sign anything is happening. Alpha is open
        // already, so it is not one of the three.
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.text('Connecting to Beta (1 of 3)…'), findsOneWidget);
        expect(find.byType(LinearProgressIndicator), findsOneWidget);
        expect(find.widgetWithText(TextButton, 'Cancel'), findsOneWidget);

        betaHeld.complete();
        await settle(tester);

        expect(ssh.dialled, ['b', 'c']);
        expect(find.text('Connecting to Gamma (2 of 3)…'), findsOneWidget);
        expect(find.textContaining('Connecting to Beta'), findsNothing);

        gammaHeld.complete();
        await settle(tester);

        expect(ssh.dialled, ['b', 'c', 'd']);
        expect(find.byType(SessionsScreen), findsOneWidget);
        expect(sessions.length, 4);
      },
    );

    testWidgets(
      'Cancel stops before the next host, and keeps the one already '
      'dialling if it connects',
      (tester) async {
        final betaHeld = Completer<void>();
        ssh.held['b'] = betaHeld;
        // Either would be reported if it were tried.
        ssh.failures['c'] = const SshConnectionException('No route to host.');
        await pumpHostList(
          tester,
          saved: [_beta, _gamma, _delta],
          withoutCredentials: {'d'},
        );

        await chooseFromGroupMenu(tester, 'Connect all');
        expect(find.text('Connecting to Beta (1 of 3)…'), findsOneWidget);

        final cancel = find.widgetWithText(TextButton, 'Cancel');
        await tester.tap(cancel);
        await settle(tester);

        // Beta's dial cannot be called back, so the strip stays until it
        // ends, with Cancel no longer offered.
        expect(find.text('Connecting to Beta (1 of 3)…'), findsOneWidget);
        expect(tester.widget<TextButton>(cancel).onPressed, isNull);

        betaHeld.complete();
        await settle(tester);

        expect(ssh.dialled, ['b']);
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.byType(SessionsScreen), findsOneWidget);
        expect(sessions.length, 1);
        expect(sessions.liveForHost('b'), hasLength(1));
      },
    );

    testWidgets(
      'after Cancel, reports only a host that was tried and failed, with '
      'the strip gone',
      (tester) async {
        final betaHeld = Completer<void>();
        ssh.held['b'] = betaHeld;
        ssh.failures['b'] = const SshConnectionException(
          'Connection timed out.',
        );
        ssh.failures['c'] = const SshConnectionException('No route to host.');
        await pumpHostList(
          tester,
          saved: [_beta, _gamma, _delta],
          withoutCredentials: {'d'},
        );

        await chooseFromGroupMenu(tester, 'Connect all');
        await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
        await settle(tester);
        betaHeld.complete();
        await settle(tester);

        expect(ssh.dialled, ['b']);
        expect(find.text('1 host did not connect'), findsOneWidget);
        final summary = find.byType(AlertDialog);
        expect(
          find.descendant(of: summary, matching: find.text('Beta')),
          findsOneWidget,
        );
        for (final never in ['Gamma', 'Delta', 'No route to host.']) {
          expect(
            find.descendant(of: summary, matching: find.text(never)),
            findsNothing,
            reason: never,
          );
        }
        // The list is still on screen behind the summary, so this is the
        // strip really gone, not just covered by another route.
        expect(find.textContaining('Connecting to'), findsNothing);
        expect(find.byType(LinearProgressIndicator), findsNothing);

        await tester.tap(find.text('OK'));
        await settle(tester);

        expect(find.byType(SessionsScreen), findsNothing);
        expect(sessions.isEmpty, isTrue);
        expect(find.textContaining('Connecting to'), findsNothing);
      },
    );

    testWidgets(
      'wraps the strip rather than cut off the count, for a host with no '
      'label on a narrow phone',
      (tester) async {
        // With no label the strip names the host by its whole target, and
        // the count comes after it, where an ellipsis would cut first.
        const bare = Host(
          id: 'x',
          label: '',
          hostname: '192.168.100.200',
          port: 22,
          username: 'admin',
          authMethod: SshAuthMethod.password,
          group: 'Work',
        );
        final bareHeld = Completer<void>();
        ssh.held['x'] = bareHeld;
        await pumpHostList(
          tester,
          saved: [bare, _beta],
          size: const Size(360, 900),
        );

        await chooseFromGroupMenu(tester, 'Connect all');

        final strip = find.text(
          'Connecting to admin@192.168.100.200 (1 of 2)…',
        );
        expect(strip, findsOneWidget);
        final paragraph = tester.renderObject<RenderParagraph>(strip);
        expect(paragraph.didExceedMaxLines, isFalse);
        // The last character is laid out inside the text's own box, so the
        // count is on screen and not clipped away below it.
        final length = paragraph.text.toPlainText().length;
        final last = paragraph.getBoxesForSelection(
          TextSelection(baseOffset: length - 1, extentOffset: length),
        );
        expect(last, isNotEmpty);
        expect(last.last.bottom, lessThanOrEqualTo(paragraph.size.height));
        expect(last.last.right, lessThanOrEqualTo(paragraph.size.width));
        expect(tester.takeException(), isNull);

        bareHeld.complete();
        await settle(tester);

        expect(ssh.dialled, ['x', 'b']);
        expect(find.byType(SessionsScreen), findsOneWidget);
      },
    );

    testWidgets('with every host already open, just shows the sessions', (
      tester,
    ) async {
      openSession(_alpha);
      final beta = openSession(_beta);
      await pumpHostList(tester, saved: [_alpha, _beta]);

      await chooseFromGroupMenu(tester, 'Connect all');

      expect(ssh.dialled, isEmpty);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byType(SessionsScreen), findsOneWidget);
      expect(sessions.length, 2);
      expect(sessions.active, beta);
    });

    testWidgets('with nothing connected, reports and stays on the list', (
      tester,
    ) async {
      ssh.failures['b'] = const SshConnectionException('No route to host.');
      ssh.failures['c'] = StateError('The keyring is locked.');
      await pumpHostList(tester, saved: [_beta, _gamma]);

      await chooseFromGroupMenu(tester, 'Connect all');

      expect(find.text('2 hosts did not connect'), findsOneWidget);
      expect(find.text('No route to host.'), findsOneWidget);
      // An unexpected error keeps what actually went wrong, not just the
      // generic line.
      expect(
        find.text('Something went wrong while connecting.'),
        findsOneWidget,
      );
      expect(find.text('Bad state: The keyring is locked.'), findsOneWidget);
      // The run is over by the time it reports, so the strip is gone from
      // the list behind the summary.
      expect(find.textContaining('Connecting to'), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      await tester.tap(find.text('OK'));
      await settle(tester);

      expect(find.byType(SessionsScreen), findsNothing);
      expect(sessions.isEmpty, isTrue);
    });
  });

  testWidgets('Push files… opens the fan-out push for the group\'s hosts', (
    tester,
  ) async {
    await pumpHostList(
      tester,
      saved: [_alpha, _beta, _host('x', 'Loose box', group: null)],
    );

    await chooseFromGroupMenu(tester, 'Push files…');

    final push = tester.widget<FleetPushScreen>(find.byType(FleetPushScreen));
    expect([for (final h in push.hosts) h.id], ['a', 'b']);
  });

  group('Upload files…', () {
    Future<void> openHostSheet(WidgetTester tester, String label) async {
      await tester.longPress(find.text(label));
      await settle(tester);
    }

    testWidgets('sits right after Browse files in the host sheet', (
      tester,
    ) async {
      await pumpHostList(tester, saved: [_alpha]);
      await openHostSheet(tester, 'Alpha');

      final sheet = find.byType(BottomSheet);
      final upload = find.descendant(
        of: sheet,
        matching: find.text('Upload files…'),
      );
      expect(upload, findsOneWidget);
      expect(
        find.descendant(
          of: sheet,
          matching: find.text(
            'Pick files, then choose the folder on the server',
          ),
        ),
        findsOneWidget,
      );
      final tiles = tester
          .widgetList<ListTile>(
            find.descendant(of: sheet, matching: find.byType(ListTile)),
          )
          .map((tile) => (tile.title! as Text).data)
          .toList();
      expect(tiles.indexOf('Upload files…'), tiles.indexOf('Browse files') + 1);
    });

    testWidgets(
      'on a host already open, hands the files to that session\'s browser '
      'without asking',
      (tester) async {
        final alpha = openSession(_alpha);
        openSession(_beta); // in front
        final storage = _PickingStorage(_picked);
        await pumpHostList(
          tester,
          saved: [_alpha, _beta],
          deviceStorage: storage,
        );

        await openHostSheet(tester, 'Alpha');
        await tester.tap(find.text('Upload files…'));
        await settle(tester);

        expect(storage.picks, 1);
        expect(ssh.dialled, isEmpty);
        expect(find.text('Already connected'), findsNothing);
        expect(alpha.controller.pendingUpload?.files, _picked);
        expect(alpha.view, SessionView.files);
        expect(sessions.active, alpha);
        expect(sessions.length, 2);
        expect(find.byType(SessionsScreen), findsOneWidget);
      },
    );

    testWidgets(
      'on a host not open, connects into its file browser holding the files',
      (tester) async {
        final storage = _PickingStorage(_picked);
        await pumpHostList(tester, saved: [_beta], deviceStorage: storage);

        await openHostSheet(tester, 'Beta');
        await tester.tap(find.text('Upload files…'));
        await settle(tester);

        expect(ssh.dialled, ['b']);
        final session = sessions.liveForHost('b').single;
        expect(session.view, SessionView.files);
        expect(session.controller.pendingUpload?.files, _picked);
        expect(find.byType(SessionsScreen), findsOneWidget);
      },
    );

    testWidgets(
      'on a host that fails to connect, Try again still holds the files',
      (tester) async {
        ssh.failures['b'] = const SshConnectionException(
          'Connection timed out.',
        );
        final storage = _PickingStorage(_picked);
        await pumpHostList(tester, saved: [_beta], deviceStorage: storage);

        await openHostSheet(tester, 'Beta');
        await tester.tap(find.text('Upload files…'));
        await settle(tester);

        expect(find.text('Connection timed out.'), findsOneWidget);
        expect(sessions.isEmpty, isTrue);

        ssh.failures.remove('b');
        await tester.tap(find.text('Try again'));
        await settle(tester);

        expect(ssh.dialled, ['b', 'b']);
        expect(storage.picks, 1);
        final session = sessions.liveForHost('b').single;
        expect(session.view, SessionView.files);
        expect(session.controller.pendingUpload?.files, _picked);
        expect(find.byType(SessionsScreen), findsOneWidget);
      },
    );

    testWidgets('picking nothing does nothing', (tester) async {
      final storage = _PickingStorage(const []);
      await pumpHostList(tester, saved: [_beta], deviceStorage: storage);

      await openHostSheet(tester, 'Beta');
      await tester.tap(find.text('Upload files…'));
      await settle(tester);

      expect(storage.picks, 1);
      expect(ssh.dialled, isEmpty);
      expect(sessions.isEmpty, isTrue);
      expect(find.byType(SessionsScreen), findsNothing);
    });

    testWidgets('a picker that fails says why', (tester) async {
      final storage = _PickingStorage(
        const [],
        error: const DeviceStorageException('Could not read the file.'),
      );
      await pumpHostList(tester, saved: [_beta], deviceStorage: storage);

      await openHostSheet(tester, 'Beta');
      await tester.tap(find.text('Upload files…'));
      await settle(tester);

      expect(find.text('Could not read the file.'), findsOneWidget);
      expect(ssh.dialled, isEmpty);
    });
  });

  // An agent host keeps no secret, so "nothing saved" is its normal state:
  // every way in once answered it with "No saved credentials".
  group('a host that signs in with the OS agent', () {
    final agent = Host(
      id: 'g',
      label: 'Agent box',
      hostname: 'g.example.test',
      port: 22,
      username: 'ops',
      authMethod: SshAuthMethod.agent,
      group: 'Work',
    );

    testWidgets('connects from a tap with nothing saved for it', (
      tester,
    ) async {
      await pumpHostList(tester, saved: [agent], withoutCredentials: {'g'});

      await tester.tap(find.text('Agent box'));
      await settle(tester);

      expect(find.text('No saved credentials for this host.'), findsNothing);
      expect(ssh.dialled, ['g']);
      expect(sessions.liveForHost('g'), hasLength(1));
      expect(find.byType(SessionsScreen), findsOneWidget);
    });

    testWidgets('is signed in to by Connect all, while a password host with '
        'nothing saved is still reported', (tester) async {
      await pumpHostList(
        tester,
        saved: [agent, _beta],
        withoutCredentials: {'g', 'b'},
      );

      await chooseFromGroupMenu(tester, 'Connect all');

      expect(ssh.dialled, ['g']);
      expect(sessions.liveForHost('g'), hasLength(1));
      expect(find.textContaining('Beta'), findsWidgets);
      expect(find.text('No saved credentials for this host.'), findsOneWidget);
    });
  });
}
