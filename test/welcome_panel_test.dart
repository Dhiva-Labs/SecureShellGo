import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:secure_shell_go/models/app_settings.dart';
import 'package:secure_shell_go/models/host.dart';
import 'package:secure_shell_go/models/host_ai_access.dart';
import 'package:secure_shell_go/screens/host_edit_screen.dart';
import 'package:secure_shell_go/screens/host_list_screen.dart';
import 'package:secure_shell_go/services/credential_store.dart';
import 'package:secure_shell_go/services/host_grouping.dart';
import 'package:secure_shell_go/services/host_store.dart';
import 'package:secure_shell_go/services/known_hosts_service.dart';
import 'package:secure_shell_go/services/session_manager.dart';
import 'package:secure_shell_go/services/settings_store.dart';
import 'package:secure_shell_go/services/ssh_service.dart';
import 'package:secure_shell_go/theme.dart';
import 'package:secure_shell_go/widgets/host_list_presentation.dart';
import 'package:secure_shell_go/widgets/welcome_panel.dart';

import 'support/settle.dart';

class _MemoryBackend implements SecureStorageBackend {
  final Map<String, String> data = {};

  @override
  Future<void> write(String key, String value) async => data[key] = value;

  @override
  Future<String?> read(String key) async => data[key];

  @override
  Future<void> delete(String key) async => data.remove(key);
}

Host _host(String id, {String? label, DateTime? last, String? group}) => Host(
  id: id,
  label: label ?? 'Host $id',
  hostname: '$id.example.org',
  port: 22,
  username: 'ops',
  authMethod: SshAuthMethod.password,
  lastConnectedAt: last,
  group: group,
);

void main() {
  const styles = [UiStyle.aurora, UiStyle.aws, UiStyle.gcp];
  const sizes = [Size(360, 740), Size(1280, 800)];

  void useView(WidgetTester tester, Size size) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  Widget panelApp(
    ThemeData theme, {
    VoidCallback? onAdd,
    VoidCallback? onQuick,
    VoidCallback? onImport,
    VoidCallback? onRestore,
    bool disableAnimations = false,
  }) => MaterialApp(
    theme: theme,
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(
        context,
      ).copyWith(disableAnimations: disableAnimations),
      child: child!,
    ),
    home: Scaffold(
      body: CustomScrollView(
        slivers: [
          SliverFillRemaining(
            hasScrollBody: false,
            child: WelcomePanel(
              onAddHost: onAdd ?? () {},
              onQuickConnect: onQuick ?? () {},
              onImportSshConfig: onImport,
              onRestoreBackup: onRestore,
            ),
          ),
        ],
      ),
    ),
  );

  group('WelcomePanel layout', () {
    for (final style in styles) {
      for (final brightness in Brightness.values) {
        for (final size in sizes) {
          testWidgets(
            '${style.name} ${brightness.name} ${size.width.toInt()}x${size.height.toInt()}',
            (tester) async {
              useView(tester, size);
              await tester.pumpWidget(
                panelApp(
                  AppTheme.themeFor(style, brightness),
                  onImport: () {},
                  onRestore: () {},
                ),
              );
              await tester.pump(const Duration(milliseconds: 300));
              expect(tester.takeException(), isNull);

              expect(find.text('Your servers, one tap away'), findsOneWidget);
              expect(find.text('Encrypted on this device'), findsOneWidget);
              expect(find.text('Open source'), findsOneWidget);
              expect(find.text('No account, no ads'), findsOneWidget);
              for (final label in [
                'Add host',
                'Quick connect',
                'Import from ~/.ssh/config',
                'Restore a backup',
              ]) {
                final finder = find.text(label);
                expect(finder, findsOneWidget, reason: label);
                await tester.ensureVisible(finder);
                await tester.pump();
                final rect = tester.getRect(finder);
                expect(
                  Offset.zero & size,
                  predicate<Rect>((r) => r.contains(rect.center)),
                  reason: '$label is on screen',
                );
              }
              // The theme's full-width filled buttons must come out bounded.
              final add = tester.getSize(
                find.ancestor(
                  of: find.text('Add host'),
                  matching: find.byType(FilledButton),
                ),
              );
              expect(add.width, lessThanOrEqualTo(420));
              expect(add.height, greaterThanOrEqualTo(40));
              expect(tester.takeException(), isNull);
            },
          );
        }
      }
    }

    testWidgets('a short, wide window drops the hero mark', (tester) async {
      useView(tester, const Size(800, 400));
      await tester.pumpWidget(
        panelApp(AppTheme.themeFor(UiStyle.aurora, Brightness.dark)),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byIcon(Icons.terminal_rounded), findsNothing);
      expect(find.text('Add host'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a wide window puts the panel in one card', (tester) async {
      useView(tester, const Size(1280, 800));
      await tester.pumpWidget(
        panelApp(AppTheme.themeFor(UiStyle.aurora, Brightness.light)),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.descendant(
          of: find.byType(WelcomePanel),
          matching: find.byType(Card),
        ),
        findsOneWidget,
      );
    });
  });

  group('WelcomePanel actions', () {
    testWidgets('each button calls its callback', (tester) async {
      useView(tester, const Size(1280, 800));
      final calls = <String>[];
      await tester.pumpWidget(
        panelApp(
          AppTheme.themeFor(UiStyle.aurora, Brightness.dark),
          onAdd: () => calls.add('add'),
          onQuick: () => calls.add('quick'),
          onImport: () => calls.add('import'),
          onRestore: () => calls.add('restore'),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      for (final label in [
        'Add host',
        'Quick connect',
        'Import from ~/.ssh/config',
        'Restore a backup',
      ]) {
        await tester.tap(find.text(label));
      }
      expect(calls, ['add', 'quick', 'import', 'restore']);
    });

    testWidgets('import and restore are hidden when null', (tester) async {
      useView(tester, const Size(360, 740));
      await tester.pumpWidget(
        panelApp(AppTheme.themeFor(UiStyle.aurora, Brightness.dark)),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Add host'), findsOneWidget);
      expect(find.text('Quick connect'), findsOneWidget);
      expect(find.text('Import from ~/.ssh/config'), findsNothing);
      expect(find.text('Restore a backup'), findsNothing);
    });
  });

  group('WelcomePanel motion', () {
    double opacity(WidgetTester tester) => tester
        .widget<Opacity>(
          find.descendant(
            of: find.byType(WelcomePanel),
            matching: find.byType(Opacity),
          ),
        )
        .opacity;

    testWidgets('fades in over 240ms', (tester) async {
      useView(tester, const Size(360, 740));
      await tester.pumpWidget(
        panelApp(AppTheme.themeFor(UiStyle.aurora, Brightness.dark)),
      );
      expect(opacity(tester), lessThan(1));
      await tester.pump(const Duration(milliseconds: 300));
      expect(opacity(tester), 1);
    });

    testWidgets('with animations disabled, is final at once', (tester) async {
      useView(tester, const Size(360, 740));
      await tester.pumpWidget(
        panelApp(
          AppTheme.themeFor(UiStyle.aurora, Brightness.dark),
          disableAnimations: true,
        ),
      );
      expect(opacity(tester), 1);
    });
  });

  group('HostRecentsRow.pick', () {
    final now = DateTime(2026, 12, 1, 12);
    List<Host> hosts({required int total, required int connected}) => [
      for (var i = 0; i < total; i++)
        _host(
          'h$i',
          last: i < connected ? now.subtract(Duration(hours: i)) : null,
        ),
    ];

    test('needs 6 hosts, 2 of them connected', () {
      expect(
        HostRecentsRow.pick(hosts(total: 5, connected: 5), width: 800),
        isEmpty,
      );
      expect(
        HostRecentsRow.pick(hosts(total: 6, connected: 1), width: 800),
        isEmpty,
      );
      expect(
        HostRecentsRow.pick(hosts(total: 6, connected: 2), width: 800),
        hasLength(2),
      );
    });

    test('newest first, 4 under 600dp and 6 otherwise', () {
      final all = hosts(total: 9, connected: 9).reversed.toList();
      final narrow = HostRecentsRow.pick(all, width: 599);
      expect(narrow.map((h) => h.id), ['h0', 'h1', 'h2', 'h3']);
      expect(HostRecentsRow.pick(all, width: 600), hasLength(6));
    });
  });

  group('live dot', () {
    testWidgets('marks only a host with a live session', (tester) async {
      useView(tester, const Size(360, 740));
      final semantics = tester.ensureSemantics();
      final sections = HostGrouping.buildSections([
        _host('a'),
        _host('b'),
      ], query: '');
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.themeFor(UiStyle.aurora, Brightness.dark),
          home: Scaffold(
            body: CustomScrollView(
              slivers: HostListPresentation.buildSectionSlivers(
                sections: sections,
                style: UiStyle.aurora,
                width: 360,
                searching: false,
                isCollapsed: (_) => false,
                connectingHostId: null,
                liveHostIds: const {'a'},
                actions: HostListActions(
                  onToggleSection: (_) {},
                  onRenameGroup: (_) {},
                  onDeleteGroup: (_) {},
                  onConnect: (_) {},
                  onHostMenu: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      expect(
        find.byWidgetPredicate(
          (w) => w is Semantics && w.properties.label == 'Connected',
        ),
        findsOneWidget,
      );
      expect(
        find.text('H'),
        findsNWidgets(2),
        reason: 'initials of the avatars',
      );
      semantics.dispose();
    });
  });

  group('host list screen', () {
    late Directory dir;
    late SettingsStore settings;
    late HostStore store;
    late KnownHostsService knownHosts;
    late _MemoryBackend backend;
    late CredentialStore credentials;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('welcome_panel_test');
      settings = SettingsStore(
        file: File('${dir.path}/${SettingsStore.fileName}'),
      );
      store = HostStore(file: File('${dir.path}/${HostStore.fileName}'));
      knownHosts = KnownHostsService(
        file: File('${dir.path}/${KnownHostsService.fileName}'),
      );
      backend = _MemoryBackend();
      credentials = CredentialStore(backend: backend);
    });

    tearDown(() async {
      settings.dispose();
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    Future<void> pumpList(
      WidgetTester tester,
      List<Host> saved, {
      Size size = const Size(1280, 900),
      TargetPlatform platform = TargetPlatform.linux,
    }) async {
      useView(tester, size);
      final sessions = SessionManager();
      addTearDown(sessions.dispose);
      await tester.runAsync(() async {
        for (final host in saved) {
          await store.add(host);
        }
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.themeFor(
            UiStyle.aurora,
            Brightness.dark,
          ).copyWith(platform: platform),
          home: HostListScreen(
            hostStore: store,
            credentialStore: credentials,
            knownHosts: knownHosts,
            sshService: SshService(knownHosts: knownHosts),
            settingsStore: settings,
            sessions: sessions,
          ),
        ),
      );
      await settleIo(tester);
      await tester.pump(const Duration(milliseconds: 600));
    }

    testWidgets('no hosts: welcome panel, no search, FAB or select icon', (
      tester,
    ) async {
      await pumpList(tester, const []);
      expect(find.text('Your servers, one tap away'), findsOneWidget);
      expect(find.byType(FloatingActionButton), findsNothing);
      expect(find.byIcon(Icons.checklist_outlined), findsNothing);
      expect(find.byIcon(Icons.search), findsNothing);
      // Quick connect keeps its bar; the panel's button adds no second field.
      expect(find.byType(TextField), findsOneWidget);
      expect(find.text('Import from ~/.ssh/config'), findsOneWidget);
      expect(find.text('Restore a backup'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('the panel Quick connect button focuses the bar', (
      tester,
    ) async {
      await pumpList(tester, const []);
      final field = find.byType(TextField);
      expect(tester.widget<TextField>(field).focusNode!.hasFocus, isFalse);
      await tester.tap(
        find.ancestor(
          of: find.text('Quick connect'),
          matching: find.byType(FilledButton),
        ),
      );
      await tester.pump();
      expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    });

    testWidgets('import is hidden where there is no ~/.ssh/config', (
      tester,
    ) async {
      await pumpList(
        tester,
        const [],
        size: const Size(360, 740),
        platform: TargetPlatform.android,
      );
      expect(find.text('Add host'), findsOneWidget);
      expect(find.text('Import from ~/.ssh/config'), findsNothing);
    });

    testWidgets('with hosts: search, extended FAB from 600dp', (tester) async {
      await pumpList(tester, [_host('a')]);
      expect(find.text('Your servers, one tap away'), findsNothing);
      expect(find.byIcon(Icons.search), findsOneWidget);
      expect(find.byIcon(Icons.checklist_outlined), findsOneWidget);
      final fab = find.byType(FloatingActionButton);
      expect(fab, findsOneWidget);
      expect(
        find.descendant(of: fab, matching: find.text('Add host')),
        findsOneWidget,
      );
    });

    testWidgets('on a phone the FAB is just the plus', (tester) async {
      await pumpList(tester, [_host('a')], size: const Size(360, 740));
      final fab = find.byType(FloatingActionButton);
      expect(fab, findsOneWidget);
      expect(
        find.descendant(of: fab, matching: find.text('Add host')),
        findsNothing,
      );
    });

    final now = DateTime.now();
    List<Host> six({required int connected}) => [
      for (var i = 0; i < 6; i++)
        _host(
          'h$i',
          label: 'Server ${String.fromCharCode(65 + i)}',
          last: i < connected ? now.subtract(Duration(hours: i + 1)) : null,
        ),
    ];

    testWidgets('recents row shows from 6 hosts with 2 connected', (
      tester,
    ) async {
      await pumpList(tester, six(connected: 3));
      expect(find.text('Recent'), findsOneWidget);
    });

    testWidgets('recents row is hidden with too few connected hosts', (
      tester,
    ) async {
      await pumpList(tester, six(connected: 1));
      expect(find.text('Recent'), findsNothing);
    });

    testWidgets('recents row is hidden while searching', (tester) async {
      await pumpList(tester, six(connected: 3));
      expect(find.text('Recent'), findsOneWidget);
      await tester.enterText(
        find.widgetWithIcon(TextField, Icons.search),
        'Server',
      );
      await tester.pump();
      expect(find.text('Recent'), findsNothing);
    });

    testWidgets('recents row is hidden in selection mode', (tester) async {
      await pumpList(tester, six(connected: 3));
      await tester.tap(find.byIcon(Icons.checklist_outlined));
      await tester.pump();
      expect(find.text('Recent'), findsNothing);
    });

    testWidgets('Duplicate opens a prefilled form without secrets', (
      tester,
    ) async {
      final original = Host(
        id: 'orig',
        label: 'Build box',
        hostname: 'build.example.org',
        port: 2222,
        username: 'ci',
        authMethod: SshAuthMethod.password,
        lastConnectedAt: DateTime(2026, 1, 1),
        group: 'CI',
        aiAccess: HostAiAccess.fullControl,
      );
      await tester.runAsync(
        () => credentials.save(
          'orig',
          const SshCredentials(password: 'hunter2-secret'),
        ),
      );
      await pumpList(tester, [original]);

      await tester.longPress(find.text('Build box'));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('Duplicate'));
      await settleIo(tester, rounds: 10);
      await tester.pump(const Duration(milliseconds: 600));

      expect(find.byType(HostEditScreen), findsOneWidget);
      final screen = tester.widget<HostEditScreen>(find.byType(HostEditScreen));
      expect(screen.host, isNull, reason: 'a new host, not an edit');
      expect(screen.template!.id, isNot('orig'));
      expect(screen.template!.lastConnectedAt, isNull);
      expect(screen.template!.aiAccess, HostAiAccess.off);

      final texts = [
        for (final e in tester.widgetList<EditableText>(
          find.byType(EditableText),
        ))
          e.controller.text,
      ];
      expect(texts, contains('Build box (copy)'));
      expect(texts, contains('build.example.org'));
      expect(texts, contains('2222'));
      expect(texts, contains('ci'));
      expect(texts.any((t) => t.contains('hunter2')), isFalse);
      expect(await tester.runAsync(store.all), hasLength(1));
    });
  });
}
