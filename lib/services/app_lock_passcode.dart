// ignore_for_file: prefer_initializing_formals
import 'dart:convert';
import 'dart:typed_data';

import 'backup_crypto.dart';
import 'secure_storage_backend.dart';

/// What checking a typed passcode found.
enum PasscodeCheck {
  match,
  mismatch,

  /// Nothing is stored: the lock has no credential to check against.
  notSet,

  /// Something is stored but could not be reached (a locked keyring the
  /// system did not unlock). Distinct from [notSet] so that a keyring that is
  /// merely closed never reads as "no passcode", which opens the gate.
  unreadable,
}

/// The Linux app-lock passcode, kept as a salted Argon2id hash.
///
/// Only the hash and its salt are stored — never the passcode — in the same
/// secure storage the credentials use (the system keyring, or the vault where
/// there is none), under [storageKey]. The derivation is
/// [BackupCrypto.argon2idHash], the primitive and costs the backup container
/// already uses, run off the UI isolate.
///
/// The record carries the costs it was written with, so a later release can
/// raise them and still read an old hash. They are bounded on the way back in
/// the way a backup header is: a record asking for gigabytes is treated as
/// damaged, not obeyed.
class AppLockPasscodeStore {
  AppLockPasscodeStore({
    required SecureStorageBackend storage,
    BackupKdfParams params = const BackupKdfParams.argon2id(),
    bool useIsolate = true,
  }) : _storage = storage,
       _params = params,
       _useIsolate = useIsolate;

  static const String storageKey = 'app_lock_passcode';

  /// Shortest passcode accepted. There is no upper bound beyond sanity: it
  /// is hashed, not stored, and is never shown anywhere.
  static const int minLength = 6;
  static const int maxLength = 256;

  static const int _saltLength = 16;
  static const int _hashLength = BackupCrypto.keyLength;

  final SecureStorageBackend _storage;
  final BackupKdfParams _params;
  final bool _useIsolate;

  /// The record as last written or read, kept in memory for this run.
  ///
  /// Only the salted hash, never the passcode. It exists for one case: a
  /// vault sealed with a passphrase, which the app lock itself re-seals as it
  /// goes up (`VaultLockWatch`) and which can only be reopened by a prompt —
  /// and a prompt raised while the gate is up would sit underneath it, out of
  /// reach, with no way past. With the hash held here the gate can still be
  /// checked.
  String? _cached;

  /// Whether [passcode] is long enough, counting characters rather than
  /// UTF-16 units.
  static bool isAcceptable(String passcode) {
    final length = passcode.runes.length;
    return length >= minLength && length <= maxLength;
  }

  /// Stores a fresh hash of [passcode] with a new random salt. Throws
  /// [ArgumentError] for one that is too short, and
  /// [SecureStorageUnavailableException] if it cannot be protected.
  Future<void> set(String passcode) async {
    if (!isAcceptable(passcode)) {
      throw ArgumentError.value(passcode.runes.length, 'length');
    }
    final salt = BackupCrypto.randomBytes(_saltLength);
    final hash = await BackupCrypto.argon2idHash(
      passphrase: passcode,
      salt: salt,
      params: _params,
      useIsolate: _useIsolate,
    );
    final record = jsonEncode(<String, Object>{
      'v': 1,
      'kdf': 'argon2id',
      'm': _params.memoryKiB,
      't': _params.iterations,
      'p': _params.lanes,
      'salt': base64Encode(salt),
      'hash': base64Encode(hash),
    });
    await _storage.write(storageKey, record);
    _cached = record;
  }

  /// Forgets the passcode.
  Future<void> remove() async {
    _cached = null;
    await _storage.delete(storageKey);
  }

  /// Whether a passcode is there to check against, without ever prompting
  /// anyone.
  ///
  /// A keyring that is only closed counts as holding one: it has a passcode
  /// that could not be read yet. A vault that needs a passphrase to open, and
  /// has not been read this run, counts as holding none — nothing can be
  /// checked against it from behind a gate, and the alternative is a lock
  /// nobody can open.
  Future<bool> exists() async {
    try {
      final raw = await readSecureStorageQuietly(_storage, storageKey);
      if (raw != null) _cached = raw;
      return raw != null;
    } on SecureStorageSealed catch (sealed) {
      return _cached != null || sealed.kind == SecureStorageSealedKind.keyring;
    }
  }

  /// Checks [passcode] against the stored record.
  Future<PasscodeCheck> verify(String passcode) async {
    final String? raw;
    try {
      raw = await _read();
    } on Object {
      return PasscodeCheck.unreadable;
    }
    if (raw == null) return PasscodeCheck.notSet;
    final record = _Record.tryParse(raw);
    // Damaged, or from something this build cannot read. With nothing
    // usable to compare against the lock has no credential, exactly as if
    // it had been removed — see the controller's note on failing open.
    if (record == null) return PasscodeCheck.notSet;
    final candidate = await BackupCrypto.argon2idHash(
      passphrase: passcode,
      salt: record.salt,
      params: record.params,
      useIsolate: _useIsolate,
    );
    return constantTimeEquals(candidate, record.hash)
        ? PasscodeCheck.match
        : PasscodeCheck.mismatch;
  }

  /// A quiet read first. If the store is closed: the copy held in memory;
  /// failing that, for a keyring, the ordinary read, which the system
  /// answers with its own unlock prompt; for a vault, nothing — it would ask
  /// for its passphrase underneath the gate. A closed store that stays
  /// closed is unreadable, never "no passcode".
  Future<String?> _read() async {
    try {
      final raw = await readSecureStorageQuietly(_storage, storageKey);
      if (raw != null) _cached = raw;
      return raw;
    } on SecureStorageSealed catch (sealed) {
      final cached = _cached;
      if (cached != null) return cached;
      if (sealed.kind == SecureStorageSealedKind.vault) return null;
      final raw = await _storage
          .read(storageKey)
          .timeout(const Duration(seconds: 60));
      if (raw == null) rethrow;
      _cached = raw;
      return raw;
    }
  }

  /// Compares in time that does not depend on where the first difference is.
  static bool constantTimeEquals(Uint8List a, Uint8List b) {
    var diff = a.length ^ b.length;
    final n = a.length < b.length ? a.length : b.length;
    for (var i = 0; i < n; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }
}

class _Record {
  _Record(this.params, this.salt, this.hash);

  final BackupKdfParams params;
  final Uint8List salt;
  final Uint8List hash;

  static _Record? tryParse(String raw) {
    try {
      final json = jsonDecode(raw);
      if (json is! Map<String, dynamic>) return null;
      if (json['v'] != 1 || json['kdf'] != 'argon2id') return null;
      final m = json['m'];
      final t = json['t'];
      final p = json['p'];
      if (m is! int || t is! int || p is! int) return null;
      if (m < 8 ||
          m > BackupCrypto.argon2MaxMemoryKiB ||
          t < 1 ||
          t > BackupCrypto.argon2MaxIterations ||
          p < 1 ||
          p > BackupCrypto.argon2MaxLanes) {
        return null;
      }
      final salt = base64Decode(json['salt'] as String);
      final hash = base64Decode(json['hash'] as String);
      if (salt.length < 8 || hash.length != AppLockPasscodeStore._hashLength) {
        return null;
      }
      return _Record(
        BackupKdfParams.argon2id(memoryKiB: m, iterations: t, lanes: p),
        salt,
        hash,
      );
    } on Object {
      return null;
    }
  }
}
