import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart' show DateFormat;

import '../l10n/l10n.dart';
import '../models/host.dart';
import '../models/path_bookmark.dart';
import '../models/remote_entry.dart';
import '../services/bookmark_store.dart';
import '../services/device_storage.dart';
import '../services/download_plan.dart';
import '../services/editor_document.dart';
import '../services/input_profile.dart';
import '../services/remote_exec.dart';
import '../services/remote_entry_actions.dart';
import '../services/remote_file_ops.dart';
import '../services/remote_path.dart';
import '../services/remote_transfer_plan.dart';
import '../services/server_side_job.dart';
import '../services/session_controller.dart';
import '../services/session_manager.dart';
import '../services/settings_store.dart';
import '../services/sftp_service.dart';
import '../services/transfer_queue.dart';
import '../services/upload_plan.dart';
import '../theme.dart';
import '../widgets/app_snack.dart';
import '../widgets/bookmark_sheet.dart';
import '../widgets/remote_file_ops_dialogs.dart';
import '../widgets/transfer_panel.dart';
import 'log_viewer_screen.dart';
import 'remote_directory_picker.dart';
import 'remote_editor_screen.dart';
import 'remote_search_screen.dart';

/// What to do when a download would land on an existing file name.
enum _CollisionChoice { keepBoth, overwrite, cancel }

/// Whether the direct route is offered for this destination, and — when it
/// is not — a plain-English reason we can put under the disabled toggle so
/// the user is not left wondering.
class _DirectRouteOffer {
  const _DirectRouteOffer({required this.eligible, this.reason});

  final bool eligible;
  final String? reason;
}

/// The payload of a drag from a file row in one session's browser onto
/// another session's tab in the strip above.
///
/// Immutable and self-contained: it names its source (so the drop target can
/// refuse a drop on the same session, and so the transfer can be queued on
/// the source session's queue), the entries the user dragged (a single row,
/// or every selected row when the drag starts in selection mode), and the
/// directory those rows came from (informational — the drop dialog names it
/// when picking the destination folder).
///
/// A public type on purpose: the drop target is defined in `session_screen.dart`
/// and must know the payload's shape at compile time. Flutter's `DragTarget`
/// silently drops payloads whose type does not match its type parameter, so
/// mismatching this would look like "the drop simply did nothing" with no
/// error message to grep for.
class TabDropPayload {
  const TabDropPayload({
    required this.sourceSessionId,
    required this.entries,
    required this.sourceDirectory,
  });

  final String sourceSessionId;
  final List<RemoteEntry> entries;
  final String sourceDirectory;
}

/// The remote file browser: the other view on a live session.
///
/// Reuses the session's authenticated connection through
/// [SessionController.sftp], so opening it costs one extra SSH channel and no
/// extra credentials.
class FileBrowserPane extends StatefulWidget {
  // Not const: the bookmarkStore fallback below is a static final, not a
  // compile-time constant, so this constructor can no longer be one either.
  // No call site in the app built this with `const` (its `session` argument
  // never was), so nothing downstream is affected.
  FileBrowserPane({
    super.key,
    required this.session,
    required this.settingsStore,
    this.sessions,
    this.sessionId,
    this.initialShowHidden = false,
    this.onHide,
    BookmarkStore? bookmarkStore,
  }) : bookmarkStore = bookmarkStore ?? BookmarkStore.instance;

  final SessionController session;

  /// Where the editor gets the terminal font size and colour scheme from, so
  /// a file opened out of this browser is drawn in the same palette as the
  /// terminal next to it.
  final SettingsStore settingsStore;

  /// The other open sessions, so a file can be sent straight to one of them.
  /// Null in a context with no manager behind it, which simply hides the
  /// server-to-server actions.
  final SessionManager? sessions;

  /// Which entry in [sessions] this pane is showing — the *source* of a
  /// server-to-server transfer, and the one destination it must not offer.
  final String? sessionId;

  /// Seeds the per-session "show hidden files" toggle from Settings. The
  /// toggle itself stays per-session after that — this only sets where it
  /// starts.
  final bool initialShowHidden;

  /// Puts the browser away so the terminal beside it has the page, from a
  /// button in its toolbar. Null, where it is not beside the terminal, hides
  /// the button.
  final VoidCallback? onHide;

  /// Per-host saved paths, for the path bar's star toggle and its bookmarks
  /// sheet. Defaults to the process-wide store — see
  /// [BookmarkStore.instance] for why this is not threaded down from
  /// `main.dart` instead. Tests hand in their own instance, backed by a temp
  /// file, so runs do not share state with each other.
  final BookmarkStore bookmarkStore;

  @override
  State<FileBrowserPane> createState() => _FileBrowserPaneState();
}

class _FileBrowserPaneState extends State<FileBrowserPane>
    with AutomaticKeepAliveClientMixin {
  RemoteFileSystem? _sftp;

  String _path = RemotePath.root;
  List<RemoteEntry> _entries = const [];
  final Set<String> _selected = {};

  /// Only ever true for the first listing, when there is nothing yet to keep
  /// on screen; see [_opening] for every folder change after that.
  bool _loading = true;
  bool _showHidden = false;
  SftpFailure? _failure;

  /// The folder being opened, while its listing is still on the way.
  ///
  /// The folder being left stays on screen meanwhile, under the thin
  /// progress line, instead of blanking to a spinner on every click: a list
  /// that vanishes and comes back reads as a flicker, and throws away the
  /// user's place when the next folder turns out not to open.
  String? _opening;

  /// Bumped by every listing asked for, so only the newest one lands. With
  /// the old folder still on screen and still clickable, a second folder can
  /// be opened before the first has answered, and the slower reply must not
  /// overwrite the newer one.
  int _listingRequest = 0;

  /// Watches for a share arriving on this session while the browser is
  /// already open — the pending request lives on the controller, not in an
  /// event, so a pane built *after* the share still finds it.
  StreamSubscription<void>? _sessionChanges;

  StreamSubscription<List<TransferTask>>? _transferChanges;

  /// Files arriving from *another* session's transfer queue, which this pane
  /// cannot see from its own.
  StreamSubscription<String>? _arrivals;

  /// Transfers already counted, so each finishing is noticed exactly once.
  final Set<String> _refreshedFor = {};

  /// Deletes, renames, new folders and permission changes still waiting on
  /// the server, for the progress line under the toolbar. A count, not a
  /// flag, because a rename can start while a big folder is still being
  /// deleted, and the line must stay up until both are done.
  int _operationsInFlight = 0;

  /// What the server can do for the actions that run there — compress,
  /// extract, search, duplicate, change owner. Nothing until the probe in
  /// [initState] has answered.
  RemoteToolkit _toolkit = RemoteToolkit.none;
  Future<RemoteToolkit>? _toolkitProbe;

  /// Those actions while they run on the server, for the strip under the
  /// toolbar.
  final List<ServerOpEntry> _serverOps = [];

  /// Set when a transfer changed the directory on screen, cleared by the
  /// refresh it triggers once the queue is quiet.
  bool _uploadLanded = false;

  /// This host's saved paths, for the star toggle and the bookmarks sheet.
  /// Loaded once in [initState] and kept in sync by hand after every add,
  /// remove or rename — a session's host never changes mid-life, so there is
  /// nothing to re-fetch this for beyond the pane's own edits.
  List<PathBookmark> _bookmarks = const [];

  // ------------------------------------------------------- the location bar

  /// Whether the path bar is showing its text field instead of breadcrumbs.
  bool _jumping = false;
  bool _jumpBusy = false;

  /// The server's own refusal from the last failed jump, shown under the
  /// field. Held here rather than in [_failure] because a jump that fails must
  /// leave the listing — and the banner over it — exactly as it was.
  String? _jumpError;

  final TextEditingController _jumpController = TextEditingController();
  final FocusNode _jumpFocus = FocusNode();

  /// What Ctrl+L bubbles up from.
  ///
  /// `Shortcuts` only sees a key event on its way up from whatever holds the
  /// primary focus, so the pane needs a focus node of its own for the binding
  /// to be reachable. It deliberately does *not* autofocus: in the side-by-side
  /// layout the terminal is built at the same moment and autofocusing here
  /// would take the keyboard away from it. Clicking anywhere in the pane hands
  /// it over instead, which is the point at which the user means the browser.
  final FocusNode _paneFocus = FocusNode(debugLabel: 'file browser pane');

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _showHidden = widget.initialShowHidden;
    _sessionChanges = widget.session.changes.listen((_) {
      if (mounted) setState(() {});
    });
    _transferChanges =
        widget.session.transfers.changes.listen(_handleTransfers);
    _arrivals = widget.session.arrivals.listen(_handleArrival);
    unawaited(_openHome());
    unawaited(_reloadBookmarks());
    unawaited(_tools());
  }

  @override
  void dispose() {
    _sessionChanges?.cancel();
    _transferChanges?.cancel();
    _arrivals?.cancel();
    _jumpController.dispose();
    _jumpFocus.dispose();
    _paneFocus.dispose();
    super.dispose();
  }

  /// A file copied in from another server landed here.
  void _handleArrival(String directory) {
    if (!mounted || _loading || directory != _path) return;
    unawaited(_refresh());
  }

  /// Shows a finished transfer in the listing the moment it changes it.
  ///
  /// The file went into (or out of) the directory on screen, so leaving the
  /// user looking at a listing that does not reflect that — until they think
  /// to pull to refresh — makes a successful transfer look like a failed one.
  void _handleTransfers(List<TransferTask> tasks) {
    for (final task in tasks) {
      if (task.status != TransferStatus.completed) continue;
      // An upload lands here; a *move* to another server takes a file away
      // from here. Both change what this listing should say. A plain copy to
      // another server changes nothing on this side.
      final changesThisDirectory = switch (task.direction) {
        TransferDirection.upload => true,
        TransferDirection.serverToServer => task.moveSource,
        TransferDirection.download => false,
      };
      if (!changesThisDirectory) continue;
      if (!_refreshedFor.add(task.id)) continue;
      if (RemotePath.parent(task.remotePath) == _path) _uploadLanded = true;
    }
    // One listing after the batch, not one per file: uploading five files
    // should not cost five round trips just to redraw the same directory.
    if (!_uploadLanded || widget.session.transfers.hasActive) return;
    _uploadLanded = false;
    if (mounted && !_loading) unawaited(_refresh());
  }

  List<RemoteEntry> get _visible => _showHidden
      ? _entries
      : _entries.where((e) => !e.isHidden).toList(growable: false);

  bool get _selecting => _selected.isNotEmpty;

  Future<RemoteFileSystem> _client() async {
    final existing = _sftp;
    if (existing != null) return existing;
    final service = await widget.session.sftp();
    _sftp = service;
    return service;
  }

  Future<void> _openHome() async {
    setState(() {
      _loading = true;
      _failure = null;
    });
    try {
      final sftp = await _client();
      final home = await sftp.home();
      await _navigate(home, showProgress: false);
    } on SftpFailure catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _failure = e;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _failure = SftpFailure(
          context.l10n.filesErrorStartSession,
          details: e.toString(),
        );
      });
    }
  }

  /// Lists [path] and shows it. [showProgress] puts up the thin line under
  /// the toolbar while the listing is on the way — see [_opening] — and is
  /// off for a refresh, which redraws the folder already on screen.
  Future<void> _navigate(String path, {bool showProgress = true}) async {
    final request = ++_listingRequest;
    if (showProgress) {
      setState(() {
        _opening = path;
        _failure = null;
      });
    }

    try {
      final sftp = await _client();
      final entries = await sftp.list(path);
      if (!mounted || request != _listingRequest) return;
      setState(() {
        _path = RemotePath.normalize(path);
        _entries = entries;
        _selected.clear();
        _loading = false;
        _opening = null;
        _failure = null;
      });
    } on SftpFailure catch (e) {
      if (!mounted || request != _listingRequest) return;
      setState(() {
        _loading = false;
        _opening = null;
        _failure = e;
        // Staying put on a failed navigation matters: a permission-denied
        // directory should leave the user where they were, with an
        // explanation, not on a blank screen with no way back.
      });
    } catch (e) {
      if (!mounted || request != _listingRequest) return;
      setState(() {
        _loading = false;
        _opening = null;
        _failure = SftpFailure(
          context.l10n.filesErrorOpenPath(path),
          details: e.toString(),
        );
      });
    }
  }

  /// Lists the folder on screen again — or, while another one is being
  /// opened, that one. Refreshing the folder being left would supersede the
  /// open still on its way and put the user back where they had just left.
  Future<void> _refresh() =>
      _navigate(_opening ?? _path, showProgress: false);

  void _goUp() {
    final parent = RemotePath.parent(_path);
    if (parent != _path) unawaited(_navigate(parent));
  }

  // --------------------------------------------------------- go to a path

  /// Swaps the breadcrumbs for the path field, seeded with where we are.
  ///
  /// Seeded and fully selected, browser-address-bar style: the common case is
  /// typing somewhere else entirely (`/etc/nginx/sites-available/default`),
  /// and the seed is still there for anyone who presses End and extends it.
  void _openJump() {
    final seed = _path == RemotePath.root ? _path : '$_path/';
    setState(() {
      _jumping = true;
      _jumpError = null;
      _jumpController.text = seed;
      _jumpController.selection = TextSelection(
        baseOffset: 0,
        extentOffset: seed.length,
      );
    });
    _jumpFocus.requestFocus();
  }

  void _closeJump() {
    if (!_jumping) return;
    setState(() {
      _jumping = false;
      _jumpError = null;
    });
    // Back to the pane, not to nothing: Ctrl+L has to still work after Esc.
    _paneFocus.requestFocus();
  }

  /// Turns what was typed into an absolute remote path.
  ///
  /// `~` and `~/…` expand against the server's own home — the same realpath
  /// the pane opens on — and anything not absolute is taken as relative to the
  /// directory on screen, which is what a shell would do with it. All of the
  /// arithmetic (trailing slashes, `..`, duplicate separators) is
  /// [RemotePath.join]'s and [RemotePath.normalize]'s.
  Future<String> _resolveJumpTarget(
    RemoteFileSystem sftp,
    String typed,
  ) async {
    if (typed == '~' || typed == '~/') return await sftp.home();
    if (typed.startsWith('~/')) {
      // Past the `~/`, not just the `~`: what is left has to stay relative or
      // `join` would treat it as an absolute path and drop the home in front.
      return RemotePath.join(await sftp.home(), typed.substring(2));
    }
    return RemotePath.join(_path, typed);
  }

  /// Goes wherever [raw] points: a directory is navigated to, a file is
  /// opened in the editor.
  ///
  /// A file is at least as likely a target as a directory here — the whole
  /// reason to type a path is knowing exactly which file you want — so what it
  /// is gets asked of the server rather than guessed from the name.
  ///
  /// Nothing about the listing is touched until the answer is in hand. A path
  /// that is not there, or that this account cannot read, leaves the browser
  /// exactly where it was and reports the server's own words under the field.
  Future<void> _jumpTo(String raw) async {
    final typed = raw.trim();
    if (typed.isEmpty || _jumpBusy) return;

    setState(() {
      _jumpBusy = true;
      _jumpError = null;
    });

    try {
      final sftp = await _client();
      final target = await _resolveJumpTarget(sftp, typed);
      if (!mounted) return;

      // Something that stats as a non-directory is the file that was asked
      // for by name. Everything else goes through `list`, whose refusal is
      // the message worth showing when the path is wrong — `list` on a file
      // reports "not there any more", which would be a lie.
      if (!await sftp.isDirectory(target) && await sftp.exists(target)) {
        if (!mounted) return;
        setState(() {
          _jumpBusy = false;
          _jumping = false;
        });
        // Move the browser to the file's own folder on the way past. Closing
        // the editor then leaves the user among the file's siblings rather
        // than back wherever they happened to be standing beforehand — and a
        // folder that will not list is no reason to withhold the file, which
        // is the thing they actually asked for.
        try {
          final siblings = await sftp.list(RemotePath.parent(target));
          if (!mounted) return;
          setState(() {
            // Lands over any folder still being opened by a click: the path
            // typed is the newer request.
            _listingRequest++;
            _opening = null;
            _path = RemotePath.parent(target);
            _entries = siblings;
            _selected.clear();
            _failure = null;
          });
        } on SftpFailure {
          if (!mounted) return;
        }
        await _editPath(target);
        return;
      }

      final entries = await sftp.list(target);
      if (!mounted) return;
      setState(() {
        _listingRequest++;
        _opening = null;
        _path = RemotePath.normalize(target);
        _entries = entries;
        _selected.clear();
        _failure = null;
        _jumpBusy = false;
        _jumping = false;
        _jumpError = null;
      });
    } on SftpFailure catch (e) {
      if (!mounted) return;
      setState(() {
        _jumpBusy = false;
        _jumpError = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _jumpBusy = false;
        _jumpError = context.l10n.filesErrorOpenPath(typed);
      });
    }
  }

  /// The two or three places config files actually live, one tap each.
  ///
  /// Only ever on screen while the location bar is open, so the ordinary path
  /// bar keeps the width it had. The paths are their own labels; only the
  /// home directory's is a word, and so translated.
  static List<({String label, String path})> _quickDestinations(
    AppLocalizations l10n,
  ) =>
      [
        (label: '/etc', path: '/etc'),
        (label: '/var/log', path: '/var/log'),
        (label: l10n.filesJumpHome, path: '~'),
      ];

  // ------------------------------------------------------------- bookmarks

  bool get _isBookmarked => _bookmarks.any((b) => b.path == _path);

  Future<void> _reloadBookmarks() async {
    final list =
        await widget.bookmarkStore.bookmarksForHost(widget.session.host.id);
    if (mounted) setState(() => _bookmarks = list);
  }

  /// Stars or un-stars the directory on screen. No dialog either way — a
  /// bookmark is cheap to undo by tapping the same star again, unlike a
  /// remove from inside the sheet, which is the one path that goes through
  /// [showBookmarksSheet] and its per-row menu instead.
  Future<void> _toggleBookmark() async {
    final hostId = widget.session.host.id;
    if (_isBookmarked) {
      await widget.bookmarkStore.removeForPath(hostId, _path);
    } else {
      await widget.bookmarkStore.add(hostId, _path);
    }
    await _reloadBookmarks();
  }

  Future<void> _openBookmarks() async {
    await showBookmarksSheet(
      context,
      store: widget.bookmarkStore,
      hostId: widget.session.host.id,
      currentPath: _path,
      bookmarks: _bookmarks,
      onJump: (path) => unawaited(_navigate(path)),
    );
    // The sheet can add, rename or remove rows on its own (rename/remove
    // live entirely inside it) — reload once it closes rather than trying to
    // keep two copies of "this host's bookmarks" in sync action by action.
    await _reloadBookmarks();
  }

  // ------------------------------------------------------------- selection

  void _toggleSelection(RemoteEntry entry) {
    if (!entry.isDownloadable) return;
    setState(() {
      if (!_selected.remove(entry.path)) _selected.add(entry.path);
    });
  }

  void _selectAll() {
    setState(() {
      _selected
        ..clear()
        ..addAll(_visible.where((e) => e.isDownloadable).map((e) => e.path));
    });
  }

  void _clearSelection() => setState(_selected.clear);

  // ------------------------------------------------------------- transfers

  Future<void> _downloadSelected() async {
    final chosen = _visible
        .where((e) => _selected.contains(e.path))
        .toList(growable: false);
    _clearSelection();
    await _download(chosen);
  }

  Future<void> _download(List<RemoteEntry> entries) async {
    if (entries.isEmpty) return;

    final permitted = await widget.session.ensureDownloadPermission();
    if (!mounted) return;
    if (!permitted) {
      _snack(context.l10n.transferStoragePermission, isError: true);
      return;
    }

    // Resolve collisions once, up front, rather than interrupting the user
    // mid-queue with a dialog per file.
    var applyToAll = false;
    var overwriteAll = false;

    for (final entry in entries) {
      final saveAs = RemotePath.sanitiseFileName(entry.name);
      var overwrite = overwriteAll;

      if (!applyToAll) {
        final collides = await widget.session.downloadWouldCollide(saveAs);
        if (!mounted) return;
        if (collides) {
          final choice = await _askAboutCollision(
            saveAs,
            offerApplyToAll: entries.length > 1,
          );
          if (!mounted) return;
          switch (choice.$1) {
            case _CollisionChoice.cancel:
              return;
            case _CollisionChoice.overwrite:
              overwrite = true;
            case _CollisionChoice.keepBoth:
              overwrite = false;
          }
          if (choice.$2) {
            applyToAll = true;
            overwriteAll = overwrite;
          }
        }
      }

      widget.session.queueDownload(entry, overwrite: overwrite);
    }
    // No "Downloading…" toast: the transfer bar under the list and the badge
    // in the app bar already say so, with progress, and a snackbar saying it
    // again only covers the shell for four seconds. The bar's own "Saved to"
    // is the message that matters, once there is one.
  }

  /// Returns the choice, and whether it applies to the rest of the batch.
  Future<(_CollisionChoice, bool)> _askAboutCollision(
    String fileName, {
    required bool offerApplyToAll,
  }) async {
    var applyToAll = false;
    final choice = await showDialog<_CollisionChoice>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text(context.l10n.transferDownloadExistsTitle),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                context.l10n.transferDownloadExistsBody(fileName),
                style: const TextStyle(height: 1.35),
              ),
              if (offerApplyToAll)
                CheckboxListTile(
                  value: applyToAll,
                  onChanged: (v) =>
                      setDialogState(() => applyToAll = v ?? false),
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text(
                    context.l10n.transferApplyToRest,
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () =>
                  Navigator.of(context).pop(_CollisionChoice.cancel),
              child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
            ),
            TextButton(
              onPressed: () =>
                  Navigator.of(context).pop(_CollisionChoice.overwrite),
              child: Text(context.l10n.transferReplace),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.of(context).pop(_CollisionChoice.keepBoth),
              child: Text(context.l10n.transferKeepBoth),
            ),
          ],
        ),
      ),
    );
    return (choice ?? _CollisionChoice.cancel, applyToAll);
  }

  // --------------------------------------------------------------- uploads

  /// The primary upload path: pick any number of files, and land them in the
  /// directory the user is looking at.
  Future<void> _pickAndUpload() async {
    try {
      final picked = await widget.session.pickLocalFiles();
      if (!mounted || picked.isEmpty) return;
      await _uploadFiles(picked);
    } on DeviceStorageException catch (e) {
      if (mounted) _snack(e.message, isError: true);
    }
  }

  /// The other upload path: pick a whole folder and land it in the directory
  /// the user is looking at. The shape is preserved: empty subfolders too.
  ///
  /// The local walk happens synchronously before anything is queued, so the
  /// user can be told a count and a total before any bytes move — the same
  /// courtesy the recursive download path extends before it schedules
  /// hundreds of files.
  Future<void> _pickAndUploadFolder() async {
    final PickedLocalDirectory? picked;
    try {
      picked = await widget.session.pickLocalDirectory();
    } on DeviceStorageException catch (e) {
      if (mounted) _snack(e.message, isError: true);
      return;
    }
    if (!mounted || picked == null) return;

    // Captured now, in case the user navigates while the walk is running.
    final directory = _path;

    final LocalDirectoryTree tree;
    try {
      tree = await readLocalDirectoryTree(picked.path);
    } on LocalDirectoryWalkFailure catch (e) {
      if (mounted) _snack(e.message, isError: true);
      return;
    }
    if (!mounted) return;

    if (tree.isEmpty) {
      _snack(context.l10n.transferFolderEmpty(picked.name));
      return;
    }

    // Whole-folder collision decision at the top level. Every file below
    // cascades from this choice, the same rule the S2S folder path uses.
    UploadCollisionResponse? decision;
    final sftp = await _client();
    if (!mounted) return;
    final existing = await remoteNamesIn(sftp, directory, [picked.name]);
    if (!mounted) return;
    if (existing.contains(picked.name)) {
      decision = await askAboutRemoteCollisionDialog(
        context,
        picked.name,
        directory,
        offerApplyToAll: false,
        hostLabel: widget.session.host.displayName,
      );
      if (!mounted || decision == null) return;
    }

    String landingName = picked.name;
    var overwrite = false;
    if (decision != null) {
      switch (decision.action) {
        case UploadCollisionAction.overwrite:
          overwrite = true;
        case UploadCollisionAction.keepBoth:
          landingName = RemotePath.deduplicate(
            picked.name,
            (candidate) => existing.contains(candidate),
          );
        case UploadCollisionAction.skip:
          _snack(context.l10n.transferSkippedName(picked.name));
          return;
      }
    }

    widget.session.queueUploadDirectory(
      pickedPath: picked.path,
      pickedName: picked.name,
      remoteDirectory: directory,
      asName: landingName,
      overwrite: overwrite,
      totalBytes: tree.totalBytes,
    );
    // Nothing to announce: the transfer bar shows the upload from here on.
  }

  /// Uploads [files] into the directory currently on screen, resolving name
  /// collisions with the server first.
  ///
  /// Shared by the picker and by files handed to the session from the Android
  /// share sheet — from here down they are the same thing.
  Future<void> _uploadFiles(List<PickedLocalFile> files) async {
    if (files.isEmpty) return;
    // Captured now: the user can navigate away while a collision dialog is
    // up, and the upload must land where they said, not where they ended up.
    final directory = _path;

    try {
      final sftp = await _client();
      final existing = await remoteNamesIn(
        sftp,
        directory,
        files.map((f) => f.name),
      );
      if (!mounted) return;

      final plan = await resolveUploadPlan(
        fileNames: files.map((f) => f.name).toList(growable: false),
        existingNames: existing,
        ask: (fileName, {required offerApplyToAll}) => _askAboutRemoteCollision(
          fileName,
          directory,
          offerApplyToAll: offerApplyToAll,
        ),
      );
      if (!mounted || plan.cancelled) return;

      if (plan.uploads.isEmpty) {
        _snack(context.l10n.transferNothingUploaded);
        return;
      }
      for (final upload in plan.uploads) {
        widget.session.queueUpload(
          files[upload.sourceIndex],
          directory,
          asName: upload.remoteName,
        );
      }
      // The transfer bar shows the uploads themselves. What it cannot show
      // is the files the user chose to skip, so only that earns a snackbar.
      if (plan.skipped.isNotEmpty) {
        _snack(_uploadQueuedMessage(plan, directory));
      }
    } on SftpFailure catch (e) {
      if (mounted) _snack(e.message, isError: true);
    }
  }

  String _uploadQueuedMessage(UploadPlan plan, String directory) {
    final l10n = context.l10n;
    final count = plan.uploads.length;
    final head = count == 1
        ? l10n.transferUploadingName(
            plan.uploads.single.remoteName,
            directory,
          )
        : l10n.transferUploadingCount(count, directory);
    if (plan.skipped.isEmpty) return head;
    return '$head · ${l10n.transferNoteSkipped(plan.skipped.length)}';
  }

  Future<UploadCollisionResponse?> _askAboutRemoteCollision(
    String fileName,
    String directory, {
    required bool offerApplyToAll,
    String? hostLabel,
  }) =>
      askAboutRemoteCollisionDialog(
        context,
        fileName,
        directory,
        offerApplyToAll: offerApplyToAll,
        hostLabel: hostLabel,
      );

  /// Takes the files a share handed to this session and uploads them here.
  Future<void> _uploadShared(PendingUpload pending) async {
    widget.session.clearPendingUpload();
    await _uploadFiles(pending.files);
  }

  // ---------------------------------------------------- server to server

  /// The other sessions this pane could send files to, or an empty list when
  /// there is no manager behind it.
  List<ManagedSession> get _destinations {
    final manager = widget.sessions;
    final id = widget.sessionId;
    if (manager == null || id == null) return const [];
    return manager.destinationsFor(id);
  }

  /// Copies (or moves) [entries] straight to another connected server.
  ///
  /// The bytes go source → this app → destination, chunk by chunk, and never
  /// touch the device's storage: see `remote_copy.dart` for how the read side
  /// is held back by the write side. Nothing here waits for that — the plan is
  /// made, the transfers are queued on this session, and both sessions stay
  /// usable while they run.
  Future<void> _sendToServer(
    List<RemoteEntry> entries, {
    required bool move,
  }) async {
    if (entries.isEmpty) return;
    final destinations = _destinations;
    if (destinations.isEmpty) {
      _snack(context.l10n.transferNeedSecondServer);
      return;
    }

    final target = destinations.length == 1
        ? destinations.single
        : await _pickDestinationSession(destinations, move: move);
    if (!mounted || target == null) return;

    // Once the destination is known, the rest of the flow — route pick,
    // folder pick, collision plan, queue, snackbar — is shared with the
    // drag-onto-tab entry point in `session_screen.dart`, which walks in
    // already knowing which tab was dropped on.
    await sendEntriesToSession(
      context,
      source: widget.session,
      destination: target,
      entries: entries,
      move: move,
      onQueued: _clearSelection,
    );
  }

  /// Which of several open servers the files are going to.
  Future<ManagedSession?> _pickDestinationSession(
    List<ManagedSession> destinations, {
    required bool move,
  }) {
    final theme = Theme.of(context);
    return showModalBottomSheet<ManagedSession>(
      context: context,
      backgroundColor: theme.colorScheme.surfaceContainerHigh,
      // One row per open session, so this list has no fixed height — enough
      // servers and a Column would overflow instead of scrolling, hiding the
      // destinations at the bottom. Shrink-wrapped so a short list still
      // sizes itself to its content.
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              title: Text(
                move
                    ? context.l10n.transferPickServerMove
                    : context.l10n.transferPickServerCopy,
              ),
              subtitle: Text(context.l10n.transferPickServerSubtitle),
            ),
            const Divider(height: 1),
            for (final destination in destinations)
              ListTile(
                leading: Icon(Icons.dns_outlined,
                    color: theme.colorScheme.primary),
                title: Text(destination.host.displayName),
                subtitle: Text(destination.host.target),
                onTap: () => Navigator.of(context).pop(destination),
              ),
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------ recursive folder download

  /// Walks [directory] and downloads everything under it, keeping the shape
  /// of the tree under `Download/<name>/`.
  ///
  /// The walk happens first and as its own step: a folder is the one thing in
  /// this browser whose size is invisible from the row that was tapped, so
  /// the user gets a count and a total before anything moves, and a way out
  /// while the scan is still running.
  Future<void> _downloadDirectory(RemoteEntry directory) async {
    final permitted = await widget.session.ensureDownloadPermission();
    if (!mounted) return;
    if (!permitted) {
      _snack(context.l10n.transferStoragePermission, isError: true);
      return;
    }

    final RemoteFileSystem sftp;
    try {
      sftp = await _client();
    } on SftpFailure catch (e) {
      if (mounted) _snack(e.message, isError: true);
      return;
    }
    if (!mounted) return;

    final outcome = await showDialog<_ScanOutcome>(
      context: context,
      barrierDismissible: false,
      builder: (context) => _ScanningDialog(
        filesystem: sftp,
        directory: directory.path,
        name: directory.name,
      ),
    );
    if (!mounted || outcome == null || outcome.cancelled) return;

    final failure = outcome.error;
    if (failure != null) {
      _snack(
        failure is SftpFailure
            ? failure.message
            : context.l10n.transferFolderReadFailed(directory.name),
        isError: true,
      );
      return;
    }

    final plan = outcome.plan!;
    if (plan.isEmpty) {
      _snack(
        plan.unreadable.isEmpty
            ? context.l10n.transferFolderNoFiles(directory.name)
            : context.l10n.transferFolderUnreadable(directory.name),
      );
      return;
    }

    final confirmed = await _confirmDirectoryDownload(directory.name, plan);
    if (!mounted || confirmed != true) return;

    for (final file in plan.files) {
      widget.session.queuePlannedDownload(file);
    }
    // The confirm just named the count and the folder, and the transfer bar
    // takes it from here: a toast repeating both would only cover the shell.
  }

  Future<bool?> _confirmDirectoryDownload(
    String name,
    DirectoryDownloadPlan plan,
  ) {
    final l10n = context.l10n;
    final notes = <String>[
      if (plan.skippedLinks > 0)
        l10n.transferFolderSkippedLinks(plan.skippedLinks),
      if (plan.unreadable.isNotEmpty)
        l10n.transferFolderUnreadableFolders(plan.unreadable.length),
      if (plan.truncated) l10n.transferFolderTruncated(plan.fileCount),
    ];

    return showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.l10n.transferFolderConfirmTitle(name)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              context.l10n.transferFolderConfirmBody(
                plan.fileCount,
                RemotePath.formatBytes(plan.totalBytes),
                plan.rootName,
              ),
              style: const TextStyle(height: 1.35),
            ),
            for (final note in notes) ...[
              const SizedBox(height: 10),
              Text(
                note,
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.3,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(context.l10n.filesDownload),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------- editing

  /// Opens [entry] in the built-in editor, over this session's SFTP channel.
  ///
  /// The same [RemoteFileSystem] the listing came from is handed straight to
  /// the editor: no second connection, no second credential prompt, and no
  /// interaction with the transfer queue — an edit is a round trip, not a
  /// transfer. The refusals (binary, too large) belong to the editor, which
  /// is where the bytes are, so nothing is pre-judged from the row here.
  Future<void> _edit(RemoteEntry entry) => _editPath(entry.path);

  /// The same, for a path with no row behind it — what the location bar hands
  /// over when what was typed turns out to be a file.
  Future<void> _editPath(String path) async {
    final RemoteFileSystem sftp;
    try {
      sftp = await _client();
    } on SftpFailure catch (e) {
      if (mounted) _snack(e.message, isError: true);
      return;
    }
    if (!mounted) return;

    await openRemoteEditor(
      context,
      filesystem: sftp,
      settingsStore: widget.settingsStore,
      paths: [path],
      hostLabel: widget.session.host.displayName,
    );
    // A save changes the size and the timestamp on the row behind the
    // editor; coming back to a listing that still shows the old ones makes a
    // successful save look like it did nothing.
    if (mounted && !_loading) unawaited(_refresh());
  }

  /// Opens the live log viewer on [entry].
  ///
  /// Straight to the viewer with no SFTP round trip first: the tail runs over
  /// an exec channel, not the filesystem, and the viewer does its own
  /// readable check before it starts anything.
  Future<void> _tail(RemoteEntry entry) async {
    await openLogViewer(
      context,
      session: widget.session,
      path: entry.path,
      settingsStore: widget.settingsStore,
    );
  }

  /// Puts the remote path on the clipboard, so it can be pasted straight into
  /// the terminal pane next door.
  Future<void> _copyPath(RemoteEntry entry) async {
    await Clipboard.setData(ClipboardData(text: entry.path));
    if (mounted) _snack(context.l10n.filesCopiedPath(entry.path));
  }

  // -------------------------------------------------------- file operations

  /// Runs [operation] with the progress line showing.
  ///
  /// A recursive delete is one round trip per file, which over a phone's
  /// connection can take long enough that a listing that has not changed yet
  /// looks like a delete that did nothing.
  Future<T> _whileWorking<T>(Future<T> Function() operation) async {
    setState(() => _operationsInFlight++);
    try {
      return await operation();
    } finally {
      _operationsInFlight--;
      if (mounted) setState(() {});
    }
  }

  /// Whether the listing is about to hide [name], so the snackbar for a new
  /// `.env` can say so rather than look like a create that failed.
  bool _hiddenByFilter(String name) => name.startsWith('.') && !_showHidden;

  /// Asks, then deletes [entries] from the server and redraws the listing.
  ///
  /// One at a time and to the end: a refusal on one entry is no reason to
  /// keep the rest, which the user has already confirmed. What could not be
  /// deleted is said afterwards, in the server's words.
  Future<void> _delete(List<RemoteEntry> entries) async {
    if (entries.isEmpty) return;
    final confirmed = await _confirmDelete(entries);
    if (!mounted || confirmed != true) return;

    final RemoteFileSystem sftp;
    try {
      sftp = await _client();
    } on SftpFailure catch (e) {
      if (mounted) _snack(e.message, isError: true);
      return;
    }
    if (!mounted) return;

    final failures = <SftpFailure>[];
    await _whileWorking(() async {
      for (final entry in entries) {
        final failure = await deleteRemoteEntry(sftp, entry);
        if (failure != null) failures.add(failure);
      }
    });
    if (!mounted) return;
    // Cleared here as well as by the refresh, which keeps the selection if
    // the listing fails — and a selection of paths that are gone would offer
    // to download them.
    _clearSelection();
    await _refresh();
    if (!mounted) return;

    final l10n = context.l10n;
    if (failures.isEmpty) {
      _snack(
        entries.length == 1
            ? l10n.filesSnackDeletedName(entries.single.name)
            : l10n.filesSnackDeletedCount(entries.length),
      );
    } else if (entries.length == 1) {
      _snack(failures.single.message, isError: true);
    } else {
      _snack(
        l10n.filesSnackDeleteFailures(
          entries.length,
          failures.length,
          failures.first.message,
        ),
        isError: true,
      );
    }
  }

  Future<void> _deleteSelected() => _delete(
        _visible
            .where((e) => _selected.contains(e.path))
            .toList(growable: false),
      );

  /// Names what is about to go, and says plainly when that is more than the
  /// row that was tapped — a folder takes everything under it with it — or
  /// less: a link goes on its own, and what it points to stays.
  Future<bool?> _confirmDelete(List<RemoteEntry> entries) {
    final single = entries.length == 1 ? entries.single : null;
    final String title;
    final String body;
    final l10n = context.l10n;
    if (single == null) {
      title = l10n.filesDeleteTitleMany(entries.length);
      body = entries.any((e) => e.kind == RemoteEntryKind.directory)
          ? l10n.filesDeleteBodyManyFolders
          : l10n.filesDeleteBodyMany;
    } else if (single.kind == RemoteEntryKind.directory) {
      title = l10n.filesDeleteFolderTitle(single.name);
      body = l10n.filesDeleteFolderBody;
    } else if (single.kind == RemoteEntryKind.symlink) {
      title = l10n.filesDeleteLinkTitle(single.name);
      body = single.isNavigable
          ? l10n.filesDeleteLinkToFolderBody
          : l10n.filesDeleteLinkToFileBody;
    } else {
      title = l10n.filesDeleteFileTitle(single.name);
      body = l10n.filesDeleteFileBody;
    }

    // Enough names to recognise the batch by, without a dialog that grows
    // off the screen when the selection is a whole folder's worth.
    const listed = 5;
    final names = single == null
        ? [for (final entry in entries.take(listed)) entry.name]
        : const <String>[];
    final unlisted = entries.length - names.length;

    return showDialog<bool>(
      context: context,
      builder: (context) {
        final theme = Theme.of(context);
        return AlertDialog(
          title: Text(title),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final name in names)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontFamily: AppTheme.monoFontFamily,
                      fontFamilyFallback: AppTheme.monoFontFamilyFallback,
                      fontSize: 13,
                    ),
                  ),
                ),
              if (single == null && unlisted > 0)
                Text(
                  context.l10n.filesDeleteMoreNames(unlisted),
                  style: TextStyle(
                    fontSize: 13,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              if (names.isNotEmpty) const SizedBox(height: 8),
              Text(body, style: const TextStyle(height: 1.35)),
            ],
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
  }

  /// Renames [entry] where it stands. The dialog refuses a name that is
  /// taken before the server is asked — see [remoteNameTaken] for why the
  /// server cannot be left to refuse it.
  Future<void> _rename(RemoteEntry entry) async {
    final l10n = context.l10n;
    final RemoteFileSystem sftp;
    try {
      sftp = await _client();
    } on SftpFailure catch (e) {
      if (mounted) _snack(e.message, isError: true);
      return;
    }
    if (!mounted) return;

    final directory = RemotePath.parent(entry.path);
    final name = await showDialog<String>(
      context: context,
      builder: (context) => _NameDialog(
        title: l10n.filesRenameTitle,
        confirmLabel: l10n.filesRenameButton,
        initial: entry.name,
        // A file keeps its extension unless the user means to change it,
        // the way every desktop file manager starts a rename.
        selectStem: !entry.isNavigable,
        check: (name) async {
          if (name == entry.name) return null;
          final taken = await remoteNameTaken(
            sftp,
            directory,
            name,
            renaming: entry.name,
          );
          return taken ? l10n.filesRenameTaken(name) : null;
        },
      ),
    );
    if (!mounted || name == null || name == entry.name) return;

    try {
      await _whileWorking(
        () => sftp.rename(entry.path, RemotePath.join(directory, name)),
      );
    } on SftpFailure catch (e) {
      if (mounted) _snack(e.message, isError: true);
      return;
    }
    if (!mounted) return;
    await _refresh();
    if (!mounted) return;
    _snack(
      _hiddenByFilter(name)
          ? l10n.filesSnackRenamedHidden(name)
          : l10n.filesSnackRenamed(name),
    );
  }

  /// F2 with exactly one row selected.
  void _renameSelected() {
    final chosen = _visible.where((e) => _selected.contains(e.path));
    if (chosen.length == 1) unawaited(_rename(chosen.single));
  }

  /// Makes a folder in the directory on screen.
  Future<void> _createFolder() async {
    final l10n = context.l10n;
    // Captured now, like an upload's destination: the folder goes where the
    // user was looking when they asked for it.
    final directory = _path;
    final RemoteFileSystem sftp;
    try {
      sftp = await _client();
    } on SftpFailure catch (e) {
      if (mounted) _snack(e.message, isError: true);
      return;
    }
    if (!mounted) return;

    final name = await showDialog<String>(
      context: context,
      builder: (context) => _NameDialog(
        title: l10n.filesNewFolder,
        confirmLabel: l10n.filesNewFolderCreate,
        hint: l10n.filesNewFolderHint,
        check: (name) async => await remoteNameTaken(sftp, directory, name)
            ? l10n.filesNameExistsHere(name)
            : null,
      ),
    );
    if (!mounted || name == null) return;

    try {
      await _whileWorking(() => sftp.mkdir(RemotePath.join(directory, name)));
    } on SftpFailure catch (e) {
      if (mounted) _snack(e.message, isError: true);
      return;
    }
    if (!mounted) return;
    await _refresh();
    if (!mounted) return;
    _snack(
      _hiddenByFilter(name)
          ? l10n.filesSnackCreatedFolderHidden(name)
          : l10n.filesSnackCreatedFolder(name),
    );
  }

  /// Whether the Permissions row belongs on [entry]'s sheet: the server
  /// reported a mode in the listing, and the filesystem can change one.
  ///
  /// Files and folders only. A server's chmod follows a symlink, so offering
  /// it on a link would show and change the permissions of whatever the link
  /// points to, under the link's name.
  bool _canChangePermissions(RemoteEntry entry) =>
      _sftp is RemoteFileMetadata &&
      entry.permissions != null &&
      (entry.kind == RemoteEntryKind.file ||
          entry.kind == RemoteEntryKind.directory);

  /// Shows [entry]'s mode, fresh from the server, and applies a new one.
  Future<void> _editPermissions(RemoteEntry entry) async {
    final RemoteFileSystem sftp;
    try {
      sftp = await _client();
    } on SftpFailure catch (e) {
      if (mounted) _snack(e.message, isError: true);
      return;
    }
    if (sftp is! RemoteFileMetadata) return;
    final metadata = sftp as RemoteFileMetadata;

    // Asked again rather than read off the row: the listing can be minutes
    // old, and the dialog is about to offer to write this value back.
    final current = (await metadata.statFile(entry.path))?.permissions;
    if (!mounted) return;
    if (current == null) {
      _snack(
        context.l10n.filesPermissionsUnknown(entry.name),
        isError: true,
      );
      return;
    }

    final chosen = await showDialog<int>(
      context: context,
      builder: (context) => _PermissionsDialog(name: entry.name, mode: current),
    );
    if (!mounted || chosen == null || chosen == current) return;

    final applied =
        await _whileWorking(() => metadata.setPermissions(entry.path, chosen));
    if (!mounted) return;
    if (!applied) {
      _snack(
        context.l10n.filesPermissionsRefused(entry.name),
        isError: true,
      );
      return;
    }
    await _refresh();
    if (!mounted) return;
    _snack(
      context.l10n.filesSnackPermissionsChanged(
        entry.name,
        _octalMode(chosen),
      ),
    );
  }

  // ------------------------------------------------- server-side operations

  /// Asks the server, once, what it can do; see [RemoteToolkit]. Until it
  /// answers the actions that need it are simply not offered. A probe that
  /// met a dropped link learnt nothing, so it is asked again next time.
  Future<RemoteToolkit> _tools() => _toolkitProbe ??= () async {
        final transport = widget.session.connection;
        final kit = await RemoteToolkit.probe(transport);
        if (kit.tools.isEmpty && transport.isClosed) _toolkitProbe = null;
        if (mounted) setState(() => _toolkit = kit);
        return kit;
      }();

  /// Runs [script] as a job on the server, with a line under the toolbar
  /// that can stop it, and says how it went.
  Future<ServerOpOutcome> _runServerOp(
    String label,
    String script, {
    String? afterCancel,
  }) async {
    final op = ServerOperation(
      transport: () => widget.session.connection,
      script: script,
      afterCancel: afterCancel,
    );
    final entry = ServerOpEntry(label: label, onStop: op.cancel);
    setState(() => _serverOps.add(entry));
    try {
      return await op.run();
    } finally {
      if (mounted) setState(() => _serverOps.remove(entry));
    }
  }

  /// Refreshes if the folder on screen is the one that changed, then says
  /// how [outcome] went.
  Future<void> _reportServerOp(
    ServerOpOutcome outcome,
    String what, {
    required String directory,
    String? success,
    SnackBarAction? action,
  }) async {
    if (!mounted) return;
    if (outcome.state != ServerOpState.failed && _path == directory) {
      await _refresh();
    }
    if (!mounted) return;
    if (outcome.succeeded && success != null) {
      showReplacingSnackBar(
        context,
        // Not persistent, which a SnackBar with an action otherwise is: an
        // extract's "Open" would hold the bottom of the window, over the
        // shell, until something else replaced it.
        SnackBar(content: Text(success), action: action, persist: false),
      );
      return;
    }
    _snack(
      describeServerOp(context.l10n, outcome, what),
      isError: outcome.state == ServerOpState.failed ||
          outcome.state == ServerOpState.lost,
    );
  }

  /// Packs [entries] (all in the folder on screen) into one archive beside
  /// them.
  Future<void> _compress(List<RemoteEntry> entries) async {
    if (entries.isEmpty) return;
    final l10n = context.l10n;
    final kit = await _tools();
    final formats = kit.compressFormats;
    if (!mounted || formats.isEmpty) return;
    final directory = RemotePath.parent(entries.first.path);
    final RemoteFileSystem sftp;
    try {
      sftp = await _client();
    } on SftpFailure catch (e) {
      if (mounted) _snack(e.message, isError: true);
      return;
    }
    if (!mounted) return;
    final folderName = RemotePath.basename(directory);
    final stem = entries.length == 1
        ? (entries.single.isNavigable
            ? entries.single.name
            : ArchiveKind.stem(entries.single.name))
        : (folderName == RemotePath.root ? 'archive' : folderName);
    final choice = await showDialog<CompressChoice>(
      context: context,
      builder: (context) => CompressDialog(
        itemNames: [for (final e in entries) e.name],
        suggestedStem: stem,
        formats: formats,
        check: (name) async => await remoteNameTaken(sftp, directory, name)
            ? l10n.filesNameExistsHere(name)
            : null,
      ),
    );
    if (!mounted || choice == null) return;

    // Kept well under the 255-byte name limit whatever the archive's name.
    final head = choice.name.length > 100
        ? choice.name.substring(0, 100)
        : choice.name;
    final part = '.$head.ssg-part-${ServerSideJob.newId().substring(0, 8)}';
    final what = entries.length == 1
        ? l10n.filesCompressProgressName(entries.single.name)
        : l10n.filesCompressProgressCount(entries.length);
    _clearSelection();
    final outcome = await _runServerOp(
      what,
      RemoteFileCommands.compress(
        directory: directory,
        names: [for (final e in entries) e.name],
        archiveName: choice.name,
        partName: part,
        format: choice.format,
        tools: kit,
      ),
      afterCancel:
          RemoteFileCommands.removeFile(RemotePath.join(directory, part)),
    );
    await _reportServerOp(
      outcome,
      what,
      directory: directory,
      success: _hiddenByFilter(choice.name)
          ? l10n.filesCompressDoneHidden(choice.name)
          : l10n.filesCompressDone(choice.name),
    );
  }

  /// Unpacks [entry] into a folder beside it — a new one, unless the user
  /// chooses to go into one that is already there.
  Future<void> _extract(RemoteEntry entry) async {
    final l10n = context.l10n;
    final kind = ArchiveKind.of(entry.name);
    if (kind == null) return;
    final kit = await _tools();
    if (!mounted || !kit.canExtract(kind)) return;
    final directory = RemotePath.parent(entry.path);
    final RemoteFileSystem sftp;
    try {
      sftp = await _client();
    } on SftpFailure catch (e) {
      if (mounted) _snack(e.message, isError: true);
      return;
    }
    if (!mounted) return;
    final choice = await showDialog<ExtractChoice>(
      context: context,
      builder: (context) => ExtractDialog(
        archiveName: entry.name,
        suggestedFolder: ArchiveKind.stem(entry.name),
        folderExists: (name) async {
          if (!await remoteNameTaken(sftp, directory, name)) return false;
          final entries = await sftp.list(directory);
          final there = entries.where((e) => e.name == name).firstOrNull;
          if (there == null || there.kind == RemoteEntryKind.directory) {
            return true;
          }
          return l10n.filesExtractNotAFolder(name);
        },
      ),
    );
    if (!mounted || choice == null) return;

    final target = RemotePath.join(directory, choice.folder);
    final what = l10n.filesExtractProgress(entry.name);
    final outcome = await _runServerOp(
      what,
      RemoteFileCommands.extract(
        archivePath: entry.path,
        kind: kind,
        destination: target,
        mode: choice.mode,
        tools: kit,
      ),
    );
    await _reportServerOp(
      outcome,
      what,
      directory: directory,
      success: l10n.filesExtractDone(choice.folder),
      action: SnackBarAction(
        label: l10n.filesExtractOpen,
        onPressed: () => unawaited(_navigate(target)),
      ),
    );
  }

  /// Copies each of [entries] beside itself, as "name copy".
  Future<void> _duplicate(List<RemoteEntry> entries) async {
    if (entries.isEmpty) return;
    final l10n = context.l10n;
    final kit = await _tools();
    if (!mounted || !kit.canDuplicate) return;
    final RemoteFileSystem sftp;
    try {
      sftp = await _client();
    } on SftpFailure catch (e) {
      if (mounted) _snack(e.message, isError: true);
      return;
    }
    _clearSelection();
    for (final entry in entries) {
      if (!mounted) return;
      final directory = RemotePath.parent(entry.path);
      final Set<String> taken;
      try {
        taken = {for (final e in await sftp.list(directory)) e.name};
      } on SftpFailure catch (e) {
        if (mounted) _snack(e.message, isError: true);
        return;
      }
      final name = RemoteFileCommands.copyName(
        entry.name,
        taken.contains,
        isDirectory: entry.kind == RemoteEntryKind.directory,
      );
      final what = l10n.filesDuplicateProgress(entry.name);
      final outcome = await _runServerOp(
        what,
        RemoteFileCommands.duplicate(
          source: entry.path,
          destination: RemotePath.join(directory, name),
          tools: kit,
        ),
      );
      await _reportServerOp(
        outcome,
        what,
        directory: directory,
        success: l10n.filesDuplicateDone(name),
      );
      if (!outcome.succeeded) return;
    }
  }

  /// `chown` on [entries], through a form that shows whose they are now.
  Future<void> _changeOwner(List<RemoteEntry> entries) async {
    if (entries.isEmpty) return;
    final l10n = context.l10n;
    final kit = await _tools();
    if (!mounted || !kit.canChangeOwner) return;
    ({String owner, String group})? current;
    if (entries.length == 1) {
      try {
        final result = await RemoteExec.run(
          widget.session.connection,
          RemoteFileCommands.ownerOf(entries.single.path),
        );
        if (result.succeeded) {
          current = RemoteFileCommands.parseOwner(result.stdout);
        }
      } catch (_) {
        // The form works without it.
      }
    }
    if (!mounted) return;
    final choice = await showDialog<OwnerChoice>(
      context: context,
      builder: (context) => ChangeOwnerDialog(
        itemNames: [for (final e in entries) e.name],
        anyFolder: entries.any((e) => e.kind == RemoteEntryKind.directory),
        currentOwner: current?.owner,
        currentGroup: current?.group,
      ),
    );
    if (!mounted || choice == null) return;
    final directory = RemotePath.parent(entries.first.path);
    final spec = RemoteFileCommands.ownerSpec(choice.owner, choice.group)!;
    final what = entries.length == 1
        ? l10n.filesOwnerProgressName(entries.single.name)
        : l10n.filesOwnerProgressCount(entries.length);
    _clearSelection();
    final outcome = await _runServerOp(
      what,
      RemoteFileCommands.changeOwner(
        paths: [for (final e in entries) e.path],
        owner: choice.owner,
        group: choice.group,
        recursive: choice.recursive,
      ),
    );
    await _reportServerOp(
      outcome,
      what,
      directory: directory,
      success: entries.length == 1
          ? l10n.filesOwnerDoneName(entries.single.name, spec)
          : l10n.filesOwnerDoneCount(entries.length, spec),
    );
  }

  /// Searches the server from the folder on screen, and opens what was
  /// picked: a folder by going into it, a file by going to its folder and
  /// offering its actions.
  Future<void> _openSearch() async {
    final kit = await _tools();
    if (!mounted || !kit.canSearch) return;
    final hit = await Navigator.of(context).push<RemoteSearchHit>(
      MaterialPageRoute(
        builder: (_) => RemoteSearchScreen(
          transport: () => widget.session.connection,
          directory: _path,
          toolkit: kit,
        ),
      ),
    );
    if (!mounted || hit == null) return;
    if (hit.isDirectory) {
      await _navigate(hit.path);
      return;
    }
    await _navigate(hit.folder);
    if (!mounted) return;
    final entry = _entries.where((e) => e.path == hit.path).firstOrNull;
    if (entry == null) {
      _snack(
        context.l10n.filesSearchHitGone(hit.name, hit.folder),
        isError: true,
      );
      return;
    }
    if (entry.isHidden && !_showHidden) setState(() => _showHidden = true);
    await _showEntryActions(entry);
  }

  List<RemoteEntry> get _selectedEntries => _visible
      .where((e) => _selected.contains(e.path))
      .toList(growable: false);

  /// Says [message] in place of whatever snackbar is up, rather than queued
  /// behind it — see [showReplacingSnackBar].
  ///
  /// The pane's own Scaffold is nested, so this lands on the session
  /// screen's and spans the whole window, over the shell: three deletes in a
  /// row used to hold it there for twelve seconds. An error keeps the
  /// default, longer duration and the error colour; anything else is gone in
  /// three.
  void _snack(String message, {bool isError = false}) {
    if (!isError) {
      showReplacingSnack(context, message);
      return;
    }
    showReplacingSnackBar(
      context,
      SnackBar(
        content: Text(message),
        backgroundColor: Theme.of(context).colorScheme.error,
      ),
    );
  }

  Future<void> _sendSelected({required bool move}) async {
    final chosen = _visible
        .where((e) => _selected.contains(e.path))
        .toList(growable: false);
    await _sendToServer(chosen, move: move);
  }

  /// Everything that can be done to [entry] from its row, in order.
  ///
  /// The one list both the long-press sheet and the right-click menu are
  /// drawn from, so the two can never offer different things, or the same
  /// things in a different order. Read fresh each time, so the "another
  /// server" rows appear only when there is in fact another server open right
  /// now. Directories are first-class targets since Phase 12.5 — the
  /// folder-copy and folder-move paths handle them the same way the file
  /// paths do at this layer.
  List<_EntryAction> _entryActions(RemoteEntry entry) {
    final l10n = context.l10n;
    final canSend = (entry.kind == RemoteEntryKind.file ||
            entry.kind == RemoteEntryKind.directory) &&
        _destinations.isNotEmpty;
    final isFolder = entry.kind == RemoteEntryKind.directory;
    final canChmod = _canChangePermissions(entry);
    // The server-side rows, only for what this server's tools can do.
    final kit = _toolkit;
    if (kit.tools.isEmpty) unawaited(_tools());
    final archive = entry.isDownloadable ? ArchiveKind.of(entry.name) : null;
    final canExtract = archive != null && kit.canExtract(archive);
    final real = entry.kind != RemoteEntryKind.other;
    final canCompress = real && kit.compressFormats.isNotEmpty;
    final canDuplicate = real && kit.canDuplicate;
    final canChown = real && kit.canChangeOwner;

    return [
      if (entry.isDownloadable)
        _EntryAction(
          icon: Icons.edit_note,
          label: l10n.filesActionEdit,
          subtitle: l10n.filesActionEditSubtitle,
          highlight: true,
          onSelected: () => unawaited(_edit(entry)),
        ),
      if (entry.isDownloadable)
        _EntryAction(
          icon: Icons.download,
          label: l10n.filesDownload,
          subtitle: l10n.filesActionDownloadSubtitle,
          onSelected: () => unawaited(_download([entry])),
        ),
      // Same predicate as Edit and Download: a regular file the server will
      // let us read. `tail -F` on a directory follows nothing, and the
      // viewer's own readable check would only refuse it a round trip later.
      if (entry.isDownloadable)
        _EntryAction(
          icon: Icons.subject,
          label: l10n.filesActionTail,
          subtitle: l10n.filesActionTailSubtitle,
          onSelected: () => unawaited(_tail(entry)),
        ),
      if (entry.isNavigable)
        _EntryAction(
          icon: Icons.download_for_offline_outlined,
          label: l10n.filesActionDownloadFolder,
          subtitle: l10n.filesActionDownloadFolderSubtitle(entry.name),
          onSelected: () => unawaited(_downloadDirectory(entry)),
        ),
      if (canSend) ...[
        _EntryAction(
          icon: Icons.drive_file_move_outlined,
          label: isFolder
              ? l10n.filesActionCopyFolderToServer
              : l10n.filesActionCopyToServer,
          subtitle: l10n.filesActionCopyToServerSubtitle,
          onSelected: () => unawaited(_sendToServer([entry], move: false)),
        ),
        _EntryAction(
          icon: Icons.drive_file_move_rtl_outlined,
          label: isFolder
              ? l10n.filesActionMoveFolderToServer
              : l10n.filesActionMoveToServer,
          subtitle: isFolder
              ? l10n.filesActionMoveFolderToServerSubtitle
              : l10n.filesActionMoveToServerSubtitle,
          onSelected: () => unawaited(_sendToServer([entry], move: true)),
        ),
      ],
      _EntryAction(
        icon: Icons.drive_file_rename_outline,
        label: l10n.filesActionRename,
        keys: 'F2',
        onSelected: () => unawaited(_rename(entry)),
      ),
      if (canChmod)
        _EntryAction(
          icon: Icons.lock_outline,
          label: l10n.filesActionPermissions,
          subtitle: l10n.filesActionPermissionsNow(
            _octalMode(entry.permissions!),
          ),
          onSelected: () => unawaited(_editPermissions(entry)),
        ),
      if (canExtract)
        _EntryAction(
          icon: Icons.unarchive_outlined,
          label: l10n.filesExtractAction,
          subtitle: l10n.filesExtractActionSubtitle,
          onSelected: () => unawaited(_extract(entry)),
        ),
      if (canCompress)
        _EntryAction(
          icon: Icons.archive_outlined,
          label: l10n.filesCompressAction,
          // One format or both: there are only the two.
          subtitle: kit.compressFormats.length == 1
              ? l10n.filesCompressActionSubtitleOne(
                  kit.compressFormats.single.label,
                )
              : l10n.filesCompressActionSubtitleTwo(
                  kit.compressFormats.first.label,
                  kit.compressFormats.last.label,
                ),
          onSelected: () => unawaited(_compress([entry])),
        ),
      if (canDuplicate)
        _EntryAction(
          icon: Icons.control_point_duplicate,
          label: l10n.filesDuplicateAction,
          subtitle: l10n.filesDuplicateActionSubtitle(
            RemoteFileCommands.copyName(
              entry.name,
              (name) => _entries.any((e) => e.name == name),
              isDirectory: isFolder,
            ),
          ),
          onSelected: () => unawaited(_duplicate([entry])),
        ),
      if (canChown)
        _EntryAction(
          icon: Icons.manage_accounts_outlined,
          label: l10n.filesOwnerAction,
          onSelected: () => unawaited(_changeOwner([entry])),
        ),
      if (entry.isDownloadable)
        _EntryAction(
          icon: Icons.checklist,
          label: l10n.filesActionSelect,
          onSelected: () => _toggleSelection(entry),
        ),
      _EntryAction(
        icon: Icons.copy_all_outlined,
        label: l10n.filesActionCopyPath,
        subtitle: entry.path,
        subtitleLines: 1,
        onSelected: () => unawaited(_copyPath(entry)),
      ),
      // Last, and in the error colour, as on the host list: the one row here
      // that cannot be taken back.
      _EntryAction(
        icon: Icons.delete_outline,
        label: isFolder
            ? l10n.filesActionDeleteFolder
            : MaterialLocalizations.of(context).deleteButtonTooltip,
        subtitle: isFolder
            ? l10n.filesActionDeleteFolderSubtitle
            : entry.kind == RemoteEntryKind.symlink
                ? l10n.filesActionDeleteLinkSubtitle
                : null,
        keys: 'Del',
        destructive: true,
        onSelected: () => unawaited(_delete([entry])),
      ),
    ];
  }

  /// The colour an action's icon is drawn in, the same in the sheet and the
  /// menu.
  static Color? _actionColour(_EntryAction action, ThemeData theme) {
    if (action.destructive) return theme.colorScheme.error;
    if (action.highlight) return theme.colorScheme.primary;
    return null;
  }

  /// [entry]'s actions as a sheet from the bottom of the window: what a
  /// long-press opens, with a finger, and the rows are big enough to hit and
  /// say what each one does.
  Future<void> _showEntryActions(RemoteEntry entry) async {
    final actions = _entryActions(entry);
    final keyboard = InputProfile.of(context).keyboard;
    final theme = Theme.of(context);

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: theme.colorScheme.surfaceContainerHigh,
      // Scrolls, like the destination picker: a file next to another open
      // server has ten rows here, more than the default 9/16-height sheet
      // holds on a phone, and a Column would overflow and hide Delete.
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              title: Text(entry.name, maxLines: 2, overflow: TextOverflow.ellipsis),
              subtitle: Text(
                '${RemotePath.formatBytes(entry.size)} · '
                '${_formatTime(entry.modified, _localeOf(context))}',
              ),
            ),
            const Divider(height: 1),
            for (final action in actions)
              ListTile(
                leading: Icon(
                  action.icon,
                  color: _actionColour(action, theme),
                ),
                title: Text(
                  action.label,
                  style: action.destructive
                      ? TextStyle(color: theme.colorScheme.error)
                      : null,
                ),
                subtitle: action.subtitle == null
                    ? null
                    : Text(
                        action.subtitle!,
                        maxLines: action.subtitleLines,
                        overflow: action.subtitleLines == null
                            ? null
                            : TextOverflow.ellipsis,
                      ),
                // The keys behind the rows that have one, where there is a
                // hardware keyboard to press them on.
                trailing: keyboard && action.keys != null
                    ? Text(
                        action.keys!,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      )
                    : null,
                onTap: () {
                  Navigator.of(context).pop();
                  action.onSelected();
                },
              ),
          ],
        ),
      ),
    );
  }

  /// [entry]'s actions as a menu at [globalPosition]: what a right-click
  /// opens, the way every desktop file manager offers them.
  ///
  /// A sheet rising from the bottom of the window is a phone's answer, and
  /// with a mouse it is the wrong one — it covers the terminal beside the
  /// browser, and sends the pointer to the far end of the screen for an
  /// action the user meant to take where they clicked. The rows are the
  /// sheet's own, from [_entryActions], one line each.
  Future<void> _showEntryMenu(RemoteEntry entry, Offset globalPosition) async {
    final actions = _entryActions(entry);
    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    final at = overlay.globalToLocal(globalPosition);
    final keyboard = InputProfile.of(context).keyboard;
    final theme = Theme.of(context);

    final chosen = await showMenu<_EntryAction>(
      context: context,
      position: RelativeRect.fromRect(
        at & Size.zero,
        Offset.zero & overlay.size,
      ),
      items: [
        for (final action in actions) ...[
          // Set apart, so a slip of the pointer off the row above is not a
          // delete.
          if (action.destructive) const PopupMenuDivider(),
          PopupMenuItem<_EntryAction>(
            value: action,
            child: Row(
              children: [
                Icon(
                  action.icon,
                  size: 18,
                  color: _actionColour(action, theme),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    action.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: action.destructive
                        ? TextStyle(color: theme.colorScheme.error)
                        : null,
                  ),
                ),
                if (keyboard && action.keys != null) ...[
                  const SizedBox(width: 24),
                  Text(
                    action.keys!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ],
    );
    if (!mounted) return;
    chosen?.onSelected();
  }

  // ------------------------------------------------------------------ build

  @override
  Widget build(BuildContext context) {
    super.build(context);

    final pending = widget.session.pendingUpload;

    // A Scaffold *inside* the pane, not around both panes: on a tablet the
    // browser sits next to the terminal, and an upload button anchored to the
    // window would float over the wrong half of it. Nested here, the FAB
    // belongs to the file list, sits above the transfer bar (which is this
    // Scaffold's bottom bar, so the two can never overlap), and stays clear
    // of the app bar's transfers badge.
    final pane = Scaffold(
      body: Column(
        children: [
          _PathBar(
            path: _path,
            onNavigate: (target) => unawaited(_navigate(target)),
            onUp: _goUp,
            isBookmarked: _isBookmarked,
            onToggleBookmark: () => unawaited(_toggleBookmark()),
            onOpenBookmarks: () => unawaited(_openBookmarks()),
            jumping: _jumping,
            jumpBusy: _jumpBusy,
            jumpError: _jumpError,
            jumpController: _jumpController,
            jumpFocus: _jumpFocus,
            quickDestinations: _quickDestinations(context.l10n),
            onOpenJump: _openJump,
            onCloseJump: _closeJump,
            onJump: (target) => unawaited(_jumpTo(target)),
            onJumpEdited: () {
              // Only when there is something to clear: a setState per
              // keystroke would rebuild the listing behind the bar for nothing.
              if (_jumpError != null) setState(() => _jumpError = null);
            },
          ),
          if (pending != null)
            _SharedFilesBanner(
              pending: pending,
              directory: _path,
              onUpload: () => unawaited(_uploadShared(pending)),
              onDismiss: widget.session.clearPendingUpload,
            ),
          if (_selecting)
            _SelectionBar(
              count: _selected.length,
              onSelectAll: _selectAll,
              onClear: _clearSelection,
              onDownload: () => unawaited(_downloadSelected()),
              onDelete: () => unawaited(_deleteSelected()),
              onSendToServer: _destinations.isEmpty
                  ? null
                  : (move) => unawaited(_sendSelected(move: move)),
              more: [
                if (_toolkit.compressFormats.isNotEmpty)
                  _BarAction(context.l10n.filesCompressAction,
                      () => unawaited(_compress(_selectedEntries))),
                if (_toolkit.canDuplicate)
                  _BarAction(context.l10n.filesDuplicateAction,
                      () => unawaited(_duplicate(_selectedEntries))),
                if (_toolkit.canChangeOwner)
                  _BarAction(context.l10n.filesOwnerAction,
                      () => unawaited(_changeOwner(_selectedEntries))),
              ],
            )
          else
            _BrowserActions(
              showHidden: _showHidden,
              onToggleHidden: () => setState(() => _showHidden = !_showHidden),
              onRefresh: () => unawaited(_refresh()),
              onNewFolder: () => unawaited(_createFolder()),
              onUpload: () => unawaited(_pickAndUpload()),
              onUploadFolder: _folderPickerAvailable
                  ? () => unawaited(_pickAndUploadFolder())
                  : null,
              onSearch: _toolkit.canSearch
                  ? () => unawaited(_openSearch())
                  : null,
              onHide: widget.onHide,
            ),
          if (_operationsInFlight > 0 || _opening != null)
            const LinearProgressIndicator(minHeight: 2)
          else
            const Divider(height: 1),
          if (_serverOps.isNotEmpty) ServerOpsStrip(ops: List.of(_serverOps)),
          Expanded(child: _buildBody()),
        ],
      ),
      // Hidden while selecting: that bar has its own primary action, and two
      // competing ones is how a user ends up tapping neither.
      floatingActionButton: _selecting
          ? null
          : FloatingActionButton.extended(
              // No hero: every open session has a browser of its own, and two
              // buttons sharing the default tag assert when a page is pushed.
              heroTag: null,
              onPressed: () => unawaited(
                pending != null ? _uploadShared(pending) : _pickAndUpload(),
              ),
              icon: const Icon(Icons.upload_file),
              // The label names the destination, because "here" is the whole
              // point: uploads land in the directory on screen, and the path
              // bar directly above says which one that is.
              label: Text(
                pending != null
                    ? context.l10n.filesUploadCountHere(pending.count)
                    : context.l10n.filesUploadHere,
              ),
              tooltip: context.l10n.filesUploadTooltip(_path),
            ),
      bottomNavigationBar: TransferSummaryBar(
        queue: widget.session.transfers,
        onTap: () => showTransfersSheet(
          context,
          widget.session.transfers,
          onOpen: widget.session.openDownload,
        ),
      ),
    );

    // Escape is only bound while the bar is open. `CallbackShortcuts` reports
    // a key as handled whenever it has a binding for it, and swallowing every
    // Escape in the pane to run a no-op would be a bug waiting to be filed.
    //
    // F2 and Delete act on the selection from here; with nothing selected,
    // each row binds them for itself (see [_buildEntryTile]). Never while the
    // path field is open: it is inside this pane, and Delete is a key it
    // needs for its own text.
    final selectionKeys = _selecting && !_jumping;
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.keyL, control: true):
            _openJump,
        const SingleActivator(LogicalKeyboardKey.keyL, meta: true): _openJump,
        if (_jumping)
          const SingleActivator(LogicalKeyboardKey.escape): _closeJump,
        if (selectionKeys)
          const SingleActivator(LogicalKeyboardKey.delete): () =>
              unawaited(_deleteSelected()),
        if (selectionKeys && _selected.length == 1)
          const SingleActivator(LogicalKeyboardKey.f2): _renameSelected,
      },
      child: Focus(
        focusNode: _paneFocus,
        // Out of the Tab order: this node exists to catch Ctrl+L, not to be
        // a stop on the way to the buttons inside it.
        skipTraversal: true,
        child: Listener(
          // Clicking into the browser is what makes it the keyboard's owner,
          // and what puts Ctrl+L in reach — see [_paneFocus]. Never steals it
          // from a descendant, so the path field keeps focus once it has it.
          onPointerDown: (_) {
            if (!_paneFocus.hasFocus) _paneFocus.requestFocus();
          },
          child: pane,
        ),
      ),
    );
  }

  /// Which rows the user meant to drag when they long-pressed [entry].
  ///
  /// Not selecting: the row under their finger, if it is a file or a
  /// directory — Phase 12.5 made folders first-class here, so a dragged
  /// folder queues one recursive-copy task on drop. Selecting: if the
  /// pressed row is *in* the selection, every selected file and folder in
  /// the selection goes; if the pressed row is not in the selection, the
  /// drag is empty and the long-press falls through to its ordinary
  /// toggle-select. Non-file, non-directory rows (dangling symlinks and
  /// anything else) cannot start a drag — the drop target has nowhere
  /// sensible to put them.
  List<RemoteEntry> _dragEntriesFor(RemoteEntry entry) {
    bool draggable(RemoteEntry e) =>
        e.isDownloadable || e.kind == RemoteEntryKind.directory;
    if (_selecting) {
      if (!_selected.contains(entry.path)) return const [];
      return _visible
          .where((e) => _selected.contains(e.path) && draggable(e))
          .toList(growable: false);
    }
    if (!draggable(entry)) return const [];
    return [entry];
  }

  /// One row, answering F2 and Delete for itself while it has the keyboard.
  ///
  /// Bound per row because the browser has no "current row" apart from
  /// keyboard focus — a tap opens, it does not select — so the row the user
  /// tabbed to is the only unambiguous target. While selecting, the bindings
  /// go quiet and the keys reach the pane's, which act on the selection. The
  /// wrapper stays in the tree either way, so entering selection mode does
  /// not rebuild the row and take its focus away.
  Widget _buildEntryTile(RemoteEntry entry) {
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        if (!_selecting) ...{
          const SingleActivator(LogicalKeyboardKey.f2): () =>
              unawaited(_rename(entry)),
          const SingleActivator(LogicalKeyboardKey.delete): () =>
              unawaited(_delete([entry])),
        },
      },
      child: _buildEntryRow(entry),
    );
  }

  Widget _buildEntryRow(RemoteEntry entry) {
    final tile = _EntryTile(
      entry: entry,
      selected: _selected.contains(entry.path),
      selecting: _selecting,
      onTap: () {
        if (_selecting) {
          _toggleSelection(entry);
        } else if (entry.isNavigable) {
          unawaited(_navigate(entry.path));
        } else if (entry.isDownloadable) {
          // A tap on something that reads as text and is small enough to
          // arrive quickly opens it for editing; everything else keeps the
          // download it has always had. The action sheet still offers both
          // either way, so neither choice is a dead end.
          if (tapShouldEdit(name: entry.name, size: entry.size)) {
            unawaited(_edit(entry));
          } else {
            unawaited(_download([entry]));
          }
        }
      },
      onLongPress: () {
        if (_selecting) {
          _toggleSelection(entry);
        } else {
          unawaited(_showEntryActions(entry));
        }
      },
      onSecondaryTap: (details) {
        if (_selecting) {
          _toggleSelection(entry);
        } else if (InputProfile.classify(details.kind) == PointerClass.touch) {
          // A stylus's barrel button is a right-click too, but the stylus is
          // held like a finger, and gets the finger's sheet.
          unawaited(_showEntryActions(entry));
        } else {
          unawaited(_showEntryMenu(entry, details.globalPosition));
        }
      },
    );

    // Drag-to-tab only offers itself when there is somewhere to drag *to* — no
    // other open session means no drop target — and only to a mouse or a
    // trackpad, see [_PointerDraggable]; a finger keeps its long-press for the
    // action sheet, which has the same "Copy to another server…" row. The
    // wrapper is there whether or not there is anything to drag, idle when
    // there is not, so the row's place in the tree never changes under a
    // gesture.
    final sessionId = widget.sessionId;
    final dragEntries = sessionId == null || _destinations.isEmpty
        ? const <RemoteEntry>[]
        : _dragEntriesFor(entry);

    return _PointerDraggable<TabDropPayload>(
      data: dragEntries.isEmpty
          ? null
          : TabDropPayload(
              sourceSessionId: sessionId!,
              entries: dragEntries,
              sourceDirectory: _path,
            ),
      maxSimultaneousDrags: dragEntries.isEmpty ? 0 : null,
      // A single row keeps its height under the pointer; a wider ghost during
      // a multi-select drag would obscure the tab strip the user is aiming at.
      feedback: _DragFeedback(entries: dragEntries),
      // Fade the source row rather than remove it: pulling a row out from
      // under the cursor makes the list jump, and the row is coming back the
      // moment the drop lands (or is refused).
      childWhenDragging: Opacity(opacity: 0.35, child: tile),
      onDragCompleted: () {
        // Only on an accepted drop — a cancelled drag leaves the selection
        // where it was, because the user has not committed to anything yet.
        if (_selecting) _clearSelection();
      },
      child: tile,
    );
  }

  /// Whether the platform has a folder picker wired up. Desktop platforms
  /// use `file_selector`'s `getDirectoryPath`; Android's SAF tree picker is
  /// a documented gap (`StorageBridge.kt`), so the entry hides on Android
  /// until the PM lands it — a menu row that silently does nothing is
  /// worse than none.
  bool get _folderPickerAvailable {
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

  Widget _buildBody() {
    // The first listing only: after that the folder on screen stays up while
    // the next one loads — see [_opening].
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }

    final failure = _failure;
    final visible = _visible;

    return RefreshIndicator(
      onRefresh: _refresh,
      child: CustomScrollView(
        // Keeps pull-to-refresh working even when the list is empty or the
        // whole view is an error message.
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          if (failure != null)
            SliverToBoxAdapter(child: _FailureBanner(failure: failure)),
          if (visible.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: _EmptyDirectory(
                hiddenCount: _entries.length,
                showHidden: _showHidden,
                onShowHidden: () => setState(() => _showHidden = true),
              ),
            )
          else
            SliverPadding(
              // Room for the upload FAB, so the last row in a directory is
              // never the one hiding under it.
              padding: const EdgeInsets.only(bottom: 88),
              sliver: SliverList.separated(
                itemCount: visible.length,
                separatorBuilder: (_, _) =>
                    const Divider(height: 1, indent: 56),
                itemBuilder: (context, index) => _buildEntryTile(visible[index]),
              ),
            ),
        ],
      ),
    );
  }
}

/// The shared "run a server-to-server transfer with a known destination" flow.
///
/// Two entry points call this: the browser pane's per-entry action sheet
/// (which picks the destination first) and the drop handler on the tab strip
/// (which knows the destination already, because that is what the drop chose).
/// The steps in between — route pick, folder pick, collision resolution,
/// queueing on the source session's [TransferQueue], and the snackbar — are
/// the same either way. It runs on [context] so that a source whose pane has
/// scrolled away can still show the dialogs on top of the sessions screen.
///
/// [onQueued] fires once the transfers have been enqueued (not once they
/// finish). The action-sheet caller uses it to clear its selection; the drop
/// caller has no selection to clear and leaves it null.
Future<void> sendEntriesToSession(
  BuildContext context, {
  required SessionController source,
  required ManagedSession destination,
  required List<RemoteEntry> entries,
  required bool move,
  VoidCallback? onQueued,
}) async {
  if (entries.isEmpty) return;
  final l10n = context.l10n;

  // The bytes-bypass-this-device switch lives here rather than on the
  // destination-picker sheet because the eligibility rule needs both
  // ends: a password-auth destination cannot be forwarded via agent
  // (see `direct_remote_copy.dart`), so we grey the switch and note
  // the reason so the user is not left wondering why it is off.
  final directOffer = _directRouteFor(destination.host, l10n);
  final chosenRoute = await _pickRoute(
    context,
    target: destination,
    offer: directOffer,
    move: move,
  );
  if (chosenRoute == null || !context.mounted) return;

  final directory = await pickRemoteDirectory(
    context,
    session: destination,
    confirmLabel: move ? l10n.transferMoveHere : l10n.transferCopyHere,
    subtitle: switch ((move, entries.length == 1)) {
      (true, true) => l10n.transferMoveNameTo(entries.single.name),
      (false, true) => l10n.transferCopyNameTo(entries.single.name),
      (true, false) => l10n.transferMoveCountTo(entries.length),
      (false, false) => l10n.transferCopyCountTo(entries.length),
    },
  );
  if (directory == null || !context.mounted) return;

  final RemoteFileSystem destinationFs;
  try {
    destinationFs = await destination.controller.sftp();
  } on SftpFailure catch (e) {
    if (context.mounted) _showErrorSnack(context, e.message);
    return;
  }
  if (!context.mounted) return;

  final RemoteTransferPlan plan;
  try {
    plan = await planRemoteTransfer(
      entries: entries,
      destination: destinationFs,
      destinationDirectory: directory,
      ask: (fileName, {required offerApplyToAll}) =>
          askAboutRemoteCollisionDialog(
        context,
        fileName,
        directory,
        offerApplyToAll: offerApplyToAll,
        hostLabel: destination.host.displayName,
      ),
    );
  } on SftpFailure catch (e) {
    if (context.mounted) _showErrorSnack(context, e.message);
    return;
  }
  if (plan.cancelled || !context.mounted) return;

  if (plan.isEmpty) {
    final theme = Theme.of(context);
    showReplacingSnackBar(
      context,
      SnackBar(
        content: Text(_nothingSentMessage(plan, l10n)),
        backgroundColor:
            plan.unsupported.isNotEmpty ? theme.colorScheme.error : null,
      ),
    );
    return;
  }

  for (final transfer in plan.transfers) {
    final entry = plan.entryFor(transfer);
    if (entry.kind == RemoteEntryKind.directory) {
      source.queueRemoteCopyDirectory(
        remotePath: entry.path,
        name: entry.name,
        destinationSessionId: destination.id,
        destinationLabel: destination.host.displayName,
        remoteDirectory: directory,
        asName: transfer.remoteName,
        overwrite: transfer.overwrite,
        moveSource: move,
        route: chosenRoute,
      );
    } else {
      source.queueRemoteCopy(
        remotePath: entry.path,
        name: entry.name,
        destinationSessionId: destination.id,
        destinationLabel: destination.host.displayName,
        remoteDirectory: directory,
        asName: transfer.remoteName,
        overwrite: transfer.overwrite,
        moveSource: move,
        totalBytes: entry.size,
        route: chosenRoute,
      );
    }
  }

  onQueued?.call();
  // The transfer bar and the app bar's badge show the copy itself, so a
  // toast that only says it has started is one more thing over the shell.
  // What they cannot show is what was left behind — skipped names, links
  // that cannot be sent — and only that is worth a snackbar.
  if (plan.skipped.isEmpty && plan.unsupported.isEmpty) return;
  showReplacingSnack(
    context,
    _sentMessage(
      l10n,
      plan,
      destination,
      directory,
      move: move,
      route: chosenRoute,
    ),
  );
}

void _showErrorSnack(BuildContext context, String message) {
  showReplacingSnackBar(
    context,
    SnackBar(
      content: Text(message),
      backgroundColor: Theme.of(context).colorScheme.error,
    ),
  );
}

/// Whether the direct path is eligible for [destination], and — when it
/// is not — a short reason to show under the disabled toggle.
_DirectRouteOffer _directRouteFor(Host destination, AppLocalizations l10n) {
  if (destination.authMethod != SshAuthMethod.privateKey) {
    return _DirectRouteOffer(
      eligible: false,
      reason: l10n.transferDirectPasswordAuth,
    );
  }
  return const _DirectRouteOffer(eligible: true);
}

/// Ask the user which route to take. The direct-transfer toggle is
/// shown either way — when ineligible it is greyed out and captioned
/// with why, so a password-auth destination does not silently pick
/// relay under a name the user never saw.
Future<TransferRoute?> _pickRoute(
  BuildContext context, {
  required ManagedSession target,
  required _DirectRouteOffer offer,
  required bool move,
}) async {
  // On whenever it can run. It is the only route that keeps going once the
  // app is closed, and the forwarded key is now held only while the source's
  // sftp signs in, not for the length of the transfer (see
  // `server_side_job.dart`). The caption still says what it exposes, and an
  // ineligible destination leaves it off and greyed out with the reason.
  var useDirect = offer.eligible;
  final go = await showDialog<bool>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setDialogState) => AlertDialog(
        title: Text(
          move
              ? context.l10n.transferRouteTitleMove
              : context.l10n.transferRouteTitleCopy,
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              context.l10n.transferRouteDestination(target.host.displayName),
              style: const TextStyle(height: 1.4),
            ),
            const SizedBox(height: 12),
            CheckboxListTile(
              value: useDirect,
              onChanged: offer.eligible
                  ? (v) => setDialogState(() => useDirect = v ?? false)
                  : null,
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              title: Text(
                context.l10n.transferRouteUseDirect,
                style: const TextStyle(fontSize: 14),
              ),
              subtitle: Text(
                offer.eligible
                    ? context.l10n
                        .transferRouteDirectExplained(target.host.displayName)
                    : offer.reason ??
                        context.l10n.transferRouteDirectUnavailable,
                style: const TextStyle(fontSize: 12, height: 1.35),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(
              move
                  ? context.l10n.transferRouteMove
                  : MaterialLocalizations.of(context).copyButtonLabel,
            ),
          ),
        ],
      ),
    ),
  );
  if (go != true) return null;
  return useDirect ? TransferRoute.direct : TransferRoute.relay;
}

/// Shared "this file already exists on the destination" prompt.
///
/// Used both by uploads (where the destination is this session) and by
/// server-to-server transfers (where the destination is another session and
/// [hostLabel] names it).
Future<UploadCollisionResponse?> askAboutRemoteCollisionDialog(
  BuildContext context,
  String fileName,
  String directory, {
  required bool offerApplyToAll,
  String? hostLabel,
}) async {
  var applyToAll = false;
  final action = await showDialog<UploadCollisionAction>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setDialogState) => AlertDialog(
        title: Text(context.l10n.transferRemoteExistsTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              hostLabel == null
                  ? context.l10n.transferRemoteExistsBody(fileName, directory)
                  : context.l10n.transferRemoteExistsBodyOnHost(
                      fileName,
                      directory,
                      hostLabel,
                    ),
              style: const TextStyle(height: 1.35),
            ),
            if (offerApplyToAll)
              CheckboxListTile(
                value: applyToAll,
                onChanged: (v) =>
                    setDialogState(() => applyToAll = v ?? false),
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: Text(
                  context.l10n.transferApplyToRest,
                  style: const TextStyle(fontSize: 13),
                ),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
          ),
          TextButton(
            onPressed: () =>
                Navigator.of(context).pop(UploadCollisionAction.skip),
            child: Text(context.l10n.transferSkip),
          ),
          TextButton(
            onPressed: () =>
                Navigator.of(context).pop(UploadCollisionAction.overwrite),
            child: Text(context.l10n.transferReplace),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.of(context).pop(UploadCollisionAction.keepBoth),
            child: Text(context.l10n.transferKeepBoth),
          ),
        ],
      ),
    ),
  );
  // A dismissed dialog is not consent to overwrite someone's file: null
  // cancels the whole batch.
  if (action == null) return null;
  return UploadCollisionResponse(action, applyToAll: applyToAll);
}

String _nothingSentMessage(RemoteTransferPlan plan, AppLocalizations l10n) {
  if (plan.unsupported.isNotEmpty && plan.entries.isEmpty) {
    return plan.unsupported.length == 1
        ? l10n.transferNothingSentLink(plan.unsupported.single)
        : l10n.transferNothingSentLinks;
  }
  return l10n.transferNothingSent;
}

String _sentMessage(
  AppLocalizations l10n,
  RemoteTransferPlan plan,
  ManagedSession target,
  String directory, {
  required bool move,
  required TransferRoute route,
}) {
  final host = target.host.displayName;
  final count = plan.transfers.length;
  final head = switch ((move, count == 1)) {
    (true, true) => l10n.transferMovingName(
        plan.transfers.single.remoteName,
        host,
        directory,
      ),
    (false, true) => l10n.transferCopyingName(
        plan.transfers.single.remoteName,
        host,
        directory,
      ),
    (true, false) => l10n.transferMovingCount(count, host, directory),
    (false, false) => l10n.transferCopyingCount(count, host, directory),
  };
  final notes = <String>[
    if (route == TransferRoute.direct) l10n.transferNoteDirect,
    if (plan.skipped.isNotEmpty) l10n.transferNoteSkipped(plan.skipped.length),
    if (plan.unsupported.isNotEmpty)
      l10n.transferNoteLinksLeftOut(plan.unsupported.length),
  ];
  return notes.isEmpty ? head : '$head · ${notes.join(' · ')}';
}

/// What [_ScanningDialog] hands back: a plan, a failure, or a cancellation.
class _ScanOutcome {
  const _ScanOutcome({this.plan, this.error, this.cancelled = false});

  final DirectoryDownloadPlan? plan;
  final Object? error;
  final bool cancelled;
}

/// Walks a remote directory while showing what it has found so far.
///
/// A dialog rather than a spinner in the corner because the walk is many
/// round trips over a phone's connection — the user needs to see it moving,
/// and needs to be able to stop it.
class _ScanningDialog extends StatefulWidget {
  const _ScanningDialog({
    required this.filesystem,
    required this.directory,
    required this.name,
  });

  final RemoteFileSystem filesystem;
  final String directory;
  final String name;

  @override
  State<_ScanningDialog> createState() => _ScanningDialogState();
}

class _ScanningDialogState extends State<_ScanningDialog> {
  var _cancelled = false;

  @override
  void initState() {
    super.initState();
    unawaited(_scan());
  }

  Future<void> _scan() async {
    _ScanOutcome outcome;
    try {
      final plan = await planDirectoryDownload(
        widget.filesystem,
        widget.directory,
        isCancelled: () => _cancelled,
      );
      outcome = _ScanOutcome(plan: plan);
    } on DirectoryWalkCancelled {
      outcome = const _ScanOutcome(cancelled: true);
    } catch (e) {
      outcome = _ScanOutcome(error: e);
    }
    if (!mounted) return;
    Navigator.of(context).pop(outcome);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(context.l10n.transferScanningTitle(widget.name)),
      content: Row(
        children: [
          const SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Text(
              context.l10n.transferScanningBody,
              style: const TextStyle(fontSize: 13, height: 1.35),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          // The walk notices between listings, so the dialog stays up for one
          // more round trip rather than popping on a scan that is still
          // running.
          onPressed: () => setState(() => _cancelled = true),
          child: Text(
            _cancelled
                ? context.l10n.transferScanningStopping
                : MaterialLocalizations.of(context).cancelButtonLabel,
          ),
        ),
      ],
    );
  }
}

/// Asks for a file or folder name, for Rename and New folder.
///
/// Checked twice, and both answers land under the field so a bad name is
/// fixed in place rather than by starting over: [RemotePath.nameProblem] for
/// what no server should be handed, then [check] for what this one already
/// has — the second is a round trip, so it runs once, on submit.
class _NameDialog extends StatefulWidget {
  const _NameDialog({
    required this.title,
    required this.confirmLabel,
    required this.check,
    this.initial = '',
    this.selectStem = false,
    this.hint,
  });

  final String title;
  final String confirmLabel;

  /// Null when the name is free to use, or why it is not.
  final Future<String?> Function(String name) check;

  final String initial;

  /// Select [initial] without its extension, so typing replaces the name
  /// and keeps the `.conf`.
  final bool selectStem;

  final String? hint;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final TextEditingController _controller;
  String? _error;
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    _controller = TextEditingController.fromValue(
      TextEditingValue(
        text: initial,
        selection: TextSelection(
          baseOffset: 0,
          extentOffset: widget.selectStem
              ? RemotePath.stem(initial).length
              : initial.length,
        ),
      ),
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_checking) return;
    final name = _controller.text;
    final problem = RemotePath.nameProblem(name);
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }

    setState(() {
      _checking = true;
      _error = null;
    });
    String? refusal;
    try {
      refusal = await widget.check(name);
    } on SftpFailure catch (e) {
      refusal = e.message;
    }
    if (!mounted) return;
    if (refusal != null) {
      setState(() {
        _checking = false;
        _error = refusal;
      });
      return;
    }
    Navigator.of(context).pop(name);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _controller,
        autofocus: true,
        // A file name is not prose, the same as the path field: no
        // capitalising it and no correcting it into a word.
        autocorrect: false,
        enableSuggestions: false,
        textCapitalization: TextCapitalization.none,
        decoration: InputDecoration(
          hintText: widget.hint,
          errorText: _error,
          errorMaxLines: 4,
        ),
        onChanged: (_) {
          if (_error != null) setState(() => _error = null);
        },
        onSubmitted: (_) => unawaited(_submit()),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
        ),
        FilledButton(
          onPressed: _checking ? null : () => unawaited(_submit()),
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}

/// A mode as read/write/execute checkboxes and as octal, kept in step.
///
/// Both, because each is somebody's natural way in: the grid for "let the
/// group write to this", the digits for whoever already knows they want 755.
/// The digits are the whole twelve bits — setuid, setgid and sticky show as
/// a fourth digit when set — and the grid only ever touches the low nine, so
/// ticking a box never quietly clears a setuid bit the user cannot see.
class _PermissionsDialog extends StatefulWidget {
  const _PermissionsDialog({required this.name, required this.mode});

  final String name;

  /// Permission bits as [RemoteFileStat.permissions] reports them.
  final int mode;

  @override
  State<_PermissionsDialog> createState() => _PermissionsDialogState();
}

class _PermissionsDialogState extends State<_PermissionsDialog> {
  /// By the names the checkboxes' screen-reader labels select on; the words
  /// on screen are looked up in [build].
  static const _classes = [('owner', 6), ('group', 3), ('others', 0)];
  static const _bits = [('read', 4), ('write', 2), ('execute', 1)];

  late int _mode = widget.mode & 0xFFF;
  late final TextEditingController _octal =
      TextEditingController(text: _octalMode(_mode));

  /// False while the digits do not parse. The grid keeps the last mode that
  /// did, and Apply waits.
  bool _octalValid = true;

  @override
  void dispose() {
    _octal.dispose();
    super.dispose();
  }

  void _toggle(int bit, bool on) {
    final mode = on ? _mode | bit : _mode & ~bit;
    setState(() {
      _mode = mode;
      _octalValid = true;
    });
    _octal.text = _octalMode(mode);
  }

  void _typed(String text) {
    final mode = _parseOctalMode(text);
    setState(() {
      _octalValid = mode != null;
      if (mode != null) _mode = mode;
    });
  }

  void _apply() {
    if (_octalValid) Navigator.of(context).pop(_mode);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = context.l10n;
    String classLabel(String who) => switch (who) {
          'owner' => l10n.filesPermissionsOwner,
          'group' => l10n.filesPermissionsGroup,
          _ => l10n.filesPermissionsOthers,
        };
    String bitLabel(String what) => switch (what) {
          'read' => l10n.filesPermissionsRead,
          'write' => l10n.filesPermissionsWrite,
          _ => l10n.filesPermissionsExecute,
        };
    const mono = TextStyle(
      fontFamily: AppTheme.monoFontFamily,
      fontFamilyFallback: AppTheme.monoFontFamilyFallback,
      fontSize: 13,
    );

    return AlertDialog(
      title: Text(l10n.filesPermissionsTitle),
      // Scrolls for a phone on its side, where the grid and the field
      // together are taller than the space a dialog gets.
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: mono,
            ),
            const SizedBox(height: 8),
            Table(
              // Wide enough for a checkbox's full 48 dp target, narrow
              // enough that the grid fits a 360 dp phone's dialog.
              defaultColumnWidth: const FixedColumnWidth(52),
              columnWidths: const {0: IntrinsicColumnWidth()},
              defaultVerticalAlignment: TableCellVerticalAlignment.middle,
              children: [
                TableRow(
                  children: [
                    const SizedBox.shrink(),
                    for (final (what, _) in _bits)
                      Center(
                        child: Text(
                          bitLabel(what),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                  ],
                ),
                for (final (who, shift) in _classes)
                  TableRow(
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: Text(classLabel(who)),
                      ),
                      for (final (what, bit) in _bits)
                        Center(
                          child: Checkbox(
                            value: _mode & (bit << shift) != 0,
                            semanticLabel:
                                l10n.filesPermissionsBitSemantics(who, what),
                            onChanged: (on) =>
                                _toggle(bit << shift, on ?? false),
                          ),
                        ),
                    ],
                  ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _octal,
              keyboardType: TextInputType.number,
              inputFormatters: [
                FilteringTextInputFormatter.allow(RegExp('[0-7]')),
                LengthLimitingTextInputFormatter(4),
              ],
              style: mono,
              decoration: InputDecoration(
                labelText: l10n.filesPermissionsOctal,
                errorText:
                    _octalValid ? null : l10n.filesPermissionsOctalError,
              ),
              onChanged: _typed,
              onSubmitted: (_) => _apply(),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
        ),
        FilledButton(
          onPressed: _octalValid ? _apply : null,
          child: Text(l10n.filesPermissionsApply),
        ),
      ],
    );
  }
}

/// `0644` as `644`, `04755` as `4755`: a fourth digit only when setuid,
/// setgid or sticky is set, the way `stat -c %a` prints a mode. Takes a
/// listing's full mode word too — the file-type bits above are dropped.
String _octalMode(int mode) =>
    (mode & 0xFFF).toRadixString(8).padLeft(3, '0');

/// The other direction, or null for anything but three or four octal
/// digits. Fewer is refused rather than padded: `75` is far more likely
/// half of `755` than a deliberate `075`.
int? _parseOctalMode(String text) => RegExp(r'^[0-7]{3,4}$').hasMatch(text)
    ? int.parse(text, radix: 8)
    : null;

/// The bar that appears when files arrive from another app's Share menu.
class _SharedFilesBanner extends StatelessWidget {
  const _SharedFilesBanner({
    required this.pending,
    required this.directory,
    required this.onUpload,
    required this.onDismiss,
  });

  final PendingUpload pending;
  final String directory;
  final VoidCallback onUpload;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final one = pending.count == 1;
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.primary.withValues(alpha: 0.14),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 4, 10),
        child: Row(
          children: [
            Icon(Icons.ios_share, size: 18, color: theme.colorScheme.primary),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    one
                        ? context.l10n
                            .filesSharedOne(pending.files.single.name)
                        : context.l10n.filesSharedMany(
                            pending.count,
                            RemotePath.formatBytes(pending.totalBytes),
                          ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    context.l10n.filesSharedHint,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
            TextButton(
              onPressed: onUpload,
              child: Text(context.l10n.filesUploadHere),
            ),
            IconButton(
              tooltip: context.l10n.filesSharedDismiss,
              icon: const Icon(Icons.close, size: 18),
              onPressed: onDismiss,
            ),
          ],
        ),
      ),
    );
  }
}

/// The bar above the listing: breadcrumbs most of the time, an editable path
/// when the user asks for one.
///
/// The two are alternatives in the same strip rather than two strips, so the
/// listing does not jump down the screen when the field opens. Breadcrumbs are
/// unchanged and still the default way around.
class _PathBar extends StatelessWidget {
  const _PathBar({
    required this.path,
    required this.onNavigate,
    required this.onUp,
    required this.isBookmarked,
    required this.onToggleBookmark,
    required this.onOpenBookmarks,
    required this.jumping,
    required this.jumpBusy,
    required this.jumpError,
    required this.jumpController,
    required this.jumpFocus,
    required this.quickDestinations,
    required this.onOpenJump,
    required this.onCloseJump,
    required this.onJump,
    required this.onJumpEdited,
  });

  final String path;
  final void Function(String path) onNavigate;
  final VoidCallback onUp;

  /// Whether [path] itself — the directory on screen right now — is
  /// bookmarked, for the star's filled/outline state.
  final bool isBookmarked;
  final VoidCallback onToggleBookmark;
  final VoidCallback onOpenBookmarks;

  final bool jumping;
  final bool jumpBusy;

  /// The server's reason for refusing the last jump, under the field.
  final String? jumpError;

  final TextEditingController jumpController;
  final FocusNode jumpFocus;
  final List<({String label, String path})> quickDestinations;
  final VoidCallback onOpenJump;
  final VoidCallback onCloseJump;
  final void Function(String path) onJump;
  final VoidCallback onJumpEdited;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Material(
      color: theme.colorScheme.surfaceContainerHigh,
      child: jumping ? _location(context, theme) : _crumbs(context, theme),
    );
  }

  Widget _crumbs(BuildContext context, ThemeData theme) {
    final crumbs = RemotePath.breadcrumbs(path);

    return Row(
      children: [
        IconButton(
          tooltip: context.l10n.filesUpOneLevel,
          icon: const Icon(Icons.arrow_upward, size: 20),
          onPressed: path == RemotePath.root ? null : onUp,
        ),
        // Beside the breadcrumbs it edits, and grouped with the other
        // navigation control rather than with the bookmark ones on the right.
        IconButton(
          tooltip: context.l10n.filesGoToPathTooltip,
          icon: const Icon(Icons.edit_location_alt_outlined, size: 20),
          onPressed: onOpenJump,
        ),
        Expanded(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            reverse: true,
            child: Row(
              children: [
                for (var i = 0; i < crumbs.length; i++) ...[
                  // None between the root and the first folder: the root's
                  // own crumb is a slash, and a second read "/ / home".
                  if (i > 1)
                    Text(
                      '/',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  TextButton(
                    onPressed: i == crumbs.length - 1
                        ? null
                        : () => onNavigate(crumbs[i].path),
                    style: TextButton.styleFrom(
                      minimumSize: Size.zero,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      disabledForegroundColor: theme.colorScheme.onSurface,
                    ),
                    child: Text(
                      crumbs[i].label == RemotePath.root
                          ? '/'
                          : crumbs[i].label,
                      style: TextStyle(
                        fontFamily: AppTheme.monoFontFamily,
                        fontFamilyFallback: AppTheme.monoFontFamilyFallback,
                        fontSize: 13,
                        fontWeight: i == crumbs.length - 1
                            ? FontWeight.w600
                            : FontWeight.normal,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        IconButton(
          tooltip: isBookmarked
              ? context.l10n.filesBookmarkRemove
              : context.l10n.filesBookmarkAdd,
          icon: Icon(
            isBookmarked ? Icons.star : Icons.star_border,
            size: 20,
            color: isBookmarked ? theme.colorScheme.primary : null,
          ),
          onPressed: onToggleBookmark,
        ),
        IconButton(
          tooltip: context.l10n.filesBookmarks,
          icon: const Icon(Icons.bookmarks_outlined, size: 20),
          onPressed: onOpenBookmarks,
        ),
      ],
    );
  }

  Widget _location(BuildContext context, ThemeData theme) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 6, 4, 6),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: jumpController,
                  focusNode: jumpFocus,
                  // A path is not prose: the phone keyboard must not
                  // capitalise it or offer to correct it into a word.
                  autocorrect: false,
                  enableSuggestions: false,
                  textCapitalization: TextCapitalization.none,
                  style: const TextStyle(
                    fontFamily: AppTheme.monoFontFamily,
                    fontFamilyFallback: AppTheme.monoFontFamilyFallback,
                    fontSize: 13,
                  ),
                  decoration: InputDecoration(
                    isDense: true,
                    labelText: context.l10n.filesGoToPathLabel,
                    hintText: '/etc/nginx/nginx.conf',
                    hintStyle: const TextStyle(fontSize: 12.5),
                    errorText: jumpError,
                    errorMaxLines: 3,
                    errorStyle: const TextStyle(fontSize: 11),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                  ),
                  onChanged: (_) => onJumpEdited(),
                  onSubmitted: onJump,
                ),
              ),
              if (jumpBusy)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 13),
                  child: SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              else
                IconButton(
                  tooltip: context.l10n.filesGo,
                  icon: const Icon(Icons.subdirectory_arrow_left, size: 20),
                  onPressed: () => onJump(jumpController.text),
                ),
              IconButton(
                tooltip: context.l10n.filesCloseJump,
                icon: const Icon(Icons.close, size: 18),
                onPressed: onCloseJump,
              ),
            ],
          ),
          const SizedBox(height: 4),
          // Where server config actually lives, one tap each. Only ever on
          // screen while this bar is open, so the ordinary path bar keeps the
          // width it had.
          SizedBox(
            // Tall enough for a compact chip's own height, so the row never
            // squeezes one against its border on a narrow pane.
            height: 34,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                for (final destination in quickDestinations) ...[
                  ActionChip(
                    label: Text(
                      destination.label,
                      style: const TextStyle(fontSize: 12),
                    ),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    onPressed: jumpBusy
                        ? null
                        : () {
                            jumpController.text = destination.path;
                            onJump(destination.path);
                          },
                  ),
                  const SizedBox(width: 6),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _BrowserActions extends StatelessWidget {
  const _BrowserActions({
    required this.showHidden,
    required this.onToggleHidden,
    required this.onRefresh,
    required this.onNewFolder,
    required this.onUpload,
    this.onUploadFolder,
    this.onSearch,
    this.onHide,
  });

  final bool showHidden;
  final VoidCallback onToggleHidden;
  final VoidCallback onRefresh;
  final VoidCallback onNewFolder;
  final VoidCallback onUpload;

  /// The folder picker's entry, or null on a platform where no picker is
  /// wired up yet (Android). On desktop we surface it as a separate icon
  /// alongside the file picker so a user who knows they want a whole folder
  /// does not have to open a menu — the FAB below still handles the common
  /// files case.
  final VoidCallback? onUploadFolder;

  /// Search on the server from here; null where the server has no `find`.
  final VoidCallback? onSearch;

  /// See [FileBrowserPane.onHide].
  final VoidCallback? onHide;

  /// The width the row needs for the hide button as well: every button at a
  /// touch target's 48dp, and enough of the label for its icon. Narrower, the
  /// button is left out rather than push the others off the edge; the app
  /// bar can hide the files too.
  double get _widthWithHide {
    final buttons =
        4 + (onSearch == null ? 0 : 1) + (onUploadFolder == null ? 0 : 1);
    return 4 + 48.0 * buttons + 56;
  }

  @override
  Widget build(BuildContext context) {
    if (onHide == null) return _row(context, hide: false);
    return LayoutBuilder(
      builder: (context, constraints) => _row(
        context,
        hide: constraints.maxWidth >= _widthWithHide,
      ),
    );
  }

  Widget _row(BuildContext context, {required bool hide}) {
    return SizedBox(
      height: 48,
      child: Row(
        children: [
          const SizedBox(width: 4),
          // Takes the room the icons leave and gives way first, so they
          // always fit: at 320 dp with large text the label would otherwise
          // push the row past the edge.
          Expanded(
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton.icon(
                onPressed: onToggleHidden,
                icon: Icon(
                  showHidden ? Icons.visibility : Icons.visibility_off_outlined,
                  size: 18,
                ),
                label: Text(
                  showHidden
                      ? context.l10n.filesHiddenShown
                      : context.l10n.filesHiddenFiles,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12.5),
                ),
              ),
            ),
          ),
          if (onSearch != null)
            IconButton(
              tooltip: context.l10n.filesSearchTooltip,
              icon: const Icon(Icons.manage_search, size: 20),
              onPressed: onSearch,
            ),
          IconButton(
            tooltip: context.l10n.filesNewFolder,
            icon: const Icon(Icons.create_new_folder_outlined, size: 20),
            onPressed: onNewFolder,
          ),
          if (onUploadFolder != null)
            IconButton(
              tooltip: context.l10n.filesUploadFolderTooltip,
              icon: const Icon(Icons.drive_folder_upload, size: 20),
              onPressed: onUploadFolder,
            ),
          IconButton(
            tooltip: context.l10n.filesUploadFileTooltip,
            icon: const Icon(Icons.upload_file, size: 20),
            onPressed: onUpload,
          ),
          IconButton(
            tooltip: context.l10n.filesRefresh,
            icon: const Icon(Icons.refresh, size: 20),
            onPressed: onRefresh,
          ),
          if (hide)
            IconButton(
              tooltip: context.l10n.filesHideBrowser,
              icon: const Icon(Icons.close, size: 20),
              onPressed: onHide,
            ),
        ],
      ),
    );
  }
}

class _SelectionBar extends StatelessWidget {
  const _SelectionBar({
    required this.count,
    required this.onSelectAll,
    required this.onClear,
    required this.onDownload,
    required this.onDelete,
    this.onSendToServer,
    this.more = const [],
  });

  final int count;
  final VoidCallback onSelectAll;
  final VoidCallback onClear;
  final VoidCallback onDownload;
  final VoidCallback onDelete;

  /// Sends the selection to another open session — `true` for a move. Null
  /// when nothing else is connected, which is the only reason the button is
  /// not there at all rather than there and disabled: "copy to another server"
  /// with no other server is not a state worth explaining in a tooltip on a
  /// bar this narrow.
  final void Function(bool move)? onSendToServer;

  /// The server-side actions this server can do on a selection, behind one
  /// menu so the bar still fits a phone held upright.
  final List<_BarAction> more;

  @override
  Widget build(BuildContext context) {
    final sendTo = onSendToServer;
    final theme = Theme.of(context);

    return Material(
      color: theme.colorScheme.primary.withValues(alpha: 0.12),
      child: SizedBox(
        height: 48,
        child: LayoutBuilder(
          builder: (context, constraints) {
            // Below this width — a phone held upright — the labelled
            // Download button no longer fits beside Delete and the send
            // menu, so it keeps only its icon and tooltip. The count gives
            // way too, last of all: the row must never overflow, because an
            // overflow here takes the listing under it down with it.
            final compact = constraints.maxWidth < 440;
            return Row(
              children: [
                IconButton(
                  tooltip: context.l10n.filesClearSelection,
                  icon: const Icon(Icons.close, size: 20),
                  onPressed: onClear,
                ),
                Expanded(
                  child: Text(
                    context.l10n.filesSelectedCount(count),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
                TextButton(
                  onPressed: onSelectAll,
                  child: Text(context.l10n.filesSelectAll),
                ),
                if (sendTo != null)
                  PopupMenuButton<bool>(
                    tooltip: context.l10n.filesSendToServer,
                    icon: const Icon(Icons.drive_file_move_outlined, size: 20),
                    onSelected: sendTo,
                    itemBuilder: (context) => [
                      PopupMenuItem<bool>(
                        value: false,
                        child: Text(context.l10n.filesActionCopyToServer),
                      ),
                      PopupMenuItem<bool>(
                        value: true,
                        child: Text(context.l10n.filesActionMoveToServer),
                      ),
                    ],
                  ),
                if (more.isNotEmpty)
                  PopupMenuButton<int>(
                    tooltip: context.l10n.filesMoreActions,
                    icon: const Icon(Icons.more_vert, size: 20),
                    onSelected: (index) => more[index].onSelected(),
                    itemBuilder: (context) => [
                      for (var i = 0; i < more.length; i++)
                        PopupMenuItem<int>(value: i, child: Text(more[i].label)),
                    ],
                  ),
                IconButton(
                  tooltip: context.l10n.filesDeleteSelected,
                  icon: const Icon(Icons.delete_outline, size: 20),
                  onPressed: onDelete,
                ),
                if (compact)
                  IconButton.filled(
                    tooltip: context.l10n.filesDownload,
                    icon: const Icon(Icons.download, size: 20),
                    onPressed: onDownload,
                  )
                else
                  FilledButton.icon(
                    onPressed: onDownload,
                    icon: const Icon(Icons.download, size: 18),
                    label: Text(context.l10n.filesDownload),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(0, 40),
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                    ),
                  ),
                const SizedBox(width: 8),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// One entry in the selection bar's "More actions" menu.
class _BarAction {
  const _BarAction(this.label, this.onSelected);

  final String label;
  final VoidCallback onSelected;
}

/// One thing that can be done to a row, for both of the ways a row offers
/// them: the sheet a long-press opens and the menu a right-click opens.
///
/// Each carries everything either needs. The sheet shows [subtitle] under
/// the label; the menu leaves it out, to keep to one line a row.
class _EntryAction {
  const _EntryAction({
    required this.icon,
    required this.label,
    required this.onSelected,
    this.subtitle,
    this.subtitleLines,
    this.keys,
    this.highlight = false,
    this.destructive = false,
  });

  final IconData icon;
  final String label;
  final String? subtitle;

  /// Where the sheet cuts [subtitle] short — a path is better ellipsed than
  /// wrapped onto a second line. Null lets it wrap.
  final int? subtitleLines;

  /// The key that does the same from the row, named where there is a
  /// hardware keyboard to press it on.
  final String? keys;

  /// In the primary colour: the action a tap on the row most often means.
  final bool highlight;

  /// In the error colour, and set apart in the menu: the one that cannot be
  /// taken back.
  final bool destructive;

  final VoidCallback onSelected;
}

/// The small chip that floats under the cursor while dragging a file (or
/// several) toward another session's tab.
///
/// Deliberately compact: the whole point of the drag is to see which tab is
/// about to accept the drop, and a ghost the size of a row would cover the
/// tab strip. Named for the batch when the drag carries a selection, so a
/// user dragging fifteen files sees "15 files" rather than the name of
/// whichever one happened to be under the finger.
/// A row's drag onto another session's tab: a long press, by mouse or
/// trackpad only.
///
/// Under a finger the long-press on a row opens the action sheet, the only
/// way into multi-select on a touch screen, and a drag recognizer would take
/// that gesture from it. This one never enters the arena for a touch pointer,
/// so the choice is made per pointer — a DeX desk drags, a Windows tablet's
/// finger does not — with nothing in the tree that depends on which was used
/// last. Swapping a bare row in for the draggable one when a finger came down
/// disposed the row's tap and long-press recognizers in the middle of the
/// gesture that caused the swap, and the first tap after a mouse was lost.
class _PointerDraggable<T extends Object> extends LongPressDraggable<T> {
  const _PointerDraggable({
    required super.child,
    required super.feedback,
    super.data,
    super.childWhenDragging,
    super.maxSimultaneousDrags,
    super.onDragCompleted,
  }) : super(hapticFeedbackOnStart: false);

  static const Set<PointerDeviceKind> devices = {
    PointerDeviceKind.mouse,
    PointerDeviceKind.trackpad,
  };

  @override
  DelayedMultiDragGestureRecognizer createRecognizer(
    GestureMultiDragStartCallback onStart,
  ) {
    return DelayedMultiDragGestureRecognizer(
      delay: delay,
      supportedDevices: devices,
      allowedButtonsFilter: allowedButtonsFilter,
    )..onStart = onStart;
  }
}

class _DragFeedback extends StatelessWidget {
  const _DragFeedback({required this.entries});

  final List<RemoteEntry> entries;

  @override
  Widget build(BuildContext context) {
    final label = entries.length == 1
        ? entries.single.name
        : context.l10n.filesDragCount(entries.length);
    final theme = Theme.of(context);
    return Material(
      // A raised container tone reads as "a card lifted off the list"
      // against both the terminal background and the file browser's own
      // surface.
      color: theme.colorScheme.surfaceContainerHigh,
      elevation: 6,
      borderRadius: BorderRadius.circular(6),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 220),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                entries.length == 1
                    ? Icons.insert_drive_file_outlined
                    : Icons.file_copy_outlined,
                size: 16,
                color: theme.colorScheme.primary,
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13, height: 1.2),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EntryTile extends StatelessWidget {
  const _EntryTile({
    required this.entry,
    required this.selected,
    required this.selecting,
    required this.onTap,
    required this.onLongPress,
    required this.onSecondaryTap,
  });

  final RemoteEntry entry;
  final bool selected;
  final bool selecting;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  /// A right-click, with where it landed and what made it: the menu it
  /// opens is anchored to the pointer.
  final GestureTapUpCallback onSecondaryTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final locale = _localeOf(context);
    final subtitle = entry.kind.isDirectory
        ? _formatTime(entry.modified, locale)
        : '${RemotePath.formatBytes(entry.size)}  ·  '
            '${_formatTime(entry.modified, locale)}';

    // ListTile has no onSecondaryTap of its own, so wrap it: a right-click
    // opens the same actions long-press opens on touch devices, as a menu
    // at the pointer. Behind the tile so the ink and hover effects still
    // come from the tile itself, not a bare GestureDetector.
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onSecondaryTapUp: onSecondaryTap,
      child: ListTile(
        // Not dense: fat-finger comfort for a list of remote files matters
        // more here than screen density.
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        selected: selected,
        selectedTileColor: theme.colorScheme.primary.withValues(alpha: 0.1),
        leading: selecting && entry.isDownloadable
            ? Icon(
                selected ? Icons.check_circle : Icons.circle_outlined,
                color: selected
                    ? theme.colorScheme.primary
                    : theme.colorScheme.onSurfaceVariant,
              )
            : Icon(_iconFor(entry), color: _colourFor(entry, theme)),
        title: Text(
          entry.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 14,
            color: entry.isHidden
                ? theme.colorScheme.onSurfaceVariant
                : theme.colorScheme.onSurface,
          ),
        ),
        subtitle: Text(subtitle, style: theme.textTheme.bodySmall),
        trailing: entry.isNavigable
            ? const Icon(Icons.chevron_right, size: 18)
            : null,
        onTap: onTap,
        onLongPress: onLongPress,
      ),
    );
  }

  static IconData _iconFor(RemoteEntry entry) => switch (entry.kind) {
        RemoteEntryKind.directory => Icons.folder,
        RemoteEntryKind.symlink => Icons.link,
        RemoteEntryKind.file => Icons.insert_drive_file_outlined,
        RemoteEntryKind.other => Icons.help_outline,
      };

  static Color? _colourFor(RemoteEntry entry, ThemeData theme) =>
      switch (entry.kind) {
        RemoteEntryKind.directory => theme.colorScheme.primary,
        RemoteEntryKind.symlink => theme.colorScheme.primary,
        _ => theme.colorScheme.onSurfaceVariant,
      };
}

class _FailureBanner extends StatelessWidget {
  const _FailureBanner({required this.failure});

  final SftpFailure failure;

  @override
  Widget build(BuildContext context) {
    final denied = failure.isPermissionDenied;
    final theme = Theme.of(context);
    final color = denied
        ? theme.colorScheme.surfaceContainerHigh
        : theme.colorScheme.error.withValues(alpha: 0.15);

    return Material(
      color: color,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              denied ? Icons.lock_outline : Icons.error_outline,
              size: 20,
              color: denied ? null : theme.colorScheme.error,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                failure.message,
                style: const TextStyle(fontSize: 13, height: 1.35),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EmptyDirectory extends StatelessWidget {
  const _EmptyDirectory({
    required this.hiddenCount,
    required this.showHidden,
    required this.onShowHidden,
  });

  final int hiddenCount;
  final bool showHidden;
  final VoidCallback onShowHidden;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final onlyHidden = !showHidden && hiddenCount > 0;

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              onlyHidden ? Icons.visibility_off_outlined : Icons.folder_open,
              size: 56,
              color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.6),
            ),
            const SizedBox(height: 16),
            Text(
              onlyHidden
                  ? context.l10n.filesOnlyHidden
                  : context.l10n.filesEmptyFolder,
              style: theme.textTheme.titleMedium,
            ),
            if (onlyHidden) ...[
              const SizedBox(height: 12),
              TextButton(
                onPressed: onShowHidden,
                child: Text(context.l10n.filesShowHidden(hiddenCount)),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// The language the pane is showing, for [_formatTime].
Locale _localeOf(BuildContext context) =>
    Localizations.maybeLocaleOf(context) ?? const Locale('en');

/// `14:32` today, `26 Jul 14:32` this year, `26 Jul 2024` before that — the
/// same progressive-detail rule `ls -l` uses, and for the same reason: the
/// year is noise until it is not.
///
/// Exactly that in English, whatever the device's region. In another
/// language the same three steps in its own month names and date order,
/// from intl's date data — which the app's localization delegates load, and
/// a widget test without them does not, so there it falls back to English.
String _formatTime(DateTime? time, Locale locale) {
  if (time == null) return '—';
  final now = DateTime.now();
  final today =
      time.year == now.year && time.month == now.month && time.day == now.day;

  final tag = _dateLocale(locale);
  if (tag != null) {
    try {
      if (today) return DateFormat.Hm(tag).format(time);
      if (time.year == now.year) {
        return DateFormat.MMMd(tag).add_Hm().format(time);
      }
      return DateFormat.yMMMd(tag).format(time);
    } catch (_) {
      // Date data missing after all: the English below.
    }
  }

  const months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];
  final hh = time.hour.toString().padLeft(2, '0');
  final mm = time.minute.toString().padLeft(2, '0');

  if (today) return '$hh:$mm';
  if (time.year == now.year) {
    return '${time.day} ${months[time.month - 1]} $hh:$mm';
  }
  return '${time.day} ${months[time.month - 1]} ${time.year}';
}

/// The intl locale to write dates in for [locale]: null for English, and for
/// any language whose date data is not loaded. Asking intl before any data is
/// loaded throws rather than answering, so that counts as not loaded.
String? _dateLocale(Locale locale) {
  if (locale.languageCode == 'en') return null;
  for (final tag in {locale.toString(), locale.languageCode}) {
    try {
      if (DateFormat.localeExists(tag)) return tag;
    } catch (_) {
      return null;
    }
  }
  return null;
}
