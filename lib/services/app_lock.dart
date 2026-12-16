import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../models/app_settings.dart';
import 'app_lock_passcode.dart';
import 'linux_app_lock.dart';
import 'secure_storage_backend.dart';

/// Whether this device can back the app lock at all.
enum AppLockSupport {
  /// There is a credential to check against, and a way to check it.
  available,

  /// The platform can do this, but the user has no screen lock set up. The
  /// setting is offered and refused with an explanation rather than hidden:
  /// "your device has no PIN" is actionable, a missing row is not.
  noDeviceCredential,

  /// Nothing to call on this platform. See [AppLockPlatform.reasonFor].
  unsupportedPlatform,
}

/// How one authentication attempt ended.
enum AppLockOutcome {
  success,

  /// A wrong fingerprint or PIN. The only outcome that counts toward the
  /// cooldown — see [AppLockController].
  failed,

  /// The user dismissed the prompt. Deliberately *not* a failure: backing out
  /// of the sheet is not a guess at the credential, and treating it as one
  /// would let a pocket-tap walk someone into a lockout.
  cancelled,

  /// The platform itself has rate-limited biometrics (Android's
  /// `ERROR_LOCKOUT`). The app's own cooldown stays out of the way here — the
  /// OS is already holding the door.
  lockedOut,

  /// The prompt could not be shown at all.
  unavailable,
}

/// The OS-authentication half of the app lock.
///
/// An interface rather than a bare channel call, for the reason this codebase
/// gives everywhere else (`session_foreground.dart`, `keep_awake.dart`): the
/// interesting logic is *when* to demand authentication and what to do when
/// it fails, and that has to be testable without a device.
abstract class AppLockAuthenticator {
  Future<AppLockSupport> support();

  /// Shows the OS prompt. [reason] is what the sheet tells the user it is
  /// for.
  Future<AppLockOutcome> authenticate({required String reason});

  /// Asks the platform to keep the app's contents out of screenshots and the
  /// recent-apps thumbnail.
  ///
  /// Part of this interface rather than a loose channel call because it is
  /// the same platform capability seen from a different angle, and because it
  /// has to be turned on the moment the *setting* is enabled — not when the
  /// gate goes up. The launcher's thumbnail is captured as the app leaves, so
  /// by the time a lock screen is drawn the picture of the terminal behind it
  /// already exists.
  Future<void> setSecureDisplay(bool enabled);
}

/// An authenticator that wants to hear about settings changes. Kept off
/// [AppLockAuthenticator] so the many fakes that implement that need not
/// grow it.
abstract interface class AppLockSettingsAware {
  void applySettings(AppSettings settings);
}

/// Which kinds of unlock the device has hardware for, for the Settings
/// subtitle. Android only; elsewhere there is nothing to list.
enum AppLockMethod { fingerprint, face, iris }

abstract interface class AppLockMethodsProvider {
  Future<List<AppLockMethod>> methods();
}

/// An authenticator whose main credential is a passcode typed into the app's
/// own gate rather than a system prompt. Linux. The system-prompt half
/// ([AppLockAuthenticator.authenticate]) is then only a shortcut, such as a
/// fingerprint.
abstract interface class PasscodeAppLock {
  /// Whether a passcode is stored.
  Future<bool> hasPasscode();

  /// Whether a fingerprint reader with enrolled fingers can be used.
  Future<bool> fingerprintAvailable();

  /// Stops a fingerprint wait that is in progress.
  Future<void> cancelFingerprint();

  /// [AppLockOutcome.success], [AppLockOutcome.failed] for a wrong one,
  /// [AppLockOutcome.unavailable] when none is set, and
  /// [AppLockOutcome.cancelled] when the store could not be read.
  Future<AppLockOutcome> checkPasscode(String passcode);

  /// Stores [passcode]; the caller has already checked it is long enough.
  Future<void> setPasscode(String passcode);

  /// Replaces the passcode. False, and nothing changed, if [current] is
  /// wrong.
  Future<bool> changePasscode({required String current, required String next});

  /// Deletes the passcode. False, and nothing changed, if [current] is wrong.
  Future<bool> removePasscode(String current);
}

/// What each platform actually got, and why.
///
/// The short version: **Android, Windows and Linux are implemented; macOS
/// reports the setting as unavailable.** The long version is worth writing
/// down, because "we ran out of time" and "this cannot be done safely with
/// what we have" are very different answers and only one of them is true
/// here.
///
///  * **Android** — implemented, through `AppLockBridge.kt` on a hand-rolled
///    method channel, matching this project's standing policy of zero
///    third-party native dependencies (see `StorageBridge.kt`). It uses the
///    *framework* `android.hardware.biometrics.BiometricPrompt` rather than
///    `androidx.biometric`, specifically so that no new Gradle dependency is
///    needed: API 30+ gets
///    `setAllowedAuthenticators(BIOMETRIC_STRONG or DEVICE_CREDENTIAL)`, API
///    28–29 gets the deprecated `setDeviceCredentialAllowed(true)`, and API
///    23–27 falls back to `KeyguardManager`'s
///    `createConfirmDeviceCredentialIntent`.
///    So device-credential fallback exists on every level this app supports.
///
///    `BIOMETRIC_STRONG` leaves out face unlock on the many phones whose
///    camera-only face unlock is rated Class 2 ("weak"). Settings has an
///    opt-in, off by default, for those: on API 30+ it asks for
///    `BIOMETRIC_WEAK or DEVICE_CREDENTIAL` instead. The cost is real — a
///    weak face unlock is easier to fool with a photo — and the setting says
///    so. API 28–29 and 23–27 have no way to choose a class and are
///    unchanged. [MethodChannelAppLock.methods] lists the hardware that
///    exists (fingerprint, face, iris) so Settings can say what the lock
///    will actually use.
///
///  * **Linux** — implemented as an *app* lock, not a system one
///    ([LinuxAppLock]). The mechanism that is reachable without new native
///    code, polkit via `pkexec`, answers the wrong question: it
///    authenticates *an administrator* in order to run something as root.
///    Two consequences make it unusable as a personal screen lock. A user who
///    is not in the admin group could never unlock their own app — which
///    would breach the rule that a lock must never permanently lock someone
///    out of their own data — and on a shared machine any *other* admin
///    could unlock it, which is precisely the person a lock is for.
///    Escalating to root to reveal a terminal UI is disproportionate on top
///    of that. The correct system API, a PAM conversation, means hand-rolled
///    `dart:ffi` against `libpam` — delicate native code on the
///    authentication path that is not something to write unverified.
///
///    So the credential is the app's own. Enabling the lock asks for a
///    passcode (six characters or more, typed twice). Only an Argon2id hash
///    and its salt are stored, in the same secure storage as saved
///    credentials, under `app_lock_passcode`; the derivation is the one
///    [BackupCrypto] uses for backups, run off the UI isolate. A check is a
///    constant-time comparison, a wrong passcode counts toward the
///    controller's cooldown, and changing or removing the passcode needs the
///    current one.
///
///    On top of that, where fprintd is installed and the user has enrolled a
///    finger, the gate also waits for the reader (`fprintd.dart`, over the
///    system D-Bus with the pure-Dart `dbus` package) and only
///    `verify-match` opens it; the app never sees fingerprint data. No D-Bus,
///    no fprintd, no reader, or a snap or Flatpak sandbox: no fingerprint
///    and no error, just the passcode.
///
///    One storage case needs saying out loud. Where there is no keyring and
///    the credential vault is sealed with a *passphrase*, the app lock reseals
///    it as it goes up, and reopening it means a prompt that would sit under
///    the gate. So the hash read or written earlier in the run is kept in
///    memory (the hash, never the passcode) and checked from there; but at a
///    cold launch such a vault cannot be read, there is no credential to check,
///    and the lock opens (see [AppLockController]) rather than shut for good.
///    The cooldown is in memory too, so an app restart resets it.
///
///    What this does *not* do: it is a UI gate, like the other platforms'
///    locks, not encryption, and it is only as strong as the passcode and the
///    keyring that holds the hash. Someone already running as the user can
///    read the keyring or the process, so it keeps a passer-by out, not a
///    local attacker. A forgotten passcode has a way out that costs no data:
///    `--reset-app-lock`, run in a terminal, removes the `app_lock_passcode`
///    entry through the app's own storage, which leaves the lock with no
///    credential, and it opens (see [AppLockController]'s note on failing
///    open, and `app_lock_reset.dart`). It cannot be done from a keyring app:
///    `flutter_secure_storage` keeps every secret in one keyring item, so
///    deleting "the passcode" there deletes every saved password with it.
///
///  * **Windows** — implemented, through Windows Hello:
///    `UserConsentVerifier::RequestVerificationForWindowAsync` in C++/WinRT
///    (`windows/runner/windows_hello.cpp`), on the same channel and with the
///    same answers as the Android bridge. Hello is the PIN, fingerprint or
///    face the user signs in to Windows with. See [WindowsHelloAppLock] for
///    how it fails closed, and for why there is no screenshot flag.
///
///  * **macOS** — not implemented: `LAContext` (`LocalAuthentication`) needs
///    Swift in `macos/Runner`, which cannot be built or exercised here. The
///    tractable follow-up — roughly forty lines of native in a runner that
///    already exists — for someone who can build and test on a Mac.
class AppLockPlatform {
  const AppLockPlatform._();

  /// Why Settings shows the toggle disabled. Settings words it, in the app's
  /// language (`screens/settings/setting_labels.dart`).
  static AppLockUnavailable reasonFor({
    required bool isLinux,
    required bool isWindows,
    required bool isMacOS,
  }) {
    // Linux can always set a passcode, so it is not reported unavailable by
    // [currentReason] in practice; the case remains so the answer is still
    // total for a build where the store cannot be reached.
    if (isLinux) return AppLockUnavailable.linux;
    if (isWindows) return AppLockUnavailable.windowsHelloOff;
    if (isMacOS) return AppLockUnavailable.macOS;
    return AppLockUnavailable.otherPlatform;
  }

  /// [reasonFor] for the platform this build is running on.
  static AppLockUnavailable get currentReason => reasonFor(
        isLinux: Platform.isLinux,
        isWindows: Platform.isWindows,
        isMacOS: Platform.isMacOS,
      );

  /// What Settings asks the user to set up when the platform can lock the
  /// app but there is nothing to unlock it with
  /// ([AppLockSupport.noDeviceCredential]).
  static AppLockSetup setupHintFor({
    required bool isWindows,
    bool isLinux = false,
  }) => isWindows
      ? AppLockSetup.windowsHello
      : isLinux
      ? AppLockSetup.passcode
      : AppLockSetup.screenLock;

  /// [setupHintFor] for the platform this build is running on.
  static AppLockSetup get currentSetupHint =>
      setupHintFor(isWindows: Platform.isWindows, isLinux: Platform.isLinux);
}

/// Why this platform cannot lock the app — see [AppLockPlatform].
enum AppLockUnavailable {
  /// The app passcode could not be used: no secure storage to keep its hash.
  linux,

  /// Windows Hello is off, or the PC has none.
  windowsHelloOff,

  /// `LAContext` is not wired up in this build.
  macOS,

  otherPlatform,
}

/// What the user has to set up before the app lock can be turned on.
enum AppLockSetup {
  /// A Windows Hello PIN, fingerprint or face.
  windowsHello,

  /// An Android screen lock: PIN, pattern, password or biometric.
  screenLock,

  /// A passcode for this app (Linux).
  passcode,
}

/// Talks to `AppLockBridge.kt`.
///
/// Every failure mode collapses to something safe: if the channel is missing
/// (desktop, unit tests) or the platform throws, [support] reports
/// [AppLockSupport.unsupportedPlatform] and [authenticate] reports
/// [AppLockOutcome.unavailable]. A broken bridge therefore shows the setting
/// as unavailable — it can never leave a lock screen up with no way past it,
/// which is the one failure this feature must not have.
class MethodChannelAppLock
    implements
        AppLockAuthenticator,
        AppLockSettingsAware,
        AppLockMethodsProvider {
  MethodChannelAppLock({@visibleForTesting bool? isAndroid})
    : _isAndroid = isAndroid ?? Platform.isAndroid;

  final bool _isAndroid;

  /// Whether the user accepted Class 2 ("weak") biometrics such as many
  /// phones' camera-only face unlock. Sent with every `authenticate`.
  bool allowBasicBiometrics = false;

  @override
  void applySettings(AppSettings settings) {
    allowBasicBiometrics = settings.appLockAllowBasicBiometrics;
  }

  /// The unlock hardware this phone has, from `PackageManager` features.
  /// Empty when it cannot be asked; the lock itself does not depend on it.
  @override
  Future<List<AppLockMethod>> methods() async {
    if (!_isAndroid) return const <AppLockMethod>[];
    try {
      final reply = await channel.invokeListMethod<String>('methods');
      return [
        for (final name in reply ?? const <String>[])
          for (final method in AppLockMethod.values)
            if (method.name == name) method,
      ];
    } on MissingPluginException {
      return const <AppLockMethod>[];
    } on PlatformException {
      return const <AppLockMethod>[];
    }
  }

  static const MethodChannel channel =
      MethodChannel('com.dhivalabs.secure_shell_go/app_lock');

  @override
  Future<AppLockSupport> support() async {
    // Only Android has a bridge listening. Asking anyway would work — the
    // MissingPluginException below catches it — but this keeps the desktop
    // path free of an exception on every settings screen build.
    if (!_isAndroid) return AppLockSupport.unsupportedPlatform;
    try {
      final reply = await channel.invokeMethod<String>('support');
      return switch (reply) {
        'available' => AppLockSupport.available,
        'noDeviceCredential' => AppLockSupport.noDeviceCredential,
        _ => AppLockSupport.unsupportedPlatform,
      };
    } on MissingPluginException {
      return AppLockSupport.unsupportedPlatform;
    } on PlatformException {
      return AppLockSupport.unsupportedPlatform;
    }
  }

  @override
  Future<AppLockOutcome> authenticate({required String reason}) async {
    if (!_isAndroid) return AppLockOutcome.unavailable;
    try {
      final reply = await channel.invokeMethod<String>(
        'authenticate',
        <String, dynamic>{
          'reason': reason,
          'allowBasicBiometrics': allowBasicBiometrics,
        },
      );
      return switch (reply) {
        'success' => AppLockOutcome.success,
        'failed' => AppLockOutcome.failed,
        'cancelled' => AppLockOutcome.cancelled,
        'lockedOut' => AppLockOutcome.lockedOut,
        _ => AppLockOutcome.unavailable,
      };
    } on MissingPluginException {
      return AppLockOutcome.unavailable;
    } on PlatformException {
      return AppLockOutcome.unavailable;
    }
  }

  @override
  Future<void> setSecureDisplay(bool enabled) async {
    if (!_isAndroid) return;
    try {
      await channel.invokeMethod<void>(
        'setSecure',
        <String, dynamic>{'enabled': enabled},
      );
    } on MissingPluginException {
      // Desktop and unit-test runs: no window flag to set.
    } on PlatformException {
      // Failing to set FLAG_SECURE costs a thumbnail in the app switcher, not
      // the lock itself. Not worth interrupting the user over.
    }
  }
}

/// Windows Hello, through `windows/runner/windows_hello.cpp`.
///
/// The same channel, methods and answers as [MethodChannelAppLock] — the
/// runner registers its own handler on that channel name — but the failures
/// fold the other way where it matters:
///
///  * [support] that cannot reach the runner reports
///    [AppLockSupport.unsupportedPlatform], so a build without the native
///    half simply never offers the lock.
///  * [authenticate] that throws — anything at all, not only a
///    [PlatformException] — or answers something unknown, reports
///    [AppLockOutcome.cancelled]: the gate stays up with Unlock live. Once
///    Hello has said it is set up, nothing here may answer
///    [AppLockOutcome.unavailable], which opens the gate — the same rule
///    `AppLockBridge.kt` follows, and the reason the controller's fail-open
///    path is for *no credential*, not for *the prompt broke*. Only the
///    runner answers `unavailable`, and only when Hello itself reports it is
///    not set up or is switched off by policy. A gate stuck shut by a
///    persistently broken prompt clears at the next launch, where [support]
///    is asked again.
class WindowsHelloAppLock implements AppLockAuthenticator {
  const WindowsHelloAppLock({
    MethodChannel channel = MethodChannelAppLock.channel,
  })  :
        // ignore: prefer_initializing_formals
        _channel = channel;

  final MethodChannel _channel;

  @override
  Future<AppLockSupport> support() async {
    try {
      final reply = await _channel.invokeMethod<String>('support');
      return switch (reply) {
        'available' => AppLockSupport.available,
        'noDeviceCredential' => AppLockSupport.noDeviceCredential,
        _ => AppLockSupport.unsupportedPlatform,
      };
    } on MissingPluginException {
      return AppLockSupport.unsupportedPlatform;
    } on PlatformException {
      return AppLockSupport.unsupportedPlatform;
    }
  }

  @override
  Future<AppLockOutcome> authenticate({required String reason}) async {
    try {
      final reply = await _channel.invokeMethod<String>(
        'authenticate',
        <String, dynamic>{'reason': reason},
      );
      return switch (reply) {
        'success' => AppLockOutcome.success,
        'failed' => AppLockOutcome.failed,
        'lockedOut' => AppLockOutcome.lockedOut,
        'unavailable' => AppLockOutcome.unavailable,
        _ => AppLockOutcome.cancelled,
      };
    } on MissingPluginException {
      return AppLockOutcome.cancelled;
    } on PlatformException {
      return AppLockOutcome.cancelled;
    } catch (_) {
      // Anything else — a reply of the wrong type is a TypeError, not a
      // PlatformException — must not reach the controller either, which
      // treats an authenticator that throws as one that cannot run and
      // opens the gate.
      return AppLockOutcome.cancelled;
    }
  }

  /// Nothing to do on Windows, on purpose. Android needs the flag because
  /// its recent-apps thumbnail is a snapshot taken as the app leaves, before
  /// the lock screen exists. Taskbar and Alt+Tab previews are live, so they
  /// show the lock screen as soon as it is up. Blocking capture instead
  /// (`WDA_EXCLUDEFROMCAPTURE`) would black the window out of every screen
  /// share for anyone with the lock on — a high price for no gain.
  @override
  Future<void> setSecureDisplay(bool enabled) async {}
}

/// The authenticator for the platform this build is running on.
///
/// [storage] is where the Linux passcode hash goes: the app's composite
/// secure storage, the same one saved credentials use. Left out, the plain
/// keyring backend is used.
AppLockAuthenticator createDefaultAppLockAuthenticator({
  SecureStorageBackend? storage,
}) {
  if (Platform.isWindows) return const WindowsHelloAppLock();
  if (Platform.isLinux) {
    return LinuxAppLock(
      passcodes: AppLockPasscodeStore(
        storage: storage ?? FlutterSecureStorageBackend(),
      ),
    );
  }
  return MethodChannelAppLock();
}
