import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:secure_shell_go/models/host.dart';
import 'package:secure_shell_go/models/known_host.dart';
import 'package:secure_shell_go/services/known_hosts_service.dart';
import 'package:secure_shell_go/services/ssh_service.dart';
import 'package:secure_shell_go/widgets/host_key_dialog.dart';

/// A host that pinned one key type must not be talked into another by a
/// server (or a machine in the middle) that only offers the other.
void main() {
  Host host({bool legacy = false}) => Host(
        id: 'h',
        label: 'h',
        hostname: 'web.example.com',
        port: 22,
        username: 'root',
        authMethod: SshAuthMethod.password,
        legacyAlgorithms: legacy,
      );

  group('host key algorithms follow what is pinned', () {
    test('nothing pinned: the library defaults, untouched', () {
      expect(sshAlgorithmsFor(host()).hostkey, const SSHAlgorithms().hostkey);
    });

    test('an ed25519 pin goes first and the rest stay on offer', () {
      final offered = sshAlgorithmsFor(
        host(),
        pinnedKeyTypes: ['ssh-ed25519'],
      ).hostkey;
      expect(offered.first, SSHHostkeyType.ed25519);
      expect(offered.toSet(), const SSHAlgorithms().hostkey.toSet());
      expect(offered.length, const SSHAlgorithms().hostkey.length);
    });

    test('an rsa pin puts both SHA-2 signatures first, strongest first', () {
      final offered = sshAlgorithmsFor(
        host(),
        pinnedKeyTypes: ['ssh-rsa'],
      ).hostkey;
      expect(offered.take(2), [
        SSHHostkeyType.rsaSha512,
        SSHHostkeyType.rsaSha256,
      ]);
      expect(offered, contains(SSHHostkeyType.ed25519));
      expect(offered, isNot(contains(SSHHostkeyType.rsaSha1)));
    });

    test('an ecdsa pin goes first', () {
      final offered = sshAlgorithmsFor(
        host(),
        pinnedKeyTypes: ['ecdsa-sha2-nistp384'],
      ).hostkey;
      expect(offered.first, SSHHostkeyType.ecdsa384);
    });

    test('several pins keep their order and nothing is repeated', () {
      final offered = sshAlgorithmsFor(
        host(),
        pinnedKeyTypes: ['ssh-rsa', 'ssh-ed25519'],
      ).hostkey;
      expect(offered.take(3), [
        SSHHostkeyType.rsaSha512,
        SSHHostkeyType.rsaSha256,
        SSHHostkeyType.ed25519,
      ]);
      expect(offered.toSet().length, offered.length);
    });

    test('an unknown stored type is ignored rather than breaking the list',
        () {
      final offered = sshAlgorithmsFor(
        host(),
        pinnedKeyTypes: ['sk-ssh-ed25519@openssh.com'],
      ).hostkey;
      expect(offered, const SSHAlgorithms().hostkey);
    });

    test('legacy hosts keep legacy last, and the pin still leads', () {
      final offered = sshAlgorithmsFor(
        host(legacy: true),
        pinnedKeyTypes: ['ssh-rsa'],
      ).hostkey;
      expect(offered.first, SSHHostkeyType.rsaSha512);
      expect(offered.last, SSHHostkeyType.rsaSha1);
      expect(offered.toSet().length, offered.length);
    });

    test('legacy with no pin is exactly as before', () {
      final offered = sshAlgorithmsFor(host(legacy: true)).hostkey;
      expect(offered, [
        ...const SSHAlgorithms().hostkey,
        SSHHostkeyType.rsaSha1,
      ]);
    });
  });

  group('known key types for a host', () {
    late Directory dir;
    late KnownHostsService hosts;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('ssg_downgrade');
      hosts = KnownHostsService(file: File('${dir.path}/known_hosts.json'));
    });
    tearDown(() => dir.delete(recursive: true));

    test('lists the canonical types of this host and port only', () async {
      Future<void> trust(String h, int port, String type) => hosts.trust(
            KnownHostKey(
              hostname: h,
              port: port,
              keyType: type,
              fingerprint: 'SHA256:x$type',
              addedAt: DateTime(2026),
            ),
          );
      await trust('web.example.com', 22, 'ssh-ed25519');
      await trust('web.example.com', 22, 'rsa-sha2-512');
      await trust('web.example.com', 2222, 'ecdsa-sha2-nistp256');
      await trust('other.example.com', 22, 'ssh-rsa');

      expect(
        (await hosts.keyTypesFor('web.example.com', 22)).toSet(),
        {'ssh-ed25519', 'ssh-rsa'},
      );
      expect(await hosts.keyTypesFor('web.example.com', 2222),
          ['ecdsa-sha2-nistp256']);
      expect(await hosts.keyTypesFor('nowhere.example.com', 22), isEmpty);
    });
  });

  group('the dialog for a known host showing another key type', () {
    const other = HostKeyPrompt(
      kind: HostKeyPromptKind.unknown,
      hostname: 'web.example.com',
      port: 22,
      keyType: 'ssh-rsa',
      fingerprint: 'SHA256:abc',
      hostHasOtherKeys: true,
    );
    const first = HostKeyPrompt(
      kind: HostKeyPromptKind.unknown,
      hostname: 'web.example.com',
      port: 22,
      keyType: 'ssh-ed25519',
      fingerprint: 'SHA256:abc',
    );

    Future<void> open(WidgetTester tester, HostKeyPrompt prompt) async {
      await tester.binding.setSurfaceSize(const Size(900, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showHostKeyDialog(context, prompt),
              child: const Text('open'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
    }

    testWidgets('warns, names the type and needs the box ticked',
        (tester) async {
      await open(tester, other);

      expect(find.text('Host key type is different'), findsOneWidget);
      expect(find.textContaining('different key type'), findsOneWidget);
      expect(find.textContaining('ssh-rsa'), findsWidgets);
      expect(find.text('Accept & save'), findsNothing);

      final trust = find.widgetWithText(FilledButton, 'Trust new key');
      expect(tester.widget<FilledButton>(trust).onPressed, isNull);
      await tester.tap(find.byType(CheckboxListTile));
      await tester.pump();
      expect(tester.widget<FilledButton>(trust).onPressed, isNotNull);
    });

    testWidgets('a first connection is still the mild prompt',
        (tester) async {
      await open(tester, first);

      expect(find.text('Accept & save'), findsOneWidget);
      expect(find.byType(CheckboxListTile), findsNothing);
      expect(find.text('Host key type is different'), findsNothing);
    });
  });
}
