import 'dart:async';

import 'app_lock.dart';

/// The single owner of the platform's "keep this window out of screenshots"
/// flag (Android `FLAG_SECURE`; a no-op on Windows and Linux, where the
/// authenticators ignore it).
///
/// Two independent things want it on: the app lock setting (the whole app,
/// for as long as the setting is on) and any screen showing a secret (a
/// pairing token, a passphrase, a saved credential), which only needs it
/// while it is up. Each used to be able to switch the other off. Here they
/// are combined once: the flag is on while the lock wants it *or* at least
/// one secure screen is open, and is pushed to the platform only when that
/// combined answer changes.
class SecureDisplayCoordinator {
  SecureDisplayCoordinator(this._authenticator);

  /// The one the app uses. Tests build their own around a fake.
  static SecureDisplayCoordinator shared =
      SecureDisplayCoordinator(createDefaultAppLockAuthenticator());

  final AppLockAuthenticator _authenticator;

  bool _appLockWants = false;
  int _screens = 0;
  bool _applied = false;

  /// Whether the flag should currently be on.
  bool get isSecure => _appLockWants || _screens > 0;

  /// Secure screens currently open. Exposed for tests.
  int get openScreens => _screens;

  /// The app lock's wish: on while the setting is on.
  void setAppLockWanted(bool wanted) {
    _appLockWants = wanted;
    _sync();
  }

  /// A screen showing a secret opened. Pair with [release].
  void acquire() {
    _screens++;
    _sync();
  }

  /// That screen closed. Releasing more than was acquired is ignored.
  void release() {
    if (_screens > 0) _screens--;
    _sync();
  }

  void _sync() {
    final want = isSecure;
    if (want == _applied) return;
    _applied = want;
    unawaited(_authenticator.setSecureDisplay(want));
  }
}
