import 'package:flutter_test/flutter_test.dart';
import 'package:secure_shell_go/models/host.dart';

void main() {
  const host = Host(
    id: 'fixed-id',
    label: 'Home server',
    hostname: 'example.com',
    port: 2222,
    username: 'dev',
    authMethod: SshAuthMethod.privateKey,
    group: 'Work',
    colorLabel: HostColorLabel.blue,
  );

  group('Host.toJson/fromJson', () {
    test('round-trips group and colorLabel', () {
      final restored = Host.fromJson(host.toJson());
      expect(restored.group, 'Work');
      expect(restored.colorLabel, HostColorLabel.blue);
    });

    test('round-trips a host with neither group nor colorLabel', () {
      const bare = Host(
        id: 'x',
        label: '',
        hostname: 'example.com',
        port: 22,
        username: 'dev',
        authMethod: SshAuthMethod.password,
      );
      final restored = Host.fromJson(bare.toJson());
      expect(restored.group, isNull);
      expect(restored.colorLabel, isNull);
      // Neither key should even be written when both are absent — keeps a
      // freshly-saved host's JSON identical to one from before this feature.
      expect(bare.toJson().containsKey('group'), isFalse);
      expect(bare.toJson().containsKey('colorLabel'), isFalse);
    });

    test('a map from before v1.3.0 (no group/colorLabel keys) loads as '
        'Ungrouped with no colour', () {
      final restored = Host.fromJson(const {
        'id': 'legacy',
        'label': '',
        'hostname': 'example.com',
        'port': 22,
        'username': 'dev',
        'authMethod': 'password',
      });
      expect(restored.group, isNull);
      expect(restored.colorLabel, isNull);
    });

    test('a blank group string reads as Ungrouped, not an empty-named group',
        () {
      final restored = Host.fromJson(const {
        'id': 'a',
        'label': '',
        'hostname': 'example.com',
        'port': 22,
        'username': 'dev',
        'authMethod': 'password',
        'group': '   ',
      });
      expect(restored.group, isNull);
    });

    test('an unrecognised colorLabel id loads as no colour', () {
      final restored = Host.fromJson(const {
        'id': 'a',
        'label': '',
        'hostname': 'example.com',
        'port': 22,
        'username': 'dev',
        'authMethod': 'password',
        'colorLabel': 'ultraviolet',
      });
      expect(restored.colorLabel, isNull);
    });
  });

  group('Host.withGroup', () {
    test('changes only the group, leaving every other field untouched', () {
      final moved = host.withGroup('Home');
      expect(moved.group, 'Home');
      expect(moved.id, host.id);
      expect(moved.label, host.label);
      expect(moved.hostname, host.hostname);
      expect(moved.port, host.port);
      expect(moved.username, host.username);
      expect(moved.authMethod, host.authMethod);
      expect(moved.colorLabel, host.colorLabel);
    });

    test('withGroup(null) clears the group, which copyWith cannot do', () {
      expect(host.withGroup(null).group, isNull);
    });
  });

  group('HostColorLabel', () {
    test('every value has a distinct, human-readable label', () {
      final labels = {for (final v in HostColorLabel.values) v.label};
      expect(labels, hasLength(HostColorLabel.values.length));
    });
  });

  group('Host.jumpHostId', () {
    test('round-trips through JSON', () {
      final restored = Host.fromJson(
        host.copyWith(jumpHostId: 'bastion-1').toJson(),
      );
      expect(restored.jumpHostId, 'bastion-1');
    });

    test('is absent from JSON when unset, and reads back as null', () {
      expect(host.toJson().containsKey('jumpHostId'), isFalse);
      expect(Host.fromJson(host.toJson()).jumpHostId, isNull);
    });

    test('a host saved before jump hosts existed reads as direct', () {
      final legacy = {
        'id': 'x',
        'label': 'Old',
        'hostname': 'example.com',
        'port': 22,
        'username': 'dev',
        'authMethod': 'password',
      };
      expect(Host.fromJson(legacy).jumpHostId, isNull);
    });

    test('an empty stored id reads as null, not as an unmatchable id', () {
      final restored = Host.fromJson({
        ...host.toJson(),
        'jumpHostId': '   ',
      });
      expect(restored.jumpHostId, isNull);
    });

    test('withJumpHost(null) clears it, which copyWith cannot do', () {
      final via = host.copyWith(jumpHostId: 'bastion-1');
      expect(via.copyWith(jumpHostId: null).jumpHostId, 'bastion-1');
      expect(via.withJumpHost(null).jumpHostId, isNull);
    });

    // The bug this guards against is a real one: withGroup rebuilds the host
    // field by field, so every field added later has to be added to it too.
    test('survives withGroup, which rebuilds field by field', () {
      final via = host.copyWith(jumpHostId: 'bastion-1');
      expect(via.withGroup('Elsewhere').jumpHostId, 'bastion-1');
      expect(via.withGroup(null).jumpHostId, 'bastion-1');
    });

    test('survives withJumpHost, which rebuilds field by field', () {
      final moved = host.withJumpHost('bastion-1');
      expect(moved.id, host.id);
      expect(moved.label, host.label);
      expect(moved.hostname, host.hostname);
      expect(moved.port, host.port);
      expect(moved.username, host.username);
      expect(moved.authMethod, host.authMethod);
      expect(moved.group, host.group);
      expect(moved.colorLabel, host.colorLabel);
    });
  });

  group('SshAuthMethod.agent', () {
    test('round-trips through JSON', () {
      final restored = Host.fromJson(
        host.copyWith(authMethod: SshAuthMethod.agent).toJson(),
      );
      expect(restored.authMethod, SshAuthMethod.agent);
    });

    test('an unknown method still falls back to password', () {
      expect(SshAuthMethod.fromName('totally-new'), SshAuthMethod.password);
      expect(SshAuthMethod.fromName(null), SshAuthMethod.password);
    });

    // A desktop-saved agent host must parse on a phone rather than throwing,
    // so the connect path can be the thing that explains the problem.
    test('parses on any platform, so a synced host cannot crash the list', () {
      final restored = Host.fromJson({
        'id': 'x',
        'label': 'Desktop box',
        'hostname': 'example.com',
        'port': 22,
        'username': 'dev',
        'authMethod': 'agent',
      });
      expect(restored.authMethod, SshAuthMethod.agent);
    });

    test('is the only method that stores no secret', () {
      final storeless = [
        for (final m in SshAuthMethod.values)
          if (m.storesNoSecret) m,
      ];
      expect(storeless, [SshAuthMethod.agent]);
    });
  });

  group('the 1.5 per-host options', () {
    const all = Host(
      id: 'opts',
      label: 'Build box',
      hostname: 'build.example.com',
      port: 22,
      username: 'ci',
      authMethod: SshAuthMethod.agent,
      agentForwarding: true,
      x11Forwarding: true,
      persistentSession: PersistentSession.tmux,
      certificate: 'ssh-ed25519-cert-v01@openssh.com AAAAC3 ci@build',
      transport: HostTransport.mosh,
    );

    test('a host using none of them saves exactly as before they existed',
        () {
      expect(
        host.toJson().keys,
        isNot(anyOf(
          contains('agentForwarding'),
          contains('x11Forwarding'),
          contains('persistentSession'),
          contains('certificate'),
          contains('transport'),
        )),
      );
    });

    test('a host saved before 1.5 reads as all off, plain SSH', () {
      final restored = Host.fromJson(const {
        'id': 'old',
        'hostname': 'old.example.com',
        'username': 'root',
        'authMethod': 'password',
      });
      expect(restored.agentForwarding, isFalse);
      expect(restored.x11Forwarding, isFalse);
      expect(restored.persistentSession, PersistentSession.off);
      expect(restored.certificate, isNull);
      expect(restored.transport, HostTransport.ssh);
    });

    test('every option round-trips through JSON', () {
      final restored = Host.fromJson(all.toJson());
      expect(restored.agentForwarding, isTrue);
      expect(restored.x11Forwarding, isTrue);
      expect(restored.persistentSession, PersistentSession.tmux);
      expect(restored.certificate, all.certificate);
      expect(restored.transport, HostTransport.mosh);
      for (final p in PersistentSession.values) {
        expect(
          Host.fromJson(all.copyWith(persistentSession: p).toJson())
              .persistentSession,
          p,
        );
      }
    });

    test('unknown or blank stored values fall back to the defaults', () {
      final restored = Host.fromJson({
        ...all.toJson(),
        'persistentSession': 'zellij',
        'transport': 'quic',
        'certificate': '  ',
      });
      expect(restored.persistentSession, PersistentSession.off);
      expect(restored.transport, HostTransport.ssh);
      expect(restored.certificate, isNull);
    });

    test('survive every helper that rebuilds a host field by field', () {
      for (final rebuilt in [
        all.withGroup('Other'),
        all.withJumpHost('jump'),
        all.withCertificate(all.certificate),
        all.copyWith(label: 'Renamed'),
      ]) {
        expect(rebuilt.agentForwarding, isTrue);
        expect(rebuilt.x11Forwarding, isTrue);
        expect(rebuilt.persistentSession, PersistentSession.tmux);
        expect(rebuilt.certificate, all.certificate);
        expect(rebuilt.transport, HostTransport.mosh);
        expect(rebuilt.legacyAlgorithms, all.legacyAlgorithms);
      }
    });

    test('withCertificate(null) removes it, which copyWith cannot do', () {
      expect(all.copyWith(certificate: null).certificate, all.certificate);
      final cleared = all.withCertificate(null);
      expect(cleared.certificate, isNull);
      expect(cleared.toJson().containsKey('certificate'), isFalse);
    });
  });

  group('the 1.6 per-host options', () {
    const choice = DesktopChoice(
      kind: DesktopChoiceKind.virtualSession,
      session: 'xfce',
      keepRunning: true,
    );
    const all = Host(
      id: 'desk',
      label: 'Study PC',
      hostname: '192.168.1.40',
      port: 22,
      username: 'me',
      authMethod: SshAuthMethod.privateKey,
      openAs: HostOpenAs.desktop,
      macAddress: '02:00:00:aa:bb:cc',
      desktopChoice: choice,
    );

    test('a host using none of them saves exactly as before they existed',
        () {
      expect(
        host.toJson().keys,
        isNot(anyOf(contains('openAs'), contains('mac'), contains('desktop'))),
      );
    });

    test('a host saved before 1.6 opens in a terminal and remembers nothing',
        () {
      final restored = Host.fromJson(const {
        'id': 'old',
        'hostname': 'old.example.com',
        'username': 'root',
        'authMethod': 'password',
      });
      expect(restored.openAs, HostOpenAs.terminal);
      expect(restored.macAddress, isNull);
      expect(restored.desktopChoice, isNull);
    });

    test('every option round-trips through JSON', () {
      final restored = Host.fromJson(all.toJson());
      expect(restored.openAs, HostOpenAs.desktop);
      expect(restored.macAddress, '02:00:00:aa:bb:cc');
      expect(restored.desktopChoice!.kind, DesktopChoiceKind.virtualSession);
      expect(restored.desktopChoice!.session, 'xfce');
      expect(restored.desktopChoice!.keepRunning, isTrue);
      for (final view in HostOpenAs.values) {
        expect(Host.fromJson(all.copyWith(openAs: view).toJson()).openAs, view);
      }
    });

    test('unknown or damaged stored values fall back, and the host still loads',
        () {
      final restored = Host.fromJson({
        ...all.toJson(),
        'openAs': 'hologram',
        'mac': 'not-a-mac',
        'desktop': {'kind': 'teleport'},
      });
      expect(restored.id, 'desk');
      expect(restored.openAs, HostOpenAs.terminal);
      expect(restored.macAddress, isNull);
      expect(restored.desktopChoice, isNull);

      final wrongTypes = Host.fromJson({
        ...all.toJson(),
        'openAs': 3,
        'mac': 42,
        'desktop': 'screen',
      });
      expect(wrongTypes.openAs, HostOpenAs.terminal);
      expect(wrongTypes.macAddress, isNull);
      expect(wrongTypes.desktopChoice, isNull);
    });

    test('a stored address in another notation is read into the one form', () {
      final restored = Host.fromJson({
        ...all.toJson(),
        'mac': '02-00-00-AA-BB-CC',
      });
      expect(restored.macAddress, '02:00:00:aa:bb:cc');
    });

    test('survive every helper that rebuilds a host field by field', () {
      for (final rebuilt in [
        all.withGroup('Other'),
        all.withJumpHost('jump'),
        all.withCertificate('ssh-ed25519-cert-v01@openssh.com AAAAC3 me'),
        all.withMacAddress(all.macAddress),
        all.withDesktopChoice(choice),
        all.copyWith(label: 'Renamed'),
      ]) {
        expect(rebuilt.openAs, HostOpenAs.desktop);
        expect(rebuilt.macAddress, '02:00:00:aa:bb:cc');
        expect(rebuilt.desktopChoice, same(choice));
      }
    });

    test('the two new helpers change only their own field', () {
      const full = Host(
        id: 'full',
        label: 'Everything',
        hostname: '10.0.0.9',
        port: 2200,
        username: 'ops',
        authMethod: SshAuthMethod.agent,
        group: 'Lab',
        colorLabel: HostColorLabel.teal,
        startupCommand: 'tmux a',
        jumpHostId: 'bastion',
        legacyAlgorithms: true,
        agentForwarding: true,
        x11Forwarding: true,
        persistentSession: PersistentSession.screen,
        certificate: 'ssh-ed25519-cert-v01@openssh.com AAAAC3 ops',
        transport: HostTransport.mosh,
        openAs: HostOpenAs.files,
        macAddress: '02:00:00:00:00:01',
        desktopChoice: choice,
      );
      Map<String, dynamic> without(Host h, String key) =>
          h.toJson()..remove(key);

      final moved = full.withMacAddress('02:00:00:00:00:02');
      expect(moved.macAddress, '02:00:00:00:00:02');
      expect(without(moved, 'mac'), without(full, 'mac'));

      const other = DesktopChoice(kind: DesktopChoiceKind.screen);
      final rechosen = full.withDesktopChoice(other);
      expect(rechosen.desktopChoice, same(other));
      expect(without(rechosen, 'desktop'), without(full, 'desktop'));
    });

    test('withMacAddress(null) and withDesktopChoice(null) clear, which '
        'copyWith cannot do', () {
      expect(all.copyWith(macAddress: null).macAddress, all.macAddress);
      expect(all.copyWith(desktopChoice: null).desktopChoice, same(choice));

      final unwakeable = all.withMacAddress(null);
      expect(unwakeable.macAddress, isNull);
      expect(unwakeable.toJson().containsKey('mac'), isFalse);

      final askAgain = all.withDesktopChoice(null);
      expect(askAgain.desktopChoice, isNull);
      expect(askAgain.toJson().containsKey('desktop'), isFalse);
    });
  });

  group('normaliseMacAddress', () {
    test('reads the notations people paste into one form', () {
      for (final typed in [
        'AA:BB:CC:DD:EE:FF',
        'aa-bb-cc-dd-ee-ff',
        'aabb.ccdd.eeff',
        'AABBCCDDEEFF',
        '  aa:bb:cc:dd:ee:ff  ',
      ]) {
        expect(normaliseMacAddress(typed), 'aa:bb:cc:dd:ee:ff', reason: typed);
      }
    });

    test('is null for anything that is not an address', () {
      for (final typed in [
        null,
        '',
        'aa:bb:cc:dd:ee',
        'aa:bb:cc:dd:ee:ff:00',
        'gg:bb:cc:dd:ee:ff',
        '192.168.1.40',
        'aa bb cc dd ee ff',
      ]) {
        expect(normaliseMacAddress(typed), isNull, reason: '$typed');
      }
    });
  });

  group('DesktopChoice', () {
    test('each kind round-trips with the fields that belong to it', () {
      const choices = [
        DesktopChoice(kind: DesktopChoiceKind.screen),
        DesktopChoice(kind: DesktopChoiceKind.mac),
        DesktopChoice(
          kind: DesktopChoiceKind.virtualSession,
          session: 'xfce',
          keepRunning: true,
        ),
        DesktopChoice(
          kind: DesktopChoiceKind.virtualApp,
          command: 'firefox --private-window',
          label: 'Firefox',
        ),
      ];
      for (final choice in choices) {
        final restored = DesktopChoice.fromJson(choice.toJson())!;
        expect(restored.kind, choice.kind);
        expect(restored.session, choice.session);
        expect(restored.command, choice.command);
        expect(restored.label, choice.label);
        expect(restored.keepRunning, choice.keepRunning);
      }
    });

    test('a choice that could not be acted on reads as none', () {
      expect(DesktopChoice.fromJson(null), isNull);
      expect(DesktopChoice.fromJson('screen'), isNull);
      expect(DesktopChoice.fromJson(const <String, dynamic>{}), isNull);
      expect(
        DesktopChoice.fromJson(const {'kind': 'virtualSession'}),
        isNull,
        reason: 'a session with no name',
      );
      expect(
        DesktopChoice.fromJson(const {'kind': 'virtualApp', 'command': '  '}),
        isNull,
        reason: 'a program with no command',
      );
    });

    test('fields that belong to another kind are dropped, not carried', () {
      final restored = DesktopChoice.fromJson(const {
        'kind': 'screen',
        'session': 'xfce',
        'command': 'rm -rf ~',
        'keepRunning': true,
      })!;
      expect(restored.session, isNull);
      expect(restored.command, isNull);
      expect(restored.keepRunning, isFalse);
    });
  });
}
