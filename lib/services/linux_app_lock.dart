// ignore_for_file: prefer_initializing_formals
import 'app_lock.dart';
import 'app_lock_passcode.dart';
import 'fprintd.dart';

/// The Linux app lock: a passcode for this app, and the fingerprint reader as
/// a shortcut where there is one. See [AppLockPlatform] for why this and not
/// the system's own authentication.
///
/// The passcode is the lock; the fingerprint only ever *opens* it, never
/// replaces it, so a machine with no reader, no fprintd, or a sandbox that
/// hides the bus behaves identically apart from one missing shortcut.
///
/// Outcome mapping, and why it is not the obvious one. The controller opens
/// the gate on [AppLockOutcome.unavailable], so that answer is reserved for
/// "there is no passcode to check". A fingerprint that cannot be read, a
/// reader another program holds, a closed keyring: all of those are
/// [AppLockOutcome.cancelled] here — the gate stays up and the passcode field
/// is still the way in.
class LinuxAppLock implements AppLockAuthenticator, PasscodeAppLock {
  LinuxAppLock({
    required AppLockPasscodeStore passcodes,
    FingerprintReader? fingerprint,
  }) : _passcodes = passcodes,
       _fingerprint = fingerprint ?? createDefaultFingerprintReader();

  final AppLockPasscodeStore _passcodes;
  final FingerprintReader _fingerprint;

  /// `available` once a passcode exists. Before that the toggle is still
  /// offered — Settings asks for the passcode as part of turning it on — and
  /// a settings file that says "on" with no passcode behind it opens rather
  /// than locking someone out of an app nothing can unlock.
  @override
  Future<AppLockSupport> support() async => await _passcodes.exists()
      ? AppLockSupport.available
      : AppLockSupport.noDeviceCredential;

  /// The fingerprint half. The passcode is typed into the gate, not asked for
  /// here.
  @override
  Future<AppLockOutcome> authenticate({required String reason}) async {
    if (!await _passcodes.exists()) return AppLockOutcome.unavailable;
    if (!await _fingerprint.isAvailable()) return AppLockOutcome.cancelled;
    return switch (await _fingerprint.verify()) {
      FingerprintResult.match => AppLockOutcome.success,
      FingerprintResult.noMatch => AppLockOutcome.failed,
      FingerprintResult.cancelled ||
      FingerprintResult.unavailable => AppLockOutcome.cancelled,
    };
  }

  /// Nothing to do on Linux: there is no recent-apps thumbnail, and
  /// excluding the window from capture would blank it for every screen share.
  @override
  Future<void> setSecureDisplay(bool enabled) async {}

  @override
  Future<bool> hasPasscode() => _passcodes.exists();

  @override
  Future<bool> fingerprintAvailable() => _fingerprint.isAvailable();

  @override
  Future<void> cancelFingerprint() => _fingerprint.cancel();

  @override
  Future<AppLockOutcome> checkPasscode(String passcode) async {
    return switch (await _passcodes.verify(passcode)) {
      PasscodeCheck.match => AppLockOutcome.success,
      PasscodeCheck.mismatch => AppLockOutcome.failed,
      PasscodeCheck.notSet => AppLockOutcome.unavailable,
      PasscodeCheck.unreadable => AppLockOutcome.cancelled,
    };
  }

  @override
  Future<void> setPasscode(String passcode) => _passcodes.set(passcode);

  @override
  Future<bool> changePasscode({
    required String current,
    required String next,
  }) async {
    if (await _passcodes.verify(current) != PasscodeCheck.match) return false;
    await _passcodes.set(next);
    return true;
  }

  @override
  Future<bool> removePasscode(String current) async {
    if (await _passcodes.verify(current) != PasscodeCheck.match) return false;
    await _passcodes.remove();
    return true;
  }
}
