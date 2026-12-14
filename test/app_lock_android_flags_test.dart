import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:secure_shell_go/models/app_settings.dart';
import 'package:secure_shell_go/services/app_lock.dart';
import 'package:secure_shell_go/services/app_lock_controller.dart';

/// The Android half of the channel, played by a mock: what Dart sends the
/// bridge for the basic-biometrics opt-in, and how it reads the hardware list.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  Object? methodsReply = <Object?>['fingerprint', 'face'];
  Object? supportReply = 'available';

  setUp(() {
    calls.clear();
    methodsReply = <Object?>['fingerprint', 'face'];
    supportReply = 'available';
    messenger.setMockMethodCallHandler(MethodChannelAppLock.channel, (
      call,
    ) async {
      calls.add(call);
      switch (call.method) {
        case 'authenticate':
          return 'success';
        case 'methods':
          if (methodsReply is Exception) throw methodsReply!;
          return methodsReply;
        case 'support':
          return supportReply;
      }
      throw MissingPluginException();
    });
  });

  tearDown(
    () =>
        messenger.setMockMethodCallHandler(MethodChannelAppLock.channel, null),
  );

  test('authenticate sends the flag off by default', () async {
    final lock = MethodChannelAppLock(isAndroid: true);
    expect(await lock.authenticate(reason: 'Unlock'), AppLockOutcome.success);
    final args = calls.single.arguments as Map<Object?, Object?>;
    expect(args['allowBasicBiometrics'], isFalse);
    expect(args['reason'], 'Unlock');
  });

  test('authenticate sends the flag once the setting is on', () async {
    final lock = MethodChannelAppLock(isAndroid: true)
      ..applySettings(const AppSettings(appLockAllowBasicBiometrics: true));
    await lock.authenticate(reason: 'Unlock');
    expect((calls.single.arguments as Map)['allowBasicBiometrics'], isTrue);

    lock.applySettings(const AppSettings());
    await lock.authenticate(reason: 'Unlock');
    expect((calls.last.arguments as Map)['allowBasicBiometrics'], isFalse);
  });

  test('the controller hands settings to the authenticator', () async {
    final lock = MethodChannelAppLock(isAndroid: true);
    final controller = AppLockController(authenticator: lock);
    addTearDown(controller.dispose);
    controller.applySettings(
      const AppSettings(
        appLockEnabled: true,
        appLockAllowBasicBiometrics: true,
      ),
    );
    expect(lock.allowBasicBiometrics, isTrue);
  });

  test('support keeps answering the plain strings', () async {
    final lock = MethodChannelAppLock(isAndroid: true);
    expect(await lock.support(), AppLockSupport.available);
    supportReply = 'noDeviceCredential';
    expect(await lock.support(), AppLockSupport.noDeviceCredential);
  });

  test('methods lists the hardware the bridge reports', () async {
    final lock = MethodChannelAppLock(isAndroid: true);
    expect(await lock.methods(), [
      AppLockMethod.fingerprint,
      AppLockMethod.face,
    ]);
    methodsReply = <Object?>['iris', 'unknown-thing'];
    expect(await lock.methods(), [AppLockMethod.iris]);
  });

  test('methods is empty when the bridge cannot be asked', () async {
    methodsReply = PlatformException(code: 'x');
    final lock = MethodChannelAppLock(isAndroid: true);
    expect(await lock.methods(), isEmpty);
    // And off Android it never asks.
    calls.clear();
    expect(await MethodChannelAppLock(isAndroid: false).methods(), isEmpty);
    expect(calls, isEmpty);
  });
}
