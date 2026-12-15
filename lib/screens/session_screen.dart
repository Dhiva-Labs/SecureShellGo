import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:flutter/services.dart' show HardwareKeyboard;

import '../l10n/l10n.dart';
import '../models/app_settings.dart';
import '../services/broadcast_input.dart';
import '../services/device_storage.dart';
import '../services/display_hinge.dart';
import '../services/fleet_push_run_registry.dart';
import '../services/bridge/bridge_terminals.dart';
import '../services/input_profile.dart';
import '../services/keep_awake.dart';
import '../services/layout_breakpoints.dart';
import '../services/session_controller.dart';
import '../services/session_manager.dart';
import '../services/settings_store.dart';
import '../services/snippet_store.dart';
import '../services/terminal_workspace.dart';
import '../services/transfer_hub.dart';
import '../services/transfer_queue.dart';
import '../services/tunnel_runtime.dart';
import '../services/visible_text.dart';
import '../theme.dart';
import '../widgets/app_snack.dart';
import '../widgets/connection_security_dialog.dart';
import '../widgets/hinge_split.dart';
import '../widgets/session_banners.dart';
import '../widgets/session_log_actions.dart';
import '../widgets/session_shortcuts.dart';
import '../widgets/snippet_picker.dart';
import '../widgets/transfer_hub_panel.dart';
import '../widgets/transfer_panel.dart';
import '../widgets/tunnel_indicator.dart';
import 'file_browser_pane.dart';
import 'fleet_push_screen.dart';
import 'log_viewer_screen.dart';
import 'remote_app_launcher.dart';
import 'remote_desktop_launch.dart';
import 'server_stats_screen.dart';
import 'services_screen.dart';
import 'terminal_pane.dart';
import 'workspace_view.dart';

/// Every open session, as tabs over one screen.
///
/// Phase 3 lifted ownership of the connection out of the terminal and into a
/// `SessionController` held by this screen; Phase 12 lifts it one level
/// further, out of the widget tree and into [SessionManager]. The reason is
/// the same shape as last time: as long as the route owned the session, the
/// only way to reach the host list — which is where a *second* session comes
/// from — was to tear the first one down.
///
/// So this screen owns nothing but the view now. Popping it leaves the
/// sessions connected and takes the user back to the host list, which says so;
/// closing a tab is what ends a session, and closing the last one is what
/// brings the foreground service down and pops this route.
///
/// Every open session is in the widget tree at once, inside an [IndexedStack].
/// That is not an optimisation — it is the requirement: a `htop` in the
/// session behind this one keeps running, keeps redrawing into its own
/// `Terminal`, and is exactly where it was when its tab comes back to the
/// front, because its `TerminalPane` was never disposed.
///
/// Phase 13 adds a second body for a mouse: the split workspace, where up to
/// four panes each show a session and the rest wait in the tab strip. The
/// bargain above is unchanged there — a session with no pane of its own is
/// still built, still laid out at full size, and merely not painted. Touch
/// alone never builds a workspace at all; see [_workspaceOn].
class SessionsScreen extends StatefulWidget {
  const SessionsScreen({
    super.key,
    required this.sessions,
    required this.settingsStore,
    this.onAddSession,
    this.workspace,
    this.snippetStore,
    this.autoOpenSnippetPicker = false,
    this.tunnels,
    this.fleetPushRegistry,
    this.bridgeTerminals,
    KeepAwakeController? keepAwake,
  }) : keepAwake = keepAwake ?? const MethodChannelKeepAwake();

  final SessionManager sessions;
  final SettingsStore settingsStore;

  /// Goes to the host list to start another session. Null falls back to
  /// popping this route, which lands in the same place.
  final VoidCallback? onAddSession;

  /// The desktop pane layout, built in `main.dart` so that splits, ratios and
  /// bindings survive a trip to the host list — which is how a second session
  /// is opened, and so the single most likely moment for the user to want the
  /// layout back the way they left it.
  ///
  /// Null builds a private one that lives and dies with this route, which is
  /// what tests (and mobile, which never reads it) get.
  final TerminalWorkspace? workspace;

  /// Backs the lightning-bolt snippet picker. Optional, like `shareIntake`
  /// on `HostListScreen`, so a caller that does not care just gets a fresh
  /// store — see `_snippetStore` below.
  final SnippetStore? snippetStore;

  /// Opens the snippet picker for the active session as soon as this screen
  /// is built — how the command palette's "Snippets…" result (wired in
  /// `host_list_screen.dart`) lands on a session it had to push this whole
  /// screen to reach.
  final bool autoOpenSnippetPicker;

  /// Backs the app bar's tunnel count chip. Null — every test, and any
  /// build without the tunnel manager wired in — simply shows no chip.
  final TunnelRuntime? tunnels;

  /// The one place a running fleet push can be found again once its own
  /// setup screen has been left — surfaced as a banner in the "all
  /// transfers" sheet, see `widgets/transfer_hub_panel.dart`. Null (every
  /// test, and any build without it wired in) just means that sheet never
  /// shows the banner.
  final FleetPushRunRegistry? fleetPushRegistry;

  /// The AI Bridge's assistant terminals, for the Take over and Stop on a
  /// session an assistant drives. Null where there is no bridge.
  final BridgeTerminals? bridgeTerminals;

  /// Test seam; production leaves this to the default channel-backed one.
  final KeepAwakeController keepAwake;

  @override
  State<SessionsScreen> createState() => _SessionsScreenState();
}

/// What the app bar's split button can do to the focused pane.
enum _WorkspaceAction { splitRight, splitDown, closePane }

/// How one session's terminal and file browser share its page.
enum _Panes {
  /// One at a time, behind the app bar's toggle: phones, split panes, and a
  /// terminal the user has asked to have the whole width.
  single,

  /// Terminal left, files right — either side of the hinge, when one runs
  /// down the middle of the screen.
  sideBySide,

  /// Terminal above a half-open fold, files below it: a foldable stood on a
  /// table like a laptop.
  stacked,
}

/// The monitoring views reachable from a session's overflow menu.
///
/// They live behind one menu rather than as three more icons because none of
/// them is something the user reaches for mid-keystroke — the bar is already
/// carrying everything that is.
enum _MonitorAction { stats, services, tail }

/// The session's menu, the app bar's ⋮: the terminal's find and session log,
/// then the monitoring views — and, on a phone too narrow for its icons,
/// every other action but the files toggle, so the host's name keeps room to
/// be read.
enum _SessionMenu {
  upload,
  find,
  recordLog,
  stopLog,
  snippets,
  stats,
  connectionSecurity,
  services,
  tail,
  remoteDesktop,
  appWindow,
  newSession,
  close,
}

/// Below this width the snippets, new-session and disconnect buttons go into
/// [_SessionMenu]. A 320dp phone has room for the back arrow, the files
/// toggle and about three more icons; with all five the host's name was down
/// to its first letter and an ellipsis.
const double _overflowActionsBelow = 360;

class _SessionsScreenState extends State<SessionsScreen> {
  StreamSubscription<void>? _changes;
  StreamSubscription<void>? _workspaceChanges;
  StreamSubscription<void>? _broadcastChanges;

  /// Falls back to a route-scoped workspace when none was handed down — see
  /// [SessionsScreen.workspace]. Only that fallback is disposed here.
  late final TerminalWorkspace _workspace =
      widget.workspace ?? TerminalWorkspace();
  late final bool _ownsWorkspace = widget.workspace == null;

  /// Whether typing goes to every visible pane at once.
  ///
  /// Route-scoped on purpose, unlike the workspace above. The layout is the
  /// user's and has to survive a trip to the host list; "everything I type
  /// goes to four servers" is a *mode*, and a mode that outlived the screen it
  /// is explained on would be waiting, unannounced, for the next person to
  /// open a session and start typing. Coming back here always finds it off.
  late final BroadcastInput _broadcast = BroadcastInput(workspace: _workspace);

  /// One stable key per session, so that moving a session between panes — or
  /// out of the panes entirely when its pane closes — *reparents* its page
  /// rather than rebuilding it. Without this, dragging a session to the other
  /// half of the window would reset its file browser to the home directory
  /// and re-open its SFTP channel.
  final Map<String, GlobalKey> _pageKeys = {};

  /// Whether this screen has put the manager's active session on screen in
  /// the workspace yet — see [_showActiveSession]. Once as it comes up, and
  /// once more each time it comes out from under another route with a
  /// different session picked meanwhile ([_noticeCovering]). Never on an
  /// ordinary change: a pane the user has emptied stays empty.
  var _showedActive = false;

  /// Whether another route is over this one, and which session was in front
  /// as it came over. See [_noticeCovering].
  var _covered = false;
  String? _activeWhenCovered;

  /// Backs the lightning-bolt icon in the app bar. See the field doc on
  /// `SessionsScreen.snippetStore`.
  late final SnippetStore _snippetStore = widget.snippetStore ?? SnippetStore();

  // Merges every open session's own TransferQueue for the "all transfers"
  // app-bar icon below — see transfer_hub.dart. Built once per screen, not
  // per session, since it is the *set* of sessions this follows.
  late final TransferHub _hub = TransferHub.forSessionManager(widget.sessions);

  /// The terminal has the whole width, where it would otherwise share it with
  /// the file browser. Kept in Settings, so files put away stay away for the
  /// next session and the next run.
  late bool _terminalFullWidth =
      widget.settingsStore.current.terminalFullWidth;

  /// The terminal's share of the page beside the files. Held here rather than
  /// by each page so that every tab's split agrees; kept in Settings too.
  late double _splitRatio = widget.settingsStore.current.terminalSplitRatio;

  /// Where the keyboard goes when it leaves a terminal for something that
  /// takes no typing — the files, or a tab that shows them.
  ///
  /// Under the [Shortcuts] in [build], which is the point. Unfocusing would
  /// hand the keyboard to the route's scope, above them, and Ctrl+Shift+E,
  /// Ctrl+Tab and Ctrl+Shift+T would then reach nothing until a click put it
  /// back somewhere below. Skips traversal: it is a resting place, not a
  /// control Tab should stop on.
  final FocusNode _screenFocus =
      FocusNode(debugLabel: 'sessions screen', skipTraversal: true);

  @override
  void initState() {
    super.initState();
    // One subscription for N sessions: the manager folds every session's own
    // change stream into its own, so a drop on a background tab still repaints
    // that tab's status dot.
    _changes = widget.sessions.changes.listen((_) {
      if (!mounted) return;
      _syncWorkspace();
      setState(() {});
    });
    _workspaceChanges = _workspace.changes.listen(_handleWorkspaceChange);
    // Its own stream rather than a flag read during build: the broadcaster
    // also turns *itself* off (when a split collapses), and that has to repaint
    // the app bar and every pane header without anything else having happened.
    _broadcastChanges = _broadcast.changes.listen((_) {
      if (mounted) setState(() {});
    });
    if (widget.settingsStore.current.keepScreenAwake) {
      unawaited(widget.keepAwake.setEnabled(true));
    }
    if (widget.autoOpenSnippetPicker) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _openSnippetPicker();
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _noticeCovering();
    // The first sync has to happen after the platform is readable and before
    // the first build, which is exactly this hook. Doing it in `build` would
    // mean mutating a controller — and notifying its listeners — from inside a
    // build, which is the "setState() called during build" crash.
    _syncWorkspace();
  }

  /// Lets the next sync line the panes up again when this screen comes back
  /// out from under another route with a different session in front.
  ///
  /// The screen stays mounted under a share sheet. A share to a host that is
  /// already open selects that session, shows its files and pops, all in one
  /// go, so the screen never comes up again to line things up. The select
  /// reaches this screen's listener only after the pop, with the screen in
  /// front again, so this compares the session in front before and after
  /// rather than watching for the select itself.
  ///
  /// Menus and dialogs are routes too, so coming back alone is not enough:
  /// a pane the user emptied stays empty. Nor when the session in front was
  /// closed meanwhile, say behind a confirm dialog: the manager hands the
  /// front to a neighbour then, and a close with no dialog leaves the pane
  /// empty too.
  void _noticeCovering() {
    final inFront = ModalRoute.isCurrentOf(context) ?? true;
    final active = widget.sessions.activeId;
    if (!inFront) {
      if (!_covered) {
        _covered = true;
        _activeWhenCovered = active;
      }
      return;
    }
    if (!_covered) return;
    final before = _activeWhenCovered;
    _covered = false;
    _activeWhenCovered = null;
    if (active != before && widget.sessions.byId(before) != null) {
      _showedActive = false;
    }
  }

  @override
  void dispose() {
    _changes?.cancel();
    _workspaceChanges?.cancel();
    _broadcastChanges?.cancel();
    // Hand the taps back. This screen is the only thing that ever sets them,
    // and the sessions outlive it — a closure left pointing at a disposed
    // broadcaster would fire on the next keystroke after the user came back.
    for (final entry in widget.sessions.sessions) {
      entry.controller.onInputSent = null;
    }
    unawaited(_broadcast.dispose());
    unawaited(_hub.dispose());
    if (_ownsWorkspace) unawaited(_workspace.dispose());
    // The sessions are deliberately *not* disposed here — they belong to the
    // manager and outlive this route.
    unawaited(widget.keepAwake.setEnabled(false));
    _screenFocus.dispose();
    super.dispose();
  }

  /// Whether the split workspace is on offer: wherever a mouse or trackpad is
  /// in hand — a desktop, a DeX window, a tablet in a trackpad cover — since
  /// dragging a divider and working four panes want a precise pointer, not
  /// whichever operating system is underneath. See `input_profile.dart`.
  ///
  /// A split, once made, stays on offer whatever was touched since: taking
  /// the panes away because a finger brushed a touch laptop's screen would
  /// lose the layout the user built.
  bool _workspaceOn(BuildContext context) =>
      InputProfile.of(context).mouse || _workspace.isSplit;

  /// Tells the workspace which sessions exist. Touch alone never calls this —
  /// and never reads the workspace either, so the tabbed layout is untouched
  /// by everything below. Runs again from [didChangeDependencies] when a
  /// mouse first turns up, which is how a DeX user's sessions find their way
  /// into a workspace.
  void _syncWorkspace() {
    if (!_workspaceOn(context)) return;
    final manager = widget.sessions;
    final ids = manager.sessions.map((s) => s.id).toList(growable: false);
    _pageKeys.removeWhere((id, _) => !ids.contains(id));
    _workspace.syncSessions(ids, activeId: manager.activeId);
    if (!_showedActive) {
      _showedActive = true;
      _showActiveSession(manager.activeId);
    }
    _attachInputTaps(manager);
  }

  /// Puts [activeId] where the keyboard is, as the screen comes up or comes
  /// back from under a route that picked another session.
  ///
  /// The workspace outlives this screen, so it comes back showing whatever it
  /// was left showing, while the host list may have picked another session
  /// since: to upload to, to switch to, or to take a share. Without this the
  /// title and tab would name that one over a pane painting the last.
  ///
  /// Synchronous, straight after the sync, on purpose: the workspace's change
  /// stream is delivered later, and [_handleWorkspaceChange] then selects the
  /// focused pane's session. Lined up first, that is this one again rather
  /// than the stale pane's.
  void _showActiveSession(String? activeId) {
    if (activeId == null) return;
    final pane = _workspace.paneForSession(activeId);
    if (pane == null) {
      _workspace.showSession(activeId);
    } else {
      // Already in a pane of a split: move to it rather than trade places,
      // which would rearrange a layout the user built.
      _workspace.focusPane(pane.id);
    }
  }

  /// Points every open session's keystroke tap at the broadcaster.
  ///
  /// Re-applied on every sync rather than once per session, because a session
  /// opened later has to be tapped too and this is the one place that hears
  /// about every one of them. The tap itself is inert while broadcasting is
  /// off — [BroadcastInput.handleInput] returns before doing anything — so
  /// this costs one null check per keystroke in the ordinary case.
  ///
  /// Workspace only, like everything else past [_syncWorkspace]'s guard: the
  /// tabbed phone layout has one session on screen at a time, so there is
  /// nothing to broadcast *to*.
  void _attachInputTaps(SessionManager manager) {
    for (final entry in manager.sessions) {
      final id = entry.id;
      entry.controller.onInputSent = (data) => _broadcast.handleInput(id, data);
    }
  }

  void _handleWorkspaceChange(void _) {
    if (!mounted) return;
    // The app bar's title, transfer button and disconnect action all read
    // `SessionManager.active`. On desktop the pane holding the keyboard *is*
    // the session the user is working in, so the two are kept in step here
    // rather than left as two competing ideas of what "active" means.
    final focused = _workspace.focusedSessionId;
    if (focused != null) widget.sessions.select(focused);
    setState(() {});
  }

  /// A tab was tapped. In the workspace that means "show this one in the pane
  /// I am looking at" — otherwise a tab for a session that is not in any pane
  /// would change the app bar and nothing else.
  void _selectSession(String id) {
    if (_workspaceOn(context)) _workspace.showSession(id);
    widget.sessions.select(id);
  }

  /// Ctrl+Tab and Ctrl+Shift+Tab: the next or previous tab, wrapping round.
  ///
  /// In a split workspace a session that already has a pane is reached by
  /// moving the focus to that pane. Showing it in the focused one, as a tab
  /// tap does, would trade the two panes' sessions — a layout rearranged by a
  /// key that only meant "go to the next one".
  void _cycleSession({required bool backwards}) {
    final entries = widget.sessions.sessions;
    if (entries.length < 2) return;
    final at = entries.indexWhere((s) => s.id == widget.sessions.activeId);
    final next = (at + (backwards ? -1 : 1)) % entries.length;
    final id = entries[next].id;
    final pane =
        _workspaceOn(context) ? _workspace.paneForSession(id) : null;
    if (pane != null) {
      _workspace.focusPane(pane.id);
      widget.sessions.select(id);
      return;
    }
    _selectSession(id);
  }

  /// The panes of a split that are showing a session, in the order they are
  /// laid out: left to right, top to bottom.
  List<WorkspacePane> _panesWithSessions() => [
        for (final pane in _workspace.panes)
          if (!pane.isEmpty) pane,
      ];

  /// Ctrl+Shift+N and Ctrl+Shift+P: the keyboard to the next or previous
  /// pane, wrapping round, without changing what any pane shows — unlike
  /// Ctrl+Tab, which brings a session with no pane into the focused one.
  ///
  /// An empty pane is passed over: there is no terminal in it to type into,
  /// and focusing one would leave the keys going to the terminal the
  /// highlight had just left. Focusing a pane is all it takes; the page it
  /// shows puts the caret in its terminal as it becomes the active one.
  void _cyclePane({required bool backwards}) {
    final panes = _panesWithSessions();
    if (panes.length < 2) return;
    final at = panes.indexWhere((p) => p.id == _workspace.focusedPaneId);
    final next = at < 0
        ? (backwards ? panes.length - 1 : 0)
        : (at + (backwards ? -1 : 1)) % panes.length;
    _workspace.focusPane(panes[next].id);
  }

  /// The terminal takes the whole width, or gives the files their side back.
  /// Going full width shows every tab's terminal, whichever pane each was
  /// last sent to — that is what the button says it does. Beside the
  /// terminal an upload sends a tab to its files without anyone seeing it
  /// happen, and nothing else would send it back, so a tab not on screen now
  /// would turn up later as files alone.
  ///
  /// Except a tab with an upload waiting: its files are where the upload's
  /// button is, and the page would only send it back to them.
  void _toggleTerminalFullWidth() =>
      _setTerminalFullWidth(!_terminalFullWidth);

  void _setTerminalFullWidth(bool fullWidth) {
    setState(() => _terminalFullWidth = fullWidth);
    if (fullWidth) {
      for (final entry in widget.sessions.sessions) {
        if (entry.controller.pendingUpload != null) continue;
        widget.sessions.showView(entry.id, SessionView.terminal);
      }
    }
    _saveLayout((s) => s.copyWith(terminalFullWidth: fullWidth));
  }

  void _setSplitRatio(double ratio) {
    setState(() => _splitRatio = ratio);
    _saveLayout((s) => s.copyWith(terminalSplitRatio: ratio));
  }

  /// The screen already shows the change, so a save that fails (a full disk)
  /// costs only its being remembered, and is not worth an unhandled error.
  void _saveLayout(AppSettings Function(AppSettings current) change) {
    unawaited(
      widget.settingsStore.update(change).catchError((Object _) {}),
    );
  }

  void _toggleFiles() {
    final active = widget.sessions.active;
    if (active == null) return;
    _show(active.view == SessionView.terminal
        ? SessionView.files
        : SessionView.terminal);
  }

  void _handleWorkspaceAction(_WorkspaceAction action) {
    switch (action) {
      case _WorkspaceAction.splitRight:
        _workspace.splitFocused(WorkspaceAxis.row);
      case _WorkspaceAction.splitDown:
        _workspace.splitFocused(WorkspaceAxis.column);
      case _WorkspaceAction.closePane:
        _workspace.closePane(_workspace.focusedPaneId);
    }
  }

  /// Opens one of the monitoring views on [session].
  ///
  /// Each is a plain pushed route that borrows the session's already-
  /// authenticated transport for exec channels; none of them owns the
  /// session, and leaving one leaves the shell and any transfers untouched.
  Future<void> _handleMonitorAction(
    _MonitorAction action,
    SessionController session,
  ) async {
    switch (action) {
      case _MonitorAction.stats:
        await openServerStats(context, session: session);
      case _MonitorAction.services:
        await openServicesScreen(context, session: session);
      case _MonitorAction.tail:
        await promptAndTailFile(
          context,
          session: session,
          settingsStore: widget.settingsStore,
        );
    }
  }

  Future<void> _handleSessionMenu(
    _SessionMenu choice,
    SessionController session,
  ) async {
    switch (choice) {
      case _SessionMenu.upload:
        await _pickUpload(session);
      case _SessionMenu.find:
        // On a phone the file browser may be in front; find is for the
        // terminal, so that comes forward first.
        _show(SessionView.terminal);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) TerminalPane.showFind(session);
        });
      case _SessionMenu.recordLog:
        await SessionLogActions.start(context, session);
      case _SessionMenu.stopLog:
        await SessionLogActions.stop(context, session);
      case _SessionMenu.snippets:
        _openSnippetPicker();
      case _SessionMenu.stats:
        await _handleMonitorAction(_MonitorAction.stats, session);
      case _SessionMenu.connectionSecurity:
        final security = session.connectionSecurity;
        if (security != null) {
          await ConnectionSecurityDialog.show(context, security);
        }
      case _SessionMenu.services:
        await _handleMonitorAction(_MonitorAction.services, session);
      case _SessionMenu.tail:
        await _handleMonitorAction(_MonitorAction.tail, session);
      case _SessionMenu.remoteDesktop:
        await startRemoteDesktop(context, session);
      case _SessionMenu.appWindow:
        await openRemoteAppLauncher(
          context,
          session: session,
          onOfferVirtualDesktop: () =>
              unawaited(startRemoteDesktop(context, session, virtualOnly: true)),
          onFixServer: () => fixX11OnServer(context, session),
          listInstalledApps: () => installedRemoteApps(session),
        );
      case _SessionMenu.newSession:
        _addSession();
      case _SessionMenu.close:
        await _closeActive();
    }
  }

  /// Picks files on this device for [session] and opens its file browser,
  /// whose banner then asks which folder they go to: the same way on as a
  /// file shared from another app.
  Future<void> _pickUpload(SessionController session) async {
    final entry = widget.sessions.sessions
        .where((s) => identical(s.controller, session))
        .firstOrNull;
    if (entry == null) return;
    final List<PickedLocalFile> files;
    try {
      files = await session.pickLocalFiles();
    } on DeviceStorageException catch (e) {
      if (mounted) showReplacingSnack(context, e.message);
      return;
    }
    // The picker can be up a long time; the session may have gone meanwhile.
    // A tab the user closed needs no telling; a connection that dropped does,
    // or the files chosen vanish without a word.
    if (!mounted || files.isEmpty) return;
    if (widget.sessions.byId(entry.id) == null) return;
    if (entry.isClosed) {
      showReplacingSnack(context, context.l10n.sessionUploadClosed);
      return;
    }
    session.requestUpload(files);
    widget.sessions.showView(entry.id, SessionView.files);
  }

  void _addSession() {
    final add = widget.onAddSession;
    if (add != null) {
      add();
      return;
    }
    Navigator.of(context).pop();
  }

  /// Opens the snippet picker (FEATURE 1) over the active session — the
  /// lightning-bolt app-bar icon, and where `autoOpenSnippetPicker` lands.
  void _openSnippetPicker() {
    final active = widget.sessions.active;
    if (active == null) return;
    unawaited(
      showSnippetPicker(
        context,
        snippetStore: _snippetStore,
        session: active.controller,
      ),
    );
  }

  void _show(SessionView view) {
    final active = widget.sessions.active;
    if (active == null || active.view == view) return;
    // Take the focus out of the terminal, which drops the soft keyboard on
    // the way to the files — or the file list opens behind it. To the
    // screen's own node, not by unfocusing: see [_screenFocus]. Coming back
    // to the terminal, the page puts the caret in it if there is a keyboard
    // to type with.
    _screenFocus.requestFocus();
    widget.sessions.showView(active.id, view);
  }

  Future<void> _closeActive() async {
    final active = widget.sessions.active;
    if (active == null) return;
    await _closeSession(active);
  }

  /// A file (or a selection) was dragged from one session's browser onto
  /// [target]'s tab. The payload carries every entry the user meant to send
  /// and names the source, so we can queue the transfer on the source
  /// session's queue and hand the destination to the shared flow that the
  /// per-entry action sheet also uses.
  ///
  /// Same-session drops are refused earlier, in the [DragTarget]'s
  /// `onWillAcceptWithDetails`; by the time this runs, the drop is real.
  Future<void> _handleTabDrop(
    ManagedSession target,
    TabDropPayload payload,
  ) async {
    final source = widget.sessions.byId(payload.sourceSessionId);
    if (source == null) {
      // The source session was closed between the drag starting and the drop
      // landing. Surface a message rather than dropping silently.
      showReplacingSnack(context, context.l10n.sessionTabDropClosed);
      return;
    }

    // Drop always brings the destination to the front, so the user can see
    // the folder picker land on the tab they were aiming for.
    widget.sessions.select(target.id);

    await sendEntriesToSession(
      context,
      source: source.controller,
      destination: target,
      entries: payload.entries,
      // Drag-and-drop is copy semantics: it lands a duplicate. Moving a file
      // is destructive on the source and stays behind the explicit "Move to
      // another server…" action sheet row.
      move: false,
    );
  }

  /// Ends one session, asking first if there is anything to lose.
  ///
  /// Only this session: the confirmation names it, the transfer count is its
  /// own, and every other tab carries on regardless of the answer.
  ///
  /// Every way of closing one comes through here — the app bar, a tab's ×,
  /// Ctrl+Shift+W and the Close on a session's banner — so that none of them
  /// can skip the question, or leave this screen up with nothing on it.
  ///
  /// A session that has already ended is closed without asking, unless it is
  /// still holding transfers: a dropped connection that can reconnect keeps
  /// its unfinished ones waiting, and closing the tab is what loses them.
  Future<void> _closeSession(ManagedSession entry) async {
    final transfers = entry.controller.transfers.activeCount;
    if (!entry.isClosed || transfers > 0) {
      final l10n = context.l10n;
      final question = transfers > 0
          ? l10n.sessionCloseQuestionTransfers(
              transfers, entry.host.displayName)
          : l10n.sessionCloseQuestion(entry.host.displayName);
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          // There is nothing left to disconnect from on a session that has
          // ended, so it is asked without the title and closed by name.
          title: entry.isClosed ? null : Text(l10n.sessionCloseTitle),
          content: Text(
            SessionLogActions.isRecording(entry.controller)
                ? l10n.sessionCloseWithLog(question)
                : question,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(l10n.sessionCloseStay),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(
                entry.isClosed ? l10n.sessionCloseTab : l10n.sessionDisconnect,
              ),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }
    // A log being recorded is saved before its session goes.
    if (SessionLogActions.isRecording(entry.controller) && mounted) {
      await SessionLogActions.stopBeforeClose(context, entry.controller);
    }

    // The last tab closing takes the screen with it — there is nothing left
    // here to look at, and the host list is where a new session starts.
    //
    // The pop has to happen on the near side of the teardown. `close` drops
    // the session from the list before its first await and only then waits
    // on `controller.dispose()`, which closes the SSH transport and can take
    // seconds against a server that has stopped answering. By then this
    // screen has already rebuilt with nothing to show and fallen back to the
    // empty Scaffold above, so awaiting the whole of `close` first left the
    // user watching a blank window for the length of the disconnect.
    final closing = widget.sessions.close(entry.id);
    if (mounted && widget.sessions.isEmpty) Navigator.of(context).pop();
    await closing;
  }

  /// One session's page, with the identity that lets it be moved rather than
  /// rebuilt. See [_pageKeys].
  ///
  /// [visible] is whether it is on screen at all — the tab in front, or any
  /// pane of a split — where [active] is whether it has the keyboard.
  Widget _page(
    ManagedSession entry, {
    required SessionManager manager,
    required bool active,
    required bool visible,
    required _Panes panes,
  }) {
    return _SessionPage(
      key: _pageKeys.putIfAbsent(entry.id, GlobalKey.new),
      entry: entry,
      manager: manager,
      settingsStore: widget.settingsStore,
      active: active,
      visible: visible,
      panes: panes,
      screenFocus: _screenFocus,
      terminals: widget.bridgeTerminals,
      onClose: () => unawaited(_closeSession(entry)),
      splitRatio: _splitRatio,
      onSplitRatioChanged: _setSplitRatio,
      onHideFiles: () => _setTerminalFullWidth(true),
    );
  }

  /// Phones and tablets: one session at a time, all of them alive.
  Widget _tabbedBody(
    SessionManager manager,
    List<ManagedSession> entries,
    _Panes panes,
  ) {
    return IndexedStack(
      index: entries.indexWhere((s) => s.id == manager.activeId),
      sizing: StackFit.expand,
      children: [
        for (final entry in entries)
          // Every session's terminal is live and focusable at once. Without
          // this, a keystroke after switching tabs would go to whichever
          // terminal happened to hold focus — including one the user cannot
          // see.
          ExcludeFocus(
            excluding: entry.id != manager.activeId,
            child: _page(
              entry,
              manager: manager,
              active: entry.id == manager.activeId,
              visible: entry.id == manager.activeId,
              panes: panes,
            ),
          ),
      ],
    );
  }

  /// With a mouse: the pane tree, over every session that has no pane of its
  /// own.
  ///
  /// [panes] is already [_Panes.single] when the workspace is split: a split
  /// pane is half a window or less, and handing it the side-by-side layout
  /// would put a 40-column terminal next to a file browser too narrow to read
  /// a filename in — so each pane shows one view at a time and the app bar's
  /// toggle switches the focused one between them.
  Widget _workspaceBody(
    SessionManager manager,
    List<ManagedSession> entries,
    _Panes panes,
  ) {
    final visible = _workspace.visibleSessionIds.toSet();
    final focusedSessionId = _workspace.focusedSessionId;

    return Stack(
      fit: StackFit.expand,
      children: [
        // A session with no pane of its own is still built and still laid out
        // at the full size of the workspace — it is simply never painted.
        // That is the same bargain the tabbed layout's IndexedStack makes, and
        // it is what keeps a background `htop` running, and running at a width
        // it will not have to reflow from when its pane comes back.
        for (final entry in entries)
          if (!visible.contains(entry.id))
            Visibility(
              visible: false,
              maintainState: true,
              maintainAnimation: true,
              maintainSize: true,
              maintainInteractivity: false,
              child: ExcludeFocus(
                child: _page(
                  entry,
                  manager: manager,
                  active: false,
                  visible: false,
                  panes: panes,
                ),
              ),
            ),
        WorkspaceView(
          workspace: _workspace,
          sessions: entries,
          onAddSession: _addSession,
          broadcasting: _broadcast.enabled,
          paneContent: (entry) => _page(
            entry,
            manager: manager,
            // Exactly one pane is focused, and a session appears in at most
            // one pane, so at most one page is `active` — which is what puts
            // the caret in that terminal and keeps it out of the others.
            active: entry.id == focusedSessionId,
            // Every pane is on screen, focused or not, and so is its banner.
            visible: true,
            panes: panes,
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final manager = widget.sessions;
    final entries = manager.sessions;
    final active = manager.active;

    if (active == null) {
      // Only reachable for the frame between the last session closing and the
      // pop landing — [_closeSession] pops as the last one goes. Should one
      // ever go some other way, this screen goes too rather than stay up
      // blank: once, since a route already on its way out is not current.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || widget.sessions.isNotEmpty) return;
        if (ModalRoute.of(context)?.isCurrent ?? false) {
          Navigator.of(context).pop();
        }
      });
      return const Scaffold(body: SizedBox.shrink());
    }

    // Material 3 window size classes (see `layout_breakpoints.dart`), read
    // from `MediaQuery` rather than the platform/device — a Chromebook, a
    // DeX window and an unfolded foldable are all just "wide" by width, and a
    // physical tablet in split-screen is not.
    final size = MediaQuery.sizeOf(context);
    final wide = WindowSizeClass.forWidth(size.width).isAtLeastMedium;
    final input = InputProfile.of(context);

    // A mouse gets the split workspace; touch gets the tabbed layout it
    // always had, untouched.
    final workspaceOn = _workspaceOn(context);
    final split = workspaceOn && _workspace.isSplit;

    // Terminal and files share the page when the window is wide *and* tall
    // enough for both to be usable, or when a hinge has already split the
    // screen in two — then each gets a side, or the half above and below a
    // fold in tabletop posture.
    final hinge = HingeCut.axisOf(MediaQuery.displayFeaturesOf(context), size);
    final roomForBoth = hinge != null ||
        WindowSizeClass.fitsSideBySide(size.width, size.height);
    final panes = split || _terminalFullWidth || !roomForBoth
        ? _Panes.single
        : hinge == HingeAxis.stacked
            ? _Panes.stacked
            : _Panes.sideBySide;

    // Only offer the drop target when there is anywhere to drop *from*: with
    // one session open there is no other tab to drag to. The strip does not
    // even render in that case, but the callback is defined on the widget so
    // the check has to be here.
    final canReceiveDrops = entries.length > 1;

    final closed = active.isClosed;
    final theme = Theme.of(context);
    final l10n = context.l10n;
    final narrow = size.width < _overflowActionsBelow;

    final scaffold = Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        leading: IconButton(
          tooltip: entries.length == 1
              ? l10n.sessionBackOne
              : l10n.sessionBackMany,
          icon: const Icon(Icons.arrow_back),
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              active.host.displayName,
              style: const TextStyle(fontSize: 16),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.circle,
                  size: 8,
                  color: closed
                      ? theme.colorScheme.error
                      : theme.colorScheme.primary,
                ),
                const SizedBox(width: 6),
                // Flexible: on a phone the actions leave the title a hundred
                // pixels or so, and a long user@host overflowed them.
                Flexible(
                  child: Text(
                    closed ? l10n.sessionDisconnectedStatus : active.host.target,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
        actions: [
          // A port forward keeps working while the user is in a shell with
          // nothing on screen mentioning it, so it gets a standing reminder
          // here. Renders nothing when no tunnel is running.
          if (widget.tunnels != null)
            TunnelIndicator(tunnels: widget.tunnels!),
          // First in the row, and impossible to miss once it is on: while
          // broadcasting, this is the single most important fact about what
          // the next keystroke is going to do.
          if (split)
            _BroadcastAction(
              enabled: _broadcast.enabled,
              paneCount: _broadcast.targetCount,
              // No `setState`: toggling publishes on the broadcaster's own
              // stream, which this screen is already listening to.
              onToggle: _broadcast.toggle,
            ),
          // Only from the second session on. With one open, every transfer
          // is this session's, and "All transfers" beside it was the same
          // list under the same badge twice.
          if (entries.length > 1)
            _TransferAction(
              queue: active.controller.transfers,
              onTap: () => showTransfersSheet(
                context,
                active.controller.transfers,
                onOpen: active.controller.openDownload,
              ),
            ),
          if (workspaceOn)
            PopupMenuButton<_WorkspaceAction>(
              tooltip: l10n.sessionSplitTooltip,
              icon: const Icon(Icons.splitscreen_outlined),
              onSelected: _handleWorkspaceAction,
              itemBuilder: (context) => [
                PopupMenuItem<_WorkspaceAction>(
                  value: _WorkspaceAction.splitRight,
                  enabled: _workspace.canSplit,
                  child: Text(l10n.workspaceSplitRight),
                ),
                PopupMenuItem<_WorkspaceAction>(
                  value: _WorkspaceAction.splitDown,
                  enabled: _workspace.canSplit,
                  child: Text(l10n.workspaceSplitDown),
                ),
                const PopupMenuDivider(),
                PopupMenuItem<_WorkspaceAction>(
                  value: _WorkspaceAction.closePane,
                  // Closing the only pane would leave nothing to focus and
                  // nowhere to put the next session.
                  enabled: split,
                  child: Text(l10n.workspaceClosePane),
                ),
              ],
            ),
          // Persistent across every tab, unlike the button above: this one
          // is not "this session's transfers" but every session's, so it
          // stays put — and its badge counted — whichever tab is in front.
          TransferHubAction(
            hub: _hub,
            onTap: () {
              // The only transfer button while one session is open, so it
              // opens that session's own list: the same transfers, but with
              // the Open on a finished download that the merged list does not
              // offer. A fleet push is shown only in the merged one, so
              // while one is being held, that is still where this goes.
              if (entries.length == 1 &&
                  widget.fleetPushRegistry?.current == null) {
                unawaited(
                  showTransfersSheet(
                    context,
                    active.controller.transfers,
                    onOpen: active.controller.openDownload,
                  ),
                );
                return;
              }
              // Captured before the sheet opens: once its banner is tapped,
              // the sheet itself is popped first, and a `Navigator` handle
              // stays valid across that in a way a `BuildContext` from
              // inside the (about to be torn down) sheet does not.
              final navigator = Navigator.of(context);
              showTransferHubSheet(
                context,
                _hub,
                fleetPush: widget.fleetPushRegistry,
                onOpenFleetPush: (sheetContext, service) {
                  Navigator.of(sheetContext).pop();
                  navigator.push<void>(
                    MaterialPageRoute<void>(
                      builder: (_) => FleetPushResultsScreen(
                        service: service,
                        registry: widget.fleetPushRegistry,
                      ),
                    ),
                  );
                },
              );
            },
          ),
          // Both panes are already on screen when they share the page, so a
          // toggle between them means nothing there — only where they take
          // turns: a phone, a split workspace pane, a full-width terminal.
          if (panes == _Panes.single)
            IconButton(
              tooltip: SessionShortcuts.tooltip(
                active.view == SessionView.terminal
                    ? l10n.sessionBrowseFiles
                    : l10n.sessionBackToTerminal,
                SessionShortcuts.toggleFiles,
                keyboard: input.keyboard,
                platform: theme.platform,
              ),
              icon: Icon(
                active.view == SessionView.terminal
                    ? Icons.folder_outlined
                    : Icons.terminal,
              ),
              onPressed: _toggleFiles,
            ),
          // Where they could share it, the terminal can have it all instead:
          // a tablet's 40% for files is a lot to give up to a log being
          // tailed.
          if (!split && roomForBoth)
            IconButton(
              tooltip: SessionShortcuts.tooltip(
                _terminalFullWidth
                    ? l10n.sessionShowFilesBeside
                    : l10n.sessionTerminalFullWidth,
                SessionShortcuts.toggleFullWidth,
                keyboard: input.keyboard,
                platform: theme.platform,
              ),
              icon: Icon(
                _terminalFullWidth
                    ? Icons.vertical_split_outlined
                    : Icons.open_in_full,
              ),
              onPressed: _toggleTerminalFullWidth,
            ),
          // On a tablet or desktop window remote desktop gets a button of
          // its own; on a phone it is in the menu, where it does not squeeze
          // the host's name out of the title.
          if (wide)
            IconButton(
              tooltip: l10n.sessionRemoteDesktop,
              icon: const Icon(Icons.desktop_windows_outlined),
              onPressed: closed || active.controller.isSshLostUnderMosh
                  ? null
                  : () => unawaited(
                      startRemoteDesktop(context, active.controller),
                    ),
            ),
          if (!narrow)
            IconButton(
              tooltip: l10n.sessionSnippets,
              icon: const Icon(Icons.bolt_outlined),
              onPressed: _openSnippetPicker,
            ),
          // The session's menu: find and the session log first — they work
          // on the terminal's own buffer, so a closed session's scrollback
          // can still be searched and its log saved — then monitoring,
          // disabled on a closed session: all three run commands over the
          // transport, and there is not one. On a narrow phone the buttons
          // around it move in here too.
          PopupMenuButton<_SessionMenu>(
            tooltip: MaterialLocalizations.of(context).moreButtonTooltip,
            icon: const Icon(Icons.more_vert),
            onSelected: (choice) =>
                unawaited(_handleSessionMenu(choice, active.controller)),
            itemBuilder: (context) {
              final recording =
                  SessionLogActions.isRecording(active.controller);
              // An item's label with its keys at the far end, where there is
              // a keyboard to press them on.
              Widget withKeys(Widget label, String keys) => Row(
                    children: [
                      Expanded(child: label),
                      if (input.keyboard) ...[
                        const SizedBox(width: 24),
                        Text(
                          keys,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ],
                  );
              return [
                // Needs the SSH side, as the file browser it opens does.
                PopupMenuItem<_SessionMenu>(
                  value: _SessionMenu.upload,
                  enabled: !closed && !active.controller.isSshLostUnderMosh,
                  child: Text(l10n.sessionUploadFiles),
                ),
                PopupMenuItem<_SessionMenu>(
                  value: _SessionMenu.find,
                  child: withKeys(
                    Text(l10n.sessionFindInTerminal),
                    'Ctrl+Shift+F',
                  ),
                ),
                if (recording)
                  PopupMenuItem<_SessionMenu>(
                    value: _SessionMenu.stopLog,
                    child: Text(l10n.sessionLogStopAndSave),
                  )
                else
                  PopupMenuItem<_SessionMenu>(
                    value: _SessionMenu.recordLog,
                    enabled: !closed,
                    child: Text(l10n.sessionLogRecordMenu),
                  ),
                if (narrow)
                  PopupMenuItem<_SessionMenu>(
                    value: _SessionMenu.snippets,
                    child: Text(l10n.sessionSnippets),
                  ),
                const PopupMenuDivider(),
                PopupMenuItem<_SessionMenu>(
                  value: _SessionMenu.stats,
                  enabled: !closed,
                  child: Text(l10n.sessionServerStats),
                ),
                PopupMenuItem<_SessionMenu>(
                  value: _SessionMenu.connectionSecurity,
                  enabled: !closed && active.controller.connectionSecurity != null,
                  child: Text(l10n.connectionSecurityTitle),
                ),
                PopupMenuItem<_SessionMenu>(
                  value: _SessionMenu.services,
                  enabled: !closed,
                  child: Text(l10n.sessionServicesProcesses),
                ),
                PopupMenuItem<_SessionMenu>(
                  value: _SessionMenu.tail,
                  enabled: !closed,
                  child: Text(l10n.sessionTailFile),
                ),
                // Both need the SSH side: a Mosh session whose SSH link has
                // gone has nothing to carry a desktop or an X11 window.
                const PopupMenuDivider(),
                PopupMenuItem<_SessionMenu>(
                  value: _SessionMenu.remoteDesktop,
                  enabled: !closed && !active.controller.isSshLostUnderMosh,
                  child: Text(l10n.sessionRemoteDesktop),
                ),
                PopupMenuItem<_SessionMenu>(
                  value: _SessionMenu.appWindow,
                  enabled: !closed && !active.controller.isSshLostUnderMosh,
                  child: Text(l10n.sessionOpenAppWindow),
                ),
                if (narrow) ...[
                  const PopupMenuDivider(),
                  PopupMenuItem<_SessionMenu>(
                    value: _SessionMenu.newSession,
                    child: withKeys(
                      Text(l10n.sessionNew),
                      SessionShortcuts.label(
                        SessionShortcuts.newSession,
                        platform: theme.platform,
                      ),
                    ),
                  ),
                  PopupMenuItem<_SessionMenu>(
                    value: _SessionMenu.close,
                    child: withKeys(
                      Text(
                        closed ? l10n.sessionCloseTab : l10n.sessionDisconnect,
                        style: closed
                            ? null
                            : TextStyle(color: theme.colorScheme.error),
                      ),
                      SessionShortcuts.label(
                        SessionShortcuts.closeSession,
                        platform: theme.platform,
                      ),
                    ),
                  ),
                ],
              ];
            },
          ),
          if (!narrow) ...[
            // With one session open this is the only sign that a second one
            // is possible, so it stays in the bar rather than living only in
            // the tab strip that has not appeared yet.
            IconButton(
              tooltip: SessionShortcuts.tooltip(
                l10n.sessionNew,
                SessionShortcuts.newSession,
                keyboard: input.keyboard,
                platform: theme.platform,
              ),
              icon: const Icon(Icons.add),
              onPressed: _addSession,
            ),
            IconButton(
              tooltip: SessionShortcuts.tooltip(
                closed ? l10n.sessionCloseTab : l10n.sessionDisconnect,
                SessionShortcuts.closeSession,
                keyboard: input.keyboard,
                platform: theme.platform,
              ),
              icon: Icon(closed ? Icons.close : Icons.power_settings_new),
              color: closed ? null : theme.colorScheme.error,
              onPressed: () => unawaited(_closeActive()),
            ),
          ],
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            // One session looks as it always did: no strip, no chrome, just
            // the session.
            if (entries.length > 1)
              SessionTabStrip(
                sessions: entries,
                activeId: manager.activeId,
                compact: !wide,
                touch: input.touch,
                onSelect: _selectSession,
                onClose: (entry) => unawaited(_closeSession(entry)),
                onAdd: _addSession,
                onDrop: canReceiveDrops ? _handleTabDrop : null,
              ),
            Expanded(
              child: workspaceOn
                  ? _workspaceBody(manager, entries, panes)
                  : _tabbedBody(manager, entries, panes),
            ),
          ],
        ),
      ),
    );

    // Every chord has a binding here for whatever has the focus, and the
    // terminal hands its own to the same actions before the shell can see
    // them — see `session_shortcuts.dart`.
    return Shortcuts(
      shortcuts: SessionShortcuts.bindingsFor(theme.platform),
      child: Actions(
        actions: <Type, Action<Intent>>{
          NewSessionIntent: _SessionAction<NewSessionIntent>(
            onInvoke: (_) => _addSession(),
          ),
          CycleSessionIntent: _SessionAction<CycleSessionIntent>(
            enabled: entries.length > 1,
            onInvoke: (intent) => _cycleSession(backwards: intent.backwards),
          ),
          ToggleSessionFilesIntent: _SessionAction<ToggleSessionFilesIntent>(
            enabled: panes == _Panes.single,
            onInvoke: (_) => _toggleFiles(),
          ),
          ToggleTerminalFullWidthIntent:
              _SessionAction<ToggleTerminalFullWidthIntent>(
            enabled: !split && roomForBoth,
            onInvoke: (_) => _toggleTerminalFullWidth(),
          ),
          CloseSessionIntent: _SessionAction<CloseSessionIntent>(
            onInvoke: (_) => unawaited(_closeActive()),
          ),
          // Only while there is another pane to go to: otherwise the chord
          // is the shell's, which reads it as plain Ctrl+N or Ctrl+P.
          CyclePaneIntent: _SessionAction<CyclePaneIntent>(
            enabled: split && _panesWithSessions().length > 1,
            onInvoke: (intent) => _cyclePane(backwards: intent.backwards),
          ),
        },
        child: Focus(
          focusNode: _screenFocus,
          child: scaffold,
        ),
      ),
    );
  }
}

/// One session's two panes, and everything that is true of that session alone.
///
/// A widget per session rather than a map of per-session state on the screen:
/// [IndexedStack] keeps every child's `State` alive, so this is where a
/// session's pane keys, terminal focus and announcement subscriptions can live
/// without any of them needing to be looked up by id.
class _SessionPage extends StatefulWidget {
  const _SessionPage({
    super.key,
    required this.entry,
    required this.manager,
    required this.settingsStore,
    required this.active,
    required this.visible,
    required this.panes,
    required this.screenFocus,
    required this.onClose,
    required this.splitRatio,
    required this.onSplitRatioChanged,
    required this.onHideFiles,
    this.terminals,
  });

  final ManagedSession entry;
  final SessionManager manager;
  final SettingsStore settingsStore;
  final bool active;

  /// On screen, whether or not it has the keyboard: the tab in front, or any
  /// pane of a split. Its banners can be seen, so they speak for it.
  final bool visible;

  final _Panes panes;

  /// The screen's resting place for the keyboard, under its shortcuts — see
  /// `_SessionsScreenState._screenFocus`.
  final FocusNode screenFocus;

  /// Closes this session the way the app bar does — see
  /// `_SessionsScreenState._closeSession` — for the Close on its banner.
  final VoidCallback onClose;

  /// For the banner of a session an AI assistant drives.
  final BridgeTerminals? terminals;

  /// The terminal's share of the page beside the files, and where a drag of
  /// the line between them reports a new one.
  final double splitRatio;
  final ValueChanged<double> onSplitRatioChanged;

  /// Gives the terminal the whole page, for the file browser's own button.
  final VoidCallback onHideFiles;

  @override
  State<_SessionPage> createState() => _SessionPageState();
}

class _SessionPageState extends State<_SessionPage> {
  /// Stable identities for the two panes, so that going from the compact
  /// `IndexedStack` to the medium/expanded side-by-side `Row` (and back, on a
  /// fold or a DeX window resize) moves the *same* `TerminalPane` /
  /// `FileBrowserPane` element instead of destroying and recreating it.
  /// `TerminalPane`'s `Terminal` — scrollback, cursor, the lot — lives inside
  /// its `State`, created once in `initState`; only a `GlobalKey` lets Flutter
  /// reparent that `State` across a structural change in the same build rather
  /// than tearing it down. Without this, folding or resizing into a wide
  /// window would silently drop the running session's scrollback and open a
  /// second SFTP channel.
  final GlobalKey _terminalPaneKey = GlobalKey();
  final GlobalKey _fileBrowserPaneKey = GlobalKey();

  /// Owned here rather than by `TerminalPane` so that a tab coming to the
  /// front can put the caret back in this terminal.
  final FocusNode _terminalFocus = FocusNode(debugLabel: 'terminal');

  StreamSubscription<void>? _sessionChanges;
  StreamSubscription<List<TransferTask>>? _transferChanges;

  /// The view this page last showed, to notice the terminal coming back.
  late SessionView _shownView = widget.entry.view;

  SessionController get _session => widget.entry.controller;

  @override
  void initState() {
    super.initState();
    _sessionChanges = _session.changes.listen(_handleSessionChange);
    _transferChanges = _session.transfers.changes.listen(_handleTransfers);
    // A share to a host already open from the host list lands while no page
    // is listening, so it is looked for here as well as on each change.
    // After the frame: switching views notifies the screen being built.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _session.pendingUpload != null) {
        widget.manager.showView(widget.entry.id, SessionView.files);
      }
    });
  }

  @override
  void didUpdateWidget(_SessionPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Coming to the front: put the keyboard back where the user expects it.
    // Post-frame because `ExcludeFocus` above only stops excluding this
    // subtree as part of the same build that is running right now.
    if (!oldWidget.active && widget.active) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !widget.active) return;
        if (_terminalShown && !widget.entry.isClosed) {
          _terminalFocus.requestFocus();
        } else {
          _focusScreenIfStranded();
        }
      });
    }
    // Back from the files with Ctrl+Shift+E: the toggle took the focus out of
    // the terminal to put the soft keyboard away, which a hardware keyboard
    // has no use for — the next key belongs in the terminal it just switched
    // back to. Off to the files some other way (a shared file arriving), the
    // terminal behind them must not keep the keys — unless it is not behind
    // them but beside them, or the window narrowing to one pane is what has
    // just put the files in front.
    final view = widget.entry.view;
    final viewChanged = view != _shownView;
    _shownView = view;
    final filesCameForward = widget.panes == _Panes.single &&
        view == SessionView.files &&
        (viewChanged || oldWidget.panes != _Panes.single);
    if (viewChanged &&
        widget.active &&
        view == SessionView.terminal &&
        !widget.entry.isClosed &&
        InputProfile.of(context).keyboard) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.active) _terminalFocus.requestFocus();
      });
    } else if (widget.active && filesCameForward) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.active) _focusScreenIfStranded();
      });
    }
  }

  /// Beside or below the files the terminal is always on screen, whatever
  /// view the session last asked for: an upload asks for the files, which
  /// there were showing already.
  bool get _terminalShown =>
      widget.panes != _Panes.single ||
      widget.entry.view == SessionView.terminal;

  /// The file browser's own button. The click on it gave the browser the
  /// keyboard, which with the browser put away would leave the keys nowhere.
  void _hideFiles() {
    final keyboard = InputProfile.of(context).keyboard;
    widget.onHideFiles();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !widget.active) return;
      if (keyboard && !widget.entry.isClosed) {
        _terminalFocus.requestFocus();
      } else {
        widget.screenFocus.requestFocus();
      }
    });
  }

  /// Gives the keyboard to the screen where this page has left it nowhere
  /// useful: in its terminal, now hidden behind the files, or dropped to the
  /// route's scope above the screen's shortcuts — which is where it lands
  /// when the tab that had it goes to the back. Focus anywhere else, a
  /// dialog or the file browser's path field, is left where it is.
  void _focusScreenIfStranded() {
    final primary = FocusManager.instance.primaryFocus;
    final screen = widget.screenFocus;
    if (primary == null ||
        _terminalFocus.hasFocus ||
        identical(primary, screen.enclosingScope)) {
      screen.requestFocus();
    }
  }

  @override
  void dispose() {
    _sessionChanges?.cancel();
    _transferChanges?.cancel();
    _terminalFocus.dispose();
    super.dispose();
  }

  void _handleSessionChange(void _) {
    if (!mounted) return;
    setState(() {
      // A share can arrive on a session showing the terminal; the file browser
      // is where the destination gets chosen, so go there.
      if (_session.pendingUpload != null) {
        widget.manager.showView(widget.entry.id, SessionView.files);
      }
    });

    // Whose drop this was matters now that several sessions can be open, and
    // the session itself remembers whether it has been announced — a `State`
    // is too short-lived a thing to be trusted with that.
    final reason = _session.takeDisconnectAnnouncement();
    if (reason == null) return;
    // On screen, the banner above the terminal already says so, with the
    // ways on from there; a red bar repeating it would only sit over the
    // key bar. Taken all the same, so that the drop is not announced again
    // the moment this tab goes to the back.
    if (widget.visible) return;
    final theme = Theme.of(context);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          context.l10n.sessionOnHost(widget.entry.host.displayName, reason),
        ),
        backgroundColor: theme.colorScheme.error,
      ),
    );
  }

  /// Announces finished downloads, with a way straight to the file.
  ///
  /// Downloads land in the shared Downloads collection, which is the right
  /// default and also completely invisible from inside this app — so the
  /// moment one finishes is the moment to offer "Open", rather than leaving
  /// the user to go and find a file manager.
  ///
  /// Which downloads are new, and whether the batch is finished, is decided by
  /// [SessionController.takeDownloadAnnouncement] rather than here — that
  /// memory has to outlive this `State`, which a fold, a window resize or any
  /// other reason to rebuild the route is free to replace.
  void _handleTransfers(List<TransferTask> tasks) {
    if (!mounted) return;

    final batch = _session.takeDownloadAnnouncement(tasks);
    if (batch.isEmpty) return;

    // In place of whatever is up, not behind it: a second batch landing a
    // moment after the first makes the first one's news stale.
    showReplacingSnackBar(
      context,
      buildDownloadSavedSnackBar(
        context.l10n,
        batch: batch,
        // A download that finished on a session the user is not looking at
        // still gets announced — with the host named, since "Saved notes.txt"
        // from a tab three along is otherwise a mystery.
        from: widget.active ? null : widget.entry.host.displayName,
        onOpen: (task) => unawaited(_openDownload(task)),
        onShowAll: () => unawaited(
          showTransfersSheet(
            context,
            _session.transfers,
            onOpen: _session.openDownload,
          ),
        ),
      ),
    );
  }

  Future<void> _openDownload(TransferTask task) async {
    final messenger = ScaffoldMessenger.of(context);
    final noApp = context.l10n.transferPanelNoAppForFile;
    final opened = await _session.openDownload(task);
    if (!opened) {
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(noApp)));
    }
  }

  Widget _terminalPane() {
    return TerminalPane(
      key: _terminalPaneKey,
      session: _session,
      settingsStore: widget.settingsStore,
      focusNode: _terminalFocus,
      // Only the session in front may take the keyboard when it is built.
      autofocus: widget.active,
    );
  }

  Widget _fileBrowserPane() {
    return FileBrowserPane(
      key: _fileBrowserPaneKey,
      session: _session,
      settingsStore: widget.settingsStore,
      sessions: widget.manager,
      sessionId: widget.entry.id,
      initialShowHidden: widget.settingsStore.current.showHiddenFilesByDefault,
      // Only while it shares the page; taking turns, the app bar's toggle is
      // the way back to the terminal.
      onHide: widget.panes == _Panes.single ? null : _hideFiles,
    );
  }

  @override
  Widget build(BuildContext context) {
    final entry = widget.entry;

    // Once both panes have been on screen, the file browser is live and its
    // SFTP channel open; folding back to compact should not throw that away
    // and re-show the "not built yet" placeholder in the IndexedStack branch.
    if (widget.panes != _Panes.single) widget.manager.markFilesBuilt(entry.id);

    return Column(
      children: [
        SessionBanners(
          session: entry,
          onCloseTab: widget.onClose,
          terminals: widget.terminals,
        ),
        Expanded(
          child: switch (widget.panes) {
            // Phones: one pane at a time behind the app-bar toggle.
            _Panes.single => IndexedStack(
                index: entry.view == SessionView.terminal ? 0 : 1,
                sizing: StackFit.expand,
                children: [
                  _terminalPane(),
                  if (entry.filesBuilt)
                    _fileBrowserPane()
                  else
                    const SizedBox.shrink(),
                ],
              ),
            // Tablets, DeX and foldables: both panes live at once, sharing the
            // one `SessionController` — the file browser opening its SFTP
            // channel here is deliberate, not lazy, since there is no "ask for
            // it" tap in this layout for it to wait on. Split at the hinge
            // when there is one.
            _Panes.sideBySide => HingeSplit(
                axis: HingeAxis.sideBySide,
                first: _terminalPane(),
                second: _fileBrowserPane(),
                ratio: widget.splitRatio,
                onRatioChanged: widget.onSplitRatioChanged,
              ),
            _Panes.stacked => HingeSplit(
                axis: HingeAxis.stacked,
                first: _terminalPane(),
                second: _fileBrowserPane(),
                ratio: widget.splitRatio,
                onRatioChanged: widget.onSplitRatioChanged,
              ),
          },
        ),
      ],
    );
  }
}

/// The row of open sessions, above the panes.
///
/// Only appears from the second session on. A strip with one tab in it is
/// chrome that says nothing, and the whole point of the single-session case is
/// that it should look exactly as it did before any of this existed.
///
/// With more tabs than fit, it scrolls: a mouse wheel turns sideways here,
/// a mouse can drag it like a finger, and the tab in front is brought into
/// view whenever that changes.
@visibleForTesting
class SessionTabStrip extends StatefulWidget {
  const SessionTabStrip({
    super.key,
    required this.sessions,
    required this.activeId,
    required this.compact,
    required this.onSelect,
    required this.onClose,
    required this.onAdd,
    this.touch = false,
    this.onDrop,
  });

  final List<ManagedSession> sessions;
  final String? activeId;

  /// Phones get narrower tabs; a tablet or a desktop window has room to show
  /// the whole host label.
  final bool compact;

  /// Touch has been seen: every tab, and its close button, is a 48dp target.
  /// A mouse gets the slimmer strip it always had.
  final bool touch;

  final void Function(String id) onSelect;
  final void Function(ManagedSession entry) onClose;
  final VoidCallback onAdd;

  /// A file (or a selection) was dropped onto [target]'s tab from another
  /// session's browser. Null when there is nothing to drag from — one
  /// session open, or the callers are still on a build that predates the
  /// drag-and-drop path.
  ///
  /// Non-nullable target because same-session drops are refused earlier by
  /// each tab's [DragTarget], so a callback that runs has already crossed
  /// that check.
  final void Function(ManagedSession target, TabDropPayload payload)? onDrop;

  @override
  State<SessionTabStrip> createState() => _SessionTabStripState();
}

class _SessionTabStripState extends State<SessionTabStrip> {
  static const double _stripPadding = 4;

  final ScrollController _scroll = ScrollController();

  /// One per tab, so that the one in front can be found and scrolled to.
  final Map<String, GlobalKey> _tabKeys = {};

  @override
  void initState() {
    super.initState();
    _revealActiveAfterFrame(animate: false);
  }

  @override
  void didUpdateWidget(SessionTabStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    final ids = {for (final entry in widget.sessions) entry.id};
    _tabKeys.removeWhere((id, _) => !ids.contains(id));
    // Only when the front changes — a tab tapped, Ctrl+Tab, a session opened
    // — and not on every rebuild: the screen rebuilds on any change to any
    // session, and the strip would keep snapping back from where the user
    // had scrolled it.
    if (widget.activeId != oldWidget.activeId) _revealActiveAfterFrame();
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _revealActiveAfterFrame({bool animate = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _revealActive(animate: animate);
    });
  }

  /// Scrolls just far enough to show the tab in front whole, so the tabs
  /// around it move as little as they can.
  void _revealActive({required bool animate}) {
    final tab = _tabKeys[widget.activeId]?.currentContext?.findRenderObject();
    if (tab is! RenderBox || !tab.attached || !_scroll.hasClients) return;
    final viewport = RenderAbstractViewport.maybeOf(tab);
    if (viewport == null) return;
    final position = _scroll.position;
    // With the strip's own padding either side, so the first and last tabs
    // come to rest where they started rather than 4dp short of it.
    final area = Rect.fromLTRB(
      -_stripPadding,
      0,
      tab.size.width + _stripPadding,
      tab.size.height,
    );
    final atStart = viewport.getOffsetToReveal(tab, 0, rect: area).offset;
    final atEnd = viewport.getOffsetToReveal(tab, 1, rect: area).offset;
    // A tab wider than the strip shows its start.
    final wanted =
        atEnd > atStart ? atStart : position.pixels.clamp(atEnd, atStart);
    final target =
        wanted.clamp(position.minScrollExtent, position.maxScrollExtent);
    if (target == position.pixels) return;
    if (animate) {
      unawaited(
        position.animateTo(
          target,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOutCubic,
        ),
      );
    } else {
      position.jumpTo(target);
    }
  }

  /// How far the wheel has turned towards the next tab (positive) or the
  /// previous one, carried between events: a high-resolution wheel or a
  /// trackpad arrives in small steps, and those add up to one tab at a time
  /// as a notch of an ordinary wheel does.
  double _wheelTravel = 0;

  /// The travel that moves one tab. A notch of a mouse wheel arrives as
  /// 20dp or more on every desktop; a trackpad, which can send dozens of
  /// small steps a second, has to travel further.
  static const double _mouseStepToSwitch = 20;
  static const double _trackpadStepToSwitch = 60;

  /// The wheel over the tabs moves to the next or the previous session, as it
  /// does over a browser's tabs: down for the next one, up for the one
  /// before, stopping at either end. Sideways — Shift with the wheel, a tilt
  /// wheel, a trackpad swipe — still scrolls the strip itself, so a long row
  /// can be looked along without leaving the session in front.
  ///
  /// Through the resolver, so each event is handled once: the strip's own
  /// scroll view claims a sideways one first.
  void _handleWheel(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    final dx = event.scrollDelta.dx;
    final dy = event.scrollDelta.dy;
    if (HardwareKeyboard.instance.isShiftPressed || dx.abs() > dy.abs()) {
      _scrollSideways(event, dx.abs() > dy.abs() ? dx : dy);
      return;
    }
    if (dy == 0) return;

    final ids = [for (final entry in widget.sessions) entry.id];
    final at = ids.indexOf(widget.activeId ?? '');
    if (at < 0) return;
    // A turn back the other way starts again from nothing, rather than first
    // having to undo what was left over from the last one.
    if (_wheelTravel != 0 && _wheelTravel.sign != dy.sign) _wheelTravel = 0;
    _wheelTravel += dy;
    final step = event.kind == PointerDeviceKind.trackpad
        ? _trackpadStepToSwitch
        : _mouseStepToSwitch;
    if (_wheelTravel.abs() < step) {
      // Still on its way to a tab: taken, so nothing under the strip
      // scrolls meanwhile.
      GestureBinding.instance.pointerSignalResolver.register(event, (_) {});
      return;
    }
    final next = at + (_wheelTravel > 0 ? 1 : -1);
    _wheelTravel = 0;
    if (next < 0 || next >= ids.length) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      widget.onSelect(ids[next]);
    });
  }

  void _scrollSideways(PointerScrollEvent event, double delta) {
    if (!_scroll.hasClients || delta == 0) return;
    final position = _scroll.position;
    final target = (position.pixels + delta)
        .clamp(position.minScrollExtent, position.maxScrollExtent);
    if (target == position.pixels) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      if (_scroll.hasClients) _scroll.position.pointerScroll(delta);
    });
  }

  /// A mouse dragging the strip, as a finger would. Null between drags.
  Drag? _mouseDrag;

  void _startMouseDrag(DragStartDetails details) {
    if (!_scroll.hasClients) return;
    _mouseDrag = _scroll.position.drag(details, () => _mouseDrag = null);
  }

  void _updateMouseDrag(DragUpdateDetails details) =>
      _mouseDrag?.update(details);

  void _endMouseDrag(DragEndDetails details) => _mouseDrag?.end(details);

  void _cancelMouseDrag() => _mouseDrag?.cancel();

  GlobalKey _keyFor(String id) => _tabKeys.putIfAbsent(id, GlobalKey.new);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final onDrop = widget.onDrop;
    return Material(
      color: theme.colorScheme.surfaceContainerHigh,
      child: SizedBox(
        height: widget.touch ? 52 : (widget.compact ? 42 : 46),
        child: Row(
          children: [
            Expanded(
              child: Listener(
                onPointerSignal: _handleWheel,
                child: ScrollConfiguration(
                  // Everything but the mouse drags it as the scroll view's
                  // own; the mouse has its own drag below.
                  behavior: ScrollConfiguration.of(context).copyWith(
                    dragDevices: {...PointerDeviceKind.values}
                      ..remove(PointerDeviceKind.mouse),
                    scrollbars: false,
                  ),
                  // Painted in the tabs' own bottom margin, so it takes no
                  // height and covers no label. Only where it has something
                  // to say: with nothing off screen there is no thumb. No
                  // margin round it, which would put its track over the foot
                  // of every tab, and a press there would page the strip.
                  child: ScrollbarTheme(
                    data: ScrollbarTheme.of(context).copyWith(
                      crossAxisMargin: 0,
                    ),
                    child: Scrollbar(
                      controller: _scroll,
                      thumbVisibility: !widget.touch,
                      thickness: 3,
                      child: RawGestureDetector(
                        gestures: {
                          _MouseStripDrag: GestureRecognizerFactoryWithHandlers<
                              _MouseStripDrag>(
                            () => _MouseStripDrag(debugOwner: this),
                            (drag) => drag
                              ..dragStartBehavior = DragStartBehavior.down
                              ..onStart = _startMouseDrag
                              ..onUpdate = _updateMouseDrag
                              ..onEnd = _endMouseDrag
                              ..onCancel = _cancelMouseDrag,
                          ),
                        },
                        child: SingleChildScrollView(
                          controller: _scroll,
                          scrollDirection: Axis.horizontal,
                          padding: const EdgeInsets.symmetric(
                            horizontal: _stripPadding,
                          ),
                          // Every tab is built, not just those on screen, so
                          // the one in front can always be found to scroll to.
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (final entry in widget.sessions)
                                _SessionTab(
                                  key: _keyFor(entry.id),
                                  entry: entry,
                                  selected: entry.id == widget.activeId,
                                  touch: widget.touch,
                                  maxWidth: (widget.compact ? 148 : 220) +
                                      (widget.touch ? 16 : 0),
                                  onTap: () => widget.onSelect(entry.id),
                                  onClose: () => widget.onClose(entry),
                                  onDrop: onDrop == null
                                      ? null
                                      : (payload) => onDrop(entry, payload),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const VerticalDivider(width: 1, indent: 8, endIndent: 8),
            IconButton(
              tooltip: context.l10n.sessionNew,
              icon: const Icon(Icons.add, size: 20),
              onPressed: widget.onAdd,
            ),
          ],
        ),
      ),
    );
  }
}

/// A mouse drag along the tab strip, taken only once the mouse has gone as
/// far as a finger must before its drag counts. A scroll view's own drag
/// takes a mouse at its first pixel, so a click that drifted by that much
/// would pick no tab and close none.
class _MouseStripDrag extends HorizontalDragGestureRecognizer {
  _MouseStripDrag({super.debugOwner})
      : super(supportedDevices: const {PointerDeviceKind.mouse});

  @override
  bool hasSufficientGlobalDistanceToAccept(
    PointerDeviceKind pointerDeviceKind,
    double? deviceTouchSlop,
  ) =>
      globalDistanceMoved.abs() > kTouchSlop;
}

class _SessionTab extends StatelessWidget {
  const _SessionTab({
    super.key,
    required this.entry,
    required this.selected,
    required this.maxWidth,
    required this.onTap,
    required this.onClose,
    this.touch = false,
    this.onDrop,
  });

  final ManagedSession entry;
  final bool selected;
  final bool touch;
  final double maxWidth;
  final VoidCallback onTap;
  final VoidCallback onClose;

  /// A payload was dropped onto this tab. Same-session drops are already
  /// filtered out; null when there is no cross-session drop path (only one
  /// session open).
  final void Function(TabDropPayload payload)? onDrop;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final closed = entry.isClosed;

    // The base tab: same widget the drag-target below wraps around, so a tab
    // that does not accept drops (only one session open, or a build with no
    // drop callback wired in) looks and behaves exactly as it always did.
    Widget buildTab({required bool hovering}) {
      // Material asserts `shape` and `borderRadius` are not both set: use one
      // or the other. The hovering border needs to hug the rounded corners,
      // so it goes through `shape`; the non-hovering path stays on the
      // simpler `borderRadius` it always used.
      final radius = BorderRadius.circular(8);
      return Padding(
        padding: EdgeInsets.symmetric(vertical: touch ? 2 : 4, horizontal: 2),
        child: Material(
          color: selected
              ? theme.colorScheme.primary.withValues(alpha: 0.16)
              : Colors.transparent,
          borderRadius: hovering ? null : radius,
          shape: hovering
              ? RoundedRectangleBorder(
                  side: BorderSide(color: theme.colorScheme.primary, width: 2),
                  borderRadius: radius,
                )
              : null,
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(8),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxWidth),
              child: Padding(
                padding: const EdgeInsets.only(left: 10),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.circle,
                      size: 8,
                      color: closed
                          ? theme.colorScheme.error
                          : theme.colorScheme.primary,
                    ),
                    const SizedBox(width: 8),
                    // A session an AI assistant opened carries a marker, so
                    // it is never mistaken for one the user started.
                    if (entry.controller.assistantDrive != null) ...[
                      Tooltip(
                        message: context.l10n.assistantTabMarker(
                          visibleLine(
                            entry.controller.assistantDrive!.clientName,
                            maxChars: 40,
                          ),
                        ),
                        child: Icon(
                          Icons.smart_toy_outlined,
                          key: const ValueKey('assistant-tab-marker'),
                          size: 15,
                          color: theme.colorScheme.tertiary,
                        ),
                      ),
                      const SizedBox(width: 6),
                    ],
                    Flexible(
                      child: Text(
                        entry.host.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight:
                              selected ? FontWeight.w600 : FontWeight.normal,
                          color: selected
                              ? theme.colorScheme.onSurface
                              : theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: closed
                          ? context.l10n.sessionTabClose(entry.host.displayName)
                          : context.l10n
                              .sessionTabDisconnect(entry.host.displayName),
                      icon: const Icon(Icons.close, size: 15),
                      // Compact density takes 8dp back off the constraints
                      // below, which touch cannot spare.
                      visualDensity: touch
                          ? VisualDensity.standard
                          : VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      constraints: BoxConstraints(
                        minWidth: touch ? 48 : 32,
                        minHeight: touch ? 48 : 32,
                      ),
                      onPressed: onClose,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    final drop = onDrop;
    if (drop == null) return buildTab(hovering: false);

    // The type parameter is not decoration: `DragTarget<TabDropPayload>`
    // silently refuses any other payload type, and without it Flutter's
    // arena would happily match a `DragTarget<dynamic>` against payloads
    // meant for something else — the drop would land with no visible error.
    return DragTarget<TabDropPayload>(
      onWillAcceptWithDetails: (details) {
        // A drop onto the tab of the session the file already lives on is a
        // no-op (same-session copy is a rename or a `cp` on the shell, not a
        // transfer). Refuse it silently: no highlight, and the drag continues
        // as if this tab were not there, so releasing over it counts as a
        // cancel.
        return details.data.sourceSessionId != entry.id;
      },
      onAcceptWithDetails: (details) => drop(details.data),
      builder: (context, candidateData, rejectedData) =>
          buildTab(hovering: candidateData.isNotEmpty),
    );
  }
}

/// The "saved" announcement for a batch of finished downloads.
///
/// Built by a free function, rather than inline where it is shown, so that a
/// test can hold it and watch it go away — because the bug this shape exists
/// to keep fixed was entirely about how long it stayed.
///
/// `persist: false` is the fix and is not optional. Flutter's [SnackBar]
/// derives `persist` from whether an action was given — `persist ?? action !=
/// null` — so any bar with a button on it defaults to staying up until
/// something dismisses it. The dismissal timer still runs; it just returns
/// without hiding anything. This announcement has carried an "Open" action
/// since it was written, so it inherited that default and sat on screen
/// through folder changes, Settings, the host list and reconnects, which
/// read as the app being stuck rather than as a considered choice. Four
/// seconds and gone is right here: "Open" is a convenience, not the only way
/// to the file — the same action lives permanently on the row in the
/// transfers sheet behind the app bar's button.
@visibleForTesting
SnackBar buildDownloadSavedSnackBar(
  AppLocalizations l10n, {
  required List<TransferTask> batch,
  required void Function(TransferTask task) onOpen,
  required VoidCallback onShowAll,
  String? from,
}) {
  final single = batch.length == 1 ? batch.single : null;
  final uri = single?.destinationUri;
  final saved = single != null
      ? l10n.transferPanelSavedFile(single.destination ?? single.name)
      : l10n.transferPanelSavedToDownloads(batch.length);

  return SnackBar(
    persist: false,
    // Named only when the download finished on a session other than the one
    // on screen, so the ordinary single-session case reads exactly as it
    // always did.
    content: Text(from == null ? saved : l10n.sessionOnHost(from, saved)),
    action: single != null && uri != null && uri.isNotEmpty
        ? SnackBarAction(
            label: l10n.transferPanelOpen,
            onPressed: () => onOpen(single),
          )
        // A batch has no single file to open, so the useful action is the
        // list of what landed — every row there has its own "Open".
        : SnackBarAction(label: l10n.sessionDownloadShow, onPressed: onShowAll),
  );
}

/// The broadcast-input toggle, and — while it is on — the loudest thing in
/// the app bar.
///
/// Two quite different shapes on purpose. Off, it is an ordinary icon button
/// that says nothing, because "not broadcasting" is the normal state of the
/// world and normal states do not deserve chrome. On, it becomes a filled
/// warning-coloured chip that names the number of panes involved, because at
/// that point the user's mental model and the app's behaviour have diverged in
/// a way that can cost them a production server — and an icon in a slightly
/// different tint is not enough to close that gap.
class _BroadcastAction extends StatelessWidget {
  const _BroadcastAction({
    required this.enabled,
    required this.paneCount,
    required this.onToggle,
  });

  final bool enabled;

  /// How many panes a keystroke lands in, the focused one included.
  final int paneCount;

  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    if (!enabled) {
      return IconButton(
        tooltip: context.l10n.sessionBroadcastStart,
        icon: const Icon(Icons.podcasts_outlined),
        onPressed: onToggle,
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
      child: Tooltip(
        message: context.l10n.sessionBroadcastStop,
        child: Material(
          color: AppTheme.danger,
          borderRadius: BorderRadius.circular(6),
          child: InkWell(
            onTap: onToggle,
            borderRadius: BorderRadius.circular(6),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.podcasts, size: 16, color: Colors.white),
                  const SizedBox(width: 6),
                  Text(
                    context.l10n.sessionBroadcastingTo(paneCount),
                    style: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: Colors.white,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// An action that is only sometimes there to take: a disabled one leaves its
/// key to the terminal, see [SessionShortcuts.dispatch].
class _SessionAction<T extends Intent> extends CallbackAction<T> {
  _SessionAction({required super.onInvoke, this.enabled = true});

  final bool enabled;

  @override
  bool isEnabled(T intent) => enabled;
}

/// App-bar transfer button, with a count badge while anything is moving.
class _TransferAction extends StatelessWidget {
  const _TransferAction({required this.queue, required this.onTap});

  final TransferQueue queue;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return TransferQueueBuilder(
      queue: queue,
      builder: (context, tasks) {
        if (tasks.isEmpty) return const SizedBox.shrink();
        final active = tasks.where((t) => t.status.isActive).length;
        final failed = tasks.any((t) => t.status == TransferStatus.failed);

        return IconButton(
          tooltip: context.l10n.transferPanelTitle,
          onPressed: onTap,
          icon: Badge(
            isLabelVisible: active > 0 || failed,
            backgroundColor:
                failed && active == 0 ? theme.colorScheme.error : null,
            label: active > 0 ? Text('$active') : null,
            child: const Icon(Icons.swap_vert),
          ),
        );
      },
    );
  }
}
