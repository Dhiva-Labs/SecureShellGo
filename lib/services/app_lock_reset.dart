import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'app_lock_passcode.dart';
import 'secure_storage_backend.dart';

/// The way out of a forgotten Linux app-lock passcode.
///
/// The passcode is only ever stored as a hash, so it cannot be shown or
/// recovered, and the gate offers no "forgot" button that opens it: anything
/// a passer-by could press would make the lock pointless. Instead the app
/// itself, started from a terminal with exactly one argument,
/// `--reset-app-lock`, removes the passcode and nothing else, then exits
/// without opening a window.
///
/// Why a terminal is a fair price. The lock is a screen gate for someone
/// standing at the desk, not a defence against code running as the user
/// (see [AppLockPlatform]): anyone with a shell as this user can already
/// read the keyring outright. Asking for that shell asks for nothing the
/// lock was ever protecting against, and costs the owner no data.
///
/// Why it has to be the app and not the system's keyring tool. On Linux every
/// secret the app keeps (saved passwords, keys, passphrases, the passcode
/// hash) lives in one keyring item, a single JSON record that
/// `flutter_secure_storage` reads and writes whole. A keyring app can only
/// delete that whole item, which takes every saved password with it. Going
/// through the app's own storage deletes the one entry.
///
/// It also refuses unless standard input is a terminal, so no launcher, file
/// association or link handler can pass the flag on someone's behalf.
abstract final class AppLockReset {
  /// The only argument that asks for a reset. Matched exactly, and only as
  /// the sole argument.
  static const String flag = '--reset-app-lock';

  /// Whether [args] ask for a reset: exactly [flag] and nothing else.
  static bool isRequest(List<String> args) =>
      args.length == 1 && args.single == flag;

  /// Removes the app-lock passcode from [storage], and nothing else.
  ///
  /// Never prompts for the vault's passphrase. A locked keyring gets the
  /// ordinary read, which the desktop answers with its own unlock prompt,
  /// exactly as the gate does. The result is checked by reading back, since
  /// a delete is best-effort and says nothing when it fails.
  static Future<AppLockResetResult> removePasscode(
    SecureStorageBackend storage, {
    Duration unlockTimeout = const Duration(seconds: 60),
  }) async {
    const key = AppLockPasscodeStore.storageKey;
    String? stored;
    try {
      stored = await readSecureStorageQuietly(storage, key);
    } on SecureStorageSealed catch (sealed) {
      // A vault sealed with a passphrase: the gate cannot read the hash from
      // it at a cold start either, so there the lock already opens by itself.
      if (sealed.kind == SecureStorageSealedKind.vault) {
        return AppLockResetResult.vaultSealed;
      }
      try {
        stored = await storage.read(key).timeout(unlockTimeout);
      } on Object {
        return AppLockResetResult.unreadable;
      }
      if (stored == null) return AppLockResetResult.unreadable;
    } on Object {
      return AppLockResetResult.unreadable;
    }
    if (stored == null) return AppLockResetResult.nothingToRemove;

    try {
      await storage.delete(key);
      final after = await readSecureStorageQuietly(storage, key);
      return after == null
          ? AppLockResetResult.removed
          : AppLockResetResult.unreadable;
    } on Object {
      return AppLockResetResult.unreadable;
    }
  }

  /// What a person types to run the reset for this install, or null where
  /// there is no Linux passcode to reset.
  ///
  /// A snap or Flatpak has to be started through its own launcher so the
  /// reset runs inside the same sandbox, with the same data and keyring
  /// access, as the app. An AppImage is named by its own file. Anything else
  /// is the executable itself.
  static String? commandFor({
    required Map<String, String> environment,
    required String resolvedExecutable,
    bool isLinux = true,
  }) {
    if (!isLinux) return null;
    if ((environment['SNAP_NAME'] ?? '').isNotEmpty) {
      return 'snap run ${environment['SNAP_NAME']} $flag';
    }
    final flatpak = environment['FLATPAK_ID'] ?? '';
    if (flatpak.isNotEmpty) return 'flatpak run $flatpak $flag';
    final appImage = environment['APPIMAGE'] ?? '';
    final program = appImage.isNotEmpty ? appImage : resolvedExecutable;
    return '${_shellQuote(program)} $flag';
  }

  /// Whether standard input is a terminal, asked of the C library.
  ///
  /// Not `stdin.hasTerminal`: inside a Flutter app that answers true even
  /// with standard input on `/dev/null`, as a launcher starts it (seen on
  /// Linux with Flutter 3.44). `isatty(0)` reads the real descriptor.
  static bool stdinIsTerminal() {
    try {
      final isatty = DynamicLibrary.process()
          .lookupFunction<Int32 Function(Int32), int Function(int)>('isatty');
      return isatty(0) == 1;
    } on Object {
      return false;
    }
  }

  /// [commandFor] this process.
  static String? commandForThisInstall() => commandFor(
    environment: Platform.environment,
    resolvedExecutable: Platform.resolvedExecutable,
    isLinux: Platform.isLinux,
  );

  /// A path as one shell word: bare when it is plainly safe, otherwise in
  /// single quotes.
  static String _shellQuote(String path) {
    if (RegExp(r'^[A-Za-z0-9_./+-]+$').hasMatch(path)) return path;
    return "'${path.replaceAll("'", r"'\''")}'";
  }

  /// Runs the reset as a command: prints what happened and returns the exit
  /// status. [hasTerminal] and [out] are there for tests.
  static Future<int> run({
    required SecureStorageBackend storage,
    required bool hasTerminal,
    required StringSink out,
  }) async {
    if (!hasTerminal) {
      out.writeln(
        'SecureShell Go: $flag only works when you run it yourself in a '
        'terminal. Nothing was changed.',
      );
      return 2;
    }
    out.writeln('Removing the SecureShell Go app passcode…');
    final result = await removePasscode(storage);
    out.writeln(result.message);
    return result.exitCode;
  }
}

/// What [AppLockReset.removePasscode] did.
enum AppLockResetResult {
  /// The passcode was there and is gone. Nothing else was touched.
  removed,

  /// There was no passcode to remove.
  nothingToRemove,

  /// The secrets are in a file sealed with a passphrase, which cannot be
  /// opened without the app's own prompt. The lock opens by itself there.
  vaultSealed,

  /// The keyring could not be reached or unlocked, or the passcode was still
  /// there afterwards. Nothing was removed.
  unreadable;

  int get exitCode => switch (this) {
    removed || nothingToRemove || vaultSealed => 0,
    unreadable => 1,
  };

  String get message => switch (this) {
    removed =>
      'Done. The app passcode is removed; your hosts, saved passwords and '
          'keys are unchanged. If SecureShell Go is still open, close it and '
          'start it again. You can set a new passcode in Settings, under App '
          'lock.',
    nothingToRemove =>
      'There is no app passcode to remove. If SecureShell Go still asks for '
          'one, close it and start it again.',
    vaultSealed =>
      'Your saved passwords are in a file locked with a passphrase, so the '
          'app passcode cannot be read or removed from here. The app lock '
          'opens by itself when you start SecureShell Go again; then turn it '
          'off in Settings, under App lock.',
    unreadable =>
      'The system keyring could not be reached or unlocked, so nothing was '
          'removed. Unlock your keyring (GNOME Keyring or KWallet) and run '
          'this again. A snap needs: sudo snap connect '
          'secureshellgo:password-manager-service',
  };
}
