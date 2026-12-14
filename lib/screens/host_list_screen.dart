import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/l10n.dart';
import '../models/app_settings.dart';
import '../models/host.dart';
import '../models/snippet.dart';
import '../services/app_lock_controller.dart';
import '../services/backup_service.dart';
import '../services/assistant/assistant_service.dart';
import '../services/bridge/bridge_audit.dart';
import '../services/bridge/bridge_cli_connector.dart';
import '../services/bridge/bridge_client_store.dart';
import '../services/bridge_remote/remote_controller_token_store.dart';
import '../services/bridge/bridge_service.dart';
import '../services/credential_store.dart';
import '../services/device_storage.dart';
import '../services/fleet_push_run_registry.dart';
import '../services/headless_dialer.dart';
import '../services/host_grouping.dart';
import '../services/host_store.dart';
import '../services/input_profile.dart';
import '../services/known_hosts_service.dart';
import '../services/layout_breakpoints.dart';
import '../services/quick_connect_parser.dart';
import '../services/session_manager.dart';
import '../services/settings_store.dart';
import '../services/share_intake.dart';
import '../services/snippet_store.dart';
import '../services/ssh_service.dart';
import '../services/terminal_workspace.dart';
import '../services/tunnel_runtime.dart';
import '../theme.dart';
import '../widgets/app_snack.dart';
import '../widgets/command_palette.dart';
import '../widgets/host_key_dialog.dart';
import '../widgets/login_prompt_dialog.dart';
import '../widgets/host_list_presentation.dart';
import '../widgets/quick_connect_bar.dart';
import '../widgets/secure_screen.dart';
import '../widgets/welcome_panel.dart';
import '../widgets/snippet_picker.dart' show runSnippetOnSession;
import 'assistant_chat_screen.dart';
import 'backup_screen.dart';
import 'bridge_shared_hosts_screen.dart';
import 'fleet_push_screen.dart';
import 'fleet_run_screen.dart';
import 'host_edit_screen.dart';
import 'quick_connect_screen.dart';
import 'remote_approvals_screen.dart';
import 'session_screen.dart';
import 'settings_screen.dart';
import 'share_target_screen.dart';
import 'ssh_config_import_screen.dart';
import 'tunnels_screen.dart';

/// Dropdown-free equivalent of `HostEditScreen`'s `_newGroupSentinel`: a
/// group-picker dialog value meaning "prompt for a new name" rather than a
/// real group. The leading space keeps it out of reach of `.trim()`, so it
/// can never collide with an actual group name (always trimmed — see
/// `HostStore.renameGroup`).
const String _newGroupDialogSentinel = ' new-group';

/// The app's home screen: the list of saved hosts.
///
/// Replaces the Phase 1 [ConnectScreen] entirely. Tapping a host connects
/// immediately using its saved credentials; the FAB and each host's overflow
/// menu cover add/edit/delete and forgetting trusted host keys.
///
/// Since v1.3.0 hosts also render inside collapsible group sections (see
/// `services/host_grouping.dart`), with a simple search field that filters
/// across every group and force-expands whichever ones still have a match.
class HostListScreen extends StatefulWidget {
  const HostListScreen({
    super.key,
    required this.hostStore,
    required this.credentialStore,
    required this.knownHosts,
    required this.sshService,
    required this.settingsStore,
    required this.sessions,
    this.workspace,
    this.shareIntake,
    this.snippetStore,
    this.tunnels,
    this.appLock,
    this.backupService,
    this.bridge,
    this.bridgeClients,
    this.bridgeAudit,
    this.claudeConnector,
    this.assistant,
    this.controllerTokens,
    this.fleetPushRegistry,
    this.deviceStorage,
  });

  final HostStore hostStore;
  final CredentialStore credentialStore;
  final KnownHostsService knownHosts;
  final SshService sshService;
  final SettingsStore settingsStore;

  /// Every open session. Built in `main.dart` and passed down, because a
  /// session outlives the route showing it: leaving the sessions screen for
  /// this list is how a second one gets started.
  final SessionManager sessions;

  /// The desktop pane layout, passed straight through to [SessionsScreen].
  /// Held above this route rather than by it so that leaving the sessions
  /// screen — the very thing this list exists for — does not reset the splits.
  /// Null lets the sessions screen build a route-scoped one; mobile never
  /// reads it either way.
  final TerminalWorkspace? workspace;

  /// Where files shared from other apps arrive. The home screen owns this
  /// because it is the one route that is always on the stack — a share can
  /// land while any screen is in front, or with the app not running at all.
  /// Test seam; production builds the channel-backed default.
  final ShareIntake? shareIntake;

  /// Backs snippet management (Settings) and the lightning-bolt picker on
  /// the sessions screen, plus the command palette's snippet results.
  /// Optional, same reasoning as [shareIntake] — a single store instance is
  /// shared across every screen this one pushes so they never see a stale
  /// in-memory copy of each other's edits.
  final SnippetStore? snippetStore;

  /// The saved port forwards and whatever is currently listening for them.
  /// Held above this route, like [sessions] and [workspace], because a
  /// running tunnel must survive going anywhere else in the app. Null hides
  /// the Tunnels affordances entirely.
  final TunnelRuntime? tunnels;

  /// The optional app lock, passed straight through to [SettingsScreen] —
  /// the gate itself lives above the whole app in `main.dart`, so this route
  /// only needs it to render the setting. Null hides that section.
  final AppLockController? appLock;

  /// Backs the Backup row in Settings. Null hides it.
  final BackupService? backupService;

  /// The AI Bridge and the stores behind its Settings section and activity
  /// log. Null where the platform has no bridge, which also hides the "AI
  /// access" switch in the host form.
  final BridgeService? bridge;
  final BridgeClientStore? bridgeClients;
  final BridgeAuditLog? bridgeAudit;
  final ClaudeCliConnector? claudeConnector;

  /// The built-in assistant. Its chat is offered in the app bar only while
  /// the assistant is switched on in Settings. Null hides the entry.
  final AssistantService? assistant;

  /// The controller tokens this phone holds, one per host that is the user's
  /// own computer. Null hides "AI approvals on this computer" from the host
  /// menu.
  final RemoteControllerTokenStore? controllerTokens;

  /// Where a running fleet push is kept reachable once its own setup screen
  /// is left — held above this route like [sessions], so both this screen
  /// (which starts one) and [SessionsScreen] (whose transfer panel offers a
  /// way back into it) share the same instance. Null hides that affordance
  /// entirely; a push started with no registry simply runs to completion
  /// unobserved once its screen is popped.
  final FleetPushRunRegistry? fleetPushRegistry;

  /// Where a host's "Upload files…" picks the files from. Test seam;
  /// production picks the platform default.
  final DeviceStorage? deviceStorage;

  @override
  State<HostListScreen> createState() => _HostListScreenState();
}

class _HostListScreenState extends State<HostListScreen> {
  late Future<List<Host>> _future;

  /// Whether the last load found any saved host. While there are none the
  /// welcome panel stands in for the list, and the search field, the add
  /// button and the select toggle, which act on hosts, are hidden. Starts
  /// true so a returning user does not see them pop in on every launch.
  bool _hasHosts = true;

  /// The quick-connect field's focus, so the welcome panel's button can
  /// move the cursor into the bar above it instead of showing a second field.
  final FocusNode _quickConnectFocus = FocusNode(debugLabel: 'quick connect');

  /// The host currently being connected to, so only its tile shows a
  /// loading state while the rest of the list stays interactive.
  String? _connectingHostId;

  /// Set for the whole of a group's "Connect all", so a tap on a host, or a
  /// second "Connect all", is ignored between one host's dial and the next.
  bool _connectingAll = false;

  /// Which host a "Connect all" is dialling now, for the strip above the
  /// list. The row spinner alone is not enough: a collapsed group has no
  /// rows on screen, and each host can take the whole connect timeout.
  ({Host host, int current, int total})? _connectAllProgress;

  /// Set by the strip's Cancel. The run stops before its next host; the one
  /// already dialling cannot be called back, so it is left to finish.
  bool _connectAllCancelled = false;

  /// Set when the known-hosts store failed its integrity check on load and
  /// was dropped. Re-prompting for every host with no explanation would look
  /// like a bug; this says what actually happened.
  bool _trustStoreReset = false;

  /// Keeps the quick-connect bar's state (a half-typed target) when a
  /// rotation moves the header between pinned and scrolling — see [build].
  final GlobalKey _headerKey = GlobalKey();

  /// Below this window height the quick-connect and search bars scroll away
  /// with the list instead of staying pinned. A phone on its side is ~390dp
  /// tall, and pinned they took half of it, leaving room for one row.
  static const double _pinnedHeaderMinHeight = 560;

  /// Space left under the last host so the add-host button never sits on
  /// top of it: the FAB's 56 plus its 16 margin, and a little more.
  static const double _fabClearance = 88;

  /// Whether the list is showing checkboxes instead of connect-on-tap, for a
  /// fleet-wide "Run command…" or "Push file…". Entered from the toolbar
  /// toggle or a host's own "Select" menu entry; left via the contextual app
  /// bar's close button or Escape.
  bool _selectionMode = false;
  final Set<String> _selectedHostIds = {};

  late final ShareIntake _shareIntake = widget.shareIntake ?? ShareIntake();
  late final SnippetStore _snippetStore = widget.snippetStore ?? SnippetStore();
  late final DeviceStorage _deviceStorage =
      widget.deviceStorage ?? createDefaultDeviceStorage();

  /// So a second `shareAvailable` — or a cold-start share the warm listener
  /// also hears — cannot stack two pickers for the same files.
  bool _shareTargetOpen = false;

  /// Whether the sessions screen is already on the navigator above this route,
  /// so a second connect adds a tab to it rather than stacking a second copy.
  bool _sessionsOpen = false;

  StreamSubscription<void>? _sessionChanges;

  final _searchController = TextEditingController();

  /// Trimmed live value of [_searchController]. Kept as its own field rather
  /// than re-reading the controller everywhere a rebuild needs it.
  String _query = '';

  @override
  void initState() {
    super.initState();
    _future = _loadHosts();
    unawaited(_checkTrustStore());

    // The "still connected" bar has to follow sessions opening, closing and
    // dropping while this list is in front.
    _sessionChanges = widget.sessions.changes.listen((_) {
      if (mounted) setState(() {});
    });

    _shareIntake.listen(_openShareTarget);
    // The cold-start case: the app was launched *by* a share, so the payload
    // is already waiting on the platform side. Asked for after the first
    // frame, because the answer is a route push.
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final files = await _shareIntake.takePending();
      if (files.isNotEmpty) _openShareTarget(files);
    });
  }

  @override
  void dispose() {
    _sessionChanges?.cancel();
    _shareIntake.stop();
    _searchController.dispose();
    _quickConnectFocus.dispose();
    super.dispose();
  }

  Future<void> _openShareTarget(List<PickedLocalFile> files) async {
    if (!mounted || files.isEmpty || _shareTargetOpen) return;
    _shareTargetOpen = true;
    try {
      final opened = await Navigator.of(context).push<bool>(
        MaterialPageRoute<bool>(
          builder: (_) => ShareTargetScreen(
            files: files,
            hostStore: widget.hostStore,
            credentialStore: widget.credentialStore,
            sshService: widget.sshService,
            settingsStore: widget.settingsStore,
            sessions: widget.sessions,
          ),
        ),
      );
      // The picker only opens (or reuses) the session; showing it is this
      // route's job, since this is the route the sessions screen sits on.
      if (opened == true && mounted) await _showSessions();
    } finally {
      _shareTargetOpen = false;
      if (mounted) _refresh();
    }
  }

  /// Brings the sessions screen up, or does nothing if it is already there.
  ///
  /// Pushed from here rather than owned here: popping it comes back to this
  /// list with every session still connected, which is what makes "open a
  /// second server" possible at all.
  Future<void> _showSessions({bool autoOpenSnippetPicker = false}) async {
    if (_sessionsOpen || widget.sessions.isEmpty) return;
    _sessionsOpen = true;
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => SessionsScreen(
            sessions: widget.sessions,
            settingsStore: widget.settingsStore,
            workspace: widget.workspace,
            // "New session" is a trip back to this list. Popping is exactly
            // that, and it keeps the sessions behind it alive.
            onAddSession: () => Navigator.of(context).pop(),
            snippetStore: _snippetStore,
            autoOpenSnippetPicker: autoOpenSnippetPicker,
            tunnels: widget.tunnels,
            fleetPushRegistry: widget.fleetPushRegistry,
            bridgeTerminals: widget.bridge?.terminals,
          ),
        ),
      );
    } finally {
      _sessionsOpen = false;
      if (mounted) _refresh();
    }
  }

  Future<void> _checkTrustStore() async {
    await widget.knownHosts.ensureLoaded();
    final knownHosts = widget.knownHosts;
    if (!mounted ||
        !(knownHosts.integrityFailed || knownHosts.keyUnavailable)) {
      return;
    }
    setState(() => _trustStoreReset = true);
  }

  void _refresh() {
    // Deliberately a block body: with an arrow closure the assignment's value
    // (a Future) becomes the callback's return value, and setState throws
    // "callback argument returned a Future" AFTER running the callback but
    // BEFORE scheduling the rebuild — the field updates, the UI never
    // repaints. Verified live on the emulator via logcat.
    setState(() {
      _future = _loadHosts();
    });
  }

  /// Reads the hosts and records whether there were any, for the parts of
  /// the screen outside the list that depend on it.
  Future<List<Host>> _loadHosts() async {
    final hosts = await widget.hostStore.all();
    if (mounted && _hasHosts != hosts.isNotEmpty) {
      setState(() => _hasHosts = hosts.isNotEmpty);
    }
    return hosts;
  }

  /// Same gotcha as [_refresh]: the future is created first and only then
  /// assigned inside a block-bodied `setState`, so the assignment itself
  /// never becomes the callback's return value. `RefreshIndicator` needs the
  /// `Future` back so it knows when to stop spinning.
  Future<void> _pullToRefresh() async {
    final future = _loadHosts();
    setState(() {
      _future = future;
    });
    await future;
  }

  Future<void> _addHost() => _editForm();

  /// The welcome panel's "Restore a backup": the same screen Settings opens,
  /// with the list reloaded after it, since a restore replaces the hosts.
  Future<void> _openBackup() async {
    final service = widget.backupService;
    if (service == null) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(builder: (_) => BackupScreen(service: service)),
    );
    if (mounted) _refresh();
  }

  /// A new host form started from [host]'s connection fields. Nothing
  /// secret comes along (passwords, keys and passphrases stay in the
  /// credential store under the original's id), and neither do the AI
  /// grants or the last-connected time.
  Future<void> _duplicateHost(Host host) => _editForm(
    template: Host(
      id: widget.hostStore.newId(),
      label: context.l10n.hostListDuplicateName(host.displayName),
      hostname: host.hostname,
      port: host.port,
      username: host.username,
      authMethod: host.authMethod,
      group: host.group,
      colorLabel: host.colorLabel,
      startupCommand: host.startupCommand,
      jumpHostId: host.jumpHostId,
      legacyAlgorithms: host.legacyAlgorithms,
      agentForwarding: host.agentForwarding,
      x11Forwarding: host.x11Forwarding,
      persistentSession: host.persistentSession,
      certificate: host.certificate,
      transport: host.transport,
    ),
  );

  Future<void> _editHost(Host host) => _editForm(host: host);

  Future<void> _editForm({Host? host, Host? template}) async {
    // "Connect without saving" opens a session from inside that form and pops
    // back here; comparing the count is how this route knows to show it,
    // without the form having to reach past itself to a navigator it does not
    // own.
    final before = widget.sessions.length;

    await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => SecureScreen(
          child: HostEditScreen(
            hostStore: widget.hostStore,
            credentialStore: widget.credentialStore,
            sshService: widget.sshService,
            settingsStore: widget.settingsStore,
            sessions: widget.sessions,
            host: host,
            template: template,
            aiBridgeAvailable: widget.bridge != null,
          ),
        ),
      ),
    );
    if (!mounted) return;

    // Refresh unconditionally, the same way _connect() does: HostEditScreen
    // already persisted the host itself before popping (see
    // _HostEditScreenState._save), so the list only has to catch up with
    // disk. Gating this on the popped result is what left the list stale —
    // anything that pops the route without echoing `true` (a system back
    // gesture, a future control that calls a bare Navigator.pop()) skipped
    // the refresh even though the host was saved.
    _refresh();
    if (widget.sessions.length > before) await _showSessions();
  }

  Future<void> _connect(
    Host host, {
    SessionView view = SessionView.terminal,
    List<PickedLocalFile> uploads = const [],
  }) async {
    if (_connectingHostId != null || _connectingAll) return;

    // A second session to the same machine is a legitimate thing to want — a
    // build in one shell and a tail in another is the ordinary case — but it
    // is never what a user means by accident, and it costs a second
    // authentication. So it is asked about rather than assumed either way.
    final existing = widget.sessions.liveForHost(host.id);
    if (existing.isNotEmpty) {
      final choice = await _askAboutExistingSession(host, existing.length);
      if (!mounted || choice == null) return;
      if (choice == _ExistingSession.switchToIt) {
        widget.sessions.select(existing.first.id);
        if (view == SessionView.files) {
          widget.sessions.showView(existing.first.id, view);
        }
        await _showSessions();
        return;
      }
    }

    switch (await _dial(host)) {
      case _Abandoned():
        return;
      case _Connected(:final connection):
        // From here the connection belongs to the session manager, which
        // closes it when the user closes that session — not when this route,
        // or the sessions screen, goes away.
        widget.sessions.open(connection, initialView: view, uploads: uploads);
        await _showSessions();
      case _Failed(:final message, :final details, :final retryable):
        await _showConnectError(
          message,
          details: details,
          onRetry: retryable
              ? () => unawaited(_connect(host, view: view, uploads: uploads))
              : null,
          onEdit: () => _editHost(host),
        );
    }
  }

  /// Signs in to [host] as a tap on it does — its saved credentials, the
  /// host-key dialog, any login prompts and banners — with its row showing
  /// the spinner meanwhile, and stamps it as last connected on success.
  ///
  /// Shared by [_connect] and [_connectAll], which differ only in what they
  /// do with the result: one host's failure is a dialog for one, and a line
  /// in a summary for the other.
  Future<_DialOutcome> _dial(Host host) async {
    setState(() => _connectingHostId = host.id);
    try {
      final credentials = signInCredentials(
        host,
        await widget.credentialStore.load(host.id),
      );
      if (!mounted) return const _Abandoned();
      if (credentials == null) {
        return _Failed(
          context.l10n.hostListNoCredentials,
          details: context.l10n.hostListNoCredentialsDetails,
          retryable: false,
        );
      }

      final login = LoginDialogs(this);
      final connection = await widget.sshService.connect(
        host: host,
        credentials: credentials,
        verifyHostKey: (prompt) async {
          if (!mounted) return false;
          return showHostKeyDialog(context, prompt);
        },
        answerPrompts: login.answer,
        onBanner: login.addBanner,
      );

      if (!mounted) {
        connection.close();
        return const _Abandoned();
      }
      await login.showUnseenBanners();
      if (!mounted) {
        connection.close();
        return const _Abandoned();
      }

      // The handshake (and any host-key prompt) succeeded, so this is a real
      // connection, not just an attempt — record it for "last connected" on
      // the list. Best-effort: a write failure here should not block the
      // session the user is already in.
      // Applied to the host as the store holds it now, not to this screen's
      // older copy: a change made while the connection was being set up
      // (a host taken out of AI access, say) must not be written back over.
      final stamp = DateTime.now();
      unawaited(
        widget.hostStore
            .modify(host.id, (h) => h.copyWith(lastConnectedAt: stamp))
            .catchError((Object _) {}),
      );
      return _Connected(connection);
    } on SshConnectionException catch (e) {
      if (!mounted) return const _Abandoned();
      return _Failed(
        e.message,
        details: e.details,
        // A key turned down on a jump host on the way comes back wrapped as
        // that hop's failure, but it was still the user's own choice.
        hostKeyRejected:
            e is HostKeyRejectedException ||
            (e is JumpHostException && e.phase == JumpHostPhase.hostKey),
      );
    } catch (e) {
      if (!mounted) return const _Abandoned();
      return _Failed(
        context.l10n.hostConnectUnexpectedError,
        details: e.toString(),
      );
    } finally {
      if (mounted) setState(() => _connectingHostId = null);
    }
  }

  /// A group's "Connect all": a session on every host in [section] that has
  /// none yet, signed in to one at a time, so no host's key or password
  /// prompt ever lands on top of another's. A host that fails is noted and
  /// passed over; one whose key the user turned down was their own choice,
  /// so it is passed over without being reported.
  ///
  /// A cancel ends the run early but otherwise as usual: what did connect
  /// stays connected, and only hosts that were tried and failed are named.
  Future<void> _connectAll(HostSection section) async {
    if (_connectingHostId != null || _connectingAll) return;
    // Counted up front so the strip can say "2 of 5" of the hosts this run
    // will actually dial, not of the whole group.
    final pending = [
      for (final host in section.hosts)
        if (widget.sessions.liveForHost(host.id).isEmpty) host,
    ];
    setState(() {
      _connectingAll = true;
      _connectAllCancelled = false;
    });
    final failures = <(Host, _Failed)>[];
    var opened = false;
    try {
      for (final (index, host) in pending.indexed) {
        if (_connectAllCancelled) break;
        // The sessions screen stays reachable meanwhile, so a host can have
        // been opened from there since the list was counted.
        if (widget.sessions.liveForHost(host.id).isNotEmpty) continue;
        setState(
          () => _connectAllProgress = (
            host: host,
            current: index + 1,
            total: pending.length,
          ),
        );
        switch (await _dial(host)) {
          case _Abandoned():
            return;
          case _Connected(:final connection):
            // The first one opened comes to the front and the rest queue
            // behind it, rather than each new tab taking over in turn.
            widget.sessions.open(connection, activate: !opened);
            opened = true;
          case _Failed(hostKeyRejected: true):
            // Turned down by the user, so nothing to report back to them.
            break;
          case final _Failed failure:
            failures.add((host, failure));
        }
      }
    } finally {
      // Cleared before the summary below, so it never opens over a strip
      // still saying a host is connecting.
      _connectingAll = false;
      _connectAllProgress = null;
      _connectAllCancelled = false;
      if (mounted) setState(() {});
    }

    if (!mounted) return;
    if (failures.isNotEmpty) await _showConnectAllFailures(failures);
    if (!mounted) return;
    final anyOpen = section.hosts.any(
      (host) => widget.sessions.liveForHost(host.id).isNotEmpty,
    );
    if (anyOpen) await _showSessions();
  }

  /// The one report at the end of a "Connect all": each host that did not
  /// connect, and why — with the same detail the one-host error dialog
  /// gives, which for an unexpected error is the only real reason there is.
  Future<void> _showConnectAllFailures(List<(Host, _Failed)> failures) {
    return showDialog<void>(
      context: context,
      builder: (context) {
        final theme = Theme.of(context);
        return AlertDialog(
          icon: Icon(Icons.error_outline, color: theme.colorScheme.error),
          title: Text(context.l10n.hostListConnectAllFailed(failures.length)),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final (host, failure) in failures)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          host.displayName,
                          style: theme.textTheme.titleSmall,
                        ),
                        Text(
                          failure.message,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                            height: 1.35,
                          ),
                        ),
                        if (failure.details case final details?) ...[
                          const SizedBox(height: 4),
                          Text(
                            details,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                              fontFamily: AppTheme.monoFontFamily,
                              fontFamilyFallback:
                                  AppTheme.monoFontFamilyFallback,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(MaterialLocalizations.of(context).okButtonLabel),
            ),
          ],
        );
      },
    );
  }

  /// A host's "Upload files…": the files are picked first, then the host's
  /// file browser opens holding them, and the folder they go to is chosen
  /// there. A host already open gets them in the session it has — adding
  /// to what is there is the obvious meaning, so nothing is asked.
  Future<void> _uploadFiles(Host host) async {
    if (_connectingHostId != null || _connectingAll) return;
    final List<PickedLocalFile> files;
    try {
      files = await _deviceStorage.pickFiles();
    } on DeviceStorageException catch (e) {
      if (mounted) showReplacingSnack(context, e.message);
      return;
    }
    if (!mounted || files.isEmpty) return;

    final live = widget.sessions.liveForHost(host.id);
    if (live.isEmpty) {
      await _connect(host, view: SessionView.files, uploads: files);
      return;
    }
    final session = live.first;
    session.controller.requestUpload(files);
    widget.sessions.select(session.id);
    widget.sessions.showView(session.id, SessionView.files);
    await _showSessions();
  }

  /// Asks what "connect" means when this host is already open.
  ///
  /// Null is a cancel, and cancel is the barrier-dismiss default: opening a
  /// second authenticated connection to someone's server is not something a
  /// stray tap outside a dialog should do.
  Future<_ExistingSession?> _askAboutExistingSession(Host host, int count) {
    return showDialog<_ExistingSession>(
      context: context,
      builder: (context) {
        final l10n = context.l10n;
        return AlertDialog(
          title: Text(l10n.hostListAlreadyConnectedTitle),
          content: Text(
            l10n.hostListAlreadyConnectedBody(count, host.displayName),
            style: const TextStyle(height: 1.35),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
            ),
            TextButton(
              onPressed: () =>
                  Navigator.of(context).pop(_ExistingSession.openAnother),
              child: Text(l10n.hostListNewSession),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.of(context).pop(_ExistingSession.switchToIt),
              child: Text(l10n.hostListSwitchToSession),
            ),
          ],
        );
      },
    );
  }

  /// Says why a connection failed, and offers the two ways on from there.
  ///
  /// A wrong password and an unreachable server were both dead ends behind
  /// a lone OK: the fix was in the host's form, a long-press and a menu away,
  /// and trying again meant finding the row again. [onRetry] leads, because
  /// a server still booting or a network just back needs nothing changed;
  /// [onEdit] is for a password or an address that was wrong.
  Future<void> _showConnectError(
    String message, {
    String? details,
    VoidCallback? onRetry,
    VoidCallback? onEdit,
  }) {
    return showDialog<void>(
      context: context,
      builder: (context) {
        final theme = Theme.of(context);
        return AlertDialog(
          icon: Icon(Icons.error_outline, color: theme.colorScheme.error),
          title: Text(context.l10n.hostListConnectErrorTitle),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(message, style: const TextStyle(height: 1.35)),
                if (details != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    details,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      fontFamily: AppTheme.monoFontFamily,
                      fontFamilyFallback: AppTheme.monoFontFamilyFallback,
                    ),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            if (onEdit != null)
              TextButton(
                onPressed: () {
                  Navigator.of(context).pop();
                  onEdit();
                },
                child: Text(context.l10n.hostListEditHostButton),
              ),
            if (onRetry == null)
              FilledButton(
                onPressed: () => Navigator.of(context).pop(),
                child: Text(MaterialLocalizations.of(context).okButtonLabel),
              )
            else ...[
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: Text(MaterialLocalizations.of(context).okButtonLabel),
              ),
              FilledButton(
                onPressed: () {
                  Navigator.of(context).pop();
                  onRetry();
                },
                child: Text(context.l10n.hostListTryAgain),
              ),
            ],
          ],
        );
      },
    );
  }

  /// Puts `user@host` (or `user@host:port` for a non-standard port) on the
  /// clipboard — handy for pasting into a different terminal or a chat when
  /// telling someone else how to reach the same box.
  Future<void> _copyTarget(Host host) async {
    await Clipboard.setData(ClipboardData(text: host.target));
    if (!mounted) return;
    showReplacingSnack(context, context.l10n.hostListCopiedTarget(host.target));
  }

  /// Everything that can be done to one saved host, for the sheet a
  /// long-press opens and the menu a right-click opens alike.
  List<_HostAction> _hostActions(Host host) {
    final l10n = context.l10n;
    return [
      _HostAction(
        icon: Icons.checklist_outlined,
        title: l10n.hostListActionSelect,
        subtitle: l10n.hostListActionSelectSubtitle,
        run: () => _enterSelectionMode(host),
      ),
      _HostAction(
        icon: Icons.folder_outlined,
        title: l10n.hostListActionBrowseFiles,
        subtitle: l10n.hostListActionBrowseFilesSubtitle,
        run: () => _connect(host, view: SessionView.files),
      ),
      _HostAction(
        icon: Icons.upload_file,
        title: l10n.hostListActionUploadFiles,
        subtitle: l10n.hostListActionUploadFilesSubtitle,
        run: () => unawaited(_uploadFiles(host)),
      ),
      if (widget.controllerTokens != null)
        _HostAction(
          icon: Icons.phonelink_lock_outlined,
          title: l10n.hostListActionRemoteApprovals,
          subtitle: l10n.hostListActionRemoteApprovalsSubtitle,
          run: () => unawaited(_openRemoteApprovals(host)),
        ),
      _HostAction(
        icon: Icons.edit_outlined,
        title: l10n.hostListActionEdit,
        run: () => _editHost(host),
      ),
      _HostAction(
        icon: Icons.content_copy_outlined,
        title: l10n.hostListActionDuplicate,
        run: () => unawaited(_duplicateHost(host)),
      ),
      _HostAction(
        icon: Icons.drive_file_move_outline,
        title: l10n.hostListActionMoveToGroup,
        subtitle: host.group ?? l10n.hostListUngrouped,
        run: () => unawaited(_reassignGroup(host)),
      ),
      _HostAction(
        icon: Icons.copy_all_outlined,
        title: l10n.hostListActionCopyTarget,
        subtitle: host.target,
        run: () => unawaited(_copyTarget(host)),
      ),
      _HostAction(
        icon: Icons.key_off_outlined,
        title: l10n.hostListActionForgetKeys,
        subtitle: l10n.hostListActionForgetKeysSubtitle,
        run: () => _forgetHostKeys(host),
      ),
      _HostAction(
        icon: Icons.delete_outline,
        title: MaterialLocalizations.of(context).deleteButtonTooltip,
        destructive: true,
        run: () => _deleteHost(host),
      ),
    ];
  }

  void _showHostActions(Host host) {
    final actions = _hostActions(host);
    showModalBottomSheet<void>(
      context: context,
      // Six actions, most of them two lines tall, come to more than the
      // sheet's default allowance once the window is short — and a Column
      // overflows rather than scrolling, so the last actions became
      // unreachable behind a stripe of overflow warning. A shrink-wrapped
      // list still sizes itself to the content when it fits, and scrolls
      // when it does not.
      isScrollControlled: true,
      builder: (context) {
        final theme = Theme.of(context);
        return SafeArea(
          child: ListView(
            shrinkWrap: true,
            children: [
              for (final action in actions)
                ListTile(
                  leading: Icon(
                    action.icon,
                    color: action.destructive ? theme.colorScheme.error : null,
                  ),
                  title: Text(
                    action.title,
                    style: action.destructive
                        ? TextStyle(color: theme.colorScheme.error)
                        : null,
                  ),
                  subtitle: action.subtitle == null
                      ? null
                      : Text(action.subtitle!),
                  onTap: () {
                    Navigator.of(context).pop();
                    action.run();
                  },
                ),
            ],
          ),
        );
      },
    );
  }

  /// A right-click on a host, or its ⋮ clicked with a mouse: the same
  /// actions as the sheet, as a menu at [anchor] in global coordinates —
  /// where the pointer is, or the button's own rect — because a sheet
  /// sliding up from the bottom of a desktop window is a long way from the
  /// row that was clicked. One line each; the sheet's explanations are for
  /// the first time on a phone, not the hundredth with a mouse.
  Future<void> _showHostMenu(Host host, Rect anchor) async {
    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    final local = overlay.globalToLocal(anchor.topLeft) & anchor.size;
    final theme = Theme.of(context);
    final actions = _hostActions(host);
    final chosen = await showMenu<_HostAction>(
      context: context,
      position: RelativeRect.fromRect(local, Offset.zero & overlay.size),
      items: [
        for (final action in actions) ...[
          if (action.destructive) const PopupMenuDivider(),
          PopupMenuItem<_HostAction>(
            value: action,
            child: Row(
              children: [
                Icon(
                  action.icon,
                  size: 18,
                  color: action.destructive ? theme.colorScheme.error : null,
                ),
                const SizedBox(width: 12),
                Text(
                  action.title,
                  style: action.destructive
                      ? TextStyle(color: theme.colorScheme.error)
                      : null,
                ),
              ],
            ),
          ),
        ],
      ],
    );
    if (!mounted) return;
    chosen?.run();
  }

  // ------------------------------------------------------------ selection

  /// Turns on selection mode: checkboxes replace connect-on-tap across every
  /// presentation (see `widgets/host_list_presentation.dart`), and the app
  /// bar becomes contextual. [initial], when given, starts already checked —
  /// how the host's own "Select" menu entry begins a selection with itself
  /// in it rather than empty.
  void _enterSelectionMode([Host? initial]) {
    setState(() {
      _selectionMode = true;
      _selectedHostIds.clear();
      if (initial != null) _selectedHostIds.add(initial.id);
    });
  }

  void _exitSelectionMode() {
    if (!_selectionMode) return;
    setState(() {
      _selectionMode = false;
      _selectedHostIds.clear();
    });
  }

  void _toggleHostSelected(Host host) {
    setState(() {
      if (!_selectedHostIds.remove(host.id)) _selectedHostIds.add(host.id);
    });
  }

  /// The group header's own checkbox: select every host in [section] at
  /// once, or clear all of them if every one was already checked.
  void _toggleSelectAllInGroup(HostSection section) {
    setState(() {
      final allSelected = section.hosts.every(
        (h) => _selectedHostIds.contains(h.id),
      );
      for (final host in section.hosts) {
        if (allSelected) {
          _selectedHostIds.remove(host.id);
        } else {
          _selectedHostIds.add(host.id);
        }
      }
    });
  }

  /// "Push file…" in the contextual app bar: resolves the checked ids back
  /// to [Host] values (the presentation layer only ever hands back ids) and
  /// pushes the fan-out flow.
  Future<void> _openFleetPush() async {
    if (_selectedHostIds.isEmpty) return;
    final hosts = await _future;
    if (!mounted) return;
    final selected = hosts
        .where((h) => _selectedHostIds.contains(h.id))
        .toList();
    if (selected.isEmpty) return;
    await _openFleetPushFor(selected);
  }

  /// The fan-out push to [hosts] — the checked ones, or a group's from its
  /// own menu.
  Future<void> _openFleetPushFor(List<Host> hosts) async {
    if (hosts.isEmpty) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => FleetPushScreen(
          hosts: hosts,
          sessions: widget.sessions,
          credentialStore: widget.credentialStore,
          sshService: widget.sshService,
          deviceStorage: widget.deviceStorage,
          registry: widget.fleetPushRegistry,
        ),
      ),
    );
    if (mounted) _exitSelectionMode();
  }

  /// "Run command…" — from the selection bar with the checked hosts, or
  /// from a group's own menu with that group's. The screen lets the choice
  /// be changed before anything runs.
  Future<void> _openFleetRun(Set<String> hostIds) async {
    final hosts = await _future;
    if (!mounted) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => FleetRunScreen(
          hosts: hosts,
          initialHostIds: hostIds,
          sessions: widget.sessions,
          credentialStore: widget.credentialStore,
          sshService: widget.sshService,
          snippetStore: _snippetStore,
        ),
      ),
    );
    if (mounted) _exitSelectionMode();
  }

  /// The group-picker used by the host's own "Move to group…" action. A
  /// [SimpleDialog] rather than a dropdown: this is a one-off pick, not a
  /// form field with a save button, so there is nothing to submit — picking
  /// an option closes the dialog immediately.
  Future<void> _reassignGroup(Host host) async {
    final groupNames = await widget.hostStore.groupNames();
    if (!mounted) return;

    final selected = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text(context.l10n.hostListMoveHostTitle(host.displayName)),
        children: [
          _GroupPickOption(
            label: context.l10n.hostListUngrouped,
            selected: host.group == null,
            // Empty string stands for Ungrouped here — distinct from `null`,
            // which showDialog already uses to mean "dismissed".
            onTap: () => Navigator.of(context).pop(''),
          ),
          for (final name in groupNames)
            _GroupPickOption(
              label: name,
              selected: host.group == name,
              onTap: () => Navigator.of(context).pop(name),
            ),
          _GroupPickOption(
            label: context.l10n.hostGroupNewOption,
            selected: false,
            onTap: () => Navigator.of(context).pop(_newGroupDialogSentinel),
          ),
        ],
      ),
    );
    if (selected == null || !mounted) return;

    String? newGroup;
    if (selected == _newGroupDialogSentinel) {
      final created = await _promptGroupName(
        title: context.l10n.hostGroupNewTitle,
      );
      if (created == null || !mounted) return;
      newGroup = created;
    } else if (selected.isEmpty) {
      newGroup = null;
    } else {
      newGroup = selected;
    }

    if (newGroup == host.group) return;
    await widget.hostStore.modify(host.id, (h) => h.withGroup(newGroup));
    if (!mounted) return;
    _refresh();
  }

  /// Backs both "New group…" (blank [initialName]) and the group header's
  /// "Rename group" (pre-filled). Returns the trimmed name, or null if the
  /// dialog was cancelled or the input was left blank.
  Future<String?> _promptGroupName({
    required String title,
    String initialName = '',
  }) {
    final controller = TextEditingController(text: initialName);
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: controller,
          autofocus: true,
          textCapitalization: TextCapitalization.words,
          decoration: InputDecoration(
            labelText: context.l10n.hostGroupNameLabel,
          ),
          onSubmitted: (value) {
            final trimmed = value.trim();
            if (trimmed.isNotEmpty) Navigator.of(context).pop(trimmed);
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
          ),
          FilledButton(
            onPressed: () {
              final trimmed = controller.text.trim();
              if (trimmed.isNotEmpty) Navigator.of(context).pop(trimmed);
            },
            child: Text(MaterialLocalizations.of(context).saveButtonLabel),
          ),
        ],
      ),
    ).whenComplete(controller.dispose);
  }

  Future<void> _renameGroup(String name) async {
    final newName = await _promptGroupName(
      title: context.l10n.hostGroupRename,
      initialName: name,
    );
    if (newName == null || newName == name || !mounted) return;

    await widget.hostStore.renameGroup(name, newName);
    // Carries the collapsed/expanded state over to the renamed key — without
    // this a rename would silently pop a collapsed section back open, since
    // the new name would not be in the persisted set.
    await _moveCollapsedKey(from: name, to: newName);
    if (!mounted) return;
    _refresh();
  }

  Future<void> _deleteGroup(String name) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) {
        final theme = Theme.of(context);
        return AlertDialog(
          title: Text(context.l10n.hostListDeleteGroupTitle),
          content: Text(
            context.l10n.hostListDeleteGroupBody(name),
            style: const TextStyle(height: 1.35),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: theme.colorScheme.error,
              ),
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(
                MaterialLocalizations.of(context).deleteButtonTooltip,
              ),
            ),
          ],
        );
      },
    );
    if (confirmed != true) return;

    await widget.hostStore.deleteGroup(name);
    await _forgetCollapsedKey(name);
    if (!mounted) return;
    _refresh();
  }

  Future<void> _toggleSection(HostSection section) async {
    final key = section.settingsKey;
    final current = widget.settingsStore.current.collapsedGroups;
    final next = {...current};
    if (!next.remove(key)) next.add(key);
    await widget.settingsStore.update((s) => s.copyWith(collapsedGroups: next));
    if (mounted) setState(() {});
  }

  Future<void> _moveCollapsedKey({
    required String from,
    required String to,
  }) async {
    final current = widget.settingsStore.current.collapsedGroups;
    if (!current.contains(from)) return;
    final next = {...current}
      ..remove(from)
      ..add(to);
    await widget.settingsStore.update((s) => s.copyWith(collapsedGroups: next));
  }

  Future<void> _forgetCollapsedKey(String key) async {
    final current = widget.settingsStore.current.collapsedGroups;
    if (!current.contains(key)) return;
    final next = {...current}..remove(key);
    await widget.settingsStore.update((s) => s.copyWith(collapsedGroups: next));
  }

  Future<void> _forgetHostKeys(Host host) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.l10n.hostListForgetKeysTitle),
        content: Text(
          context.l10n.hostListForgetKeysBody('${host.hostname}:${host.port}'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(context.l10n.hostListForgetButton),
          ),
        ],
      ),
    );

    if (confirmed != true) return;
    await widget.knownHosts.forgetHost(host.hostname, host.port);
    if (!mounted) return;
    showReplacingSnack(
      context,
      context.l10n.hostListForgotKeys(host.displayName),
    );
  }

  Future<void> _deleteHost(Host host) async {
    var forgetKeys = false;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) {
          final theme = Theme.of(context);
          return AlertDialog(
            title: Text(context.l10n.hostListDeleteHostTitle),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  context.l10n.hostListDeleteHostBody(host.displayName),
                  style: const TextStyle(height: 1.35),
                ),
                CheckboxListTile(
                  value: forgetKeys,
                  onChanged: (value) =>
                      setDialogState(() => forgetKeys = value ?? false),
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text(
                    context.l10n.hostListDeleteHostForgetKeys,
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: Text(
                  MaterialLocalizations.of(context).cancelButtonLabel,
                ),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: theme.colorScheme.error,
                ),
                onPressed: () => Navigator.of(context).pop(true),
                child: Text(
                  MaterialLocalizations.of(context).deleteButtonTooltip,
                ),
              ),
            ],
          );
        },
      ),
    );

    if (confirmed != true) return;

    await widget.hostStore.delete(host.id);
    await widget.credentialStore.delete(host.id);
    // The computer's controller token goes with the host that held it, on a
    // best-effort basis: the host is already deleted.
    await widget.controllerTokens?.deleteQuietly(host.id);
    if (forgetKeys) {
      await widget.knownHosts.forgetHost(host.hostname, host.port);
    }
    if (!mounted) return;
    _refresh();
  }

  /// "AI approvals on this computer": the remote control of the host's AI
  /// Bridge. Signs in with what is saved and nobody to ask, so no terminal
  /// opens and no prompt can appear; the screen says when that is not enough.
  Future<void> _openRemoteApprovals(Host host) async {
    final tokens = widget.controllerTokens;
    if (tokens == null) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => RemoteApprovalsScreen(
          host: host,
          tokens: tokens,
          open: headlessRemoteLinkOpener(
            credentials: widget.credentialStore.loadQuiet,
            dialer: HeadlessDialer(widget.sshService).dial,
          ),
        ),
      ),
    );
  }

  Future<void> _openSettings() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => SettingsScreen(
          settingsStore: widget.settingsStore,
          knownHosts: widget.knownHosts,
          snippetStore: _snippetStore,
          tunnels: widget.tunnels,
          hostStore: widget.hostStore,
          appLock: widget.appLock,
          backupService: widget.backupService,
          bridge: widget.bridge,
          bridgeClients: widget.bridgeClients,
          bridgeAudit: widget.bridgeAudit,
          claudeConnector: widget.claudeConnector,
          assistant: widget.assistant,
        ),
      ),
    );
    // What Settings may have changed (hosts shared with the AI Bridge, a
    // restored backup) must not be read from this list's older copy.
    if (mounted) _refresh();
  }

  /// The chat with the built-in assistant. It ends with the route; the
  /// approval cards it raises come from the app-wide approval host.
  Future<void> _openAssistant() async {
    final assistant = widget.assistant;
    if (assistant == null) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => AssistantChatScreen(
          service: assistant,
          hostStore: widget.hostStore,
          onOpenSettings: () => unawaited(_openSettings()),
          onOpenSharedHosts: () => Navigator.of(context).push<void>(
            MaterialPageRoute<void>(
              builder: (_) =>
                  BridgeSharedHostsScreen(hostStore: widget.hostStore),
            ),
          ),
        ),
      ),
    );
    if (mounted) _refresh();
  }

  /// The tunnel manager. Pushed rather than owned here, the same way the
  /// sessions screen is: popping it comes back to this list with every
  /// forward still listening.
  Future<void> _openTunnels() async {
    final tunnels = widget.tunnels;
    if (tunnels == null) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => TunnelsScreen(
          tunnels: tunnels,
          hostStore: widget.hostStore,
          uiStyle: widget.settingsStore.current.uiStyle,
        ),
      ),
    );
    if (mounted) setState(() {});
  }

  /// Whether there is an `~/.ssh/config` to import: a property of the
  /// operating system's file system, not of the hands on the device — a DeX
  /// desk has a mouse and a keyboard and still no `~/.ssh` to read. The one
  /// platform gate on this screen that stays a platform gate; what the
  /// keyboard and pointer change is read from `input_profile.dart`.
  static bool _hasSshConfigFile(BuildContext context) {
    switch (Theme.of(context).platform) {
      case TargetPlatform.linux:
      case TargetPlatform.macOS:
      case TargetPlatform.windows:
        return true;
      case TargetPlatform.android:
      case TargetPlatform.iOS:
      case TargetPlatform.fuchsia:
        return false;
    }
  }

  /// FEATURE 2: parses to a target already, so this only has to prompt for
  /// credentials and connect — see `quick_connect_screen.dart`. Mirrors
  /// `_editForm`'s "did a session open while that screen was up" check,
  /// since a quick connection also has no result value worth trusting on its
  /// own (a plain back gesture pops with nothing either).
  Future<void> _quickConnect(QuickConnectTarget target) async {
    final before = widget.sessions.length;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => QuickConnectScreen(
          target: target,
          sshService: widget.sshService,
          sessions: widget.sessions,
          hostStore: widget.hostStore,
          credentialStore: widget.credentialStore,
        ),
      ),
    );
    if (!mounted) return;
    if (widget.sessions.length > before) await _showSessions();
  }

  /// FEATURE 3: the overflow menu's "Import from ~/.ssh/config".
  Future<void> _importSshConfig() async {
    final imported = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => SshConfigImportScreen(hostStore: widget.hostStore),
      ),
    );
    if (!mounted) return;
    if (imported == true) _refresh();
  }

  /// FEATURE 4: Ctrl+K / Cmd+K. Builds the full result set fresh each time
  /// rather than caching it — hosts and snippets can change between two
  /// palette opens, and neither list is ever long enough for that to cost
  /// anything.
  Future<void> _openCommandPalette() async {
    final hosts = await _future;
    final snippets = await _snippetStore.all();
    if (!mounted) return;

    final active = widget.sessions.active;
    final sessionActive = active != null && !active.isClosed;
    final sshConfig = _hasSshConfigFile(context);
    final l10n = context.l10n;

    final items = <PaletteItem>[
      for (final host in hosts)
        PaletteItem(
          kind: PaletteItemKind.host,
          title: host.displayName,
          subtitle: host.target,
          onSelect: () => unawaited(_connect(host)),
        ),
      for (final snippet in snippets)
        PaletteItem(
          kind: PaletteItemKind.snippet,
          title: snippet.name,
          subtitle: snippet.command,
          enabled: sessionActive,
          hint: sessionActive ? null : l10n.hostListPaletteNeedsSession,
          onSelect: () => _runSnippetFromPalette(snippet),
        ),
      PaletteItem(
        kind: PaletteItemKind.action,
        title: l10n.hostListPaletteNewHost,
        onSelect: () => unawaited(_addHost()),
      ),
      if (sshConfig)
        PaletteItem(
          kind: PaletteItemKind.action,
          title: l10n.hostListPaletteImportSshConfig,
          onSelect: () => unawaited(_importSshConfig()),
        ),
      if (widget.tunnels != null)
        PaletteItem(
          kind: PaletteItemKind.action,
          title: l10n.hostListTunnels,
          onSelect: () => unawaited(_openTunnels()),
        ),
      PaletteItem(
        kind: PaletteItemKind.action,
        title: l10n.hostListSettings,
        onSelect: _openSettings,
      ),
    ];

    if (!mounted) return;
    unawaited(showCommandPalette(context, items: items));
  }

  /// A snippet chosen straight from the palette skips its own list UI (the
  /// palette already was that search-and-pick step) and fires directly at
  /// the active session, the same way `showSnippetPicker`'s list does.
  void _runSnippetFromPalette(Snippet snippet) {
    final active = widget.sessions.active;
    if (active == null || active.isClosed) return;
    unawaited(_showSessions());
    unawaited(
      runSnippetOnSession(
        context,
        snippet: snippet,
        session: active.controller,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final sshConfig = _hasSshConfigFile(context);
    final pinHeader =
        MediaQuery.sizeOf(context).height >= _pinnedHeaderMinHeight;
    final header = KeyedSubtree(
      key: _headerKey,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!_selectionMode)
            QuickConnectBar(
              focusNode: _quickConnectFocus,
              onTarget: (target) => unawaited(_quickConnect(target)),
            ),
          if (_hasHosts) _buildSearchField(),
        ],
      ),
    );

    // Ctrl+K / Cmd+K (FEATURE 4), wired locally rather than in `main.dart` —
    // `Focus(autofocus: true)` gives the shortcut something focused to
    // bubble up from as soon as this screen appears, before the user has
    // clicked anything.
    return Shortcuts(
      shortcuts: <LogicalKeySet, Intent>{
        LogicalKeySet(LogicalKeyboardKey.control, LogicalKeyboardKey.keyK):
            const _OpenPaletteIntent(),
        LogicalKeySet(LogicalKeyboardKey.meta, LogicalKeyboardKey.keyK):
            const _OpenPaletteIntent(),
        // A no-op outside selection mode — `_exitSelectionMode` already
        // guards on `_selectionMode` — so this binding is safe to leave
        // active the whole time this screen is up.
        LogicalKeySet(LogicalKeyboardKey.escape): const _ExitSelectionIntent(),
      },
      child: Actions(
        actions: <Type, Action<Intent>>{
          _OpenPaletteIntent: CallbackAction<_OpenPaletteIntent>(
            onInvoke: (intent) {
              unawaited(_openCommandPalette());
              return null;
            },
          ),
          _ExitSelectionIntent: CallbackAction<_ExitSelectionIntent>(
            onInvoke: (intent) {
              _exitSelectionMode();
              return null;
            },
          ),
        },
        child: Focus(
          autofocus: true,
          child: Scaffold(
            appBar: _selectionMode
                ? _buildSelectionAppBar()
                : AppBar(
                    // Shrinks rather than truncating to "SecureShell …" on a
                    // narrow phone with large text.
                    title: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: AlignmentDirectional.centerStart,
                      child: Text(l10n.appTitle),
                    ),
                    actions: [
                      if (_hasHosts)
                        IconButton(
                          tooltip: l10n.hostListSelectHosts,
                          icon: const Icon(Icons.checklist_outlined),
                          onPressed: () => _enterSelectionMode(),
                        ),
                      if (sshConfig)
                        PopupMenuButton<_HostListMenuAction>(
                          tooltip: MaterialLocalizations.of(
                            context,
                          ).moreButtonTooltip,
                          onSelected: (action) {
                            switch (action) {
                              case _HostListMenuAction.importSshConfig:
                                unawaited(_importSshConfig());
                            }
                          },
                          itemBuilder: (context) => [
                            PopupMenuItem(
                              value: _HostListMenuAction.importSshConfig,
                              child: Text(l10n.sshConfigImportTitle),
                            ),
                          ],
                        ),
                      if (widget.assistant != null)
                        StreamBuilder<AppSettings>(
                          initialData: widget.settingsStore.current,
                          stream: widget.settingsStore.changes,
                          builder: (context, snapshot) =>
                              (snapshot.data?.assistantEnabled ?? false)
                              ? IconButton(
                                  tooltip: l10n.assistantChatTitle,
                                  icon: const Icon(Icons.smart_toy_outlined),
                                  onPressed: () => unawaited(_openAssistant()),
                                )
                              : const SizedBox.shrink(),
                        ),
                      if (widget.tunnels != null)
                        IconButton(
                          tooltip: l10n.hostListTunnels,
                          icon: const Icon(Icons.swap_horiz),
                          onPressed: () => unawaited(_openTunnels()),
                        ),
                      IconButton(
                        tooltip: l10n.hostListSettings,
                        icon: const Icon(Icons.settings_outlined),
                        onPressed: _openSettings,
                      ),
                    ],
                  ),
            body: SafeArea(
              child: Column(
                children: [
                  if (_trustStoreReset)
                    _TrustStoreResetBanner(
                      onDismiss: () => setState(() => _trustStoreReset = false),
                      keyringLocked: widget.knownHosts.keyUnavailable,
                    ),
                  // Above the sessions bar rather than below it, so the
                  // first host to connect does not push it down mid-run.
                  if (_connectAllProgress case final progress?)
                    _ConnectAllProgressBar(
                      host: progress.host.displayName,
                      current: progress.current,
                      total: progress.total,
                      onCancel: _connectAllCancelled
                          ? null
                          : () => setState(() => _connectAllCancelled = true),
                    ),
                  // Leaving the sessions screen keeps the connections up,
                  // which is what makes opening a second server possible —
                  // and would be an invisible state if this bar did not say
                  // so.
                  if (widget.sessions.isNotEmpty)
                    _OpenSessionsBar(
                      total: widget.sessions.length,
                      live: widget.sessions.liveCount,
                      onResume: () => unawaited(_showSessions()),
                    ),
                  if (pinHeader) header,
                  Expanded(
                    child: _buildHostList(
                      scrollingHeader: pinHeader ? null : header,
                    ),
                  ),
                ],
              ),
            ),
            floatingActionButton: _selectionMode || !_hasHosts
                ? null
                : MediaQuery.sizeOf(context).width >=
                      WindowSizeClass.mediumBreakpoint
                ? FloatingActionButton.extended(
                    onPressed: _addHost,
                    icon: const Icon(Icons.add),
                    label: Text(l10n.hostListAddHost),
                  )
                : FloatingActionButton(
                    onPressed: _addHost,
                    tooltip: l10n.hostListAddHost,
                    child: const Icon(Icons.add),
                  ),
          ),
        ),
      ),
    );
  }

  /// The contextual app bar shown while [_selectionMode] is on: a close
  /// button in place of the title's usual leading space, a live count, and
  /// the fleet actions: run a command, push a file.
  AppBar _buildSelectionAppBar() {
    final count = _selectedHostIds.length;
    final l10n = context.l10n;
    return AppBar(
      leading: IconButton(
        tooltip: l10n.hostListCancelSelection,
        icon: const Icon(Icons.close),
        onPressed: _exitSelectionMode,
      ),
      title: Text(
        count == 0
            ? l10n.hostListSelectHosts
            : l10n.hostListSelectedCount(count),
      ),
      actions: [
        IconButton(
          tooltip: l10n.hostListRunCommand,
          icon: const Icon(Icons.terminal),
          onPressed: count == 0
              ? null
              : () => unawaited(_openFleetRun({..._selectedHostIds})),
        ),
        IconButton(
          tooltip: l10n.hostListPushFile,
          icon: const Icon(Icons.upload_file_outlined),
          onPressed: count == 0 ? null : () => unawaited(_openFleetPush()),
        ),
      ],
    );
  }

  Widget _buildSearchField() {
    // Ctrl+K works without a keyboard being seen — there is just nothing to
    // press it on — so the hint names it only where there is.
    final palette = Theme.of(context).platform == TargetPlatform.macOS
        ? '⌘K'
        : 'Ctrl+K';
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: TextField(
        controller: _searchController,
        decoration: InputDecoration(
          isDense: true,
          hintText: InputProfile.of(context).keyboard
              ? context.l10n.hostListSearchHintWithShortcut(palette)
              : context.l10n.hostListSearchHint,
          prefixIcon: const Icon(Icons.search, size: 20),
          suffixIcon: _query.isEmpty
              ? null
              : IconButton(
                  tooltip: context.l10n.hostListClearSearch,
                  icon: const Icon(Icons.clear, size: 18),
                  onPressed: () {
                    _searchController.clear();
                    setState(() => _query = '');
                  },
                ),
        ),
        onChanged: (value) => setState(() => _query = value),
      ),
    );
  }

  /// [scrollingHeader], when given, goes at the top of the scroll view — the
  /// short-window case in [build] — rather than pinned above it.
  Widget _buildHostList({Widget? scrollingHeader}) {
    final width = MediaQuery.sizeOf(context).width;
    // As a factor, for the grid's cell height; TextScaler can be nonlinear,
    // so measure it at body size.
    final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;

    return FutureBuilder<List<Host>>(
      future: _future,
      builder: (context, snapshot) {
        if (!snapshot.hasData) {
          const spinner = Center(child: CircularProgressIndicator());
          if (scrollingHeader == null) return spinner;
          return Column(
            children: [
              scrollingHeader,
              const Expanded(child: spinner),
            ],
          );
        }
        final hosts = snapshot.data!;
        final sections = HostGrouping.buildSections(hosts, query: _query);
        // While searching, every section still on screen already matched the
        // query — auto-expanding it is what surfaces the hit without the
        // user having to also go find and tap its (possibly collapsed)
        // header.
        final searching = _query.trim().isNotEmpty;
        final liveHostIds = {
          for (final session in widget.sessions.sessions)
            if (!session.isClosed) session.host.id,
        };
        final recents = searching || _selectionMode
            ? const <Host>[]
            : HostRecentsRow.pick(hosts, width: width);

        // A CustomScrollView with AlwaysScrollableScrollPhysics — rather than
        // gating RefreshIndicator's child on hosts.isEmpty — is what lets
        // pull-to-refresh work even from the empty-state illustration, the
        // same trick file_browser_pane.dart uses for its own empty directory.
        return RefreshIndicator(
          onRefresh: _pullToRefresh,
          child: CustomScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            slivers: [
              if (scrollingHeader != null)
                SliverToBoxAdapter(child: scrollingHeader),
              if (hosts.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: WelcomePanel(
                    onAddHost: _addHost,
                    onQuickConnect: _quickConnectFocus.requestFocus,
                    onImportSshConfig: _hasSshConfigFile(context)
                        ? () => unawaited(_importSshConfig())
                        : null,
                    onRestoreBackup: widget.backupService == null
                        ? null
                        : () => unawaited(_openBackup()),
                  ),
                )
              else if (sections.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: _NoSearchResults(query: _query.trim()),
                )
              else ...[
                if (recents.isNotEmpty)
                  SliverToBoxAdapter(
                    child: HostRecentsRow(
                      recents: recents,
                      liveHostIds: liveHostIds,
                      onConnect: _connect,
                      onHostMenu: _showHostActions,
                      onHostContextMenu: (host, anchor) =>
                          unawaited(_showHostMenu(host, anchor)),
                    ),
                  ),
                // The structural layout — grouped grid, dense table, airy
                // cards or a flat list — is chosen entirely inside this call,
                // by the active UiStyle and the window's breakpoint. This
                // screen only ever hands over data and callbacks; see
                // `widgets/host_list_presentation.dart` for the four idioms.
                ...HostListPresentation.buildSectionSlivers(
                  liveHostIds: liveHostIds,
                  sections: sections,
                  style: widget.settingsStore.current.uiStyle,
                  width: width,
                  searching: searching,
                  isCollapsed: (section) =>
                      !searching &&
                      widget.settingsStore.current.collapsedGroups.contains(
                        section.settingsKey,
                      ),
                  connectingHostId: _connectingHostId,
                  selectionMode: _selectionMode,
                  selectedHostIds: _selectedHostIds,
                  actions: HostListActions(
                    onToggleSection: _toggleSection,
                    onRenameGroup: _renameGroup,
                    onDeleteGroup: _deleteGroup,
                    onConnect: _connect,
                    onHostMenu: _showHostActions,
                    onHostContextMenu: (host, anchor) =>
                        unawaited(_showHostMenu(host, anchor)),
                    onToggleSelect: _toggleHostSelected,
                    onSelectAllInGroup: _toggleSelectAllInGroup,
                    onRunCommandInGroup: (section) => unawaited(
                      _openFleetRun({for (final h in section.hosts) h.id}),
                    ),
                    onConnectAllInGroup: (section) =>
                        unawaited(_connectAll(section)),
                    onPushFilesToGroup: (section) =>
                        unawaited(_openFleetPushFor([...section.hosts])),
                  ),
                  textScale: textScale,
                ),
              ],
              if (sections.isNotEmpty && !_selectionMode)
                const SliverToBoxAdapter(
                  child: SizedBox(height: _fabClearance),
                ),
            ],
          ),
        );
      },
    );
  }
}

/// One tappable row in the "Move to group…" dialog.
class _GroupPickOption extends StatelessWidget {
  const _GroupPickOption({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SimpleDialogOption(
      onPressed: onTap,
      child: Row(
        children: [
          SizedBox(
            width: 24,
            child: selected
                ? Icon(Icons.check, size: 18, color: theme.colorScheme.primary)
                : null,
          ),
          const SizedBox(width: 8),
          Expanded(child: Text(label)),
        ],
      ),
    );
  }
}

/// What "connect" should mean when the host is already open.
enum _ExistingSession { switchToIt, openAnother }

/// How one [_HostListScreenState._dial] ended.
sealed class _DialOutcome {
  const _DialOutcome();
}

/// Signed in. The connection is the caller's to hand to the session manager.
final class _Connected extends _DialOutcome {
  const _Connected(this.connection);

  final SshConnection connection;
}

/// Did not connect, worded for the error dialog.
final class _Failed extends _DialOutcome {
  const _Failed(
    this.message, {
    this.details,
    this.retryable = true,
    this.hostKeyRejected = false,
  });

  final String message;
  final String? details;

  /// False when trying again would fail the same way: there is nothing
  /// saved to sign in with.
  final bool retryable;

  /// The user turned down the server's key.
  final bool hostKeyRejected;
}

/// The screen went away part-way, so there is nobody left to tell.
final class _Abandoned extends _DialOutcome {
  const _Abandoned();
}

/// The overflow menu's one entry today (FEATURE 3). An enum rather than a
/// bare callback so `PopupMenuButton`'s `onSelected` stays a plain switch —
/// the shape every other `PopupMenuButton` in Flutter code tends to take.
enum _HostListMenuAction { importSshConfig }

/// Ctrl+K / Cmd+K — see the `Shortcuts`/`Actions` pair in `build()`.
class _OpenPaletteIntent extends Intent {
  const _OpenPaletteIntent();
}

/// Escape — leaves selection mode. See the `Shortcuts`/`Actions` pair in
/// `build()`.
class _ExitSelectionIntent extends Intent {
  const _ExitSelectionIntent();
}

/// The way back to sessions that are still connected behind this list.
class _OpenSessionsBar extends StatelessWidget {
  const _OpenSessionsBar({
    required this.total,
    required this.live,
    required this.onResume,
  });

  final int total;
  final int live;
  final VoidCallback onResume;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // A tab whose transport has dropped is still a tab, and saying "2
    // connected" when one of them is dead would be the sort of small lie that
    // costs a user a command.
    final dropped = total - live;
    final l10n = context.l10n;
    final label = live == 0
        ? l10n.hostListSessionsDisconnected(total)
        : [
            l10n.hostListSessionsConnected(live),
            if (dropped > 0) l10n.hostListSessionsDropped(dropped),
          ].join(' · ');

    return Material(
      color: theme.colorScheme.primary.withValues(alpha: 0.12),
      child: InkWell(
        onTap: onResume,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
          child: Row(
            children: [
              Icon(
                Icons.terminal,
                size: 18,
                color: live == 0
                    ? theme.colorScheme.error
                    : theme.colorScheme.primary,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  label,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton(onPressed: onResume, child: Text(l10n.hostListResume)),
            ],
          ),
        ),
      ),
    );
  }
}

/// What a group's "Connect all" is doing, and the way to stop it.
class _ConnectAllProgressBar extends StatelessWidget {
  const _ConnectAllProgressBar({
    required this.host,
    required this.current,
    required this.total,
    required this.onCancel,
  });

  final String host;
  final int current;
  final int total;

  /// Null once cancel has been asked for: the host already dialling still
  /// has to finish, and a button that looked live meanwhile would invite
  /// pressing it again.
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.primary.withValues(alpha: 0.12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 4, 8, 4),
            child: Row(
              children: [
                Icon(
                  Icons.lan_outlined,
                  size: 18,
                  color: theme.colorScheme.primary,
                ),
                const SizedBox(width: 10),
                Expanded(
                  // Read out as it changes, since a screen reader user has
                  // no spinner to watch either.
                  child: Semantics(
                    liveRegion: true,
                    // Wraps rather than ellipsizes: the count comes last in
                    // most languages, so a long target or large text would
                    // otherwise cut the "2 of 5" first.
                    child: Text(
                      context.l10n.hostListConnectAllProgress(
                        host,
                        current,
                        total,
                      ),
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
                TextButton(
                  onPressed: onCancel,
                  child: Text(
                    MaterialLocalizations.of(context).cancelButtonLabel,
                  ),
                ),
              ],
            ),
          ),
          // Indeterminate: a host can sit at one place for the whole connect
          // timeout, and the count is already in the text.
          const LinearProgressIndicator(minHeight: 2),
        ],
      ),
    );
  }
}

/// Shown once when known_hosts.json failed its HMAC check and was set aside
/// — or, with [keyringLocked], could not be checked at all this session.
///
/// A notice rather than an alarm: by the time it shows, nothing is trusted
/// that should not be, and the next step is the ordinary one of confirming a
/// server's key. A keyring that only lost its key never gets here at all —
/// see `IntegrityVerdict.rekeyed`.
class _TrustStoreResetBanner extends StatelessWidget {
  const _TrustStoreResetBanner({
    required this.onDismiss,
    required this.keyringLocked,
  });

  final VoidCallback onDismiss;

  /// The integrity key could not be read, so the store on disk is intact but
  /// unusable until the keyring is — and nothing accepted now is saved.
  final bool keyringLocked;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.tertiaryContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              Icons.shield_outlined,
              color: theme.colorScheme.onTertiaryContainer,
              size: 20,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                keyringLocked
                    ? context.l10n.hostListKeyringLocked
                    : context.l10n.hostListTrustStoreReset,
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.35,
                  color: theme.colorScheme.onTertiaryContainer,
                ),
              ),
            ),
            IconButton(
              tooltip: context.l10n.hostListDismiss,
              icon: const Icon(Icons.close, size: 18),
              onPressed: onDismiss,
            ),
          ],
        ),
      ),
    );
  }
}

/// Shown instead of the host list when there are saved hosts but none of
/// them match the search field.
class _NoSearchResults extends StatelessWidget {
  const _NoSearchResults({required this.query});

  final String query;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.search_off,
              size: 56,
              color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.6),
            ),
            const SizedBox(height: 16),
            Text(
              context.l10n.hostListNoMatches(query),
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium,
            ),
          ],
        ),
      ),
    );
  }
}

/// One thing that can be done to a saved host, shown as a sheet row or a
/// menu item.
class _HostAction {
  const _HostAction({
    required this.icon,
    required this.title,
    required this.run,
    this.subtitle,
    this.destructive = false,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final VoidCallback run;

  /// Drawn in the error colour, after a divider in the menu: the row that
  /// cannot be taken back.
  final bool destructive;
}
