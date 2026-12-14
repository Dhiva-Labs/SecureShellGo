import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:secure_shell_go/models/app_settings.dart';
import 'package:secure_shell_go/services/settings_store.dart';

void main() {
  late Directory tempDir;
  late File storeFile;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('settings_store_test');
    storeFile = File('${tempDir.path}/settings.json');
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  group('AppSettings', () {
    test('defaults match the documented range', () {
      const settings = AppSettings();
      expect(settings.terminalFontSize, AppSettings.defaultFontSize);
      expect(settings.colorScheme, TerminalColorScheme.classic);
      expect(settings.uiStyle, UiStyle.aurora);
      expect(settings.themeBrightness, ThemeBrightness.dark);
      expect(settings.keepScreenAwake, isFalse);
      expect(settings.showHiddenFilesByDefault, isFalse);
      expect(settings.diagnosticsLog, isFalse,
          reason: 'the diagnostics log is opt-in');
    });

    test('clampFontSize keeps values inside min/max', () {
      expect(AppSettings.clampFontSize(1), AppSettings.minFontSize);
      expect(AppSettings.clampFontSize(999), AppSettings.maxFontSize);
      expect(AppSettings.clampFontSize(16), 16);
    });

    test('copyWith clamps an out-of-range font size rather than storing it',
        () {
      const settings = AppSettings();
      expect(
        settings.copyWith(terminalFontSize: 2).terminalFontSize,
        AppSettings.minFontSize,
      );
      expect(
        settings.copyWith(terminalFontSize: 100).terminalFontSize,
        AppSettings.maxFontSize,
      );
    });

    test('copyWith leaves untouched fields alone', () {
      const settings = AppSettings(keepScreenAwake: true);
      final next = settings.copyWith(terminalFontSize: 18);
      expect(next.terminalFontSize, 18);
      expect(next.keepScreenAwake, isTrue);
    });

    test('toJson/fromJson round-trips every field', () {
      const settings = AppSettings(
        terminalFontSize: 20,
        colorScheme: TerminalColorScheme.monokai,
        uiStyle: UiStyle.gcp,
        themeBrightness: ThemeBrightness.light,
        keepScreenAwake: true,
        showHiddenFilesByDefault: true,
        collapsedGroups: {'Work', 'Home'},
      );
      final restored = AppSettings.fromJson(settings.toJson());
      expect(restored.terminalFontSize, 20);
      expect(restored.colorScheme, TerminalColorScheme.monokai);
      expect(restored.uiStyle, UiStyle.gcp);
      expect(restored.themeBrightness, ThemeBrightness.light);
      expect(restored.keepScreenAwake, isTrue);
      expect(restored.showHiddenFilesByDefault, isTrue);
      expect(restored.collapsedGroups, {'Work', 'Home'});
    });

    test('every UiStyle x ThemeBrightness combination round-trips through '
        'JSON by name', () {
      for (final style in UiStyle.values) {
        for (final brightness in ThemeBrightness.values) {
          final settings = AppSettings(
            uiStyle: style,
            themeBrightness: brightness,
          );
          final restored = AppSettings.fromJson(settings.toJson());
          expect(restored.uiStyle, style);
          expect(restored.themeBrightness, brightness);
        }
      }
    });

    test('fromJson falls back to defaults for missing fields', () {
      final settings = AppSettings.fromJson(const {});
      expect(settings.terminalFontSize, AppSettings.defaultFontSize);
      expect(settings.colorScheme, TerminalColorScheme.classic);
      expect(settings.uiStyle, UiStyle.aurora);
      expect(settings.themeBrightness, ThemeBrightness.dark);
      expect(settings.collapsedGroups, isEmpty);
    });

    test('settings.json written before v1.4.0 (no uiStyle/themeBrightness '
        'keys) loads as aurora + dark — today\'s only look — not some other '
        'style the user never chose', () {
      final settings = AppSettings.fromJson(const {
        'version': 1,
        'terminalFontSize': 14.0,
        'colorScheme': 'classic',
        'keepScreenAwake': false,
        'showHiddenFilesByDefault': false,
        'collapsedGroups': ['Work'],
        'appLockEnabled': false,
        'appLockTimeout': 'oneMinute',
      });
      expect(settings.uiStyle, UiStyle.aurora);
      expect(settings.themeBrightness, ThemeBrightness.dark);
      // Confirms this is genuinely a partial-JSON test, not just defaults:
      // every field that *was* present is still honoured.
      expect(settings.collapsedGroups, {'Work'});
    });

    test('fromJson falls back to aurora/dark for unrecognised uiStyle or '
        'themeBrightness ids', () {
      final settings = AppSettings.fromJson(const {
        'uiStyle': 'not-a-real-style',
        'themeBrightness': 'not-a-real-brightness',
      });
      expect(settings.uiStyle, UiStyle.aurora);
      expect(settings.themeBrightness, ThemeBrightness.dark);
    });

    test('settings.json written before v1.3.0 (no collapsedGroups key) '
        'loads with nothing collapsed', () {
      final settings = AppSettings.fromJson(const {
        'version': 1,
        'terminalFontSize': 14.0,
        'colorScheme': 'classic',
        'keepScreenAwake': false,
        'showHiddenFilesByDefault': false,
      });
      expect(settings.collapsedGroups, isEmpty);
    });

    test('copyWith replaces collapsedGroups wholesale, not merged', () {
      const settings = AppSettings(collapsedGroups: {'Work'});
      final next = settings.copyWith(collapsedGroups: {'Home'});
      expect(next.collapsedGroups, {'Home'});
    });

    test('fromJson falls back to classic for an unknown colour scheme name',
        () {
      final settings =
          AppSettings.fromJson(const {'colorScheme': 'not-a-real-scheme'});
      expect(settings.colorScheme, TerminalColorScheme.classic);
    });

    test('fromJson clamps a font size that was persisted out of range', () {
      final settings =
          AppSettings.fromJson(const {'terminalFontSize': 999});
      expect(settings.terminalFontSize, AppSettings.maxFontSize);
    });

    test('every new colour scheme round-trips through JSON by name', () {
      for (final scheme in TerminalColorScheme.values) {
        final settings = AppSettings(colorScheme: scheme);
        final restored = AppSettings.fromJson(settings.toJson());
        expect(restored.colorScheme, scheme);
      }
    });
  });

  group('the 1.5 settings', () {
    test('a settings.json from before 1.5 reads as what the app did then',
        () {
      final restored = AppSettings.fromJson(const {
        'terminalFontSize': 16,
        'colorScheme': 'nord',
      });
      expect(restored.scrollbackLines, 10000);
      expect(restored.cursorStyle, TerminalCursorStyle.block);
      expect(restored.cursorBlink, isFalse);
      expect(restored.bell, TerminalBell.vibrate);
      expect(restored.terminalFont, TerminalFont.system);
      expect(restored.keyBarMode, KeyBarMode.auto);
      expect(restored.diagnosticsLog, isFalse,
          reason: 'the diagnostics log is opt-in');
      expect(restored.localeOverride, isNull);
      expect(restored.editorFontSize, 16,
          reason: 'the editor followed the terminal size until it had one');
    });

    test('every new field round-trips through JSON', () {
      const settings = AppSettings(
        scrollbackLines: 50000,
        cursorStyle: TerminalCursorStyle.bar,
        cursorBlink: true,
        bell: TerminalBell.visual,
        terminalFont: TerminalFont.jetBrainsMono,
        keyBarMode: KeyBarMode.never,
        editorFontSize: 18,
        diagnosticsLog: true,
        localeOverride: 'pt-BR',
      );
      final restored = AppSettings.fromJson(settings.toJson());
      expect(restored.scrollbackLines, 50000);
      expect(restored.cursorStyle, TerminalCursorStyle.bar);
      expect(restored.cursorBlink, isTrue);
      expect(restored.bell, TerminalBell.visual);
      expect(restored.terminalFont, TerminalFont.jetBrainsMono);
      expect(restored.keyBarMode, KeyBarMode.never);
      expect(restored.editorFontSize, 18);
      expect(restored.diagnosticsLog, isTrue);
      expect(restored.localeOverride, 'pt-BR');
    });

    test('out-of-range or unknown values fall back instead of failing', () {
      final restored = AppSettings.fromJson(const {
        'scrollbackLines': 3,
        'cursorStyle': 'blob',
        'bell': 'klaxon',
        'terminalFont': 'comic',
        'keyBarMode': 'sometimes',
        'editorFontSize': 400,
        'localeOverride': ' ',
      });
      expect(restored.scrollbackLines, AppSettings.defaultScrollbackLines);
      expect(restored.cursorStyle, TerminalCursorStyle.block);
      expect(restored.bell, TerminalBell.vibrate);
      expect(restored.terminalFont, TerminalFont.system);
      expect(restored.keyBarMode, KeyBarMode.auto);
      expect(restored.editorFontSize, AppSettings.maxEditorFontSize);
      expect(restored.localeOverride, isNull);
      expect(const AppSettings().copyWith(scrollbackLines: 7).scrollbackLines,
          AppSettings.defaultScrollbackLines);
    });

    test('the language can be set and cleared, and copyWith keeps it', () {
      final set = const AppSettings().withLocaleOverride('ja');
      expect(set.localeOverride, 'ja');
      expect(set.copyWith(cursorBlink: true).localeOverride, 'ja');
      final cleared = set.withLocaleOverride(null);
      expect(cleared.localeOverride, isNull);
      expect(cleared.toJson().containsKey('localeOverride'), isFalse);
      // Clearing it leaves everything else as it was.
      final busy = const AppSettings(
        bell: TerminalBell.off,
        editorFontSize: 20,
        appLockEnabled: true,
      ).withLocaleOverride('de');
      expect(busy.withLocaleOverride(null).toJson(),
          {...busy.toJson()}..remove('localeOverride'));
    });
  });

  group('SettingsStore', () {
    test('a fresh store reads as defaults before and after loading', () {
      final store = SettingsStore(file: storeFile);
      expect(store.current.terminalFontSize, AppSettings.defaultFontSize);
    });

    test('ensureLoaded on a store with no file on disk keeps the defaults',
        () async {
      final store = SettingsStore(file: storeFile);
      await store.ensureLoaded();
      expect(store.current, isA<AppSettings>());
      expect(store.current.colorScheme, TerminalColorScheme.classic);
    });

    test('save persists settings that survive a reload', () async {
      final store = SettingsStore(file: storeFile);
      await store.save(
        const AppSettings(
          terminalFontSize: 18,
          colorScheme: TerminalColorScheme.retroGreen,
          keepScreenAwake: true,
        ),
      );

      final reloaded = SettingsStore(file: storeFile);
      await reloaded.ensureLoaded();
      expect(reloaded.current.terminalFontSize, 18);
      expect(reloaded.current.colorScheme, TerminalColorScheme.retroGreen);
      expect(reloaded.current.keepScreenAwake, isTrue);
    });

    test('a newly added colour scheme and font size survive a reload',
        () async {
      final store = SettingsStore(file: storeFile);
      await store.save(
        const AppSettings(
          terminalFontSize: 16,
          colorScheme: TerminalColorScheme.dracula,
        ),
      );

      final reloaded = SettingsStore(file: storeFile);
      await reloaded.ensureLoaded();
      expect(reloaded.current.terminalFontSize, 16);
      expect(reloaded.current.colorScheme, TerminalColorScheme.dracula);
    });

    test('update applies a partial change on top of the current settings',
        () async {
      final store = SettingsStore(file: storeFile);
      await store.save(const AppSettings(keepScreenAwake: true));

      await store.update((s) => s.copyWith(terminalFontSize: 22));

      expect(store.current.terminalFontSize, 22);
      expect(store.current.keepScreenAwake, isTrue);
    });

    test('changes emits every saved value', () async {
      final store = SettingsStore(file: storeFile);
      final expectation = expectLater(
        store.changes.map((s) => s.terminalFontSize),
        emitsInOrder([14, 20]),
      );

      await store.update((s) => s.copyWith(terminalFontSize: 14));
      await store.update((s) => s.copyWith(terminalFontSize: 20));

      await expectation;
    });

    test('a corrupt store falls back to defaults instead of failing', () async {
      await storeFile.writeAsString('{ not json');
      final store = SettingsStore(file: storeFile);
      await store.ensureLoaded();
      expect(store.current.terminalFontSize, AppSettings.defaultFontSize);
      expect(store.current.diagnosticsLog, isFalse,
          reason: 'an unreadable file must not turn logging on');
    });

    test('concurrent ensureLoaded calls share one load', () async {
      await storeFile.writeAsString(
        jsonEncode(const AppSettings(terminalFontSize: 15).toJson()),
      );
      final store = SettingsStore(file: storeFile);
      await Future.wait([store.ensureLoaded(), store.ensureLoaded()]);
      expect(store.current.terminalFontSize, 15);
    });
  });

  group('the bridge settings', () {
    test('default to off, empty, and are omitted from JSON', () {
      const settings = AppSettings();
      expect(settings.bridgeEnabled, isFalse);
      expect(settings.bridgeShowAddress, isFalse);
      expect(settings.bridgeReadSensitivePaths, isFalse);
      expect(settings.bridgeExtraBlockedPaths, isEmpty);
      expect(
        settings.toJson().keys.where((k) => k.startsWith('bridge')),
        isEmpty,
      );
    });

    test('a settings.json from before 1.6 reads as bridge off', () {
      final restored = AppSettings.fromJson(const {'terminalFontSize': 16});
      expect(restored.bridgeEnabled, isFalse);
      expect(restored.bridgeShowAddress, isFalse);
      expect(restored.bridgeReadSensitivePaths, isFalse);
      expect(restored.bridgeExtraBlockedPaths, isEmpty);
    });

    test('every field round-trips through JSON', () {
      const settings = AppSettings(
        bridgeEnabled: true,
        bridgeShowAddress: true,
        bridgeReadSensitivePaths: true,
        bridgeExtraBlockedPaths: ['/srv/secret/**', '**/*.sqlite'],
      );
      final restored = AppSettings.fromJson(settings.toJson());
      expect(restored.bridgeEnabled, isTrue);
      expect(restored.bridgeShowAddress, isTrue);
      expect(restored.bridgeReadSensitivePaths, isTrue);
      expect(restored.bridgeExtraBlockedPaths, [
        '/srv/secret/**',
        '**/*.sqlite',
      ]);
    });

    test('mangled values fall back instead of switching anything on', () {
      final restored = AppSettings.fromJson(const {
        'bridgeEnabled': 'yes',
        'bridgeShowAddress': 1,
        'bridgeReadSensitivePaths': 'true',
        'bridgeExtraBlockedPaths': ['/a', 3, '  ', null, ' /b '],
      });
      expect(restored.bridgeEnabled, isFalse);
      expect(restored.bridgeShowAddress, isFalse);
      expect(restored.bridgeReadSensitivePaths, isFalse);
      expect(restored.bridgeExtraBlockedPaths, ['/a', '/b']);
      expect(
        AppSettings.fromJson(const {
          'bridgeExtraBlockedPaths': 'oops',
        }).bridgeExtraBlockedPaths,
        isEmpty,
      );
    });

    test('copyWith, withLocaleOverride and withBridgeDefaults', () {
      final on = const AppSettings().copyWith(
        bridgeEnabled: true,
        bridgeExtraBlockedPaths: ['/x'],
        keepScreenAwake: true,
      );
      expect(on.bridgeEnabled, isTrue);
      expect(on.bridgeExtraBlockedPaths, ['/x']);
      expect(on.copyWith(keepScreenAwake: false).bridgeEnabled, isTrue);
      expect(on.withLocaleOverride('pt-BR').bridgeEnabled, isTrue);

      final reset = on.withBridgeDefaults();
      expect(reset.bridgeEnabled, isFalse);
      expect(reset.bridgeExtraBlockedPaths, isEmpty);
      expect(
        reset.keepScreenAwake,
        isTrue,
        reason: 'only the bridge fields are reset',
      );
    });

    test('bridgeTimedApprovalMinutes accepts 0, 5, 15 and 60 only', () {
      expect(const AppSettings().bridgeTimedApprovalMinutes, 0);
      expect(
        const AppSettings().toJson().containsKey('bridgeTimedApprovalMinutes'),
        isFalse,
      );
      for (final ok in [0, 5, 15, 60]) {
        final s = const AppSettings().copyWith(bridgeTimedApprovalMinutes: ok);
        expect(s.bridgeTimedApprovalMinutes, ok);
        expect(
          AppSettings.fromJson(s.toJson()).bridgeTimedApprovalMinutes,
          ok,
        );
      }
      for (final bad in [-5, 1, 10, 61, 3600]) {
        expect(
          const AppSettings()
              .copyWith(bridgeTimedApprovalMinutes: bad)
              .bridgeTimedApprovalMinutes,
          0,
        );
        expect(
          AppSettings.fromJson({'bridgeTimedApprovalMinutes': bad})
              .bridgeTimedApprovalMinutes,
          0,
        );
      }
      expect(
        AppSettings.fromJson({'bridgeTimedApprovalMinutes': '15'})
            .bridgeTimedApprovalMinutes,
        0,
      );
      // A double never counts, not even a whole one: this app writes ints.
      for (final bad in <Object?>[15.0, 15.7, 5.2, 60.0, 1e300, true, null]) {
        expect(
          AppSettings.fromJson({'bridgeTimedApprovalMinutes': bad})
              .bridgeTimedApprovalMinutes,
          0,
          reason: '$bad',
        );
      }
      expect(
        AppSettings.fromJson(
          jsonDecode('{"bridgeTimedApprovalMinutes": 15.7}')
              as Map<String, dynamic>,
        ).bridgeTimedApprovalMinutes,
        0,
      );
      expect(
        AppSettings.fromJson({'bridgeTimedApprovalMinutes': 1 << 62})
            .bridgeTimedApprovalMinutes,
        0,
      );
    });

    test('bridgeTimedApprovalMinutes survives the helpers', () {
      final on = const AppSettings().copyWith(bridgeTimedApprovalMinutes: 15);
      expect(on.copyWith(keepScreenAwake: true).bridgeTimedApprovalMinutes, 15);
      expect(on.withLocaleOverride('pt-BR').bridgeTimedApprovalMinutes, 15);
      expect(on.withBridgeDefaults().bridgeTimedApprovalMinutes, 0);
      final base = const AppSettings(keepScreenAwake: true);
      final merged = base.withBridgeFrom(on);
      expect(merged.bridgeTimedApprovalMinutes, 15);
      expect(merged.keepScreenAwake, isTrue);
    });

    test('SettingsStore persists them across a reload', () async {
      final store = SettingsStore(file: storeFile);
      await store.save(
        const AppSettings(
          bridgeEnabled: true,
          bridgeExtraBlockedPaths: ['/srv/x'],
        ),
      );
      final reloaded = SettingsStore(file: storeFile);
      await reloaded.ensureLoaded();
      expect(reloaded.current.bridgeEnabled, isTrue);
      expect(reloaded.current.bridgeExtraBlockedPaths, ['/srv/x']);
    });

    test('a failed save keeps current by default, and reverts on request',
        () async {
      await File('${tempDir.path}/blocker').writeAsString('x');
      final store =
          SettingsStore(file: File('${tempDir.path}/blocker/settings.json'));
      await store.ensureLoaded();
      final seen = <AppSettings>[];
      final watch = store.changes.listen(seen.add);

      await expectLater(
        store.save(const AppSettings(keepScreenAwake: true)),
        throwsA(isA<FileSystemException>()),
      );
      expect(store.current.keepScreenAwake, isTrue,
          reason: 'the long-standing behaviour for every other setting');

      await expectLater(
        store.save(
          store.current.copyWith(bridgeEnabled: true),
          revertOnFailure: true,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(store.current.bridgeEnabled, isFalse);
      expect(store.current.keepScreenAwake, isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(seen, isEmpty, reason: 'nothing was stored, so nothing changed');
      await watch.cancel();
      store.dispose();
    });
  });

  group('helpers that rebuild AppSettings drop nothing', () {
    // Every field set away from its default. The expectations come from
    // toJson(), so a field added later is covered as soon as it is written
    // there; the sanity check below fails if it is missing from this value.
    const full = AppSettings(
      terminalFontSize: 17,
      colorScheme: TerminalColorScheme.nord,
      uiStyle: UiStyle.gcp,
      themeBrightness: ThemeBrightness.light,
      keepScreenAwake: true,
      showHiddenFilesByDefault: true,
      collapsedGroups: {'Prod'},
      appLockEnabled: true,
      appLockTimeout: AppLockTimeout.fifteenMinutes,
      appLockAllowBasicBiometrics: true,
      scrollbackLines: 50000,
      cursorStyle: TerminalCursorStyle.bar,
      cursorBlink: true,
      copyOnSelect: true,
      bell: TerminalBell.visual,
      terminalFont: TerminalFont.jetBrainsMono,
      keyBarMode: KeyBarMode.always,
      editorFontSize: 19,
      diagnosticsLog: true,
      localeOverride: 'pt-BR',
      bridgeEnabled: true,
      bridgeShowAddress: true,
      bridgeReadSensitivePaths: true,
      bridgeExtraBlockedPaths: ['/x'],
      bridgeTimedApprovalMinutes: 15,
      terminalFullWidth: true,
      terminalSplitRatio: 0.7,
    );
    const bridgeKeys = {
      'bridgeEnabled',
      'bridgeShowAddress',
      'bridgeReadSensitivePaths',
      'bridgeExtraBlockedPaths',
      'bridgeTimedApprovalMinutes',
    };

    test('the sample really sets every field to a non-default value', () {
      final defaults = const AppSettings().toJson();
      final set = full.toJson();
      for (final key in defaults.keys) {
        if (key == 'version') continue;
        expect(set[key], isNot(equals(defaults[key])), reason: key);
      }
      for (final key in bridgeKeys.followedBy(['localeOverride'])) {
        expect(set.containsKey(key), isTrue, reason: key);
      }
    });

    test('withBridgeDefaults resets exactly the bridge fields', () {
      final expected = Map<String, dynamic>.of(full.toJson())
        ..removeWhere((k, _) => bridgeKeys.contains(k));
      expect(full.withBridgeDefaults().toJson(), expected);
      expect(full.withBridgeDefaults().copyOnSelect, isTrue);
    });

    test('withBridgeFrom takes exactly the bridge fields from the other', () {
      const other = AppSettings();
      final expected = Map<String, dynamic>.of(full.toJson())
        ..removeWhere((k, _) => bridgeKeys.contains(k));
      expect(full.withBridgeFrom(other).toJson(), expected);
      final reverse = other.withBridgeFrom(full).toJson();
      expect(
        {for (final k in bridgeKeys) k: reverse[k]},
        {for (final k in bridgeKeys) k: full.toJson()[k]},
      );
      expect(
        reverse.keys.toSet().difference(bridgeKeys),
        other.toJson().keys.toSet(),
        reason: 'nothing else comes across',
      );
    });

    test('withLocaleOverride changes only the language', () {
      final expected = Map<String, dynamic>.of(full.toJson())
        ..['localeOverride'] = 'de';
      expect(full.withLocaleOverride('de').toJson(), expected);
      final cleared = Map<String, dynamic>.of(full.toJson())
        ..remove('localeOverride');
      expect(full.withLocaleOverride(null).toJson(), cleared);
      expect(full.withLocaleOverride('  ').toJson(), cleared);
    });

    test('copyWith with no arguments is the identity', () {
      expect(full.copyWith().toJson(), full.toJson());
    });
  });
}
