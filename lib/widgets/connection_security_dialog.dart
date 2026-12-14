import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../services/connection_security.dart';

/// Shows whether a session's key exchange is post-quantum, and what host key
/// the server presented.
class ConnectionSecurityDialog extends StatelessWidget {
  const ConnectionSecurityDialog({super.key, required this.security});

  final ConnectionSecurity security;

  static Future<void> show(BuildContext context, ConnectionSecurity security) =>
      showDialog<void>(
        context: context,
        builder: (_) => ConnectionSecurityDialog(security: security),
      );

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final pq = security.isPostQuantum;
    final statusColor = pq ? scheme.primary : scheme.tertiary;

    Widget detail(String label, String value, {bool selectable = false}) =>
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style: text.labelMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              selectable
                  ? SelectableText(value, style: text.bodyMedium)
                  : Text(value, style: text.bodyMedium),
            ],
          ),
        );

    return AlertDialog(
      title: Text(l10n.connectionSecurityTitle),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  pq ? Icons.verified_user : Icons.shield_outlined,
                  color: statusColor,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    pq
                        ? l10n.connectionSecurityPostQuantum
                        : l10n.connectionSecurityNotPostQuantum,
                    style: text.titleMedium?.copyWith(color: statusColor),
                  ),
                ),
              ],
            ),
            if (security.legacyAlgorithms)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  l10n.connectionSecurityLegacy,
                  style: text.bodyMedium?.copyWith(color: scheme.error),
                ),
              ),
            const SizedBox(height: 16),
            detail(l10n.connectionSecurityKex, security.kexName),
            if (security.hostKeyType != null)
              detail(l10n.connectionSecurityHostKey, security.hostKeyType!),
            if (security.hostKeyFingerprint != null)
              detail(
                l10n.connectionSecurityFingerprint,
                security.hostKeyFingerprint!,
                selectable: true,
              ),
            const SizedBox(height: 4),
            Text(
              pq
                  ? l10n.connectionSecurityExplainPostQuantum
                  : l10n.connectionSecurityExplainClassic,
              style: text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.connectionSecurityClose),
        ),
      ],
    );
  }
}
