// ignore_for_file: prefer_initializing_formals
import 'secret_vault.dart';
import 'secure_storage_backend.dart';
import 'device_vault_key.dart';

/// How a [SecretVaultMigration.run] ended.
enum SecretVaultMigrationOutcome {
  /// There is no vault, so there is nothing to move.
  noVault,

  /// The vault is sealed with a passphrase. Never moved automatically: only
  /// its owner can open it, and the app must not guess.
  passphraseVault,

  /// The vault is there but no keyring is answering, so there is nowhere to
  /// move it to yet. Tried again on the next launch.
  keyringUnavailable,

  /// The vault could not be opened with this device's key (missing or stale
  /// key file, damaged vault). Left alone.
  vaultUnreadable,

  /// Copying or verifying failed part way. The vault is untouched and still
  /// in use, and the keyring is back as it was.
  failed,

  /// Every entry is in the keyring and read back correctly; the vault file
  /// and its device key are gone.
  migrated,
}

class SecretVaultMigrationResult {
  const SecretVaultMigrationResult(this.outcome, {this.moved = 0});

  final SecretVaultMigrationOutcome outcome;

  /// Entries copied, for [SecretVaultMigrationOutcome.migrated].
  final int moved;
}

/// Moves a device-key vault into the OS keyring once a keyring is available.
///
/// A vault is what an install without a keyring falls back to; if a keyring
/// later turns up (the snap plug gets connected, a Secret Service daemon is
/// installed) the secrets belong there, and a file whose key sits next to it
/// is the weaker of the two. The rules, in order of how much they matter:
///
///  * **All or nothing.** Every entry is written to the keyring and read back
///    and compared. Only when *all* of them check out are the vault file and
///    its key deleted. On any failure — a write refused, a read-back that
///    differs, the keyring locking part way — the vault is not touched and
///    stays the store in use, and what was written to the keyring is put back
///    as it was.
///  * **Never a passphrase vault.** Only mode 1 (device key). A passphrase
///    vault is its owner's choice and is left exactly as it is.
///  * **Nothing secret in the log.** Counts and outcomes only; no key names,
///    no values.
class SecretVaultMigration {
  SecretVaultMigration({
    required SecretVault vault,
    required SecureStorageBackend keyring,
    required DeviceVaultKey deviceKey,
    required Future<bool> Function() keyringAvailable,
    Future<void> Function()? recordKeyringAvailable,
    void Function(String message)? log,
  })  : _vault = vault,
        _keyring = keyring,
        _deviceKey = deviceKey,
        _keyringAvailable = keyringAvailable,
        _recordKeyringAvailable = recordKeyringAvailable,
        _log = log;

  final SecretVault _vault;
  final SecureStorageBackend _keyring;
  final DeviceVaultKey _deviceKey;
  final Future<bool> Function() _keyringAvailable;
  final Future<void> Function()? _recordKeyringAvailable;
  final void Function(String message)? _log;

  Future<SecretVaultMigrationResult> run() async {
    SecretVaultMigrationResult done(
      SecretVaultMigrationOutcome outcome, {
      int moved = 0,
      String? note,
    }) {
      _log?.call('Secret vault migration: ${outcome.name}'
          '${moved > 0 ? ' ($moved entries)' : ''}'
          '${note == null ? '' : ' - $note'}');
      return SecretVaultMigrationResult(outcome, moved: moved);
    }

    try {
      if (!await _vault.exists()) {
        return const SecretVaultMigrationResult(
          SecretVaultMigrationOutcome.noVault,
        );
      }
      final deviceWrapped = await _vault.isDeviceWrapped();
      if (deviceWrapped != true) {
        return done(
          deviceWrapped == false
              ? SecretVaultMigrationOutcome.passphraseVault
              : SecretVaultMigrationOutcome.vaultUnreadable,
        );
      }
      if (!await _keyringAvailable()) {
        return done(SecretVaultMigrationOutcome.keyringUnavailable);
      }

      final key = await _deviceKey.read();
      if (key == null) {
        return done(SecretVaultMigrationOutcome.vaultUnreadable);
      }
      if (!_vault.isUnlocked) {
        try {
          await _vault.unlockWithKey(key);
        } on SecretVaultException {
          return done(SecretVaultMigrationOutcome.vaultUnreadable);
        }
      }
      final entries = _vault.entries();

      // What the keyring held under these names before, so a failure can put
      // it back rather than leave half a migration behind.
      final previous = <String, String?>{};
      final touched = <String>[];
      try {
        for (final entry in entries.entries) {
          previous[entry.key] = await _keyring.read(entry.key);
          touched.add(entry.key);
          await _keyring.write(entry.key, entry.value);
          final back = await _keyring.read(entry.key);
          if (back != entry.value) {
            throw const SecureStorageUnavailableException(
              'A value read back from the keyring did not match.',
            );
          }
        }
        // Every entry is in the keyring and verified. Vault file first, key
        // second: a crash between the two leaves a key with nothing to open,
        // which is harmless, where the other order would leave a vault nobody
        // can open. Refused if something was saved meanwhile.
        await _vault.deleteVaultFile(unlessChangedFrom: entries);
      } catch (error) {
        await _restore(touched, previous);
        return done(
          SecretVaultMigrationOutcome.failed,
          note: error.runtimeType.toString(),
        );
      }

      try {
        await _deviceKey.delete();
      } catch (_) {
        // The secrets are safe in the keyring and the vault is gone; a key
        // file with nothing left to open is clutter, not a failure.
      }
      await _recordKeyringAvailable?.call();
      return done(
        SecretVaultMigrationOutcome.migrated,
        moved: entries.length,
      );
    } catch (error) {
      return done(
        SecretVaultMigrationOutcome.failed,
        note: error.runtimeType.toString(),
      );
    }
  }

  Future<void> _restore(
    List<String> touched,
    Map<String, String?> previous,
  ) async {
    for (final key in touched) {
      try {
        final before = previous[key];
        if (before == null) {
          await _keyring.delete(key);
        } else {
          await _keyring.write(key, before);
        }
      } catch (_) {
        // Best effort: the vault still wins the selection rule, so a stray
        // keyring entry is never read.
      }
    }
  }
}
