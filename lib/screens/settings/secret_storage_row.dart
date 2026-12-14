import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../services/composite_secure_storage.dart';

/// "Secrets stored in: ..." — where saved passwords and keys actually live,
/// so a fall back to a file on this device is never invisible.
///
/// Reads the answer from [describe], which the app sets at startup (it is
/// the one place that holds the storage backend); with nothing set the row
/// is left out, as in tests that build Settings alone.
class SecretStorageRow extends StatelessWidget {
  const SecretStorageRow({super.key, this.source});

  /// Set once by the app. Read-only: asking changes nothing.
  static Future<SecretStorageKind> Function()? describe;

  /// Overrides [describe]; for tests.
  final Future<SecretStorageKind> Function()? source;

  static String labelFor(SecretStorageKind kind, AppLocalizations l10n) =>
      switch (kind) {
        SecretStorageKind.keyring => l10n.secretStorageKeyring,
        SecretStorageKind.deviceFile => l10n.secretStorageDeviceFile,
        SecretStorageKind.passphraseVault =>
          l10n.secretStoragePassphraseVault,
        SecretStorageKind.keyringLocked => l10n.secretStorageKeyringLocked,
        SecretStorageKind.notSetUp => l10n.secretStorageNotSetUp,
      };

  @override
  Widget build(BuildContext context) {
    final read = source ?? describe;
    if (read == null) return const SizedBox.shrink();
    final l10n = context.l10n;
    return FutureBuilder<SecretStorageKind>(
      future: read(),
      builder: (context, snapshot) {
        final kind = snapshot.data;
        if (kind == null) return const SizedBox.shrink();
        return ListTile(
          leading: const Icon(Icons.lock_outline),
          title: Text(l10n.secretStorageTitle),
          subtitle: Text(labelFor(kind, l10n)),
        );
      },
    );
  }
}
