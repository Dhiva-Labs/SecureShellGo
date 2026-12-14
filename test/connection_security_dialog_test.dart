import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:secure_shell_go/l10n/app_localizations.dart';
import 'package:secure_shell_go/models/app_settings.dart';
import 'package:secure_shell_go/services/connection_security.dart';
import 'package:secure_shell_go/theme.dart';
import 'package:secure_shell_go/widgets/connection_security_dialog.dart';

Widget _host(ThemeData theme, ConnectionSecurity security) => MaterialApp(
  theme: theme,
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: Scaffold(body: ConnectionSecurityDialog(security: security)),
);

void main() {
  const fp = 'SHA256:abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG';
  final pq = ConnectionSecurity.fromKex(
    SSHKexType.mlkem768x25519,
    legacyAlgorithms: false,
    hostKeyType: 'ssh-ed25519',
    hostKeyFingerprint: fp,
  )!;
  final classic = ConnectionSecurity.fromKex(
    SSHKexType.x25519,
    legacyAlgorithms: false,
    hostKeyType: 'ssh-ed25519',
    hostKeyFingerprint: fp,
  )!;
  final legacy = ConnectionSecurity.fromKex(
    SSHKexType.x25519,
    legacyAlgorithms: true,
    hostKeyType: 'ssh-rsa',
    hostKeyFingerprint: fp,
  )!;

  group('ConnectionSecurity.fromKex', () {
    test('maps a post-quantum exchange', () {
      expect(pq.isPostQuantum, isTrue);
      expect(pq.kexName, 'mlkem768x25519-sha256');
      expect(pq.hostKeyType, 'ssh-ed25519');
      expect(pq.legacyAlgorithms, isFalse);
    });
    test('maps a classic exchange and the legacy flag', () {
      expect(classic.isPostQuantum, isFalse);
      expect(legacy.legacyAlgorithms, isTrue);
    });
    test('is null before any key exchange', () {
      expect(ConnectionSecurity.fromKex(null, legacyAlgorithms: false), isNull);
    });
  });

  for (final (style, brightness) in [
    (UiStyle.aurora, Brightness.dark),
    (UiStyle.aws, Brightness.light),
  ]) {
    final theme = AppTheme.themeFor(style, brightness);
    final scheme = theme.colorScheme;
    final label = '${style.name}/${brightness.name}';

    testWidgets('post-quantum ($label)', (tester) async {
      await tester.pumpWidget(_host(theme, pq));
      expect(find.text('Post-quantum protected'), findsOneWidget);
      final icon = tester.widget<Icon>(find.byIcon(Icons.verified_user));
      expect(icon.color, scheme.primary);
      expect(find.text('mlkem768x25519-sha256'), findsOneWidget);
      expect(find.text('ssh-ed25519'), findsOneWidget);
      expect(find.byType(SelectableText), findsOneWidget);
      expect(find.text(fp), findsOneWidget);
      expect(find.textContaining('against being decrypted later'), findsOneWidget);
      expect(find.textContaining('Legacy algorithms'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('classic ($label)', (tester) async {
      await tester.pumpWidget(_host(theme, classic));
      expect(find.text('Not post-quantum'), findsOneWidget);
      final icon = tester.widget<Icon>(find.byIcon(Icons.shield_outlined));
      expect(icon.color, scheme.tertiary);
      expect(find.textContaining('OpenSSH 9.9'), findsOneWidget);
      expect(find.textContaining('Legacy algorithms'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('legacy ($label)', (tester) async {
      await tester.pumpWidget(_host(theme, legacy));
      final line = tester.widget<Text>(
        find.text('Legacy algorithms are allowed for this host'),
      );
      expect(line.style?.color, scheme.error);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('omits host key rows when unknown, Close pops', (tester) async {
    final bare = ConnectionSecurity.fromKex(
      SSHKexType.x25519,
      legacyAlgorithms: false,
    )!;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (c) => TextButton(
            onPressed: () => ConnectionSecurityDialog.show(c, bare),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('Host key'), findsNothing);
    expect(find.text('Fingerprint'), findsNothing);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.byType(ConnectionSecurityDialog), findsNothing);
  });
}
