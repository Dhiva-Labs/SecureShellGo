import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Thin seam over the secure-storage backend.
///
/// Everything that needs the platform's protected store talks to this
/// instead of `FlutterSecureStorage` directly, so tests can substitute an
/// in-memory fake instead of the real backend (which needs a platform
/// channel and does not run under plain `flutter test`) — the same reason
/// `KnownHostsService` and `HostStore` take an injectable `File` instead of
/// resolving one themselves.
///
/// [write] is the one method a caller must not treat as "fire and forget":
/// on every platform this project ships to, the backend is something that
/// can be locked, missing or refused (see [FlutterSecureStorageBackend]'s
/// doc for the Linux case this project treats as a certainty rather than a
/// hypothetical), and there is no plaintext fallback anywhere in this class
/// or its callers — a write that cannot be protected throws
/// [SecureStorageUnavailableException] instead of silently succeeding
/// unprotected. [read] and [delete] fail closed instead (return null / do
/// nothing), matching how every other store in this app already treats "the
/// key/file could not be read" the same as "there is nothing there" —
/// see `KnownHostsService` and `HostStore`.
abstract class SecureStorageBackend {
  Future<void> write(String key, String value);
  Future<String?> read(String key);
  Future<void> delete(String key);
}

/// A backend whose [SecureStorageBackend.read] can stop to ask a person —
/// the credential vault's passphrase — and which can also read without
/// asking. Its own interface, rather than a method on the seam, so the many
/// test fakes that `implements SecureStorageBackend` do not all have to grow
/// it; [readSecureStorageQuietly] picks it up where it exists.
abstract interface class QuietSecureStorageRead {
  /// Like `read`, but never asks anyone. Returns null when nothing is saved
  /// under [key]; throws [SecureStorageSealed] when the store is there but
  /// cannot be opened without a person.
  Future<String?> readQuiet(String key);
}

/// Why a quiet read could not see the store.
enum SecureStorageSealedKind {
  /// The credential vault is sealed with a passphrase nobody typed yet.
  vault,

  /// The system keyring this install uses is locked or not answering.
  keyring,
}

/// Thrown by [QuietSecureStorageRead.readQuiet]: a secret may be stored, but
/// reaching it needs a person. Distinct from "nothing saved", so a caller
/// with nobody to ask (the AI Bridge) can say "open the app once" instead of
/// "no saved password".
class SecureStorageSealed implements Exception {
  const SecureStorageSealed(this.kind);

  final SecureStorageSealedKind kind;

  @override
  String toString() => switch (kind) {
    SecureStorageSealedKind.vault => 'The credential vault is locked.',
    SecureStorageSealedKind.keyring =>
      'The system keyring could not be reached or unlocked.',
  };
}

/// [key] from [backend] without ever prompting: the backend's quiet read
/// where it has one, else its ordinary read, which for every other backend
/// never prompts in the first place.
Future<String?> readSecureStorageQuietly(
  SecureStorageBackend backend,
  String key,
) => backend is QuietSecureStorageRead
    ? (backend as QuietSecureStorageRead).readQuiet(key)
    : backend.read(key);

/// Thrown by [FlutterSecureStorageBackend.write] when the platform could not
/// protect the secret — a locked or absent Linux keyring being the case this
/// project treats as certain rather than hypothetical: a headless box, a
/// session with no Secret Service provider running, or a login keyring the
/// desktop environment never unlocked.
///
/// There is deliberately no plaintext-fallback path anywhere near this type:
/// its entire purpose is to make that failure loud instead of quiet. Callers
/// should show [message] to the user rather than swallow this — it is
/// composed where the reason is actually known, which is the only place that
/// can name the way out (a snap install gets the exact `snap connect` line),
/// so a screen that substitutes its own wording only ever loses information.
class SecureStorageUnavailableException implements Exception {
  const SecureStorageUnavailableException(this.message, {this.code});

  /// A message fit for a dialog: what happened, and — where known — what to
  /// do about it.
  final String message;

  /// The platform's error code (e.g. `KeyringLocked` on Linux), when the
  /// platform reported one. Null otherwise.
  final String? code;

  @override
  String toString() => message;
}

/// The exact command a snap user has to run. snapd does not auto-connect
/// `password-manager-service` for anything but brand-store snaps, so a
/// freshly installed snap has the interface declared and unconnected, and
/// every keyring call fails until this is run once.
/// This app's snap name, as `snap/snapcraft.yaml` declares it.
const String snapName = 'secureshellgo';

const String snapKeyringConnectCommand =
    'snap connect $snapName:password-manager-service';

/// Whether this process is running from inside a snap package.
///
/// snapd sets `SNAP_NAME` for everything it launches, and children inherit
/// it: a deb or tarball build started from a snap-packaged terminal or IDE
/// sees that terminal's `SNAP_NAME`. So only *this* app's snap name counts,
/// never the mere presence of `SNAP` or `SNAP_NAME`. [environment] is for
/// tests — nothing else should pass it, since [Platform.environment] is the
/// only honest answer at runtime.
bool isRunningAsSnap({Map<String, String>? environment}) {
  final env = environment ?? Platform.environment;
  return env['SNAP_NAME'] == snapName;
}

/// The "the keyring did not answer" message, with the *actionable* half
/// chosen for where this build is actually running.
///
/// Telling a snap user to "install GNOME Keyring" is worse than useless:
/// they almost certainly have one running, and the real reason the write
/// failed is that the snap's interface to it is not connected. So the snap
/// case names the one command that fixes it, and every other Linux install
/// keeps the generic advice.
///
/// Neither half claims no keyring is *installed*. The Linux plugin raises
/// one code, `KeyringLocked`, for three different situations — no Secret
/// Service provider reachable at all, a provider running with no collection
/// aliased "default", and a default collection that simply would not
/// unlock — and nothing on the Dart side can tell them apart. "Could not be
/// reached or unlocked" is the strongest claim that is true in all three.
String keyringUnavailableMessage({Map<String, String>? environment}) {
  if (isRunningAsSnap(environment: environment)) {
    return 'Your system keyring could not be reached or unlocked. This snap '
        'has not been granted access to it — snapd does not connect that '
        'interface automatically. Run:\n\n'
        '    $snapKeyringConnectCommand\n\n'
        'then try again. SecureShell Go will not store this credential '
        'unprotected.';
  }
  return 'Your system keyring could not be reached or unlocked. It may not '
      'be running, or it may be locked — start or unlock a Secret Service '
      'provider (GNOME Keyring, KWallet) and try again. SecureShell Go will '
      'not store this credential unprotected.';
}

/// Maps a [PlatformException] thrown by the `flutter_secure_storage` write
/// path to a [SecureStorageUnavailableException] with a message fit to show
/// the user. A free function rather than a method so it is unit-testable
/// without a platform channel: constructing a [PlatformException] by hand and
/// checking the mapped message needs no plugin binding at all.
SecureStorageUnavailableException mapSecureStorageWriteError(
  PlatformException e, {
  Map<String, String>? environment,
}) {
  if (e.code == 'KeyringLocked') {
    return SecureStorageUnavailableException(
      keyringUnavailableMessage(environment: environment),
      code: e.code,
    );
  }
  return SecureStorageUnavailableException(
    'The system secure-storage service refused to save this credential'
    '${e.code.isEmpty ? '' : ' (${e.code})'}. SecureShell Go will not save '
    'it unprotected.',
    code: e.code.isEmpty ? null : e.code,
  );
}

/// Production backend.
///
/// What actually protects the secret is platform-specific:
///  - **Android**: Keystore-backed `EncryptedSharedPreferences`.
///  - **Linux**: the Secret Service API (`libsecret`) — in practice
///    GNOME Keyring or KWallet — which is itself encrypted at rest with a
///    key derived from the user's login password. If no Secret Service
///    provider is reachable or the default collection cannot be unlocked,
///    the platform plugin throws `PlatformException(code: 'KeyringLocked')`
///    (see `flutter_secure_storage_linux`'s `Secret.hpp::warmupKeyring`);
///    [write] turns that into [SecureStorageUnavailableException] rather
///    than falling back to an unprotected file — there is no such fallback
///    to fall back to.
///  - **Windows**: DPAPI, keyed to the logged-in user, protecting a file
///    (`flutter_secure_storage.dat`) in the app's roaming AppData folder.
///    Not the Credential Manager: flutter_secure_storage_windows 4.x moved
///    off it.
///  - **macOS**: the login Keychain, scoped to this app's own default
///    keychain-access group (no shared `keychain-access-groups` entitlement
///    is configured, because nothing here ever sets `kSecAttrAccessGroup`).
class FlutterSecureStorageBackend implements SecureStorageBackend {
  FlutterSecureStorageBackend() : _storage = const FlutterSecureStorage();

  /// A key that is vanishingly unlikely to have ever been written, used by
  /// [isAvailable] to force the platform to reach the keyring/keychain
  /// without disturbing anything a caller actually saved.
  static const String _probeKey = '.secure_storage_availability_probe';

  final FlutterSecureStorage _storage;

  @override
  Future<void> write(String key, String value) async {
    try {
      await _storage.write(key: key, value: value);
    } on PlatformException catch (e) {
      throw mapSecureStorageWriteError(e);
    }
  }

  @override
  Future<String?> read(String key) async {
    try {
      return await _storage.read(key: key);
    } on PlatformException {
      // A secret that cannot be read is, to every caller in this app,
      // indistinguishable from one that was never saved — every store here
      // already fails closed on that (KnownHostsService, HostStore):
      // re-prompting the user is the safe direction, not guessing at a
      // value that might not be what they last saved.
      return null;
    }
  }

  /// [read], except that a keyring that cannot be reached throws
  /// [SecureStorageUnavailableException] rather than reading as "nothing
  /// saved".
  ///
  /// For the one caller that must not confuse the two: the known-hosts
  /// integrity key, where "nothing saved" means "mint a new key", and minting
  /// over a key that was only unreadable for the moment orphans every host
  /// the user has trusted. See `KnownHostsIntegrityKey`.
  Future<String?> readOrThrow(String key) async {
    try {
      return await _storage.read(key: key);
    } on PlatformException catch (e) {
      throw SecureStorageUnavailableException(
        'The system keyring could not be read.',
        code: e.code,
      );
    }
  }

  @override
  Future<void> delete(String key) async {
    try {
      await _storage.delete(key: key);
    } on PlatformException {
      // Best-effort: nothing to clean up if the store cannot be reached.
    }
  }

  /// Best-effort, non-destructive check for whether this platform's secure
  /// storage can protect a secret right now, without writing one — meant for
  /// a settings/host-editor screen to show a warning up front rather than
  /// only learning about a locked keyring when [write] throws.
  ///
  /// Not authoritative: the keyring can lock between this call and the next
  /// [write]. [write]'s success, or the [SecureStorageUnavailableException]
  /// it throws, is the only source of truth.
  Future<bool> isAvailable() async {
    try {
      // Reading a key that (almost certainly) does not exist still forces
      // the platform to reach the keyring/keychain — on Linux in
      // particular, `getItem` calls `warmupKeyring()` regardless of whether
      // the key is present, so a locked or missing collection surfaces here
      // without this method ever writing anything.
      await _storage.read(key: _probeKey);
      return true;
    } on PlatformException {
      return false;
    }
  }
}
