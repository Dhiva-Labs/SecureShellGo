import 'dart:async';

import 'package:flutter/services.dart';

/// Copies a secret (a pairing or bridge token) to the clipboard and takes it
/// back out again after [clearAfter], so it does not sit there for any app
/// that reads the clipboard to find.
///
/// The clear is conditional: it happens only if the clipboard still holds the
/// exact value that was copied. Something the user copied in the meantime is
/// theirs and is left alone.
class SensitiveClipboard {
  const SensitiveClipboard._();

  /// How long a copied secret stays on the clipboard.
  static const Duration clearAfter = Duration(seconds: 60);

  static Timer? _pending;
  static String? _pendingValue;

  /// Copies [value] and schedules its removal. A newer copy replaces the
  /// pending clear: the earlier value is no longer ours to guard once the
  /// clipboard has been overwritten, and the new one gets a full minute.
  static Future<void> copy(String value) async {
    _pending?.cancel();
    await Clipboard.setData(ClipboardData(text: value));
    _pendingValue = value;
    _pending = Timer(clearAfter, () => unawaited(_clearIfStillHeld(value)));
  }

  static Future<void> _clearIfStillHeld(String value) async {
    if (_pendingValue == value) {
      _pending = null;
      _pendingValue = null;
    }
    try {
      final current = await Clipboard.getData(Clipboard.kTextPlain);
      if (current?.text == value) {
        await Clipboard.setData(const ClipboardData(text: ''));
      }
    } catch (_) {
      // A clipboard that cannot be read cannot be judged; leave it.
    }
  }
}
