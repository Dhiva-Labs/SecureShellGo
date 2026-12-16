import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'l10n/l10n.dart';
import 'models/app_settings.dart';
import 'screens/assistant_desktop_screen.dart';
import 'screens/host_list_screen.dart';
import 'screens/remote_desktop_launch.dart';
import 'services/app_lock.dart';
import 'services/app_data_paths.dart';
import 'services/app_lock_controller.dart';
import 'services/app_lock_reset.dart';
import 'services/secure_display_coordinator.dart';
import 'services/vault_lock_watch.dart';
import 'screens/settings/secret_storage_row.dart';
import 'services/backup_service.dart';
import 'services/bookmark_store.dart';
import 'services/assistant/assistant_service.dart';
import 'services/bridge/bridge_audit.dart';
import 'services/bridge/bridge_change_tools.dart';
import 'services/bridge/bridge_channel.dart';
import 'services/bridge/bridge_cli_connector.dart';
import 'services/bridge/bridge_client_store.dart';
import 'services/bridge/bridge_connections.dart';
import 'services/bridge/bridge_control.dart';
import 'services/bridge/bridge_desktops.dart';
import 'services/bridge/bridge_jobs.dart';
import 'services/bridge/bridge_locator.dart';
import 'services/bridge/bridge_redactor.dart';
import 'services/bridge/bridge_service.dart';
import 'services/bridge_remote/remote_controller_token_store.dart';
import 'services/bridge/bridge_terminals.dart';
import 'services/bridge/bridge_tools.dart';
import 'services/composite_secure_storage.dart';
import 'services/credential_store.dart';
import 'services/diagnostics_log.dart';
import 'services/fleet_push_run_registry.dart';
import 'services/headless_dialer.dart';
import 'services/host_store.dart';
import 'services/input_profile.dart';
import 'services/known_hosts_integrity.dart';
import 'services/known_hosts_service.dart';
import 'services/secret_vault.dart';
import 'services/server_side_job.dart';
import 'services/session_manager.dart';
import 'services/settings_store.dart';
import 'services/snippet_store.dart';
import 'services/ssh_service.dart';
import 'services/terminal_workspace.dart';
import 'services/tunnel_runtime.dart';
import 'services/tunnel_store.dart';
import 'theme.dart';
import 'widgets/app_lock_gate.dart';
import 'widgets/bridge_approval_host.dart';
import 'widgets/terminal_fonts.dart';
import 'widgets/vault_passphrase_dialog.dart';

// Framework errors, uncaught errors and uncaught async errors go to the
// on-device diagnostics log, scrubbed of secrets, while its setting is on.
// See diagnostics_log.dart.
//
// `--reset-app-lock`, as the only argument, removes a forgotten Linux app-lock
// passcode and exits before any window is shown. See app_lock_reset.dart.
void main(List<String> args) {
  if (Platform.isLinux && AppLockReset.isRequest(args)) {
    unawaited(_resetAppLock());
    return;
  }
  DiagnosticsLog.instance.runGuarded(_startApp);
}

Future<void> _resetAppLock() async {
  // No window exists yet, so anything left unhandled here would leave a
  // hidden process with nothing on the terminal. Every path prints and exits.
  var status = 1;
  try {
    WidgetsFlutterBinding.ensureInitialized();
    status = await AppLockReset.run(
      storage: createAppSecureStorage(
        keyring: FlutterSecureStorageBackend(),
        vault: SecretVault(),
        state: SecureStorageState(),
      ),
      hasTerminal: AppLockReset.stdinIsTerminal(),
      out: stdout,
    );
  } on Object catch (error) {
    stdout.writeln(
      'SecureShell Go: the app passcode could not be removed '
      '(${error.runtimeType}). Run it again, or report it on GitHub.',
    );
    status = 1;
  }
  try {
    await stdout.flush();
  } on Object {
    // Nothing more can be said.
  }
  exit(status);
}

void _startApp() {
  WidgetsFlutterBinding.ensureInitialized();
  // The bundled terminal font's licence, on the licences page.
  TerminalFonts.registerLicence();
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
    ),
  );
  runApp(const SecureShellGoApp());
}

class SecureShellGoApp extends StatefulWidget {
  const SecureShellGoApp({super.key});

  @override
  State<SecureShellGoApp> createState() => _SecureShellGoAppState();
}

class _SecureShellGoAppState extends State<SecureShellGoApp> {
  // Rebuilds the app's ThemeData when the style or brightness setting
  // changes. `AppSettings` itself is not `Listenable` — see
  // `settings_store.dart` for why — so this mirrors the app-lock wiring in
  // `initState` below: a stream subscription that calls `setState`, scoped
  // to just the two theming fields so an unrelated settings change (font
  // size, a collapsed group) does not repaint the whole app for nothing.
  UiStyle _uiStyle = UiStyle.aurora;
  ThemeBrightness _themeBrightness = ThemeBrightness.dark;

  /// Settings' language, or null to follow the device.
  String? _localeOverride;
  StreamSubscription<AppSettings>? _themeWatch;

  // Composition root. Services take their dependencies through constructors
  // and hold no globals, so there is no service locator here — see
  // ARCHITECTURE.md.
  late final FlutterSecureStorageBackend _keyring =
      FlutterSecureStorageBackend();

  // Where credentials go when the OS has no keyring to put them in. The
  // vault is only ever *reached* through the composite backend, which owns
  // the decision — see `composite_secure_storage.dart` for the rule that
  // stops a working keyring being traded for a file, and for why an install
  // with no keyring at all gets a device-encrypted vault without being asked
  // rather than being refused the save.
  late final SecretVault _secretVault = SecretVault();

  // Whether this device has ever reached a keyring: the credential store and
  // the known-hosts seal both ask, to tell "locked for now" from "never had
  // one". One instance, so what one of them learns the other knows.
  late final SecureStorageState _storageState = SecureStorageState();
  late final CompositeSecureStorageBackend _secureStorage =
      createAppSecureStorage(
    log: (message) => unawaited(
      DiagnosticsLog.instance.record(message, null, source: 'Secret storage'),
    ),
    keyring: _keyring,
    vault: _secretVault,
    state: _storageState,
    requestUnlockPassphrase: _promptVaultPassphrase,
  );

  /// Lets a passphrase-sealed vault ask for its passphrase the first time
  /// something actually needs a credential, from wherever that turns out to
  /// be. The same shape as `SshService`'s host-key prompt: the service
  /// decides when to ask, this layer knows how. A device-encrypted vault
  /// never reaches this — it opens itself.
  Future<String?> _promptVaultPassphrase() async {
    final context = _navigatorKey.currentContext;
    if (context == null) return null;
    return showUnlockVaultDialog(context);
  }

  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();

  // known_hosts.json is sealed with an HMAC whose key lives in the Keystore.
  // Fingerprints are public, so this is not about secrecy — it is about a
  // rewritten file being unable to silence the MITM warning.
  //
  // Deliberately the bare keyring, not the composite: this key is read
  // during startup, long before the user has asked for anything, and routing
  // it through the vault would put a passphrase prompt in front of a cold
  // start. A machine with no keyring is exactly as protected here as it was
  // before the vault existed — no better, and no worse.
  //
  // `readOrThrow` so a locked keyring reads as "cannot tell", not as "no key
  // yet" — the second would mint a new key over the real one. A device that
  // has never reached a keyring has no key to protect, so its store is kept
  // unsealed rather than forgotten on every launch.
  late final KnownHostsService _knownHosts = KnownHostsService(
    integrityKey: KnownHostsIntegrityKey(
      _keyring,
      readOrThrow: _keyring.readOrThrow,
      keyringEverAvailable: _storageState.keyringEverAvailable,
      recordKeyringAvailable: _storageState.recordKeyringAvailable,
    ),
  );
  // The jump-host resolver turns a saved host's `jumpHostId` into the hop's
  // own record and its own credentials, so every bastion in a chain is
  // authenticated and host-key checked exactly like a target is. The stores
  // are `late final` too, so naming them here before their own declarations
  // is fine — nothing is built until the first connect touches it.
  late final SshService _sshService = SshService(
    knownHosts: _knownHosts,
    jumpHosts: JumpHostResolver(
      lookupHost: _hostStore.get,
      loadCredentials: _credentialStore.load,
    ),
  );
  late final HostStore _hostStore = HostStore();
  // Watched by the diagnostics log, which learns each saved secret on the
  // way past so it can keep it out of the log. Values pass through as-is.
  late final CredentialStore _credentialStore = CredentialStore(
    backend: DiagnosticsLog.instance.watchCredentialStorage(_secureStorage),
  );
  late final SettingsStore _settingsStore = SettingsStore();

  // The open sessions. Built here, not by a route, because a session has to
  // outlive the screen showing it: going back to this host list is how a
  // *second* session gets started, and it must not cost the first one. See
  // `session_manager.dart`.
  //
  // The direct server-to-server path needs the *destination* host's saved
  // credential at the moment a transfer runs; the manager is the one place
  // above every session's controller with the credential store in scope.
  // The lookup is scoped to the one host id at the point of use — no
  // credential is ever exposed to the source server beyond the single
  // signing session an [SSHAgentHandler] hands out on request.
  //
  // That signing session runs on a connection of the transfer's own, dialled
  // by `connectWithAgentForwarding` and hung up when the transfer ends. It
  // cannot run on the session's connection: OpenSSH grants
  // `auth-agent-req@openssh.com` once per connection and dartssh2 asks for it
  // on every channel a client with an agent handler opens, so a session that
  // carried one would lose every exec after its first — the stats poll, the
  // log tail, the service actions, the key push. Refusing every agent request
  // on the connection the user is actually typing in is the better shape
  // anyway. See `SessionController.openAgentForwardedConnection`.
  //
  // The same two dependencies also let a session rebuild its own transport
  // after the network drops underneath it. Nothing new is cached: the
  // credential is fetched from the existing store at the moment an attempt
  // runs, and the connect goes through the same `SshService` — and therefore
  // the same known-hosts check — that a hand-made connection does.
  late final SessionManager _sessions = SessionManager(
    // Direct server-to-server copies run as jobs on the source server and
    // are remembered here, so closing the app does not stop them — see
    // `server_side_job.dart`.
    serverJobs: ServerJobStore(),
    // Network changes, coming back on screen and waking from sleep: when
    // every session checks its link instead of waiting for keep-alives to
    // notice — see `network_watch.dart`.
    network: NetworkWatch.forPlatform(),
    // Settings > Terminal > Scrollback, for each session as it opens.
    scrollbackLines: () => _settingsStore.current.scrollbackLines,
    resolveDestinationCredentials: _credentialStore.load,
    connectWithAgentForwarding: (host, credentials) => _sshService.connect(
      host: host,
      credentials: credentials,
      // Nobody is being asked anything for this one: it goes to a host this
      // session is already connected to, so known-hosts has the key and the
      // policy matches it silently. A key that has *changed* since the
      // session came up reaches this prompt, and the only honest answer with
      // no human in front of it is no — the same reasoning as the reconnect
      // path in `session_reconnect.dart`.
      verifyHostKey: (_) async => false,
      agentForwarding: true,
    ),
    reconnect: ReconnectSupport(
      loadCredentials: _credentialStore.load,
      connect: ({
        required host,
        required credentials,
        required verifyHostKey,
      }) =>
          _sshService.connect(
        host: host,
        credentials: credentials,
        verifyHostKey: verifyHostKey,
        // No `answerPrompts`, on purpose: nobody is watching a reconnect, so
        // a login prompt the saved password cannot answer has to fail the
        // attempt rather than wait. See `ReconnectConnector`.
      ),
    ),
  );

  // The saved port forwards, and whatever is currently listening for them.
  //
  // Built here for the same reason the sessions are, and more so: a tunnel
  // exists precisely so that something else — a browser, a database client,
  // a deploy script — can use it while the user is doing something entirely
  // different in this app. Tying one to the screen that started it would
  // mean closing that screen tore down the forward the user had just set up.
  //
  // A tunnel rides on a live session's transport when there is one (no
  // second authentication, no second host-key prompt) and opens its own
  // connection otherwise, through the ordinary `SshService.connect` — so
  // jump chains, known-hosts checks and TOFU prompts are the same ones every
  // other connection in the app goes through, not a second copy of them.
  late final TunnelStore _tunnelStore = TunnelStore();
  late final TunnelRuntime _tunnels = TunnelRuntime(
    profiles: _tunnelStore,
    support: TunnelSupport(
      lookupHost: _hostStore.get,
      loadCredentials: _credentialStore.load,
      connect: ({
        required host,
        required credentials,
        required verifyHostKey,
      }) async =>
          SshTunnelCarrier.dedicated(
        await _sshService.connect(
          host: host,
          credentials: credentials,
          verifyHostKey: verifyHostKey,
        ),
      ),
      findSessionCarrier: _sessionCarrierFor,
      // How a tunnel finds out that the session carrying it has reconnected:
      // `SessionController.adoptTransport` notifies on its own change stream,
      // which the manager folds into this one.
      sessionChanges: _sessions.changes,
    ),
  );

  /// A live session's transport for [hostId], dressed as something a tunnel
  /// can forward over, or null when nothing is open on that host.
  ///
  /// Borrowed, never owned: stopping a tunnel must not hang up on the shell
  /// the user is typing in. See [TunnelCarrier.release].
  TunnelCarrier? _sessionCarrierFor(String hostId) {
    for (final session in _sessions.sessions) {
      if (session.host.id != hostId || session.isClosed) continue;
      final transport = session.controller.connection;
      if (transport is SshConnection) {
        return SshTunnelCarrier.borrowed(transport.client);
      }
    }
    return null;
  }

  // The desktop split layout. Built here for the same reason the sessions are:
  // going back to the host list to open another server tears the sessions
  // screen down, and coming back must find the panes, the dividers and the
  // bindings exactly where they were left.
  //
  // The resolver is how broadcast input reaches the shells behind the visible
  // panes (see `broadcast_input.dart`); the workspace itself holds only
  // session ids. Mobile builds this and never reads it.
  // The optional app lock. Built here rather than inside a route because the
  // gate has to sit above the entire navigator — see `app_lock_gate.dart` for
  // why it is an overlay and not a pushed route — and because the idle
  // timeout has to keep running while any screen at all is in front.
  //
  // It is given no store, no session manager and no tunnel runtime, and that
  // is deliberate: locking the screen must not be able to disconnect anything
  // or delete anything. See `app_lock_controller.dart`.
  late final AppLockController _appLock = AppLockController(
    authenticator: createDefaultAppLockAuthenticator(storage: _secureStorage),
    secureDisplay: SecureDisplayCoordinator.shared,
  );

  /// Feeds settings changes to the lock, so toggling it in Settings takes
  /// effect without the settings screen having to know the controller exists.
  StreamSubscription<AppSettings>? _settingsWatch;

  /// Seals the secret vault when the app lock goes up.
  VaultLockWatch? _vaultLockWatch;

  /// Keeps the diagnostics log on or off with its setting.
  StreamSubscription<AppSettings>? _diagnosticsWatch;

  // The encrypted backup/restore feature. Every store it touches is one that
  // already lives here, so this adds no new persistence — only a way to get
  // what is already persisted in and out as one file.
  //
  // `BookmarkStore.instance` rather than a fresh one: the file browser
  // reaches its bookmarks through that shared instance, and a second in-memory
  // copy here would let the two drift apart within one process.
  late final SnippetStore _snippetStore = SnippetStore();
  late final BackupService _backupService = BackupService(
    hostStore: _hostStore,
    snippetStore: _snippetStore,
    tunnelStore: _tunnelStore,
    bookmarkStore: BookmarkStore.instance,
    settingsStore: _settingsStore,
    credentialStore: _credentialStore,
    knownHosts: _knownHosts,
    controllerTokens: _controllerTokens,
  );

  late final TerminalWorkspace _workspace = TerminalWorkspace(
    resolveSession: (id) {
      final session = _sessions.byId(id);
      if (session == null) return null;
      return LiveWorkspaceSession(session.id, session.controller);
    },
  );

  // Where a running fleet push (push-to-many-hosts) stays reachable after
  // its own setup screen is left — built here, alongside `_sessions`, so
  // both the host list (which starts one) and every sessions screen (whose
  // transfer panel offers a way back into it) share the one instance.
  final FleetPushRunRegistry _fleetPushRegistry = FleetPushRunRegistry();

  // The AI Bridge, in two halves (see `BridgeService`). The AI tools — the
  // tool host, approvals, grants, activity log, policy and the approval
  // cards — are built on every platform, Android included: the built-in
  // assistant calls `_bridge.tools` directly as `BridgeClient.builtin`, with
  // its own on/off switch passed as `builtinAssistantEnabled` (off until it
  // has a setting, so the tool host simply sits idle). The local channel —
  // the MCP listener a paired assistant on this computer connects to, the
  // launcher locator, pairing and the CLI connector — exists only where the
  // launcher ships (`BridgeService.channelSupported`), and only that half is
  // handed to the screens for now.
  //
  // Everything it needs is something that already lives here: the sessions
  // (a host with a session open is read over that session's transport), the
  // credential store and `SshService` (anything else is dialled with nobody
  // to ask, through `HeadlessDialer`), the settings and the app lock (read
  // on every call). See `lib/services/bridge/`.
  late final BridgeClientStore _bridgeClients = BridgeClientStore();
  late final BridgeAuditLog _bridgeAudit = BridgeAuditLog(
    scrub: DiagnosticsLog.instance.scrubber.scrub,
  );
  late final BridgeService _bridge = _buildBridge();

  // The phone side of Phone control: the controller token for each saved host
  // that is the user's own computer. Secure storage only, never a backup.
  late final RemoteControllerTokenStore _controllerTokens =
      RemoteControllerTokenStore(_secureStorage);

  // The built-in assistant (the chat in the app): reads its settings and API
  // key, and runs the model's tool calls through `_bridge.tools` as the
  // built-in client. The key lives in secure storage only and is taught to
  // the log scrubber, so it never reaches the diagnostics or activity logs.
  late final AssistantService _assistant = AssistantService(
    storage: _secureStorage,
    settings: () => _settingsStore.current,
    settingsChanges: _settingsStore.changes,
    appLockChanges: _appLock.changes.map((s) => s.isLocked).distinct(),
    tools: _bridge.tools,
    approvals: _bridge.approvals.pending,
    learnSecret: DiagnosticsLog.instance.scrubber.learn,
  );

  /// The bridge as the screens see it today: only where the local channel
  /// exists, so Android shows no pairing or launcher settings.
  BridgeService? get _channelBridge =>
      BridgeService.channelSupported ? _bridge : null;
  late final ClaudeCliConnector _claudeConnector = ClaudeCliConnector();

  // The approval cards: an assistant's request to change something on a
  // server, shown over whatever screen is in front, one at a time. Never
  // while the app is locked. See `widgets/bridge_approval_host.dart`.
  BridgeApprovalHost? _approvalHost;

  // The assistant's desktop (`open_desktop`), built with the bridge, and
  // what puts each one in front of the user in a viewer the moment it opens.
  BridgeDesktops? _bridgeDesktops;
  AssistantDesktopHost? _desktopHost;

  BridgeService _buildBridge() {
    final connections = BridgeConnections(
      openTransport: (hostId) {
        for (final session in _sessions.liveForHost(hostId)) {
          final transport = session.controller.connection;
          if (!transport.isClosed) return transport;
        }
        return null;
      },
      // Never a prompt for a bridge call: `loadQuiet` reports a sealed
      // vault instead of asking for its passphrase, for the host and for
      // every jump host on the way (hence an `SshService` of its own, with
      // the same known-hosts store).
      credentialLookup: _credentialStore.loadQuiet,
      dialer: HeadlessDialer(
        SshService(
          knownHosts: _knownHosts,
          jumpHosts: JumpHostResolver(
            lookupHost: _hostStore.get,
            loadCredentials: _credentialStore.loadQuiet,
          ),
        ),
      ).dial,
    );
    // The assistant's full control terminals: real session tabs among the
    // user's own, on a connection of their own dialled with nobody to ask.
    final terminals = BridgeTerminals(
      sessions: _sessions,
      dial: connections.dialOwned,
    );
    // The assistant's desktop: the server's signed-in desktop, opened as
    // "Remote desktop… → This desktop" opens it, on a connection of its own
    // dialled with nobody to ask (no agent or X11 forwarding), and shown to
    // the user in a viewer (`AssistantDesktopHost`). English for what the
    // opener says: it goes to the assistant, not to the screen.
    final desktops = _bridgeDesktops = BridgeDesktops(
      open: (host) => AssistantDesktopLink.open(
        dial: () => connections.dialOwned(host),
        opener: (transport, {required progress, required attach}) =>
            openSignedInDesktop(
              lookupAppLocalizations(const Locale('en')),
              transport,
              progress: progress,
              attach: attach,
            ),
      ),
    );
    // Long-running jobs: a tool group, and what a paired phone sees and
    // stops under Phone control.
    final jobs = BridgeJobs(
      registry: BridgeJobRegistry(),
      redactor: BridgeRedactor(scrub: DiagnosticsLog.instance.scrubber.scrub),
    );
    return BridgeService(
      settingsStore: _settingsStore,
      clients: _bridgeClients,
      connections: connections,
      tools: BridgeTools(
        loadHosts: _hostStore.all,
        settings: () => _settingsStore.current,
        isAppLocked: () => _appLock.isLocked,
        connections: connections,
        redactor: BridgeRedactor(scrub: DiagnosticsLog.instance.scrubber.scrub),
        audit: _bridgeAudit,
        changeTools: [
          ...BridgeChangeTools(
            redactor: BridgeRedactor(
              scrub: DiagnosticsLog.instance.scrubber.scrub,
            ),
          ).build(),
          terminals.openTool,
        ],
        terminalUseTools: terminals.useTools,
        // Tool groups that live in their own files (`BridgeToolModule`) are
        // registered here, one entry each.
        modules: [jobs, desktops],
        // The built-in assistant's own switch, used instead of the channel
        // switch for its calls.
        builtinAssistantEnabled: () => _settingsStore.current.assistantEnabled,
      ),
      terminals: terminals,
      // What a paired phone may stop besides terminals (Phone control).
      controlSources: [
        BridgeDesktopsControlSource(desktops),
        BridgeJobsControlSource(jobs),
      ],
      // A lock withdraws pending approvals and ends time-limited ones.
      appLockChanges: _appLock.changes.map((s) => s.isLocked).distinct(),
      // A host un-shared, stepped down or re-pointed loses its approvals.
      hostChanges: _hostStore.changes,
      createListener: (verify) async {
        final data = await AppDataPaths.resolveDirectory();
        return BridgeListener(
          bridgeDir: bridgeDirectoryFor(data.path),
          verify: verify,
        );
      },
    );
  }

  @override
  void initState() {
    super.initState();
    // Warm the known-hosts and host stores so the first connect does not
    // stall on I/O in the middle of the handshake, and the host list does
    // not show a spinner on a cold start.
    _knownHosts.ensureLoaded();
    _hostStore.ensureLoaded();
    _vaultLockWatch = VaultLockWatch(
      changes: _appLock.changes,
      lockVault: _secureStorage.lockVault,
    );
    // A device-key vault made when there was no keyring moves into one that
    // has turned up since; a no-op for everyone else.
    unawaited(_secureStorage.migrateVaultToKeyring());
    SecretStorageRow.describe = _secureStorage.describeStorage;
    // Reads the assistant's saved key (never asking for anything), which
    // also teaches the log scrubber the key before anything can log it.
    // After the settings are read: before that they say the assistant is
    // off, and its key would be skipped.
    unawaited(_settingsStore.ensureLoaded().then((_) => _assistant.load()));
    // Same reasoning as the lock below: the *loaded* settings, not the
    // defaults the store reads as before its first disk read completes,
    // otherwise a user on `aws`+light would get one frame of aurora dark on
    // every cold start.
    _uiStyle = _settingsStore.current.uiStyle;
    _themeBrightness = _settingsStore.current.themeBrightness;
    _localeOverride = _settingsStore.current.localeOverride;
    unawaited(
      _settingsStore.ensureLoaded().then((_) {
        if (!mounted) return;
        setState(() {
          _uiStyle = _settingsStore.current.uiStyle;
          _themeBrightness = _settingsStore.current.themeBrightness;
          _localeOverride = _settingsStore.current.localeOverride;
        });
        unawaited(_appLock.start(_settingsStore.current));
      }),
    );
    _settingsWatch = _settingsStore.changes.listen(_appLock.applySettings);
    _diagnosticsWatch = DiagnosticsLog.instance.follow(_settingsStore);
    // Starts listening only if the user switched the bridge on, and only
    // where there is a local channel; the tools' lock and host watches run
    // everywhere.
    unawaited(_bridge.start());
    _approvalHost = BridgeApprovalHost(
      navigatorKey: _navigatorKey,
      approvals: _bridge.approvals,
      isLocked: () => _appLock.isLocked,
      lockChanges: _appLock.changes.map((s) => s.isLocked).distinct(),
      timedMinutes: () => _settingsStore.current.bridgeTimedApprovalMinutes,
    )..start();
    final desktops = _bridgeDesktops;
    if (desktops != null) {
      _desktopHost = AssistantDesktopHost(
        navigatorKey: _navigatorKey,
        desktops: desktops,
        lockChanges: _appLock.changes.map((s) => s.isLocked).distinct(),
      )..start();
    }
    _themeWatch = _settingsStore.changes.listen((settings) {
      if (settings.uiStyle == _uiStyle &&
          settings.themeBrightness == _themeBrightness &&
          settings.localeOverride == _localeOverride) {
        return;
      }
      setState(() {
        _uiStyle = settings.uiStyle;
        _themeBrightness = settings.themeBrightness;
        _localeOverride = settings.localeOverride;
      });
    });
  }

  @override
  void dispose() {
    // Closes every live connection and releases the foreground service. The
    // app going away is the one thing that ends a session the user did not
    // close themselves.
    unawaited(_sessions.dispose());
    // Stops every listener and closes the connections the tunnels opened for
    // themselves; the ones borrowed from sessions go with the sessions above.
    unawaited(_tunnels.dispose());
    unawaited(_workspace.dispose());
    _fleetPushRegistry.dispose();
    // Closes assistant connections and the SSH connections the bridge
    // dialled, and removes the endpoint file.
    unawaited(_approvalHost?.dispose());
    unawaited(_desktopHost?.dispose());
    _assistant.dispose();
    unawaited(_bridge.dispose().whenComplete(_bridgeAudit.dispose));
    unawaited(_vaultLockWatch?.dispose());
    unawaited(_settingsWatch?.cancel());
    unawaited(_diagnosticsWatch?.cancel());
    unawaited(_themeWatch?.cancel());
    _appLock.dispose();
    _settingsStore.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'SecureShell Go',
      navigatorKey: _navigatorKey,
      // The device's language unless Settings picks one; anything the app
      // has no translation for falls back to English.
      locale: localeForTag(_localeOverride),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      debugShowCheckedModeBanner: false,
      themeMode: AppTheme.themeModeFor(_themeBrightness),
      theme: AppTheme.themeFor(_uiStyle, Brightness.light),
      darkTheme: AppTheme.themeFor(_uiStyle, Brightness.dark),
      // `builder`, so the gate is inserted *above* the Navigator rather than
      // inside it. Nothing the app pushes can end up on top of the lock, and
      // there is no lock route for a back gesture to pop. The input profile
      // goes there too, so every route and dialog can ask what is in hand.
      builder: (context, child) => InputProfileScope(
        child: AppLockGate(
          controller: _appLock,
          passcodeResetCommand: AppLockReset.commandForThisInstall(),
          child: child ?? const SizedBox.shrink(),
        ),
      ),
      home: HostListScreen(
        hostStore: _hostStore,
        credentialStore: _credentialStore,
        knownHosts: _knownHosts,
        sshService: _sshService,
        settingsStore: _settingsStore,
        sessions: _sessions,
        workspace: _workspace,
        tunnels: _tunnels,
        snippetStore: _snippetStore,
        appLock: _appLock,
        backupService: _backupService,
        // The AI settings, per-host access and activity log exist on every
        // platform (the built-in assistant works everywhere); only the
        // pairing and launcher parts need the local channel and hide
        // themselves without it.
        bridge: _bridge,
        bridgeClients: _bridgeClients,
        bridgeAudit: _bridgeAudit,
        claudeConnector: _channelBridge == null ? null : _claudeConnector,
        assistant: _assistant,
        controllerTokens: _controllerTokens,
        fleetPushRegistry: _fleetPushRegistry,
      ),
    );
  }
}
