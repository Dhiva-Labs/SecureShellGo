import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../models/host.dart';
import '../services/credential_store.dart';
import '../services/device_storage.dart';
import '../services/host_store.dart';
import '../services/remote_path.dart';
import '../services/session_manager.dart';
import '../services/settings_store.dart';
import '../services/ssh_service.dart';
import '../theme.dart';
import '../widgets/host_key_dialog.dart';
import '../widgets/login_prompt_dialog.dart';
import '../widgets/secure_screen.dart';
import 'host_edit_screen.dart';

/// Where a file shared from another app is going.
///
/// This is the screen that makes "put this on my server" a two-tap operation
/// from anywhere on the phone: share into SecureShell Go, pick the host, and
/// land in that host's file browser with the files waiting to be dropped into
/// whichever directory the user browses to.
///
/// A host that is already connected is reused rather than dialled again —
/// same credentials, same host-key check, same foreground service, all
/// already paid for. A host that is not gets the ordinary connect path,
/// host-key verification included: a share is not a reason to trust a key
/// that has not been verified.
class ShareTargetScreen extends StatefulWidget {
  const ShareTargetScreen({
    super.key,
    required this.files,
    required this.hostStore,
    required this.credentialStore,
    required this.sshService,
    required this.settingsStore,
    required this.sessions,
  });

  final List<PickedLocalFile> files;
  final HostStore hostStore;
  final CredentialStore credentialStore;
  final SshService sshService;
  final SettingsStore settingsStore;

  /// The open sessions, so a host that is already connected is reused rather
  /// than dialled a second time.
  final SessionManager sessions;

  @override
  State<ShareTargetScreen> createState() => _ShareTargetScreenState();
}

class _ShareTargetScreenState extends State<ShareTargetScreen> {
  late Future<List<Host>> _hosts;

  String? _connectingHostId;

  @override
  void initState() {
    super.initState();
    _hosts = widget.hostStore.all();
  }

  int get _totalBytes =>
      widget.files.fold<int>(0, (sum, file) => sum + file.size);

  Future<void> _sendTo(Host host) async {
    if (_connectingHostId != null) return;

    final live = widget.sessions.liveForHost(host.id);
    if (live.isNotEmpty) {
      // The session is already open: hand it the files and take the user to
      // it, rather than opening a second connection to the same machine.
      // The first one, when there are several — a share is not a good moment
      // to ask which of two shells on the same box it meant.
      final target = live.first;
      target.controller.requestUpload(widget.files);
      widget.sessions.select(target.id);
      // Straight to its files: the sessions screen is not up yet to hear the
      // request, and on a phone the session would come back showing its
      // terminal, with the Upload button out of sight behind it.
      widget.sessions.showView(target.id, SessionView.files);
      Navigator.of(context).pop(true);
      return;
    }

    setState(() {
      _connectingHostId = host.id;
    });

    final credentials = signInCredentials(
      host,
      await widget.credentialStore.load(host.id),
    );
    if (!mounted) return;
    if (credentials == null) {
      setState(() {
        _connectingHostId = null;
      });
      await _showError(
        context.l10n.shareNoCredentials(host.displayName),
        details: context.l10n.shareNoCredentialsDetails,
        onEdit: () => _editHost(host),
      );
      return;
    }

    final login = LoginDialogs(this);
    try {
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
        return;
      }
      await login.showUnseenBanners();
      if (!mounted) {
        connection.close();
        return;
      }

      final stamp = DateTime.now();
      unawaited(
        widget.hostStore
            .modify(host.id, (h) => h.copyWith(lastConnectedAt: stamp))
            .catchError((Object _) {}),
      );
      setState(() {
        _connectingHostId = null;
      });

      widget.sessions.open(
        connection,
        initialView: SessionView.files,
        uploads: widget.files,
      );
      // Popping with `true` rather than pushing the sessions screen: once the
      // session is up this picker has done its job and should not be sitting
      // behind it for a back gesture to land on, and the host list below is
      // the route that owns the sessions screen.
      if (mounted) Navigator.of(context).pop(true);
    } on SshConnectionException catch (e) {
      if (!mounted) return;
      setState(() {
        _connectingHostId = null;
      });
      await _showError(e.message, details: e.details);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _connectingHostId = null;
      });
      await _showError(
        context.l10n.shareConnectFailed,
        details: e.toString(),
      );
    }
  }

  Future<void> _editHost(Host host) async {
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
          ),
        ),
      ),
    );
    if (!mounted) return;
    final hosts = widget.hostStore.all();
    setState(() {
      _hosts = hosts;
    });
  }

  Future<void> _showError(
    String message, {
    String? details,
    VoidCallback? onEdit,
  }) {
    final theme = Theme.of(context);
    return showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        icon: Icon(Icons.error_outline, color: theme.colorScheme.error),
        title: Text(context.l10n.shareErrorTitle),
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
              child: Text(context.l10n.shareEditHost),
            ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(MaterialLocalizations.of(context).okButtonLabel),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(context.l10n.shareTitle),
      ),
      body: SafeArea(
        child: Column(
          children: [
            _SharedFilesSummary(files: widget.files, totalBytes: _totalBytes),
            const Divider(height: 1),
            Expanded(child: _buildHosts()),
          ],
        ),
      ),
    );
  }

  Widget _buildHosts() {
    return FutureBuilder<List<Host>>(
      future: _hosts,
      builder: (context, snapshot) {
        if (!snapshot.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        final hosts = snapshot.data!;
        if (hosts.isEmpty) return const _NoHosts();

        return ListView.separated(
          itemCount: hosts.length,
          separatorBuilder: (_, _) => const Divider(height: 1),
          itemBuilder: (context, index) {
            final host = hosts[index];
            final connecting = _connectingHostId == host.id;
            final live = widget.sessions.liveForHost(host.id).isNotEmpty;
            final theme = Theme.of(context);

            return ListTile(
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 16,
                vertical: 8,
              ),
              leading: CircleAvatar(
                radius: 20,
                backgroundColor: theme.colorScheme.surfaceContainerHigh,
                child: Icon(
                  host.authMethod == SshAuthMethod.password
                      ? Icons.password
                      : Icons.key,
                  size: 20,
                ),
              ),
              title: Text(
                host.displayName,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              subtitle: Text(
                live
                    ? context.l10n.shareHostAlreadyConnected(host.target)
                    : host.target,
                style: TextStyle(
                  fontSize: 12.5,
                  color: live
                      ? theme.colorScheme.primary
                      : Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
              trailing: connecting
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.chevron_right),
              onTap: connecting ? null : () => unawaited(_sendTo(host)),
            );
          },
        );
      },
    );
  }
}

/// What is being uploaded, above the list of where it could go.
class _SharedFilesSummary extends StatelessWidget {
  const _SharedFilesSummary({required this.files, required this.totalBytes});

  final List<PickedLocalFile> files;
  final int totalBytes;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = context.l10n;
    final names = files.take(3).map((f) => f.name).join(', ');
    final more = files.length - 3;

    return Container(
      width: double.infinity,
      color: theme.colorScheme.surfaceContainerHigh,
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.ios_share, size: 20, color: theme.colorScheme.primary),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  l10n.shareFilesSummary(
                    files.length,
                    RemotePath.formatBytes(totalBytes),
                  ),
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 3),
                Text(
                  more > 0 ? l10n.shareFileNamesMore(names, more) : names,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall,
                ),
                const SizedBox(height: 6),
                Text(
                  l10n.shareHint,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _NoHosts extends StatelessWidget {
  const _NoHosts();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = context.l10n;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.dns_outlined,
              size: 64,
              color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.6),
            ),
            const SizedBox(height: 18),
            Text(l10n.shareNoHostsTitle, style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              l10n.shareNoHostsBody,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 20),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(MaterialLocalizations.of(context).backButtonTooltip),
            ),
          ],
        ),
      ),
    );
  }
}
