import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../services/app_lock_passcode.dart';

/// What the passcode dialog is for.
enum PasscodeDialogMode {
  /// Choose a passcode: new, typed twice.
  set,

  /// Change it: the current one, then a new one typed twice.
  change,

  /// Turn the lock off: the current one.
  remove,
}

/// Asks for the passcode(s) [mode] needs, then runs [submit] with them. The
/// dialog stays open, with [submit]'s message under the field, until it
/// returns null. Resolves to true when [submit] succeeded, false when the
/// dialog was cancelled.
///
/// The length and match rules are checked here, before [submit] is called, so
/// a hash is never computed for something that was going to be refused.
Future<bool> showPasscodeDialog(
  BuildContext context, {
  required PasscodeDialogMode mode,
  required Future<String?> Function(String current, String next) submit,
}) async {
  final done = await showDialog<bool>(
    context: context,
    builder: (_) => _PasscodeDialog(mode: mode, submit: submit),
  );
  return done ?? false;
}

class _PasscodeDialog extends StatefulWidget {
  const _PasscodeDialog({required this.mode, required this.submit});

  final PasscodeDialogMode mode;
  final Future<String?> Function(String current, String next) submit;

  @override
  State<_PasscodeDialog> createState() => _PasscodeDialogState();
}

class _PasscodeDialogState extends State<_PasscodeDialog> {
  final _current = TextEditingController();
  final _next = TextEditingController();
  final _repeat = TextEditingController();
  String? _error;
  bool _busy = false;

  bool get _asksCurrent => widget.mode != PasscodeDialogMode.set;
  bool get _asksNew => widget.mode != PasscodeDialogMode.remove;

  @override
  void dispose() {
    _current.dispose();
    _next.dispose();
    _repeat.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_busy) return;
    final l10n = context.l10n;
    if (_asksNew) {
      if (!AppLockPasscodeStore.isAcceptable(_next.text)) {
        setState(
          () => _error = l10n.appLockPasscodeTooShort(
            AppLockPasscodeStore.minLength,
          ),
        );
        return;
      }
      if (_next.text != _repeat.text) {
        setState(() => _error = l10n.appLockPasscodeMismatch);
        return;
      }
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final problem = await widget.submit(_current.text, _next.text);
    if (!mounted) return;
    if (problem == null) {
      Navigator.of(context).pop(true);
    } else {
      setState(() {
        _busy = false;
        _error = problem;
      });
    }
  }

  Widget _field(
    TextEditingController controller,
    String label, {
    required bool last,
    bool first = false,
  }) {
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: TextField(
        controller: controller,
        autofocus: first,
        obscureText: true,
        enableSuggestions: false,
        autocorrect: false,
        readOnly: _busy,
        textInputAction: last ? TextInputAction.done : TextInputAction.next,
        onSubmitted: last ? (_) => unawaited(_save()) : null,
        decoration: InputDecoration(labelText: label),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final title = switch (widget.mode) {
      PasscodeDialogMode.set => l10n.appLockPasscodeSetTitle,
      PasscodeDialogMode.change => l10n.appLockPasscodeChangeTitle,
      PasscodeDialogMode.remove => l10n.appLockPasscodeRemoveTitle,
    };
    final body = switch (widget.mode) {
      PasscodeDialogMode.set => l10n.appLockPasscodeSetBody(
        l10n.appTitle,
        AppLockPasscodeStore.minLength,
      ),
      PasscodeDialogMode.change => null,
      PasscodeDialogMode.remove => l10n.appLockPasscodeRemoveBody,
    };
    return AlertDialog(
      title: Text(title),
      content: SizedBox(
        width: 360,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (body != null) Text(body),
              if (_asksCurrent)
                _field(
                  _current,
                  l10n.appLockPasscodeCurrent,
                  first: true,
                  last: !_asksNew,
                ),
              if (_asksNew) ...[
                _field(
                  _next,
                  l10n.appLockPasscodeNew,
                  first: !_asksCurrent,
                  last: false,
                ),
                _field(_repeat, l10n.appLockPasscodeRepeat, last: true),
              ],
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(
                    _error!,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(false),
          child: Text(l10n.appLockPasscodeCancel),
        ),
        FilledButton(
          // The theme's filled button asks for infinite width; in an action
          // bar that has to be undone.
          style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
          onPressed: _busy ? null : () => unawaited(_save()),
          child: Text(
            widget.mode == PasscodeDialogMode.remove
                ? l10n.appLockPasscodeTurnOff
                : l10n.appLockPasscodeSave,
          ),
        ),
      ],
    );
  }
}
