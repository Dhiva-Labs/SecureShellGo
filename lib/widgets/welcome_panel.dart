import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../services/layout_breakpoints.dart';

/// What the host list shows before any host is saved: what the app is, the
/// ways to get a first server in, and what it does with the secrets.
///
/// Meant to sit inside a `SliverFillRemaining(hasScrollBody: false)`.
class WelcomePanel extends StatelessWidget {
  const WelcomePanel({
    super.key,
    required this.onAddHost,
    required this.onQuickConnect,
    this.onImportSshConfig,
    this.onRestoreBackup,
  });

  final VoidCallback onAddHost;
  final VoidCallback onQuickConnect;

  /// Null hides the import button (no `~/.ssh/config` on this platform).
  final VoidCallback? onImportSshConfig;

  /// Null hides the restore button (no backup service).
  final VoidCallback? onRestoreBackup;

  static const double _columnWidth = 420;
  static const double _cardWidth = 820;
  static const double _actionsWidth = 300;

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final wide =
        WindowSizeClass.forWidth(size.width) == WindowSizeClass.expanded &&
        size.height >= WindowSizeClass.compactHeightBreakpoint;
    final short = size.height < WindowSizeClass.compactHeightBreakpoint;

    final content = wide
        ? _wideCard(context, size.width)
        : _column(context, size.width, hero: !short);

    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 240);
    return Center(
      child: TweenAnimationBuilder<double>(
        tween: Tween<double>(begin: 0, end: 1),
        duration: duration,
        curve: Curves.easeOutCubic,
        builder: (context, t, child) => Opacity(
          opacity: t,
          child: Transform.translate(
            offset: Offset(0, 12 * (1 - t)),
            child: child,
          ),
        ),
        child: content,
      ),
    );
  }

  // Side padding rather than a ConstrainedBox, because this sits in a
  // SliverFillRemaining that sizes it by intrinsic height, and a
  // ConstrainedBox measures its text at the unconstrained width: one line
  // where the real layout wraps to two, and an overflow in landscape.
  Widget _column(BuildContext context, double width, {required bool hero}) {
    final side = math.max(32.0, (width - _columnWidth) / 2);
    return Padding(
      padding: EdgeInsets.fromLTRB(side, 32, side, 32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (hero) ...[_mark(context), const SizedBox(height: 20)],
          _title(context, TextAlign.center),
          const SizedBox(height: 8),
          _body(context, TextAlign.center),
          const SizedBox(height: 28),
          _actions(context),
          const SizedBox(height: 28),
          _trust(context, WrapAlignment.center),
        ],
      ),
    );
  }

  Widget _wideCard(BuildContext context, double width) {
    final side = math.max(32.0, (width - _cardWidth) / 2);
    return Padding(
      padding: EdgeInsets.fromLTRB(side, 32, side, 32),
      child: Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(40),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _mark(context),
                    const SizedBox(height: 20),
                    _title(context, TextAlign.start),
                    const SizedBox(height: 8),
                    _body(context, TextAlign.start),
                    const SizedBox(height: 28),
                    _trust(context, WrapAlignment.start),
                  ],
                ),
              ),
              const SizedBox(width: 48),
              SizedBox(width: _actionsWidth, child: _actions(context)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _mark(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ExcludeSemantics(
      child: Container(
        width: 72,
        height: 72,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: scheme.primaryContainer,
        ),
        child: Icon(
          Icons.terminal_rounded,
          size: 36,
          color: scheme.onPrimaryContainer,
        ),
      ),
    );
  }

  Widget _title(BuildContext context, TextAlign align) {
    final theme = Theme.of(context);
    return Text(
      context.l10n.welcomeTitle,
      textAlign: align,
      style: theme.textTheme.headlineSmall?.copyWith(
        fontWeight: FontWeight.w600,
        color: theme.colorScheme.onSurface,
      ),
    );
  }

  Widget _body(BuildContext context, TextAlign align) {
    final theme = Theme.of(context);
    return Text(
      context.l10n.welcomeBody,
      textAlign: align,
      style: theme.textTheme.bodyLarge?.copyWith(
        color: theme.colorScheme.onSurfaceVariant,
      ),
    );
  }

  Widget _actions(BuildContext context) {
    final l10n = context.l10n;
    // The theme gives filled buttons an infinite minimum width, so these sit
    // in a Column that hands them a bounded one rather than in a Row.
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FilledButton.icon(
          onPressed: onAddHost,
          icon: const Icon(Icons.add),
          label: Text(l10n.hostListAddHost),
        ),
        const SizedBox(height: 10),
        FilledButton.tonalIcon(
          onPressed: onQuickConnect,
          icon: const Icon(Icons.bolt_outlined),
          label: Text(l10n.quickConnectTitle),
        ),
        if (onImportSshConfig != null) ...[
          const SizedBox(height: 10),
          OutlinedButton.icon(
            onPressed: onImportSshConfig,
            style: OutlinedButton.styleFrom(
              minimumSize: const Size.fromHeight(48),
            ),
            icon: const Icon(Icons.file_download_outlined),
            label: Text(l10n.sshConfigImportTitle),
          ),
        ],
        if (onRestoreBackup != null) ...[
          const SizedBox(height: 10),
          TextButton.icon(
            onPressed: onRestoreBackup,
            icon: const Icon(Icons.restore),
            label: Text(l10n.welcomeRestoreBackup),
          ),
        ],
      ],
    );
  }

  Widget _trust(BuildContext context, WrapAlignment alignment) {
    final l10n = context.l10n;
    return Wrap(
      alignment: alignment,
      spacing: 16,
      runSpacing: 8,
      children: [
        _TrustItem(Icons.lock_outline, l10n.welcomeTrustEncrypted),
        _TrustItem(Icons.code, l10n.welcomeTrustOpenSource),
        _TrustItem(Icons.person_off_outlined, l10n.welcomeTrustNoAccount),
      ],
    );
  }
}

class _TrustItem extends StatelessWidget {
  const _TrustItem(this.icon, this.label);

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 16, color: theme.colorScheme.primary),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            label,
            style: theme.textTheme.labelMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }
}
