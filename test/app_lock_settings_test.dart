import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:secure_shell_go/models/app_settings.dart';
import 'package:secure_shell_go/services/settings_store.dart';
import 'support/temp_dir.dart';

void main() {
  test('basic biometrics are off unless asked for', () {
    expect(const AppSettings().appLockAllowBasicBiometrics, isFalse);
    expect(AppSettings.fromJson(const {}).appLockAllowBasicBiometrics, isFalse);
    expect(
      AppSettings.fromJson(const {
        'appLockAllowBasicBiometrics': 'yes',
      }).appLockAllowBasicBiometrics,
      isFalse,
      reason: 'a value of the wrong type is not an opt-in',
    );
  });

  test('copyWith and JSON carry the flag, and leave the rest alone', () {
    final on = const AppSettings(
      appLockEnabled: true,
    ).copyWith(appLockAllowBasicBiometrics: true);
    expect(on.appLockAllowBasicBiometrics, isTrue);
    expect(on.appLockEnabled, isTrue);
    expect(on.toJson()['appLockAllowBasicBiometrics'], isTrue);
    expect(
      on.copyWith(appLockEnabled: false).appLockAllowBasicBiometrics,
      isTrue,
    );

    final back = AppSettings.fromJson(
      jsonDecode(jsonEncode(on.toJson())) as Map<String, dynamic>,
    );
    expect(back.appLockAllowBasicBiometrics, isTrue);
  });

  test('the store persists it across a reload', () async {
    final dir = await Directory.systemTemp.createTemp('app_lock_settings');
    addTearDown(() => deleteTempDir(dir));
    final file = File('${dir.path}/settings.json');

    final first = SettingsStore(file: file);
    await first.ensureLoaded();
    await first.save(
      first.current.copyWith(
        appLockEnabled: true,
        appLockAllowBasicBiometrics: true,
      ),
    );
    first.dispose();

    final second = SettingsStore(file: file);
    addTearDown(second.dispose);
    await second.ensureLoaded();
    expect(second.current.appLockAllowBasicBiometrics, isTrue);
    expect(second.current.appLockEnabled, isTrue);
  });
}
