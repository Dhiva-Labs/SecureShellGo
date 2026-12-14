import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:secure_shell_go/screens/settings/secret_storage_row.dart';
import 'package:secure_shell_go/services/app_lock_controller.dart';
import 'package:secure_shell_go/services/composite_secure_storage.dart';
import 'package:secure_shell_go/services/device_vault_key.dart';
import 'package:secure_shell_go/services/secret_vault.dart';
import 'package:secure_shell_go/services/secret_vault_migration.dart';
import 'package:secure_shell_go/services/secure_storage_backend.dart';
import 'package:secure_shell_go/services/vault_lock_watch.dart';

import 'vault_fixture.dart';

/// A keyring over a map, with switches for the ways a real one fails.
class _Keyring implements SecureStorageBackend {
  final Map<String, String> data = {};

  /// Writes after this many succeed, then every write throws (a keyring
  /// that locks part way through).
  int? writesBeforeLock;
  int _writes = 0;

  /// Read-backs of these keys return a different value.
  final Set<String> corruptOnRead = {};

  @override
  Future<void> write(String key, String value) async {
    if (writesBeforeLock != null && _writes >= writesBeforeLock!) {
      throw const SecureStorageUnavailableException(
        'locked',
        code: 'KeyringLocked',
      );
    }
    _writes++;
    data[key] = value;
  }

  @override
  Future<String?> read(String key) async =>
      corruptOnRead.contains(key) && data.containsKey(key)
      ? 'garbled'
      : data[key];

  @override
  Future<void> delete(String key) async {
    data.remove(key);
  }
}

void main() {
  const passphrase = 'correct horse battery staple';
  late Directory dir;
  late _Keyring keyring;
  late bool keyringWorks;
  late List<String> logged;
  late SecretVault vault;
  late DeviceVaultKey deviceKey;

  File vaultFile() => File('${dir.path}/${SecretVault.fileName}');
  File keyFile() => File('${dir.path}/${DeviceVaultKey.fileName}');

  CompositeSecureStorageBackend build({
    Map<String, String>? environment,
    Future<String?> Function()? requestUnlockPassphrase,
  }) {
    vault = SecretVault(file: vaultFile(), useIsolate: false);
    deviceKey = DeviceVaultKey(file: keyFile());
    return CompositeSecureStorageBackend(
      keyring: keyring,
      vault: vault,
      keyringAvailable: () async => keyringWorks,
      deviceKey: deviceKey,
      state: SecureStorageState(
        file: File('${dir.path}/${SecureStorageState.fileName}'),
      ),
      requestUnlockPassphrase: requestUnlockPassphrase,
      environment: environment ?? const {},
      log: logged.add,
    );
  }

  /// A device-key vault with [secrets], made while there was no keyring.
  Future<CompositeSecureStorageBackend> deviceVaultWith(
    Map<String, String> secrets,
  ) async {
    keyringWorks = false;
    final backend = build();
    for (final entry in secrets.entries) {
      await backend.write(entry.key, entry.value);
    }
    return backend;
  }

  Future<void> plantPassphraseVault(Map<String, String> secrets) async {
    await vaultFile().writeAsBytes(
      await buildLegacyVaultFile(passphrase: passphrase, secrets: secrets),
      flush: true,
    );
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('ssg_hardening');
    keyring = _Keyring();
    keyringWorks = true;
    logged = [];
  });

  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  group('snap: a missing keyring is a disconnected plug, not a vault', () {
    const snapEnv = {
      'SNAP': '/snap/secureshellgo/1',
      'SNAP_NAME': 'secureshellgo',
    };

    test(
      'the first save throws with the connect command, makes no vault',
      () async {
        keyringWorks = false;
        final backend = build(environment: snapEnv);

        await expectLater(
          backend.write('credentials:h', 'pw'),
          throwsA(
            isA<SecureStorageUnavailableException>()
                .having((e) => e.code, 'code', 'SnapPlugDisconnected')
                .having(
                  (e) => e.message,
                  'message',
                  contains(snapKeyringConnectCommand),
                ),
          ),
        );
        expect(await vaultFile().exists(), isFalse);
        expect(await keyFile().exists(), isFalse);
      },
    );

    test(
      'outside a snap the same situation still makes a device vault',
      () async {
        keyringWorks = false;
        final backend = build();
        await backend.write('credentials:h', 'pw');
        expect(await backend.read('credentials:h'), 'pw');
        expect(await vault.isDeviceWrapped(), isTrue);
      },
    );

    test('in a snap, an existing vault keeps working', () async {
      final plain = await deviceVaultWith({'a': '1'});
      expect(await plain.read('a'), '1');
      final snap = build(environment: snapEnv);
      await snap.write('b', '2');
      expect(await snap.read('b'), '2');
    });

    test('in a snap with a working keyring nothing changes', () async {
      final backend = build(environment: snapEnv);
      await backend.write('k', 'v');
      expect(keyring.data['k'], 'v');
    });
  });

  group('where secrets are stored, for the settings line', () {
    test('keyring', () async {
      expect(await build().describeStorage(), SecretStorageKind.keyring);
    });

    test('encrypted file on this device', () async {
      final backend = await deviceVaultWith({'a': '1'});
      expect(await backend.describeStorage(), SecretStorageKind.deviceFile);
    });

    test('passphrase vault', () async {
      await plantPassphraseVault({'a': '1'});
      expect(
        await build().describeStorage(),
        SecretStorageKind.passphraseVault,
      );
    });

    test('a keyring that has worked before but is not answering', () async {
      build();
      await build().resolve(); // records that a keyring worked
      keyringWorks = false;
      expect(await build().describeStorage(), SecretStorageKind.keyringLocked);
    });

    test('nothing yet, and asking creates nothing', () async {
      keyringWorks = false;
      final backend = build();
      expect(await backend.describeStorage(), SecretStorageKind.notSetUp);
      expect(await vaultFile().exists(), isFalse);
    });

    testWidgets('the row shows the label, and is absent without a source', (
      tester,
    ) async {
      Future<void> show(SecretStorageRow row) => tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: Column(children: [row])),
        ),
      );

      await show(const SecretStorageRow());
      expect(find.byType(ListTile), findsNothing);

      await show(
        SecretStorageRow(source: () async => SecretStorageKind.deviceFile),
      );
      await tester.pump();
      expect(find.text('Secrets stored in'), findsOneWidget);
      expect(find.text('Encrypted file on this device'), findsOneWidget);

      await show(
        SecretStorageRow(source: () async => SecretStorageKind.passphraseVault),
      );
      await tester.pump();
      expect(find.text('Passphrase-protected vault'), findsOneWidget);

      await show(
        SecretStorageRow(source: () async => SecretStorageKind.keyring),
      );
      await tester.pump();
      expect(find.text('System keyring'), findsOneWidget);
    });
  });

  group('migration into the keyring', () {
    final secrets = {'a': 'one', 'b': 'two', 'c': 'three'};

    test('moves every entry, then deletes the vault and its key', () async {
      await deviceVaultWith(secrets);
      keyringWorks = true;
      final backend = build();

      final result = await backend.migrateVaultToKeyring();

      expect(result.outcome, SecretVaultMigrationOutcome.migrated);
      expect(result.moved, 3);
      expect(keyring.data, secrets);
      expect(await vaultFile().exists(), isFalse);
      expect(await keyFile().exists(), isFalse);
      // From here the keyring is the store, and reads come from it.
      expect(await backend.resolve(), SecureStorageChoice.keyring);
      expect(await backend.read('b'), 'two');
      await backend.write('d', 'four');
      expect(keyring.data['d'], 'four');
      expect(await backend.describeStorage(), SecretStorageKind.keyring);
    });

    test('an empty vault is removed too', () async {
      final backend = build();
      await vault.createWithKey(await deviceKey.create());
      keyringWorks = true;
      final result = await backend.migrateVaultToKeyring();
      expect(result.outcome, SecretVaultMigrationOutcome.migrated);
      expect(await vaultFile().exists(), isFalse);
    });

    test(
      'the log has counts and outcomes, never a key name or a value',
      () async {
        await deviceVaultWith({'credentials:host-7': 'hunter2-value'});
        keyringWorks = true;
        await build().migrateVaultToKeyring();

        expect(logged, isNotEmpty);
        final text = logged.join('\n');
        expect(text, contains('migrated'));
        expect(text, isNot(contains('hunter2-value')));
        expect(text, isNot(contains('host-7')));
      },
    );

    test('no keyring yet: nothing happens, the vault stays in use', () async {
      final before = await deviceVaultWith(secrets);
      keyringWorks = false;
      final result = await build().migrateVaultToKeyring();

      expect(result.outcome, SecretVaultMigrationOutcome.keyringUnavailable);
      expect(await vaultFile().exists(), isTrue);
      expect(await keyFile().exists(), isTrue);
      expect(keyring.data, isEmpty);
      expect(await before.read('a'), 'one');
    });

    test('the keyring locking part way leaves the vault in use', () async {
      await deviceVaultWith(secrets);
      keyringWorks = true;
      keyring.writesBeforeLock = 2;
      final backend = build();

      final result = await backend.migrateVaultToKeyring();

      expect(result.outcome, SecretVaultMigrationOutcome.failed);
      expect(await vaultFile().exists(), isTrue);
      expect(await keyFile().exists(), isTrue);
      expect(keyring.data.containsKey('c'), isFalse);
      expect(await backend.resolve(), SecureStorageChoice.vault);
      expect(await backend.read('c'), 'three');
    });

    test('a failure puts back what the keyring held before', () async {
      await deviceVaultWith(secrets);
      keyringWorks = true;
      keyring.data['a'] = 'older-keyring-value';
      keyring.corruptOnRead.add('c');
      final backend = build();

      final result = await backend.migrateVaultToKeyring();

      expect(result.outcome, SecretVaultMigrationOutcome.failed);
      expect(await vaultFile().exists(), isTrue);
      expect(await keyFile().exists(), isTrue);
      // What it wrote is taken back, what was there before is restored.
      expect(keyring.data, {'a': 'older-keyring-value'});
      // And the vault is still what answers.
      expect(await backend.resolve(), SecureStorageChoice.vault);
      expect(await backend.read('c'), 'three');
    });

    test('a value that does not read back correctly stops it', () async {
      await deviceVaultWith(secrets);
      keyringWorks = true;
      keyring.corruptOnRead.add('b');
      final backend = build();

      final result = await backend.migrateVaultToKeyring();

      expect(result.outcome, SecretVaultMigrationOutcome.failed);
      expect(await vaultFile().exists(), isTrue);
      expect(await keyFile().exists(), isTrue);
      expect(keyring.data, isEmpty);
      expect(await backend.read('a'), 'one');
    });

    test('the keyring locking at the very first write', () async {
      await deviceVaultWith(secrets);
      keyringWorks = true;
      keyring.writesBeforeLock = 0;
      final result = await build().migrateVaultToKeyring();
      expect(result.outcome, SecretVaultMigrationOutcome.failed);
      expect(await vaultFile().exists(), isTrue);
      expect(keyring.data, isEmpty);
    });

    test('a failed attempt can be retried and then succeeds', () async {
      await deviceVaultWith(secrets);
      keyringWorks = true;
      keyring.writesBeforeLock = 1;
      expect(
        (await build().migrateVaultToKeyring()).outcome,
        SecretVaultMigrationOutcome.failed,
      );
      keyring.writesBeforeLock = null;
      final result = await build().migrateVaultToKeyring();
      expect(result.outcome, SecretVaultMigrationOutcome.migrated);
      expect(keyring.data, secrets);
    });

    test('a passphrase vault is never touched', () async {
      await plantPassphraseVault(secrets);
      final bytes = await vaultFile().readAsBytes();
      final backend = build(
        requestUnlockPassphrase: () async =>
            fail('migration must never ask for a passphrase'),
      );

      final result = await backend.migrateVaultToKeyring();

      expect(result.outcome, SecretVaultMigrationOutcome.passphraseVault);
      expect(await vaultFile().readAsBytes(), bytes);
      expect(keyring.data, isEmpty);
      expect(await backend.resolve(), SecureStorageChoice.vault);
    });

    test('a stray device key beside a passphrase vault is left, too', () async {
      await plantPassphraseVault(secrets);
      await DeviceVaultKey(file: keyFile()).create();
      final result = await build().migrateVaultToKeyring();
      expect(result.outcome, SecretVaultMigrationOutcome.passphraseVault);
      expect(await keyFile().exists(), isTrue);
    });

    test('a vault whose key is gone is left alone', () async {
      await deviceVaultWith(secrets);
      await keyFile().delete();
      keyringWorks = true;
      final result = await build().migrateVaultToKeyring();
      expect(result.outcome, SecretVaultMigrationOutcome.vaultUnreadable);
      expect(await vaultFile().exists(), isTrue);
      expect(keyring.data, isEmpty);
    });

    test('no vault at all is a quiet no-op', () async {
      final result = await build().migrateVaultToKeyring();
      expect(result.outcome, SecretVaultMigrationOutcome.noVault);
      expect(logged, isEmpty);
    });

    test('something saved while it ran stops the delete', () async {
      await deviceVaultWith(secrets);
      keyringWorks = true;
      final backend = build();
      // A save lands in the vault while the entries are being copied.
      final racing = _RacingKeyring(keyring, () async {
        await backend.write('late', 'arrival');
      });
      final migration = SecretVaultMigration(
        vault: vault,
        keyring: racing,
        deviceKey: deviceKey,
        keyringAvailable: () async => true,
      );

      final result = await migration.run();

      expect(result.outcome, SecretVaultMigrationOutcome.failed);
      expect(await vaultFile().exists(), isTrue);
      expect(await backend.read('late'), 'arrival');
      expect(keyring.data, isEmpty);
    });
  });

  group('locking the vault with the app lock', () {
    test('a device-key vault re-opens by itself on the next read', () async {
      final backend = await deviceVaultWith({'a': 'one'});
      expect(vault.isUnlocked, isTrue);

      await backend.lockVault();
      expect(vault.isUnlocked, isFalse);

      expect(await backend.read('a'), 'one');
      expect(vault.isUnlocked, isTrue);
      await backend.write('b', 'two');
      expect(await backend.read('b'), 'two');
    });

    test('a quiet read re-opens a device vault too', () async {
      final backend = await deviceVaultWith({'a': 'one'});
      await backend.lockVault();
      expect(await backend.readQuiet('a'), 'one');
    });

    test('a passphrase vault asks again, as it does on first use', () async {
      await plantPassphraseVault({'a': 'one'});
      var asked = 0;
      final backend = build(
        requestUnlockPassphrase: () async {
          asked++;
          return passphrase;
        },
      );
      expect(await backend.read('a'), 'one');
      expect(asked, 1);

      await backend.lockVault();
      expect(vault.isUnlocked, isFalse);
      expect(await backend.read('a'), 'one');
      expect(asked, 2);
    });

    test('a passphrase vault with no way to ask stays sealed', () async {
      await plantPassphraseVault({'a': 'one'});
      final backend = build(requestUnlockPassphrase: () async => passphrase);
      await backend.read('a');
      await backend.lockVault();
      final quiet = build();
      await expectLater(
        quiet.readQuiet('a'),
        throwsA(isA<SecureStorageSealed>()),
      );
    });

    test('a save racing the lock is not lost', () async {
      final backend = await deviceVaultWith({'a': 'one'});
      final writing = backend.write('b', 'two');
      final locking = backend.lockVault();
      await Future.wait([writing, locking]);
      // The write landed whole (re-opening the vault if the lock won): a
      // fresh instance sees both.
      final fresh = build();
      expect(await fresh.read('a'), 'one');
      expect(await fresh.read('b'), 'two');
    });

    test('with a keyring, locking is a harmless no-op', () async {
      final backend = build();
      await backend.write('k', 'v');
      await backend.lockVault();
      expect(await backend.read('k'), 'v');
    });

    test('the watch seals on the way into locked, once', () async {
      final changes = StreamController<AppLockState>();
      var locks = 0;
      final watch = VaultLockWatch(
        changes: changes.stream,
        lockVault: () async => locks++,
      );
      addTearDown(watch.dispose);

      changes.add(const AppLockState());
      await pumpEventQueue();
      expect(locks, 0);

      changes.add(const AppLockState(phase: AppLockPhase.locked));
      changes.add(const AppLockState(phase: AppLockPhase.authenticating));
      changes.add(
        const AppLockState(phase: AppLockPhase.locked, failedAttempts: 1),
      );
      await pumpEventQueue();
      expect(locks, 1, reason: 'one edge, however many states inside it');

      changes.add(const AppLockState());
      changes.add(const AppLockState(phase: AppLockPhase.locked));
      await pumpEventQueue();
      expect(locks, 2);
      await changes.close();
    });

    test('a vault that fails to lock does not break the watch', () async {
      final changes = StreamController<AppLockState>();
      final errors = <Object>[];
      final watch = VaultLockWatch(
        changes: changes.stream,
        lockVault: () async => throw StateError('boom'),
        onError: errors.add,
      );
      addTearDown(watch.dispose);
      changes.add(const AppLockState(phase: AppLockPhase.locked));
      await pumpEventQueue();
      expect(errors, hasLength(1));
      await changes.close();
    });
  });
}

/// Writes through to [inner], but runs [onFirstWrite] once, after the first
/// write has landed — a user saving a credential mid-migration.
class _RacingKeyring implements SecureStorageBackend {
  _RacingKeyring(this.inner, this.onFirstWrite);

  final SecureStorageBackend inner;
  Future<void> Function()? onFirstWrite;

  @override
  Future<void> write(String key, String value) async {
    await inner.write(key, value);
    final hook = onFirstWrite;
    onFirstWrite = null;
    if (hook != null) await hook();
  }

  @override
  Future<String?> read(String key) => inner.read(key);

  @override
  Future<void> delete(String key) => inner.delete(key);
}
