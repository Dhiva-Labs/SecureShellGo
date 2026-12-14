import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:secure_shell_go/models/app_settings.dart';
import 'package:secure_shell_go/services/app_lock.dart';
import 'package:secure_shell_go/services/app_lock_controller.dart';
import 'package:secure_shell_go/services/app_lock_passcode.dart';
import 'package:secure_shell_go/services/backup_crypto.dart';
import 'package:secure_shell_go/services/fprintd.dart';
import 'package:secure_shell_go/services/linux_app_lock.dart';
import 'package:secure_shell_go/services/secure_storage_backend.dart';

/// Cheap enough to run dozens of times; the production costs are the
/// backup container's, asserted below.
const fastKdf = BackupKdfParams.argon2id(
  memoryKiB: 64,
  iterations: 1,
  lanes: 1,
);

class MemoryStorage implements SecureStorageBackend, QuietSecureStorageRead {
  final Map<String, String> data = {};

  /// Makes both reads fail as a closed store would.
  bool sealed = false;

  /// Which kind of closed store [sealed] stands for.
  SecureStorageSealedKind sealedKind = SecureStorageSealedKind.keyring;

  /// Plain reads made, to show that a passphrase vault is never asked from
  /// behind the gate.
  int plainReads = 0;

  @override
  Future<void> write(String key, String value) async => data[key] = value;

  @override
  Future<String?> read(String key) async {
    plainReads++;
    return sealed ? null : data[key];
  }

  @override
  Future<String?> readQuiet(String key) async {
    if (sealed) {
      throw SecureStorageSealed(sealedKind);
    }
    return data[key];
  }

  @override
  Future<void> delete(String key) async => data.remove(key);
}

class NoReader implements FingerprintReader {
  @override
  Future<bool> isAvailable() async => false;
  @override
  Future<FingerprintResult> verify() async => FingerprintResult.unavailable;
  @override
  Future<void> cancel() async {}
}

AppLockPasscodeStore storeOn(MemoryStorage storage) =>
    AppLockPasscodeStore(storage: storage, params: fastKdf, useIsolate: false);

void main() {
  late MemoryStorage storage;
  late AppLockPasscodeStore store;

  setUp(() {
    storage = MemoryStorage();
    store = storeOn(storage);
  });

  group('AppLockPasscodeStore', () {
    test('uses the backup container\'s Argon2id costs by default', () {
      const defaults = BackupKdfParams.argon2id();
      expect(defaults.memoryKiB, BackupCrypto.argon2MemoryKiB);
      expect(defaults.iterations, BackupCrypto.argon2Iterations);
      expect(defaults.lanes, BackupCrypto.argon2Lanes);
    });

    test('a passcode is at least six characters', () {
      expect(AppLockPasscodeStore.isAcceptable('12345'), isFalse);
      expect(AppLockPasscodeStore.isAcceptable('123456'), isTrue);
      // Characters, not UTF-16 units: three emoji are three characters.
      expect(AppLockPasscodeStore.isAcceptable('😀😀😀'), isFalse);
      expect(AppLockPasscodeStore.isAcceptable('😀😀😀😀😀😀'), isTrue);
    });

    test('refuses to store one that is too short', () async {
      await expectLater(store.set('abc'), throwsArgumentError);
      expect(storage.data, isEmpty);
    });

    test(
      'stores a hash and a salt under app_lock_passcode, never the passcode',
      () async {
        await store.set('correct horse');
        expect(storage.data.keys, ['app_lock_passcode']);
        final raw = storage.data['app_lock_passcode']!;
        expect(raw, isNot(contains('correct horse')));
        expect(raw, contains('argon2id'));
        expect(raw, contains('"salt"'));
        expect(raw, contains('"hash"'));
      },
    );

    test('verifies the right passcode and refuses a wrong one', () async {
      await store.set('correct horse');
      expect(await store.verify('correct horse'), PasscodeCheck.match);
      expect(await store.verify('correct hors'), PasscodeCheck.mismatch);
      expect(await store.verify(''), PasscodeCheck.mismatch);
    });

    test(
      'the same passcode gets a different salt and hash each time',
      () async {
        await store.set('correct horse');
        final first = storage.data['app_lock_passcode'];
        await store.set('correct horse');
        expect(storage.data['app_lock_passcode'], isNot(first));
        expect(await store.verify('correct horse'), PasscodeCheck.match);
      },
    );

    test('says notSet when there is nothing, and after removal', () async {
      expect(await store.verify('whatever'), PasscodeCheck.notSet);
      expect(await store.exists(), isFalse);
      await store.set('correct horse');
      expect(await store.exists(), isTrue);
      await store.remove();
      expect(await store.exists(), isFalse);
      expect(await store.verify('correct horse'), PasscodeCheck.notSet);
    });

    test('a closed keyring is unreadable, not "no passcode"', () async {
      await store.set('correct horse');
      storage.sealed = true;
      // A fresh store: the one above still holds the hash in memory.
      final reopened = storeOn(storage);
      expect(await reopened.exists(), isTrue);
      expect(await reopened.verify('correct horse'), PasscodeCheck.unreadable);
    });

    test('a passphrase vault is never prompted from behind the gate', () async {
      storage.sealed = true;
      storage.sealedKind = SecureStorageSealedKind.vault;
      // Not read this run: nothing can be checked, so the lock has no
      // credential and opens, rather than waiting on a prompt that would sit
      // under the gate for ever.
      expect(await store.exists(), isFalse);
      expect(await store.verify('whatever'), PasscodeCheck.notSet);
      expect(storage.plainReads, 0);
    });

    test('a passphrase vault sealed by the lock is still checked from the '
        'hash held in memory', () async {
      await store.set('correct horse');
      storage.sealed = true;
      storage.sealedKind = SecureStorageSealedKind.vault;
      expect(await store.exists(), isTrue);
      expect(await store.verify('correct horse'), PasscodeCheck.match);
      expect(await store.verify('wrong horse'), PasscodeCheck.mismatch);
      expect(storage.plainReads, 0);
    });

    test('a damaged or over-costly record counts as no credential', () async {
      storage.data['app_lock_passcode'] = 'not json';
      expect(await store.verify('x'), PasscodeCheck.notSet);
      storage.data['app_lock_passcode'] =
          '{"v":1,"kdf":"argon2id","m":999999999,"t":3,"p":1,'
          '"salt":"AAAAAAAAAAAAAAAAAAAAAA==","hash":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}';
      expect(await store.verify('x'), PasscodeCheck.notSet);
    });

    test('compares in constant time over the whole length', () {
      expect(
        AppLockPasscodeStore.constantTimeEquals(
          Uint8List.fromList([1, 2, 3]),
          Uint8List.fromList([1, 2, 3]),
        ),
        isTrue,
      );
      expect(
        AppLockPasscodeStore.constantTimeEquals(
          Uint8List.fromList([1, 2, 3]),
          Uint8List.fromList([1, 2, 4]),
        ),
        isFalse,
      );
      expect(
        AppLockPasscodeStore.constantTimeEquals(
          Uint8List.fromList([1, 2, 3]),
          Uint8List.fromList([1, 2]),
        ),
        isFalse,
      );
    });
  });

  group('LinuxAppLock', () {
    late LinuxAppLock lock;

    setUp(() => lock = LinuxAppLock(passcodes: store, fingerprint: NoReader()));

    test(
      'offers the lock before a passcode exists, and is available after',
      () async {
        expect(await lock.support(), AppLockSupport.noDeviceCredential);
        await lock.setPasscode('correct horse');
        expect(await lock.support(), AppLockSupport.available);
      },
    );

    test('changing needs the current passcode', () async {
      await lock.setPasscode('correct horse');
      expect(
        await lock.changePasscode(current: 'nope nope', next: 'battery staple'),
        isFalse,
      );
      expect(await lock.checkPasscode('correct horse'), AppLockOutcome.success);
      expect(
        await lock.changePasscode(
          current: 'correct horse',
          next: 'battery staple',
        ),
        isTrue,
      );
      expect(await lock.checkPasscode('correct horse'), AppLockOutcome.failed);
      expect(
        await lock.checkPasscode('battery staple'),
        AppLockOutcome.success,
      );
    });

    test('removing needs the current passcode', () async {
      await lock.setPasscode('correct horse');
      expect(await lock.removePasscode('wrong one'), isFalse);
      expect(await lock.hasPasscode(), isTrue);
      expect(await lock.removePasscode('correct horse'), isTrue);
      expect(await lock.hasPasscode(), isFalse);
      expect(storage.data, isEmpty);
    });

    test(
      'with no reader the fingerprint half just defers to the passcode',
      () async {
        await lock.setPasscode('correct horse');
        expect(await lock.authenticate(reason: 'x'), AppLockOutcome.cancelled);
      },
    );

    test('with no passcode there is nothing to check, so it opens', () async {
      expect(await lock.authenticate(reason: 'x'), AppLockOutcome.unavailable);
      expect(await lock.checkPasscode('anything'), AppLockOutcome.unavailable);
    });

    test('a closed keyring keeps the gate shut', () async {
      await lock.setPasscode('correct horse');
      storage.sealed = true;
      // A fresh lock: the one above still holds the hash in memory.
      final reopened = LinuxAppLock(
        passcodes: storeOn(storage),
        fingerprint: NoReader(),
      );
      expect(
        await reopened.checkPasscode('correct horse'),
        AppLockOutcome.cancelled,
      );
      expect(await reopened.support(), AppLockSupport.available);
    });
  });

  group('AppLockController with a passcode', () {
    late LinuxAppLock lock;
    late AppLockController controller;
    var now = DateTime(2030);

    setUp(() async {
      now = DateTime(2030);
      lock = LinuxAppLock(passcodes: store, fingerprint: NoReader());
      await lock.setPasscode('correct horse');
      controller = AppLockController(authenticator: lock, clock: () => now);
      await controller.start(const AppSettings(appLockEnabled: true));
    });

    tearDown(() => controller.dispose());

    test('starts locked and the right passcode opens it', () async {
      expect(controller.isLocked, isTrue);
      expect(
        await controller.submitPasscode('correct horse'),
        AppLockOutcome.success,
      );
      expect(controller.isLocked, isFalse);
    });

    test(
      'a wrong passcode counts, and the fifth starts the cooldown',
      () async {
        for (var i = 1; i < AppLockController.attemptsBeforeCooldown; i++) {
          expect(
            await controller.submitPasscode('wrong $i'),
            AppLockOutcome.failed,
          );
          expect(controller.state.failedAttempts, i);
          expect(controller.isInCooldown(), isFalse);
        }
        await controller.submitPasscode('wrong 5');
        expect(controller.isInCooldown(), isTrue);
        expect(controller.cooldownRemaining(), AppLockController.baseCooldown);

        // The right passcode is refused too while the wait is on.
        expect(
          await controller.submitPasscode('correct horse'),
          AppLockOutcome.failed,
        );
        expect(controller.isLocked, isTrue);

        now = now.add(AppLockController.baseCooldown);
        expect(controller.isInCooldown(), isFalse);
        expect(
          await controller.submitPasscode('correct horse'),
          AppLockOutcome.success,
        );
        expect(controller.isLocked, isFalse);
      },
    );

    test('a passcode check is a no-op when the gate is open', () async {
      await controller.submitPasscode('correct horse');
      expect(await controller.submitPasscode('wrong'), AppLockOutcome.success);
      expect(controller.state.failedAttempts, 0);
    });
  });
}
