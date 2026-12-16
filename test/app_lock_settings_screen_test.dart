import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:secure_shell_go/l10n/l10n.dart';
import 'package:secure_shell_go/models/app_settings.dart';
import 'package:secure_shell_go/screens/settings_screen.dart';
import 'package:secure_shell_go/services/app_lock.dart';
import 'package:secure_shell_go/services/app_lock_controller.dart';
import 'package:secure_shell_go/services/app_lock_reset.dart';
import 'package:secure_shell_go/services/host_store.dart';
import 'package:secure_shell_go/services/known_hosts_service.dart';
import 'package:secure_shell_go/services/linux_app_lock.dart';
import 'package:secure_shell_go/services/settings_store.dart';
import 'package:secure_shell_go/services/tunnel_runtime.dart';
import 'package:secure_shell_go/services/tunnel_store.dart';
import 'package:secure_shell_go/theme.dart';

import 'app_lock_passcode_test.dart' show MemoryStorage, NoReader, storeOn;
import 'support/temp_dir.dart';

class AndroidLike implements AppLockAuthenticator, AppLockMethodsProvider {
  AndroidLike(this.found);
  final List<AppLockMethod> found;
  @override
  Future<AppLockSupport> support() async => AppLockSupport.available;
  @override
  Future<AppLockOutcome> authenticate({required String reason}) async =>
      AppLockOutcome.cancelled;
  @override
  Future<void> setSecureDisplay(bool enabled) async {}
  @override
  Future<List<AppLockMethod>> methods() async => found;
}

void main() {
  late Directory dir;
  late SettingsStore store;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('app_lock_settings_screen');
    store = SettingsStore(file: File('${dir.path}/settings.json'));
  });

  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    store.dispose();
    await deleteTempDir(dir);
  });

  Future<void> show(WidgetTester tester, AppLockController lock) async {
    final hosts = HostStore(file: File('${dir.path}/hosts.json'));
    final tunnels = TunnelRuntime(
      profiles: TunnelStore(file: File('${dir.path}/tunnels.json')),
      support: TunnelSupport(
        lookupHost: hosts.get,
        loadCredentials: (id) async => null,
      ),
    );
    addTearDown(tunnels.dispose);
    await tester.runAsync(store.ensureLoaded);
    tester.view.physicalSize = const Size(800, 6000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.themeFor(UiStyle.aurora, Brightness.dark),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: SettingsScreen(
          settingsStore: store,
          knownHosts: KnownHostsService(file: File('${dir.path}/kh.json')),
          appLock: lock,
          tunnels: tunnels,
          hostStore: hosts,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('Android: lists the hardware and offers the basic-face switch', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() {});
    final lock = AppLockController(
      authenticator: AndroidLike([
        AppLockMethod.fingerprint,
        AppLockMethod.face,
      ]),
    );
    addTearDown(lock.dispose);
    await show(tester, lock);

    expect(
      find.text('Uses fingerprint, face or your screen lock'),
      findsOneWidget,
    );
    expect(find.text('Allow basic face unlock'), findsOneWidget);
    expect(
      find.text(
        "Lets face unlock work on phones where it isn't rated as secure "
        'as fingerprint. Easier to fool with a photo.',
      ),
      findsOneWidget,
    );

    await tester.tap(find.text('Allow basic face unlock'));
    await tester.pumpAndSettle();
    expect(store.current.appLockAllowBasicBiometrics, isTrue);
    await tester.tap(find.text('Allow basic face unlock'));
    await tester.pumpAndSettle();
    expect(store.current.appLockAllowBasicBiometrics, isFalse);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets(
    'Android with no hardware list falls back to the plain subtitle',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() {});
      final lock = AppLockController(authenticator: AndroidLike(const []));
      addTearDown(lock.dispose);
      await show(tester, lock);
      debugDefaultTargetPlatformOverride = null;
      expect(
        find.text("Ask for this device's unlock method before showing the app"),
        findsOneWidget,
      );
    },
  );

  testWidgets('Linux: no basic-face switch', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    final lock = AppLockController(
      authenticator: LinuxAppLock(
        passcodes: storeOn(MemoryStorage()),
        fingerprint: NoReader(),
      ),
    );
    addTearDown(lock.dispose);
    await show(tester, lock);
    expect(find.text('Allow basic face unlock'), findsNothing);
    expect(
      find.text('Uses fingerprint, face or your screen lock'),
      findsNothing,
    );
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('Linux: turning it on asks for a passcode twice, six or more', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    final storage = MemoryStorage();
    final lock = AppLockController(
      authenticator: LinuxAppLock(
        passcodes: storeOn(storage),
        fingerprint: NoReader(),
      ),
    );
    addTearDown(lock.dispose);
    await show(tester, lock);

    await tester.tap(find.widgetWithText(SwitchListTile, 'App lock'));
    await tester.pumpAndSettle();
    expect(find.text('Set an app passcode'), findsOneWidget);

    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'abc');
    await tester.enterText(fields.at(1), 'abc');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('Use at least 6 characters.'), findsOneWidget);

    await tester.enterText(fields.at(0), 'correct horse');
    await tester.enterText(fields.at(1), 'correct hors');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('The two passcodes do not match.'), findsOneWidget);
    expect(store.current.appLockEnabled, isFalse);
    expect(storage.data, isEmpty);

    await tester.enterText(fields.at(1), 'correct horse');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(store.current.appLockEnabled, isTrue);
    expect(storage.data.keys, ['app_lock_passcode']);
    for (var i = 0; i < 3; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pumpAndSettle();
    }
    expect(find.text('Change passcode'), findsOneWidget);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('Linux: after --reset-app-lock the switch reads off, and '
      'turning it on asks for a new passcode', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    final storage = MemoryStorage();
    final auth = LinuxAppLock(
      passcodes: storeOn(storage),
      fingerprint: NoReader(),
    );
    await tester.runAsync(() async {
      await auth.setPasscode('forgotten one');
      // The settings file still says "on": the reset never writes it.
      await store.save(const AppSettings(appLockEnabled: true));
      expect(
        await AppLockReset.removePasscode(storage),
        AppLockResetResult.removed,
      );
    });
    final lock = AppLockController(
      authenticator: LinuxAppLock(
        passcodes: storeOn(storage),
        fingerprint: NoReader(),
      ),
    );
    addTearDown(lock.dispose);
    await show(tester, lock);
    for (var i = 0; i < 3; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pumpAndSettle();
    }

    final toggle = find.widgetWithText(SwitchListTile, 'App lock');
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
    expect(tester.widget<SwitchListTile>(toggle).onChanged, isNotNull);
    expect(find.text('Change passcode'), findsNothing);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('Set an app passcode'), findsOneWidget);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets(
    'Linux: changing and turning off both need the current passcode',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      final storage = MemoryStorage();
      final auth = LinuxAppLock(
        passcodes: storeOn(storage),
        fingerprint: NoReader(),
      );
      await tester.runAsync(() => auth.setPasscode('correct horse'));
      await tester.runAsync(
        () => store.save(const AppSettings(appLockEnabled: true)),
      );
      final lock = AppLockController(authenticator: auth);
      addTearDown(lock.dispose);
      await show(tester, lock);

      await tester.tap(find.text('Change passcode'));
      await tester.pumpAndSettle();
      var fields = find.byType(TextField);
      await tester.enterText(fields.at(0), 'not it at all');
      await tester.enterText(fields.at(1), 'battery staple');
      await tester.enterText(fields.at(2), 'battery staple');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(find.text('That passcode is not right.'), findsOneWidget);

      await tester.enterText(fields.at(0), 'correct horse');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(find.text('Current passcode'), findsNothing);
      expect(
        await auth.checkPasscode('battery staple'),
        AppLockOutcome.success,
      );

      await tester.tap(find.widgetWithText(SwitchListTile, 'App lock'));
      await tester.pumpAndSettle();
      fields = find.byType(TextField);
      await tester.enterText(fields.at(0), 'wrong wrong');
      await tester.tap(find.text('Turn off'));
      await tester.pumpAndSettle();
      expect(find.text('That passcode is not right.'), findsOneWidget);
      expect(store.current.appLockEnabled, isTrue);

      await tester.enterText(fields.at(0), 'battery staple');
      await tester.tap(find.text('Turn off'));
      await tester.pumpAndSettle();
      expect(store.current.appLockEnabled, isFalse);
      expect(storage.data, isEmpty);
      debugDefaultTargetPlatformOverride = null;
    },
  );
}
