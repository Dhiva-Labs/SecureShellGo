// ignore_for_file: prefer_initializing_formals
import 'dart:async';

import 'app_lock_controller.dart';

/// Seals the secret vault whenever the app lock goes up.
///
/// The vault keeps its decrypted secrets in memory once opened. With the app
/// locked they have no business being there: a device-key vault re-opens
/// itself on the next read, so locking costs nothing, and a passphrase vault
/// asks again, as it does on first use.
///
/// Acts on the *edge* — unlocked to locked — so a cooldown or an
/// authentication attempt inside the locked state does not seal it again and
/// again.
class VaultLockWatch {
  VaultLockWatch({
    required Stream<AppLockState> changes,
    required Future<void> Function() lockVault,
    bool initiallyLocked = false,
    void Function(Object error)? onError,
  })  : _lockVault = lockVault,
        _wasLocked = initiallyLocked {
    _subscription = changes.listen((state) {
      final locked = state.isLocked;
      if (locked && !_wasLocked) {
        unawaited(
          _lockVault().catchError((Object error) {
            onError?.call(error);
          }),
        );
      }
      _wasLocked = locked;
    });
  }

  final Future<void> Function() _lockVault;
  late final StreamSubscription<AppLockState> _subscription;
  bool _wasLocked;

  Future<void> dispose() => _subscription.cancel();
}
