import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

import '../l10n/l10n.dart';
import '../theme.dart';

/// Sends a key through the terminal's input handler.
///
/// Routing via `Terminal.keyInput` rather than writing raw bytes matters:
/// arrows and Home/End have different encodings in normal vs. application
/// cursor mode, and the handler picks the right one for the current mode.
typedef TerminalKeyCallback = void Function(
  TerminalKey key, {
  bool ctrl,
  bool alt,
});

/// Sends literal text, as if it had been typed — for the punctuation keys
/// that are awkward to reach on some soft keyboard layouts.
typedef TerminalTextCallback = void Function(String text);

/// A row of keys Android soft keyboards do not offer but a shell needs.
///
/// [ctrlActive]/[onToggleCtrl] implement a *sticky* Ctrl: tapping "Ctrl"
/// arms it, and the next character typed on the device's own keyboard is
/// sent as that control code instead of literal text (`TerminalPane`
/// converts it in `_sendToShell`, since that is the one place every
/// keystroke — soft keyboard, hardware keyboard, or this bar — already
/// funnels through). The five `^`-prefixed buttons stay as one-tap
/// shortcuts for the combos used constantly enough to be worth not having
/// to arm-then-type. The arrow keys repeat on a long press, since scrolling
/// shell history a line at a time by re-tapping is the whole reason this bar
/// has arrows at all.
class TerminalKeyBar extends StatelessWidget {
  const TerminalKeyBar({
    super.key,
    required this.onKey,
    required this.onText,
    required this.ctrlActive,
    required this.onToggleCtrl,
    required this.onPaste,
  });

  final TerminalKeyCallback onKey;
  final TerminalTextCallback onText;
  final bool ctrlActive;
  final VoidCallback onToggleCtrl;

  /// Pastes the clipboard into the shell — the same action the selection
  /// toolbar's Paste button performs, offered here too since a selection is
  /// not always active when the user wants to paste.
  final VoidCallback onPaste;

  @override
  Widget build(BuildContext context) {
    final quickCombos = <_KeyEntry>[
      _KeyEntry('esc', TerminalKey.escape),
      _KeyEntry('tab', TerminalKey.tab),
      _KeyEntry('^C', TerminalKey.keyC, ctrl: true),
      _KeyEntry('^D', TerminalKey.keyD, ctrl: true),
      _KeyEntry('^Z', TerminalKey.keyZ, ctrl: true),
      _KeyEntry('^L', TerminalKey.keyL, ctrl: true),
      _KeyEntry('^R', TerminalKey.keyR, ctrl: true),
    ];
    const literalChars = ['|', '/', '-', '~'];
    // The arrows are icons, not ◀ ▶ ▲ ▼: some Androids draw ◀ and ▶ as
    // orange emoji. The label is what a screen reader says for them.
    final navigation = <_KeyEntry>[
      _KeyEntry('Left', TerminalKey.arrowLeft, icon: Icons.keyboard_arrow_left),
      _KeyEntry('Right', TerminalKey.arrowRight,
          icon: Icons.keyboard_arrow_right),
      _KeyEntry('Up', TerminalKey.arrowUp,
          icon: Icons.keyboard_arrow_up, repeatable: true),
      _KeyEntry('Down', TerminalKey.arrowDown,
          icon: Icons.keyboard_arrow_down, repeatable: true),
      _KeyEntry('home', TerminalKey.home),
      _KeyEntry('end', TerminalKey.end),
      _KeyEntry('pgup', TerminalKey.pageUp),
      _KeyEntry('pgdn', TerminalKey.pageDown),
    ];

    final buttons = <Widget>[
      for (final entry in quickCombos)
        _KeyButton(
          label: entry.label,
          onPressed: () => onKey(entry.key, ctrl: entry.ctrl, alt: false),
        ),
      _KeyButton(
        label: 'Ctrl',
        active: ctrlActive,
        onPressed: onToggleCtrl,
      ),
      // An icon, not ⎘: common monospace fonts lack the glyph, and it drew
      // as an empty box.
      _KeyButton(
        label: context.l10n.terminalPaste,
        icon: Icons.content_paste,
        onPressed: onPaste,
      ),
      for (final char in literalChars)
        _KeyButton(label: char, onPressed: () => onText(char)),
      for (final entry in navigation)
        _KeyButton(
          label: entry.label,
          icon: entry.icon,
          iconOnly: entry.icon != null,
          repeatable: entry.repeatable,
          onPressed: () => onKey(entry.key, ctrl: entry.ctrl, alt: false),
        ),
    ];

    return Material(
      color: Theme.of(context).colorScheme.surfaceContainerHigh,
      child: SizedBox(
        // 48dp minimum touch target for every key, plus a little breathing
        // room above/below so they do not touch the terminal or the keyboard.
        height: 56,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          itemCount: buttons.length,
          separatorBuilder: (_, _) => const SizedBox(width: 6),
          itemBuilder: (context, index) => buttons[index],
        ),
      ),
    );
  }
}

class _KeyEntry {
  const _KeyEntry(
    this.label,
    this.key, {
    this.ctrl = false,
    this.repeatable = false,
    this.icon,
  });

  final String label;
  final TerminalKey key;
  final bool ctrl;

  /// Drawn instead of [label], which is then only what a screen reader says.
  final IconData? icon;

  /// Whether holding this key down repeats it — used for ↑/↓, the two keys
  /// worth holding to walk through shell history.
  final bool repeatable;
}

class _KeyButton extends StatefulWidget {
  const _KeyButton({
    required this.label,
    required this.onPressed,
    this.icon,
    this.iconOnly = false,
    this.active = false,
    this.repeatable = false,
  });

  final String label;

  /// Drawn before [label], at its size — or, with [iconOnly], instead of it.
  final IconData? icon;
  final bool iconOnly;
  final VoidCallback onPressed;
  final bool active;
  final bool repeatable;

  @override
  State<_KeyButton> createState() => _KeyButtonState();
}

class _KeyButtonState extends State<_KeyButton> {
  Timer? _repeatTimer;

  void _fire() {
    HapticFeedback.lightImpact();
    widget.onPressed();
  }

  void _startRepeat() {
    _repeatTimer?.cancel();
    _repeatTimer = Timer.periodic(const Duration(milliseconds: 110), (_) {
      widget.onPressed();
    });
  }

  void _stopRepeat() {
    _repeatTimer?.cancel();
    _repeatTimer = null;
  }

  @override
  void dispose() {
    _stopRepeat();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    Widget button = InkWell(
      onTap: _fire,
      borderRadius: BorderRadius.circular(6),
      child: Container(
        constraints: const BoxConstraints(minWidth: 48),
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          color: widget.active
              ? theme.colorScheme.primary.withValues(alpha: 0.25)
              : theme.colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: widget.active
                ? theme.colorScheme.primary
                : theme.colorScheme.onSurface.withValues(alpha: 0.12),
          ),
        ),
        alignment: Alignment.center,
        child: widget.iconOnly
            ? Icon(widget.icon, size: 22, semanticLabel: widget.label)
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (widget.icon != null) ...[
                    Icon(widget.icon, size: 15),
                    const SizedBox(width: 6),
                  ],
                  Text(
                    widget.label,
                    style: TextStyle(
                      fontFamily: AppTheme.monoFontFamily,
                      fontFamilyFallback: AppTheme.monoFontFamilyFallback,
                      fontSize: 13,
                      height: 1,
                      color: widget.active ? theme.colorScheme.primary : null,
                      fontWeight:
                          widget.active ? FontWeight.w600 : FontWeight.normal,
                    ),
                  ),
                ],
              ),
      ),
    );

    if (widget.repeatable) {
      // A long press (which, by definition, requires the finger to stay
      // still) starts the repeat; a normal tap or a drag that turns into a
      // horizontal scroll of the bar never triggers it, so this cannot
      // fight the ListView's own gesture.
      button = GestureDetector(
        onLongPressStart: (_) {
          HapticFeedback.lightImpact();
          _startRepeat();
        },
        onLongPressEnd: (_) => _stopRepeat(),
        onLongPressCancel: _stopRepeat,
        child: button,
      );
    }

    return button;
  }
}
