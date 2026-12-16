import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:secure_shell_go/l10n/l10n.dart';
import 'package:secure_shell_go/models/app_settings.dart';
import 'package:secure_shell_go/services/app_lock.dart';
import 'package:secure_shell_go/services/app_lock_controller.dart';
import 'package:secure_shell_go/services/app_lock_passcode.dart';
import 'package:secure_shell_go/services/app_lock_reset.dart';
import 'package:secure_shell_go/services/linux_app_lock.dart';
import 'package:secure_shell_go/services/secure_storage_backend.dart';
import 'package:secure_shell_go/theme.dart';
import 'package:secure_shell_go/widgets/app_lock_gate.dart';

import 'app_lock_passcode_test.dart' show MemoryStorage, NoReader, storeOn;

/// A store whose delete does nothing and says nothing, as the real
/// backends' best-effort delete can.
class StubbornStorage extends MemoryStorage {
  @override
  Future<void> delete(String key) async {}
}

/// A store that cannot be reached at all.
class BrokenStorage extends MemoryStorage {
  @override
  Future<String?> readQuiet(String key) async =>
      throw const SecureStorageUnavailableException('no keyring');
}

/// Like a locked keyring the desktop unlocks when asked: the quiet read is
/// refused, the ordinary one (which raises the system prompt) works.
class UnlockOnAskStorage extends MemoryStorage {
  bool unlocked = false;

  @override
  Future<String?> read(String key) async {
    plainReads++;
    unlocked = true;
    return data[key];
  }

  @override
  Future<String?> readQuiet(String key) async {
    if (!unlocked) {
      throw const SecureStorageSealed(SecureStorageSealedKind.keyring);
    }
    return data[key];
  }
}

const passcodeKey = AppLockPasscodeStore.storageKey;

void main() {
  group('isRequest', () {
    test('only the exact flag, alone', () {
      expect(AppLockReset.isRequest(['--reset-app-lock']), isTrue);
    });

    test('anything else starts the app as usual', () {
      for (final args in [
        <String>[],
        ['--reset-app-lock', 'extra'],
        ['extra', '--reset-app-lock'],
        ['--reset-app-lock='],
        ['--reset-app-lock=yes'],
        ['--reset-applock'],
        ['-reset-app-lock'],
        ['reset-app-lock'],
        ['--RESET-APP-LOCK'],
        [' --reset-app-lock'],
        ['file:///home/me/--reset-app-lock'],
        ['ssh://--reset-app-lock'],
      ]) {
        expect(AppLockReset.isRequest(args), isFalse, reason: '$args');
      }
    });
  });

  group('removePasscode', () {
    late MemoryStorage storage;

    setUp(() {
      storage = MemoryStorage()
        ..data['credential:host-1'] = 'host password'
        ..data['credential:host-2:key'] = 'private key';
    });

    test('removes the passcode and leaves every other secret alone', () async {
      await storeOn(storage).set('correct horse');
      expect(storage.data, contains(passcodeKey));

      final result = await AppLockReset.removePasscode(storage);

      expect(result, AppLockResetResult.removed);
      expect(storage.data, {
        'credential:host-1': 'host password',
        'credential:host-2:key': 'private key',
      });
    });

    test('a second run finds nothing and changes nothing', () async {
      await storeOn(storage).set('correct horse');
      await AppLockReset.removePasscode(storage);
      final before = Map.of(storage.data);

      final result = await AppLockReset.removePasscode(storage);

      expect(result, AppLockResetResult.nothingToRemove);
      expect(result.exitCode, 0);
      expect(storage.data, before);
    });

    test('a locked keyring that stays locked removes nothing', () async {
      await storeOn(storage).set('correct horse');
      storage.sealed = true;

      final result = await AppLockReset.removePasscode(storage);

      expect(result, AppLockResetResult.unreadable);
      expect(result.exitCode, 1);
      expect(storage.data, contains(passcodeKey));
    });

    test('a locked keyring the desktop unlocks is asked, then reset', () async {
      final unlocking = UnlockOnAskStorage()
        ..data['credential:host-1'] = 'host password';
      unlocking.data[passcodeKey] = 'hash record';

      final result = await AppLockReset.removePasscode(unlocking);

      expect(result, AppLockResetResult.removed);
      expect(unlocking.plainReads, 1);
      expect(unlocking.data, {'credential:host-1': 'host password'});
    });

    test('a passphrase vault is never asked and nothing is removed', () async {
      await storeOn(storage).set('correct horse');
      storage
        ..sealed = true
        ..sealedKind = SecureStorageSealedKind.vault
        ..plainReads = 0;

      final result = await AppLockReset.removePasscode(storage);

      expect(result, AppLockResetResult.vaultSealed);
      expect(storage.plainReads, 0);
      expect(storage.data, contains(passcodeKey));
    });

    test('a delete that silently fails is reported, not claimed', () async {
      final stubborn = StubbornStorage();
      await storeOn(stubborn).set('correct horse');

      final result = await AppLockReset.removePasscode(stubborn);

      expect(result, AppLockResetResult.unreadable);
    });

    test('a store that cannot be reached is reported', () async {
      final result = await AppLockReset.removePasscode(BrokenStorage());
      expect(result, AppLockResetResult.unreadable);
    });

    test('after a reset the Linux lock has no credential and opens', () async {
      final passcodes = storeOn(storage);
      await passcodes.set('correct horse');
      await AppLockReset.removePasscode(storage);

      // A fresh start, as the app would make after the reset.
      final lock = LinuxAppLock(
        passcodes: storeOn(storage),
        fingerprint: NoReader(),
      );
      expect(await lock.support(), AppLockSupport.noDeviceCredential);
      final controller = AppLockController(authenticator: lock);
      addTearDown(controller.dispose);
      await controller.start(const AppSettings(appLockEnabled: true));
      expect(controller.isLocked, isFalse);
    });
  });

  group('run', () {
    test('refuses without a terminal and changes nothing', () async {
      final storage = MemoryStorage();
      await storeOn(storage).set('correct horse');
      final out = StringBuffer();

      final status = await AppLockReset.run(
        storage: storage,
        hasTerminal: false,
        out: out,
      );

      expect(status, 2);
      expect(storage.data, contains(passcodeKey));
      expect(out.toString(), contains('Nothing was changed'));
    });

    test('from a terminal: removes it and says what happened', () async {
      final storage = MemoryStorage()..data['credential:host-1'] = 'pw';
      await storeOn(storage).set('correct horse');
      final out = StringBuffer();

      final status = await AppLockReset.run(
        storage: storage,
        hasTerminal: true,
        out: out,
      );

      expect(status, 0);
      expect(storage.data, {'credential:host-1': 'pw'});
      expect(out.toString(), contains('saved passwords'));
    });
  });

  group('commandFor', () {
    String? command(Map<String, String> env, {String exe = '/x/y'}) =>
        AppLockReset.commandFor(environment: env, resolvedExecutable: exe);

    test('a snap and a Flatpak go through their own launcher', () {
      expect(
        command({'SNAP_NAME': 'secureshellgo', 'SNAP': '/snap/x'}),
        'snap run secureshellgo --reset-app-lock',
      );
      expect(
        command({'FLATPAK_ID': 'com.dhivalabs.secure_shell_go'}),
        'flatpak run com.dhivalabs.secure_shell_go --reset-app-lock',
      );
    });

    test('an AppImage is named by its file, quoted when it needs to be', () {
      expect(
        command({'APPIMAGE': '/home/me/Apps/SecureShellGo.AppImage'}),
        '/home/me/Apps/SecureShellGo.AppImage --reset-app-lock',
      );
      expect(
        command({'APPIMAGE': "/home/me/My Apps/it's.AppImage"}),
        r"'/home/me/My Apps/it'\''s.AppImage' --reset-app-lock",
      );
    });

    test('otherwise the executable itself', () {
      expect(
        command({}, exe: '/opt/secureshellgo/secure_shell_go'),
        '/opt/secureshellgo/secure_shell_go --reset-app-lock',
      );
    });

    test('nothing off Linux', () {
      expect(
        AppLockReset.commandFor(
          environment: const {},
          resolvedExecutable: 'C:/x.exe',
          isLinux: false,
        ),
        isNull,
      );
    });
  });

  group('the gate', () {
    late AppLockController controller;

    Future<void> lockWith(WidgetTester tester) async {
      late LinuxAppLock lock;
      await tester.runAsync(() async {
        lock = LinuxAppLock(
          passcodes: storeOn(MemoryStorage()),
          fingerprint: NoReader(),
        );
        await lock.setPasscode('correct horse');
      });
      controller = AppLockController(authenticator: lock);
      addTearDown(controller.dispose);
      await controller.start(const AppSettings(appLockEnabled: true));
    }

    Widget app({String? command}) => MaterialApp(
      theme: AppTheme.themeFor(UiStyle.aurora, Brightness.dark),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      builder: (context, child) => AppLockGate(
        controller: controller,
        passcodeResetCommand: command,
        child: child ?? const SizedBox.shrink(),
      ),
      home: const Scaffold(body: Text('behind')),
    );

    testWidgets('Forgot passcode? shows the command, and never opens it', (
      tester,
    ) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      await lockWith(tester);
      await tester.pumpWidget(
        app(command: 'snap run secureshellgo --reset-app-lock'),
      );
      await tester.pump();

      expect(
        find.text('snap run secureshellgo --reset-app-lock'),
        findsNothing,
      );
      await tester.tap(find.text('Forgot passcode?'));
      await tester.pump();

      expect(
        find.text('snap run secureshellgo --reset-app-lock'),
        findsOneWidget,
      );
      expect(find.textContaining('removes only the app passcode'), findsOne);

      await tester.ensureVisible(find.text('Copy command'));
      await tester.pump();
      await tester.tap(find.text('Copy command'));
      await tester.pump();
      expect(copied, 'snap run secureshellgo --reset-app-lock');
      expect(find.text('Command copied'), findsOneWidget);
      expect(controller.isLocked, isTrue);
    });

    testWidgets('no command, no link', (tester) async {
      await lockWith(tester);
      await tester.pumpWidget(app());
      await tester.pump();

      expect(find.text('Passcode'), findsOneWidget);
      expect(find.text('Forgot passcode?'), findsNothing);
    });
  });
}
