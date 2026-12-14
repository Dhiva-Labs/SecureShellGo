// ignore_for_file: prefer_initializing_formals
import 'dart:async';
import 'dart:io';

import 'package:dbus/dbus.dart';

import 'secure_storage_backend.dart' show isRunningAsSnap;

/// How one fingerprint check ended.
enum FingerprintResult {
  /// fprintd said `verify-match`. The only way to this value.
  match,

  /// fprintd said `verify-no-match`.
  noMatch,

  /// Stopped by [FingerprintReader.cancel] or by running out of time.
  cancelled,

  /// There is no usable reader: no D-Bus, no fprintd, no device, no enrolled
  /// finger, a reader somebody else holds, or fprintd answered something
  /// this does not recognise.
  unavailable,
}

/// A fingerprint reader the app lock can ask. The app only ever learns
/// match or no match; fprintd keeps the fingerprint data.
abstract interface class FingerprintReader {
  /// Whether a reader with at least one enrolled finger is there to use.
  Future<bool> isAvailable();

  /// Waits for one touch and reports it. Always releases the reader before
  /// answering.
  Future<FingerprintResult> verify();

  /// Ends a [verify] that is waiting, answering [FingerprintResult.cancelled].
  Future<void> cancel();
}

/// One `VerifyStatus(result, done)` signal.
class FprintdVerifyStatus {
  const FprintdVerifyStatus(this.result, this.done);

  final String result;
  final bool done;
}

/// The `net.reactivated.Fprint` calls the app makes, and nothing more. The
/// seam that lets the flow be tested without a reader or a bus.
abstract interface class FprintdTransport {
  /// `Manager.GetDefaultDevice`: the object path, or null if there is none.
  Future<String?> defaultDevice();

  /// `Device.ListEnrolledFingers(username)`; empty when there are none.
  Future<List<String>> enrolledFingers(String device, String username);

  /// `Device.Claim("")`: the current user.
  Future<void> claim(String device);

  /// The `VerifyStatus` signal. Subscribe before [verifyStart], or a fast
  /// answer can be missed.
  Stream<FprintdVerifyStatus> verifyStatus(String device);

  Future<void> verifyStart(String device, String finger);
  Future<void> verifyStop(String device);
  Future<void> release(String device);

  Future<void> close();
}

/// Talks to fprintd through a [FprintdTransport].
///
/// Everything that goes wrong is [FingerprintResult.unavailable] or
/// [FingerprintResult.cancelled]; nothing throws. Whatever else happens, a
/// claimed device is stopped and released in a `finally`, so a failed or
/// abandoned attempt cannot leave the reader held and the next one (or the
/// login screen) unable to use it.
class FprintdFingerprintReader implements FingerprintReader {
  FprintdFingerprintReader({
    required Future<FprintdTransport?> Function() open,
    String? username,
    this.timeout = const Duration(seconds: 60),
  }) : _open = open,
       _username = username ?? _currentUser();

  final Future<FprintdTransport?> Function() _open;
  final String _username;

  /// How long one wait for a touch lasts before it is given up as
  /// [FingerprintResult.cancelled].
  final Duration timeout;

  Completer<FingerprintResult>? _active;

  static String _currentUser() =>
      Platform.environment['USER'] ?? Platform.environment['LOGNAME'] ?? '';

  @override
  Future<bool> isAvailable() async {
    FprintdTransport? transport;
    try {
      transport = await _open();
      if (transport == null) return false;
      final device = await transport.defaultDevice();
      if (device == null) return false;
      return (await transport.enrolledFingers(device, _username)).isNotEmpty;
    } on Object {
      return false;
    } finally {
      await _closeQuietly(transport);
    }
  }

  @override
  Future<FingerprintResult> verify() async {
    if (_active != null) return FingerprintResult.cancelled;
    FprintdTransport? transport;
    String? device;
    var claimed = false;
    StreamSubscription<FprintdVerifyStatus>? subscription;
    final done = Completer<FingerprintResult>();
    _active = done;
    try {
      transport = await _open();
      if (transport == null) return FingerprintResult.unavailable;
      device = await transport.defaultDevice();
      if (device == null) return FingerprintResult.unavailable;
      final fingers = await transport.enrolledFingers(device, _username);
      if (fingers.isEmpty) return FingerprintResult.unavailable;

      await transport.claim(device);
      claimed = true;
      subscription = transport
          .verifyStatus(device)
          .listen(
            (status) {
              if (done.isCompleted) return;
              // Only `verify-match` is a success, whatever else the signal says.
              if (status.result == 'verify-match') {
                done.complete(FingerprintResult.match);
              } else if (status.done) {
                done.complete(
                  status.result == 'verify-no-match'
                      ? FingerprintResult.noMatch
                      : FingerprintResult.unavailable,
                );
              }
              // A not-done status ("verify-retry-scan", "verify-swipe-too-short")
              // asks for another touch; keep waiting.
            },
            onError: (Object _) {
              if (!done.isCompleted) {
                done.complete(FingerprintResult.unavailable);
              }
            },
          );
      await transport.verifyStart(device, 'any');
      return await done.future.timeout(
        timeout,
        onTimeout: () => FingerprintResult.cancelled,
      );
    } on Object {
      return done.isCompleted
          ? await done.future
          : FingerprintResult.unavailable;
    } finally {
      _active = null;
      await subscription?.cancel();
      if (transport != null && device != null && claimed) {
        try {
          await transport.verifyStop(device);
        } on Object {
          // Not verifying any more is what was wanted.
        }
        try {
          await transport.release(device);
        } on Object {
          // Nothing further to do; fprintd also frees a device whose
          // client leaves the bus.
        }
      }
      await _closeQuietly(transport);
    }
  }

  @override
  Future<void> cancel() async {
    final active = _active;
    if (active != null && !active.isCompleted) {
      active.complete(FingerprintResult.cancelled);
    }
  }

  static Future<void> _closeQuietly(FprintdTransport? transport) async {
    try {
      await transport?.close();
    } on Object {
      // Closing a connection that is already gone.
    }
  }
}

/// A reader through the real system bus, or a reader that is never
/// available where there is no way to reach one.
FingerprintReader createDefaultFingerprintReader() =>
    FprintdFingerprintReader(open: openSystemFprintd);

/// Whether this process is inside a sandbox that keeps it off the system bus
/// name `net.reactivated.Fprint`. Snap and Flatpak both do by default, and
/// the right answer there is quietly no fingerprint, not an error.
bool isConfinedForFprintd([Map<String, String>? environment]) {
  final env = environment ?? Platform.environment;
  // Only this app's own snap is confined: a deb or tarball build launched
  // from a snap-packaged terminal inherits that terminal's SNAP variables.
  if (isRunningAsSnap(environment: env)) return true;
  if (env['FLATPAK_ID'] != null) return true;
  try {
    return environment == null && File('/.flatpak-info').existsSync();
  } on Object {
    return false;
  }
}

/// Opens the system bus, or null on a platform or in a sandbox without it.
Future<FprintdTransport?> openSystemFprintd() async {
  if (!Platform.isLinux || isConfinedForFprintd()) return null;
  try {
    return _DBusFprintdTransport(DBusClient.system());
  } on Object {
    return null;
  }
}

class _DBusFprintdTransport implements FprintdTransport {
  _DBusFprintdTransport(this._client);

  static const _busName = 'net.reactivated.Fprint';
  static const _managerInterface = 'net.reactivated.Fprint.Manager';
  static const _deviceInterface = 'net.reactivated.Fprint.Device';

  final DBusClient _client;

  DBusRemoteObject _object(String path) =>
      DBusRemoteObject(_client, name: _busName, path: DBusObjectPath(path));

  @override
  Future<String?> defaultDevice() async {
    try {
      final reply = await _object(
        '/net/reactivated/Fprint/Manager',
      ).callMethod(_managerInterface, 'GetDefaultDevice', const []);
      return reply.returnValues.first.asObjectPath().value;
    } on DBusMethodResponseException {
      // `NoSuchDevice`, or the service is not installed.
      return null;
    }
  }

  @override
  Future<List<String>> enrolledFingers(String device, String username) async {
    try {
      final reply = await _object(device).callMethod(
        _deviceInterface,
        'ListEnrolledFingers',
        [DBusString(username)],
      );
      return reply.returnValues.first.asStringArray().toList();
    } on DBusMethodResponseException {
      // `NoEnrolledPrints`.
      return const <String>[];
    }
  }

  @override
  Future<void> claim(String device) async {
    await _object(
      device,
    ).callMethod(_deviceInterface, 'Claim', [DBusString('')]);
  }

  @override
  Stream<FprintdVerifyStatus> verifyStatus(String device) {
    return DBusRemoteObjectSignalStream(
      object: _object(device),
      interface: _deviceInterface,
      name: 'VerifyStatus',
    ).map(
      (signal) => FprintdVerifyStatus(
        signal.values[0].asString(),
        signal.values[1].asBoolean(),
      ),
    );
  }

  @override
  Future<void> verifyStart(String device, String finger) async {
    await _object(
      device,
    ).callMethod(_deviceInterface, 'VerifyStart', [DBusString(finger)]);
  }

  @override
  Future<void> verifyStop(String device) async {
    await _object(device).callMethod(_deviceInterface, 'VerifyStop', const []);
  }

  @override
  Future<void> release(String device) async {
    await _object(device).callMethod(_deviceInterface, 'Release', const []);
  }

  @override
  Future<void> close() => _client.close();
}
