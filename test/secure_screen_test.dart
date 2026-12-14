import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:secure_shell_go/models/app_settings.dart';
import 'package:secure_shell_go/services/app_lock.dart';
import 'package:secure_shell_go/services/app_lock_controller.dart';
import 'package:secure_shell_go/services/secure_display_coordinator.dart';
import 'package:secure_shell_go/widgets/secure_screen.dart';

class _FakeAuthenticator implements AppLockAuthenticator {
  /// Every value pushed to the platform flag, in order.
  final List<bool> pushed = [];

  @override
  Future<AppLockSupport> support() async => AppLockSupport.available;

  @override
  Future<AppLockOutcome> authenticate({required String reason}) async =>
      AppLockOutcome.success;

  @override
  Future<void> setSecureDisplay(bool enabled) async => pushed.add(enabled);
}

void main() {
  late _FakeAuthenticator auth;
  late SecureDisplayCoordinator coordinator;

  setUp(() {
    auth = _FakeAuthenticator();
    coordinator = SecureDisplayCoordinator(auth);
  });

  group('the coordinator', () {
    test('nothing is pushed until something wants it', () {
      expect(auth.pushed, isEmpty);
      expect(coordinator.isSecure, isFalse);
    });

    test('turns on with the first screen and off with the last', () {
      coordinator.acquire();
      coordinator.acquire();
      expect(auth.pushed, [true], reason: 'pushed once, on the first');
      coordinator.release();
      expect(coordinator.isSecure, isTrue);
      expect(auth.pushed, [true]);
      coordinator.release();
      expect(auth.pushed, [true, false]);
    });

    test('never turns off while the app lock wants it on', () {
      coordinator.setAppLockWanted(true);
      coordinator.acquire();
      coordinator.release();
      expect(coordinator.isSecure, isTrue);
      expect(auth.pushed, [true], reason: 'no off in between');
      coordinator.setAppLockWanted(false);
      expect(auth.pushed, [true, false]);
    });

    test('the lock turning off keeps an open screen secure', () {
      coordinator.setAppLockWanted(true);
      coordinator.acquire();
      coordinator.setAppLockWanted(false);
      expect(coordinator.isSecure, isTrue);
      expect(auth.pushed, [true]);
      coordinator.release();
      expect(auth.pushed, [true, false]);
    });

    test('a release without an acquire is ignored', () {
      coordinator.release();
      expect(coordinator.openScreens, 0);
      coordinator.acquire();
      expect(coordinator.isSecure, isTrue);
    });
  });

  group('with the app lock controller', () {
    test('the controller drives the same flag as the screens', () {
      final controller = AppLockController(
        authenticator: auth,
        secureDisplay: coordinator,
      );
      addTearDown(controller.dispose);

      controller.applySettings(const AppSettings(appLockEnabled: true));
      expect(auth.pushed, [true]);

      coordinator.acquire();
      coordinator.release();
      expect(coordinator.isSecure, isTrue, reason: 'the lock still wants it');

      controller.applySettings(const AppSettings(appLockEnabled: false));
      expect(auth.pushed, [true, false]);
    });

    test('without a coordinator it behaves as it always did', () {
      final controller = AppLockController(authenticator: auth);
      addTearDown(controller.dispose);
      controller.applySettings(const AppSettings(appLockEnabled: true));
      controller.applySettings(const AppSettings(appLockEnabled: false));
      expect(auth.pushed, [true, false]);
    });
  });

  group('the widget', () {
    testWidgets('secure while shown, released when removed', (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: SecureScreen(
          coordinator: coordinator,
          child: const Text('secret'),
        ),
      ));
      expect(find.text('secret'), findsOneWidget);
      expect(auth.pushed, [true]);

      await tester.pumpWidget(const MaterialApp(home: Text('gone')));
      expect(auth.pushed, [true, false]);
    });

    testWidgets('two at once: the flag stays until both are gone',
        (tester) async {
      Widget two({required bool second}) => MaterialApp(
            home: Column(children: [
              SecureScreen(
                coordinator: coordinator,
                child: const Text('a'),
              ),
              if (second)
                SecureScreen(
                  coordinator: coordinator,
                  child: const Text('b'),
                ),
            ]),
          );
      await tester.pumpWidget(two(second: true));
      expect(coordinator.openScreens, 2);
      await tester.pumpWidget(two(second: false));
      expect(coordinator.openScreens, 1);
      expect(coordinator.isSecure, isTrue);
      expect(auth.pushed, [true]);
    });
  });
}
