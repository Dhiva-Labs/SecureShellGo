import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/l10n.dart';
import '../services/app_lock.dart';
import '../services/app_lock_controller.dart';

/// The full-screen gate that covers the app while it is locked.
///
/// ## An overlay, not a route
///
/// This sits above the [Navigator] (installed through `MaterialApp.builder`)
/// rather than being pushed onto it, and that is the whole design.
///
/// A pushed lock route would be a route like any other: the system back
/// gesture, a `Navigator.pop` from a stray callback, or a deep link could all
/// take it off the stack, and each of those is a way past the lock. There is
/// no stack entry here to pop, so there is nothing to pop past. The
/// [PopScope] below then catches the remaining case — a back gesture with
/// nothing above it — so the button cannot close the app out from under a
/// live session either.
///
/// ## What is left running underneath
///
/// The app stays in the widget tree, so SSH sessions, SFTP transfers and port
/// forwards all keep running while the gate is up. A lock is a lock, not a
/// disconnect. It is wrapped in an [AbsorbPointer] and an [ExcludeSemantics]
/// so that nothing underneath can be touched or read out by a screen reader
/// while it is covered.
///
/// ## Not leaking what is behind
///
/// The cover is fully opaque — a solid fill, not a blur and not a translucent
/// scrim. A blur is a reversible transform of the pixels it is hiding, and
/// "mostly unreadable" is not a security property worth relying on when a
/// terminal full of production hostnames is the thing being hidden.
///
/// The other half of that is the OS screenshot buffer, which this widget
/// cannot reach: the recent-apps thumbnail is taken by the system as the app
/// is backgrounded. `AppLockBridge.kt` sets `FLAG_SECURE` for as long as the
/// lock is switched on, which is what keeps the terminal out of the app
/// switcher and out of screenshots.
class AppLockGate extends StatefulWidget {
  const AppLockGate({
    super.key,
    required this.controller,
    required this.child,
    this.passcodeResetCommand,
  });

  final AppLockController controller;
  final Widget child;

  /// The terminal command that removes a forgotten Linux passcode for this
  /// install (see `AppLockReset`), shown behind "Forgot passcode?". Null
  /// leaves the link out.
  final String? passcodeResetCommand;

  @override
  State<AppLockGate> createState() => _AppLockGateState();
}

class _AppLockGateState extends State<AppLockGate>
    with WidgetsBindingObserver {
  StreamSubscription<AppLockState>? _subscription;

  /// Ticks only while a cooldown is counting down, so an idle lock screen is
  /// not rebuilding once a second for nothing.
  Timer? _cooldownTicker;

  /// Whether the sheet has already been raised for the current lock.
  ///
  /// Without this, [_promptIfNeeded] and the change listener chase each
  /// other: a dismissed sheet reports `cancelled`, which emits a new locked
  /// state, which fires the listener, which raises the sheet again — an
  /// unclosable prompt the user cannot get out of. Reset when the gate opens,
  /// and again when the app is brought back to the foreground, so a genuine
  /// return to a locked app still gets its prompt.
  bool _autoPrompted = false;

  /// What the OS sheet says it is for, in the app's language. Read in
  /// [didChangeDependencies], since [initState] cannot look the language up.
  String? _reason;

  /// Whether a fingerprint reader is there to wait on (Linux). Asked at start
  /// and on every return to the app, since a finger can be enrolled while it
  /// is away.
  bool _fingerprint = false;

  Future<void> _refreshFingerprint() async {
    final lock = widget.controller.passcodeLock;
    if (lock == null) return;
    final available = await lock.fingerprintAvailable();
    if (mounted && available != _fingerprint) {
      setState(() => _fingerprint = available);
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refreshFingerprint());
    _subscription = widget.controller.changes.listen((_) {
      if (!mounted) return;
      setState(_syncCooldownTicker);
      _promptIfNeeded();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final l10n = context.l10n;
    _reason = l10n.appLockPromptReason(l10n.appTitle);
    // The first prompt, here rather than in initState for the reason above.
    // Also runs on a language change, where [_autoPrompted] keeps it from
    // raising a second sheet.
    _promptIfNeeded();
  }

  Future<void> _authenticate() async {
    final reason = _reason;
    final controller = widget.controller;
    final outcome = reason == null
        ? await controller.authenticate()
        : await controller.authenticate(reason: reason);
    // A finger that did not match is a try like any other, and the next touch
    // should not need a button. Bounded by the cooldown, which refuses it.
    if (outcome == AppLockOutcome.failed &&
        mounted &&
        controller.passcodeLock != null &&
        controller.isLocked &&
        !controller.isInCooldown()) {
      unawaited(_authenticate());
    }
  }

  @override
  void dispose() {
    _cooldownTicker?.cancel();
    unawaited(_subscription?.cancel());
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// Swallows the system back button while the gate is up.
  ///
  /// This, rather than a [PopScope], because the gate lives *above* the
  /// [Navigator] (installed through `MaterialApp.builder`) and a `PopScope`
  /// only does anything with an enclosing `ModalRoute` to register itself
  /// with — up here there is none, so one would sit in the tree looking
  /// protective and doing nothing.
  ///
  /// [WidgetsBinding] offers every observer a back press before the navigator
  /// sees it, and returning true ends the dispatch. So while locked, back
  /// neither pops a route underneath the cover nor closes the app out from
  /// under a live session.
  @override
  Future<bool> didPopRoute() async {
    if (widget.controller.isLocked) return true;
    return super.didPopRoute();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // `paused`/`hidden` rather than `inactive`: on both Android and desktop,
    // `inactive` fires for things that are not the user leaving — a
    // notification shade pulled halfway down, a permission dialog, a window
    // losing focus for a moment — and locking on those would be maddening
    // with the timeout set to Immediately.
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        widget.controller.onBackgrounded();
        // Do not keep the reader held while nobody is looking.
        widget.controller.cancelPending();
      case AppLifecycleState.resumed:
        widget.controller.onForegrounded();
        // Coming back to a locked app should raise the sheet again, even if
        // one was already dismissed before leaving.
        _autoPrompted = false;
        unawaited(_refreshFingerprint());
        _promptIfNeeded();
      case AppLifecycleState.inactive:
      case AppLifecycleState.detached:
        break;
    }
  }

  /// Raises the OS sheet as soon as the gate goes up, so the common case is
  /// one glance at a fingerprint reader rather than a tap and then a glance.
  void _promptIfNeeded() {
    final controller = widget.controller;
    if (!controller.isLocked) {
      _autoPrompted = false;
      return;
    }
    if (_autoPrompted) return;
    if (controller.state.phase == AppLockPhase.authenticating) return;
    if (controller.isInCooldown()) return;
    _autoPrompted = true;
    unawaited(_authenticate());
  }

  void _syncCooldownTicker() {
    final running = widget.controller.isInCooldown();
    if (running && _cooldownTicker == null) {
      _cooldownTicker = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        setState(() {});
        if (!widget.controller.isInCooldown()) {
          _cooldownTicker?.cancel();
          _cooldownTicker = null;
        }
      });
    } else if (!running) {
      _cooldownTicker?.cancel();
      _cooldownTicker = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final locked = widget.controller.isLocked;
    return Stack(
      children: [
        // Still built, still running: the sessions behind this are the whole
        // reason the lock is not a disconnect.
        //
        // Excluded from focus as well as from pointers and semantics: the
        // keyboard goes to whatever has focus, and a terminal that kept it
        // would receive the passcode being typed into the gate.
        ExcludeFocus(
          excluding: locked,
          child: ExcludeSemantics(
            excluding: locked,
            child: AbsorbPointer(absorbing: locked, child: widget.child),
          ),
        ),
        if (locked)
          // Its own [Overlay]: the gate sits above the Navigator, so there is
          // no ancestor one for a text field's selection handles and
          // context menu — a field here asserts without it.
          Positioned.fill(
            child: _CoverOverlay(
              builder: (_) => _LockCover(
                controller: widget.controller,
                fingerprint: _fingerprint,
                onUnlock: () => unawaited(_authenticate()),
                resetCommand: widget.passcodeResetCommand,
              ),
            ),
          ),
      ],
    );
  }
}

class _LockCover extends StatelessWidget {
  const _LockCover({
    required this.controller,
    required this.onUnlock,
    required this.fingerprint,
    this.resetCommand,
  });

  final AppLockController controller;
  final bool fingerprint;
  final VoidCallback onUnlock;
  final String? resetCommand;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = context.l10n;
    final cooling = controller.isInCooldown();
    final remaining = controller.cooldownRemaining();
    final busy = controller.state.phase == AppLockPhase.authenticating;

    // Back is handled in [_AppLockGateState.didPopRoute], not by a PopScope —
    // see the note there on why one would be inert at this level.
    return Material(
      // Opaque, and the app's own background rather than a scrim over the
      // live tree. See the class doc on why this is not a blur.
      color: theme.scaffoldBackgroundColor,
      child: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 380),
            // Scrolls only when it must: a short window with the "Forgot
            // passcode?" help open.
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(32),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.lock_outline,
                    size: 56,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(height: 20),
                  Text(
                    l10n.appLockLocked(l10n.appTitle),
                    style: theme.textTheme.titleLarge,
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 10),
                  Text(
                    l10n.appLockStillRunning,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 28),
                  if (cooling)
                    Text(
                      _cooldownMessage(l10n, remaining),
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.error,
                      ),
                      textAlign: TextAlign.center,
                    )
                  else if (controller.passcodeLock != null) ...[
                    if (fingerprint &&
                        controller.state.phase == AppLockPhase.authenticating)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 16),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.fingerprint,
                              color: theme.colorScheme.primary,
                            ),
                            const SizedBox(width: 8),
                            Flexible(
                              child: Text(
                                l10n.appLockFingerprintHint,
                                style: theme.textTheme.bodyMedium,
                              ),
                            ),
                          ],
                        ),
                      ),
                    _PasscodeEntry(
                      controller: controller,
                      resetCommand: resetCommand,
                    ),
                    if (fingerprint &&
                        controller.state.phase != AppLockPhase.authenticating)
                      TextButton.icon(
                        onPressed: onUnlock,
                        icon: const Icon(Icons.fingerprint),
                        label: Text(l10n.appLockFingerprintRetry),
                      ),
                  ] else
                    FilledButton.icon(
                      onPressed: busy ? null : onUnlock,
                      icon: const Icon(Icons.lock_open_outlined),
                      label: Text(
                        busy ? l10n.appLockWaiting : l10n.appLockUnlock,
                      ),
                    ),
                  if (!cooling && controller.state.failedAttempts > 0) ...[
                    const SizedBox(height: 14),
                    Text(
                      _attemptsMessage(l10n, controller.state.failedAttempts),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      textAlign: TextAlign.center,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Says how many tries are left before the wait, and — deliberately — says
  /// nothing that could be read as a threat to the user's data, because there
  /// is none: running out of attempts costs a delay and nothing else.
  static String _attemptsMessage(AppLocalizations l10n, int failed) {
    final left = AppLockController.attemptsBeforeCooldown -
        (failed % AppLockController.attemptsBeforeCooldown);
    return l10n.appLockTriesLeft(left);
  }

  static String _cooldownMessage(AppLocalizations l10n, Duration remaining) {
    final seconds = remaining.inSeconds + (remaining.inMilliseconds % 1000 > 0
        ? 1
        : 0);
    if (seconds < 60) return l10n.appLockTooManySeconds(seconds);
    return l10n.appLockTooManyMinutes((seconds / 60).ceil());
  }
}

/// The passcode field and its Unlock button (Linux).
///
/// Obscured, submitted with Enter or the button, and emptied after every
/// attempt so a wrong one is never left on screen to be edited by whoever is
/// standing there.
class _PasscodeEntry extends StatefulWidget {
  const _PasscodeEntry({required this.controller, this.resetCommand});

  final AppLockController controller;

  /// See [AppLockGate.passcodeResetCommand].
  final String? resetCommand;

  @override
  State<_PasscodeEntry> createState() => _PasscodeEntryState();
}

class _PasscodeEntryState extends State<_PasscodeEntry> {
  final TextEditingController _text = TextEditingController();
  final FocusNode _focus = FocusNode();
  bool _checking = false;
  bool _wrong = false;
  bool _unreadable = false;

  /// Whether the "Forgot passcode?" explanation is open.
  bool _showReset = false;
  bool _commandCopied = false;

  @override
  void initState() {
    super.initState();
    // Asked for outright rather than left to `autofocus`, which only wins
    // when nothing else in the scope holds focus.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_checking || _text.text.isEmpty) return;
    final typed = _text.text;
    setState(() => _checking = true);
    final outcome = await widget.controller.submitPasscode(typed);
    if (!mounted) return;
    _text.clear();
    setState(() {
      _checking = false;
      _wrong = outcome == AppLockOutcome.failed;
      _unreadable = outcome == AppLockOutcome.cancelled;
    });
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: _text,
          focusNode: _focus,
          autofocus: true,
          obscureText: true,
          enableSuggestions: false,
          autocorrect: false,
          readOnly: _checking,
          onSubmitted: (_) => unawaited(_submit()),
          decoration: InputDecoration(
            labelText: l10n.appLockPasscodeLabel,
            errorText: _wrong
                ? l10n.appLockPasscodeWrong
                : _unreadable
                ? l10n.appLockPasscodeUnreadable
                : null,
            prefixIcon: const Icon(Icons.password_outlined),
          ),
        ),
        const SizedBox(height: 14),
        FilledButton.icon(
          onPressed: _checking ? null : () => unawaited(_submit()),
          icon: const Icon(Icons.lock_open_outlined),
          label: Text(_checking ? l10n.appLockWaiting : l10n.appLockUnlock),
        ),
        if (widget.resetCommand case final command?) ...[
          const SizedBox(height: 6),
          TextButton(
            onPressed: () => setState(() => _showReset = !_showReset),
            child: Text(l10n.appLockForgotPasscode),
          ),
          if (_showReset) _resetHelp(context, command),
        ],
      ],
    );
  }

  /// How to remove a forgotten passcode: a command run in a terminal. Nothing
  /// here opens the lock; see `AppLockReset` for why.
  Widget _resetHelp(BuildContext context, String command) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          l10n.appLockForgotBody,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(8),
          ),
          child: SelectableText(
            command,
            style: theme.textTheme.bodySmall?.copyWith(fontFamily: 'monospace'),
          ),
        ),
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: TextButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: command));
              if (mounted) setState(() => _commandCopied = true);
            },
            icon: Icon(_commandCopied ? Icons.check : Icons.copy_outlined),
            label: Text(
              _commandCopied
                  ? l10n.appLockForgotCopied
                  : l10n.appLockForgotCopy,
            ),
          ),
        ),
      ],
    );
  }
}

/// An [Overlay] holding a single entry that is rebuilt whenever its parent
/// rebuilds with a new [builder] — an entry's own builder is otherwise only
/// run when the overlay is told to.
class _CoverOverlay extends StatefulWidget {
  const _CoverOverlay({required this.builder});

  final WidgetBuilder builder;

  @override
  State<_CoverOverlay> createState() => _CoverOverlayState();
}

class _CoverOverlayState extends State<_CoverOverlay> {
  late final OverlayEntry _entry = OverlayEntry(
    builder: (context) => widget.builder(context),
  );

  @override
  void didUpdateWidget(_CoverOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _entry.markNeedsBuild();
    });
  }

  @override
  void dispose() {
    _entry.remove();
    _entry.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Overlay(initialEntries: [_entry]);
}
