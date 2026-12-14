import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:secure_shell_go/services/app_lock.dart';
import 'package:secure_shell_go/services/app_lock_passcode.dart';
import 'package:secure_shell_go/services/fprintd.dart';
import 'package:secure_shell_go/services/linux_app_lock.dart';

import 'app_lock_passcode_test.dart' show MemoryStorage, storeOn;

/// A scripted fprintd. `signals` are sent when VerifyStart is called.
class FakeFprintd implements FprintdTransport {
  String? device = '/net/reactivated/Fprint/Device/0';
  List<String> fingers = ['right-index-finger'];
  List<FprintdVerifyStatus> signals = const [
    FprintdVerifyStatus('verify-match', true),
  ];
  Object? claimError;
  Object? startError;
  bool signalsOnStart = true;

  final List<String> calls = [];
  final _status = StreamController<FprintdVerifyStatus>.broadcast();
  bool closed = false;

  @override
  Future<String?> defaultDevice() async {
    calls.add('GetDefaultDevice');
    return device;
  }

  @override
  Future<List<String>> enrolledFingers(String device, String username) async {
    calls.add('ListEnrolledFingers');
    return fingers;
  }

  @override
  Future<void> claim(String device) async {
    calls.add('Claim');
    if (claimError != null) throw claimError!;
  }

  @override
  Stream<FprintdVerifyStatus> verifyStatus(String device) {
    calls.add('subscribe');
    return _status.stream;
  }

  @override
  Future<void> verifyStart(String device, String finger) async {
    calls.add('VerifyStart($finger)');
    if (startError != null) throw startError!;
    if (signalsOnStart) {
      for (final s in signals) {
        scheduleMicrotask(() => _status.add(s));
      }
    }
  }

  @override
  Future<void> verifyStop(String device) async => calls.add('VerifyStop');

  @override
  Future<void> release(String device) async => calls.add('Release');

  @override
  Future<void> close() async {
    closed = true;
  }
}

void main() {
  late FakeFprintd fprintd;
  late FprintdFingerprintReader reader;

  setUp(() {
    fprintd = FakeFprintd();
    reader = FprintdFingerprintReader(
      open: () async => fprintd,
      username: 'tester',
      timeout: const Duration(seconds: 5),
    );
  });

  void expectCleanedUp() {
    expect(
      fprintd.calls,
      containsAllInOrder(['Claim', 'VerifyStop', 'Release']),
    );
    expect(fprintd.closed, isTrue);
  }

  group('FprintdFingerprintReader.verify', () {
    test(
      'verify-match is a match, and the reader is stopped and released',
      () async {
        expect(await reader.verify(), FingerprintResult.match);
        expect(fprintd.calls, [
          'GetDefaultDevice',
          'ListEnrolledFingers',
          'Claim',
          'subscribe',
          'VerifyStart(any)',
          'VerifyStop',
          'Release',
        ]);
        expect(fprintd.closed, isTrue);
      },
    );

    test('verify-no-match is no match', () async {
      fprintd.signals = [const FprintdVerifyStatus('verify-no-match', true)];
      expect(await reader.verify(), FingerprintResult.noMatch);
      expectCleanedUp();
    });

    test(
      'anything else that ends the attempt is unavailable, never a match',
      () async {
        for (final result in [
          'verify-unknown-error',
          'verify-disconnected',
          'something-new',
          'VERIFY-MATCH',
          'verify-match ',
        ]) {
          fprintd = FakeFprintd()
            ..signals = [FprintdVerifyStatus(result, true)];
          final r = FprintdFingerprintReader(
            open: () async => fprintd,
            username: 'tester',
          );
          final got = await r.verify();
          expect(got, FingerprintResult.unavailable, reason: result);
          expectCleanedUp();
        }
      },
    );

    test('a retry request is not an answer; the next signal is', () async {
      fprintd.signals = [
        const FprintdVerifyStatus('verify-retry-scan', false),
        const FprintdVerifyStatus('verify-swipe-too-short', false),
        const FprintdVerifyStatus('verify-match', true),
      ];
      expect(await reader.verify(), FingerprintResult.match);
    });

    test('a non-final unknown status does not open anything', () async {
      fprintd.signals = [const FprintdVerifyStatus('verify-whatever', false)];
      reader = FprintdFingerprintReader(
        open: () async => fprintd,
        username: 'tester',
        timeout: const Duration(milliseconds: 50),
      );
      expect(await reader.verify(), FingerprintResult.cancelled);
      expectCleanedUp();
    });

    test('cancel ends a wait, and still releases the reader', () async {
      fprintd.signalsOnStart = false;
      final pending = reader.verify();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await reader.cancel();
      expect(await pending, FingerprintResult.cancelled);
      expectCleanedUp();
    });

    test('no device: unavailable, nothing claimed', () async {
      fprintd.device = null;
      expect(await reader.verify(), FingerprintResult.unavailable);
      expect(fprintd.calls, ['GetDefaultDevice']);
      expect(fprintd.closed, isTrue);
    });

    test('no enrolled finger: unavailable, nothing claimed', () async {
      fprintd.fingers = [];
      expect(await reader.verify(), FingerprintResult.unavailable);
      expect(fprintd.calls, isNot(contains('Claim')));
    });

    test('no D-Bus at all: unavailable', () async {
      reader = FprintdFingerprintReader(open: () async => null);
      expect(await reader.verify(), FingerprintResult.unavailable);
      expect(await reader.isAvailable(), isFalse);
    });

    test('a failed Claim is unavailable and does not Release', () async {
      fprintd.claimError = StateError('AlreadyInUse');
      expect(await reader.verify(), FingerprintResult.unavailable);
      expect(fprintd.calls, isNot(contains('Release')));
      expect(fprintd.closed, isTrue);
    });

    test('a failed VerifyStart still stops and releases', () async {
      fprintd.startError = StateError('boom');
      expect(await reader.verify(), FingerprintResult.unavailable);
      expectCleanedUp();
    });

    test(
      'a bus that throws on open is unavailable, not an exception',
      () async {
        reader = FprintdFingerprintReader(
          open: () async => throw StateError('x'),
        );
        expect(await reader.verify(), FingerprintResult.unavailable);
      },
    );
  });

  group('FprintdFingerprintReader.isAvailable', () {
    test('needs a device with an enrolled finger', () async {
      expect(await reader.isAvailable(), isTrue);
      expect(fprintd.closed, isTrue);
      fprintd = FakeFprintd()..fingers = [];
      expect(await reader.isAvailable(), isFalse);
      fprintd = FakeFprintd()..device = null;
      expect(await reader.isAvailable(), isFalse);
    });
  });

  test('a snap or Flatpak is treated as confined', () {
    expect(
      isConfinedForFprintd({
        'SNAP': '/snap/secureshellgo/18',
        'SNAP_NAME': 'secureshellgo',
      }),
      isTrue,
    );
    // A deb build started from a snap-packaged terminal is not confined.
    expect(
      isConfinedForFprintd({'SNAP': '/snap/code/200', 'SNAP_NAME': 'code'}),
      isFalse,
    );
    expect(isConfinedForFprintd({'FLATPAK_ID': 'org.x'}), isTrue);
    expect(isConfinedForFprintd({'HOME': '/home/a'}), isFalse);
  });

  group('LinuxAppLock with a fingerprint reader', () {
    late LinuxAppLock lock;

    setUp(() async {
      lock = LinuxAppLock(
        passcodes: storeOn(MemoryStorage()),
        fingerprint: reader,
      );
      await lock.setPasscode('correct horse');
    });

    test('match opens, no-match fails', () async {
      expect(await lock.authenticate(reason: 'x'), AppLockOutcome.success);
      fprintd = FakeFprintd()
        ..signals = [const FprintdVerifyStatus('verify-no-match', true)];
      expect(await lock.authenticate(reason: 'x'), AppLockOutcome.failed);
    });

    test('an unreadable fingerprint never opens the gate', () async {
      fprintd.signals = [
        const FprintdVerifyStatus('verify-unknown-error', true),
      ];
      // `unavailable` would open the gate; the passcode is still there.
      expect(await lock.authenticate(reason: 'x'), AppLockOutcome.cancelled);
      fprintd = FakeFprintd()..device = null;
      expect(await lock.authenticate(reason: 'x'), AppLockOutcome.cancelled);
    });

    test('reports whether a reader can be used', () async {
      expect(await lock.fingerprintAvailable(), isTrue);
      fprintd.fingers = [];
      expect(await lock.fingerprintAvailable(), isFalse);
    });
  });

  test('the passcode store is not needed to build a reader', () {
    expect(createDefaultFingerprintReader(), isA<FingerprintReader>());
    expect(AppLockPasscodeStore.minLength, 6);
  });
}
