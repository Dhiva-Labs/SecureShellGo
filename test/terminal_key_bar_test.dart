import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:secure_shell_go/l10n/l10n.dart';
import 'package:secure_shell_go/widgets/terminal_key_bar.dart';
import 'package:xterm/xterm.dart';

void main() {
  testWidgets('the arrows are icons, named for a screen reader, and send '
      'the arrow keys', (tester) async {
    final sent = <TerminalKey>[];
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: TerminalKeyBar(
          onKey: (key, {bool ctrl = false, bool alt = false}) => sent.add(key),
          onText: (_) {},
          ctrlActive: false,
          onToggleCtrl: () {},
          onPaste: () {},
        ),
      ),
    ));
    // Never as ◀ ▶ ▲ ▼, which some Androids draw as orange emoji.
    for (final glyph in ['◀', '▶', '▲', '▼']) {
      expect(find.text(glyph), findsNothing);
    }
    for (final (icon, key) in [
      (Icons.keyboard_arrow_left, TerminalKey.arrowLeft),
      (Icons.keyboard_arrow_right, TerminalKey.arrowRight),
      (Icons.keyboard_arrow_up, TerminalKey.arrowUp),
      (Icons.keyboard_arrow_down, TerminalKey.arrowDown),
    ]) {
      // The bar builds its keys as they scroll into view.
      await tester.scrollUntilVisible(
        find.byIcon(icon),
        120,
        scrollable: find.byType(Scrollable),
      );
      await tester.tap(find.byIcon(icon));
      await tester.pump();
      expect(sent.last, key);
    }
    expect(find.bySemanticsLabel('Left'), findsOneWidget);
  });
}
