import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:secure_shell_go/l10n/l10n.dart';
import 'package:secure_shell_go/models/app_settings.dart';
import 'package:secure_shell_go/services/app_lock_controller.dart';
import 'package:secure_shell_go/services/fprintd.dart';
import 'package:secure_shell_go/services/linux_app_lock.dart';
import 'package:secure_shell_go/theme.dart';
import 'package:secure_shell_go/widgets/app_lock_gate.dart';

import 'app_lock_passcode_test.dart' show MemoryStorage, storeOn;

/// A reader that waits until told, so the "touch the reader" state can be
/// looked at.
class WaitingReader implements FingerprintReader {
  WaitingReader({this.present = true});

  final bool present;
  Completer<FingerprintResult>? _wait;
  int cancels = 0;

  void touch(FingerprintResult result) => _wait?.complete(result);

  @override
  Future<bool> isAvailable() async => present;

  @override
  Future<FingerprintResult> verify() {
    _wait = Completer<FingerprintResult>();
    return _wait!.future;
  }

  @override
  Future<void> cancel() async {
    cancels++;
    final wait = _wait;
    if (wait != null && !wait.isCompleted) {
      wait.complete(FingerprintResult.cancelled);
    }
  }
}

void main() {
  const enabled = AppSettings(appLockEnabled: true);
  late AppLockController controller;
  late LinuxAppLock lock;

  Future<void> setUpLock(WidgetTester tester, FingerprintReader reader) async {
    await tester.runAsync(() async {
      lock = LinuxAppLock(
        passcodes: storeOn(MemoryStorage()),
        fingerprint: reader,
      );
      await lock.setPasscode('correct horse');
    });
    controller = AppLockController(authenticator: lock);
    addTearDown(controller.dispose);
    await controller.start(enabled);
  }

  Widget app({Brightness brightness = Brightness.dark}) => MaterialApp(
    theme: AppTheme.themeFor(UiStyle.aurora, brightness),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    builder: (context, child) => AppLockGate(
      controller: controller,
      child: child ?? const SizedBox.shrink(),
    ),
    home: const Scaffold(body: Text('behind')),
  );

  testWidgets('without a reader: a passcode field and no fingerprint hint', (
    tester,
  ) async {
    await setUpLock(tester, WaitingReader(present: false));
    await tester.pumpWidget(app());
    await tester.pump();
    await tester.pump();

    expect(find.text('Touch the fingerprint reader'), findsNothing);
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.obscureText, isTrue);
    expect(find.text('Passcode'), findsOneWidget);
  });

  testWidgets('a wrong passcode says so, and Enter submits', (tester) async {
    await setUpLock(tester, WaitingReader(present: false));
    await tester.pumpWidget(app());
    await tester.pump();

    await tester.enterText(find.byType(TextField), 'wrong one');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();

    expect(find.text('That passcode is not right.'), findsOneWidget);
    expect(controller.isLocked, isTrue);
    expect(controller.state.failedAttempts, 1);
    // The attempt is not left in the field.
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      '',
    );
  });

  testWidgets('the right passcode opens the gate', (tester) async {
    await setUpLock(tester, WaitingReader(present: false));
    await tester.pumpWidget(app());
    await tester.pump();

    await tester.enterText(find.byType(TextField), 'correct horse');
    await tester.tap(find.text('Unlock'));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();

    expect(controller.isLocked, isFalse);
    expect(find.byType(TextField), findsNothing);
  });

  testWidgets('with a reader: the hint shows over the passcode field, and a '
      'match opens the gate', (tester) async {
    final reader = WaitingReader();
    await setUpLock(tester, reader);
    await tester.pumpWidget(app(brightness: Brightness.light));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('Touch the fingerprint reader'), findsOneWidget);
    expect(find.byType(TextField), findsOneWidget);

    reader.touch(FingerprintResult.match);
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
    expect(controller.isLocked, isFalse);
  });

  testWidgets('a passcode typed beside the wait opens it and ends the wait', (
    tester,
  ) async {
    final reader = WaitingReader();
    await setUpLock(tester, reader);
    await tester.pumpWidget(app());
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();

    await tester.enterText(find.byType(TextField), 'correct horse');
    await tester.tap(find.text('Unlock'));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();

    expect(controller.isLocked, isFalse);
    expect(reader.cancels, greaterThan(0));
  });

  testWidgets('a terminal that had focus does not receive the passcode',
      (tester) async {
    await setUpLock(tester, WaitingReader(present: false));
    final behind = TextEditingController();
    final terminalFocus = FocusNode();
    addTearDown(behind.dispose);
    addTearDown(terminalFocus.dispose);
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.themeFor(UiStyle.aurora, Brightness.dark),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      builder: (context, child) => AppLockGate(
        controller: controller,
        child: child ?? const SizedBox.shrink(),
      ),
      home: Scaffold(
        body: TextField(key: const Key('terminal'), controller: behind, focusNode: terminalFocus),
      ),
    ));
    await tester.pump();
    // Locked from the start here; hand focus to the terminal, then lock again
    // the way an idle timeout does.
    await tester.runAsync(() => controller.submitPasscode('correct horse'));
    await tester.pump();
    expect(controller.isLocked, isFalse);
    terminalFocus.requestFocus();
    await tester.pump();
    expect(
      tester.widget<EditableText>(find.descendant(
        of: find.byKey(const Key('terminal')),
        matching: find.byType(EditableText),
      )).focusNode.hasPrimaryFocus,
      isTrue,
    );

    controller.onBackgrounded();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    controller.applySettings(const AppSettings(
      appLockEnabled: true,
      appLockTimeout: AppLockTimeout.immediately,
    ));
    controller.onForegrounded();
    await tester.pump();
    await tester.pump();
    expect(controller.isLocked, isTrue);

    final editables = tester.widgetList<EditableText>(find.byType(EditableText));
    final passcode = editables.singleWhere((e) => e.obscureText);
    final terminal = editables.singleWhere((e) => !e.obscureText);
    expect(passcode.focusNode.hasPrimaryFocus, isTrue);
    expect(terminal.focusNode.hasFocus, isFalse);

    tester.testTextInput.enterText('typed here');
    await tester.pump();
    expect(behind.text, isEmpty);
  });

  testWidgets('the cooldown replaces the field', (tester) async {
    await setUpLock(tester, WaitingReader(present: false));
    await tester.pumpWidget(app());
    await tester.pump();
    for (var i = 0; i < AppLockController.attemptsBeforeCooldown; i++) {
      await tester.runAsync(() => controller.submitPasscode('nope $i'));
    }
    await tester.pump();
    expect(find.byType(TextField), findsNothing);
    expect(find.textContaining('Too many attempts'), findsOneWidget);
  });
}
