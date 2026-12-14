import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/host_labels.dart';
import '../l10n/l10n.dart';
import '../models/host.dart';
import '../models/host_ai_access.dart';
import '../models/host_ai_edit.dart';
import '../services/credential_store.dart';
import '../services/device_storage.dart';
import '../services/host_field_input.dart';
import '../services/host_store.dart';
import '../services/input_profile.dart';
import '../services/public_key_push.dart';
import '../services/session_manager.dart';
import '../services/settings_store.dart';
import '../services/ssh_certificate.dart';
import '../services/ssh_keygen.dart';
import '../services/ssh_service.dart';
import '../theme.dart';
import '../widgets/app_snack.dart';
import '../widgets/error_banner.dart';
import '../widgets/host_advanced_section.dart';
import '../widgets/host_ai_controls.dart';
import '../widgets/host_certificate_field.dart';
import '../widgets/host_color_dot.dart';
import '../widgets/host_key_dialog.dart';
import '../widgets/import_key_file_button.dart';
import '../widgets/inline_hint.dart';
import '../widgets/login_prompt_dialog.dart';
import '../widgets/public_key_dialog.dart';

/// Dropdown value for "New group…". Every real group name is the trimmed
/// result of a user-typed name (see `_promptNewGroupName` and
/// `HostStore.renameGroup`), so the untrimmed leading space here guarantees
/// this sentinel can never collide with one.
const String _newGroupSentinel = ' new-group';

/// Add or edit a saved host.
///
/// Saving writes the [Host] to [hostStore] and its secrets to
/// [credentialStore] — always together, so every saved host has credentials
/// behind it (see `host_list_screen.dart`, which relies on that to connect
/// on a tap without asking again). [host] null means "add"; non-null means
/// "edit", and the form (plus any previously saved credentials) is
/// pre-filled from it.
///
/// Adding also offers "Connect without saving", the one-off path the old
/// Phase 1 connect form provided, for a host you do not want remembered.
class HostEditScreen extends StatefulWidget {
  const HostEditScreen({
    super.key,
    required this.hostStore,
    required this.credentialStore,
    required this.sshService,
    required this.settingsStore,
    required this.sessions,
    this.deviceStorage,
    this.host,
    this.template,
    this.aiBridgeAvailable = false,
  });

  final HostStore hostStore;
  final CredentialStore credentialStore;
  final SshService sshService;
  final SettingsStore settingsStore;

  /// Where "Connect without saving" hands its connection. The session shows up
  /// as another tab on the sessions screen like any other.
  final SessionManager sessions;

  /// Backs the "Import key file" picker. Defaults to the real platform
  /// channel; overridable so this screen stays testable without a device.
  final DeviceStorage? deviceStorage;

  /// The host being edited, or null when adding a new one.
  final Host? host;

  /// A host to start a *new* one from ("Duplicate"): its connection fields
  /// prefill the form, but it is saved as a new host and no credentials are
  /// read from the store for it. Ignored when [host] is set.
  final Host? template;

  /// Whether the AI Bridge exists on this platform, which is when the
  /// "AI access" switch is shown. Off elsewhere; the host keeps whatever it
  /// already had either way.
  final bool aiBridgeAvailable;

  bool get isEditing => host != null;

  @override
  State<HostEditScreen> createState() => _HostEditScreenState();
}

class _HostEditScreenState extends State<HostEditScreen> {
  final _formKey = GlobalKey<FormState>();
  final _labelController = TextEditingController();
  final _hostController = TextEditingController();
  final _hostFocusNode = FocusNode();
  final _portController = TextEditingController(text: '22');
  final _usernameController = TextEditingController();
  final _passwordController = TextEditingController();
  final _keyController = TextEditingController();
  final _passphraseController = TextEditingController();
  final _passphraseFocusNode = FocusNode();
  final _startupCommandController = TextEditingController();

  /// Holds focus for the screen itself when no field has it, so Ctrl+S still
  /// reaches the shortcuts in [build]: before any field is clicked on a
  /// touch-first device, and after an action has taken focus off the field
  /// it was typed in.
  final _screenFocus = FocusNode(debugLabel: 'host form', skipTraversal: true);

  /// What the form held when it opened, or when it was last saved: the
  /// yardstick for [_isDirty]. See [_snapshot].
  late Object _pristine;

  /// Whether the [PopScope] in [build] was last built for a changed form.
  /// Typing does not rebuild this screen, so [_onTextEdited] compares against
  /// this and rebuilds only when the answer flips.
  bool _builtDirty = false;

  late final DeviceStorage _deviceStorage =
      widget.deviceStorage ?? createDefaultDeviceStorage();

  /// The id of the host row this screen has already written, when adding.
  ///
  /// [_save] is retryable: saving the host succeeds, then the credential
  /// write can still fail (a locked keyring). Without remembering what was
  /// created, [_buildHost] would mint a fresh id on the next attempt and
  /// `add` a *second* copy of the same server — which is exactly what
  /// happened before this existed.
  String? _savedHostId;

  SshAuthMethod _authMethod = SshAuthMethod.password;
  bool _obscurePassword = true;
  bool _saving = false;
  bool _connecting = false;
  bool _loadingCredentials = false;
  bool _generatingKey = false;
  bool _installingKey = false;

  /// The "Advanced" fold: transport, persistent session, forwarding and
  /// legacy algorithms. All off for every new host.
  HostAdvancedOptions _advanced = const HostAdvancedOptions();

  /// The AI Bridge controls and which of them the user touched on this form.
  /// A save writes only the touched ones, on top of the host as the store
  /// holds it at that moment (see [_withStoredAiGrants]).
  HostAiEdit _aiEdit = HostAiEdit.of(
    const Host(
      id: '',
      label: '',
      hostname: '',
      port: 22,
      username: '',
      authMethod: SshAuthMethod.password,
    ),
  );

  /// See [Host.certificate]. Carried through an edit so saving the form never
  /// drops one; it is chosen in the sign-in area, under the key it goes with.
  String? _certificate;

  /// [_keyBlob]'s last answer, and the key text it was for.
  (String, String, Uint8List?)? _keyBlobCache;
  String? _error;
  String? _errorDetails;

  /// One neutral line about the credential, shown when the host saved and its
  /// password did not. Deliberately not [_error]: the host is in the list,
  /// the thing the user came here to do worked, and a red banner over a
  /// success is what this screen used to get wrong.
  String? _credentialNotice;

  /// Every group name currently in use, for the group dropdown. Loaded async
  /// (unlike the host fields above, which come straight off [widget.host])
  /// because it has to ask [HostStore] across every saved host, not just
  /// this one.
  List<String> _groupNames = const [];
  bool _loadingGroups = true;
  String? _selectedGroup;

  /// Bumped every time the "New group…" prompt closes, to force the group
  /// dropdown's internal FormFieldState to be rebuilt from [_selectedGroup].
  /// See [_pickGroup] for why cancelling needs that as much as creating does.
  int _groupFieldEpoch = 0;
  HostColorLabel? _selectedColorLabel;

  /// Every other saved host, as jump-host candidates. Loaded for the same
  /// reason [_groupNames] is — it is a question about the whole store, not
  /// about this host.
  List<Host> _jumpCandidates = const [];
  bool _loadingJumpCandidates = true;
  String? _jumpHostId;

  @override
  void initState() {
    super.initState();
    final host = widget.host ?? widget.template;
    // Pasting `example.com:2022` into the Host field is a normal thing to do
    // and used to leave Port on 22, silently connecting somewhere else. The
    // split happens as soon as the field is left, so the user sees the port
    // land where they expect it rather than only finding out at connect time.
    _hostFocusNode.addListener(() {
      if (!_hostFocusNode.hasFocus) _splitHostAndPort();
    });
    if (host != null) {
      _labelController.text = host.label;
      _hostController.text = host.hostname;
      _portController.text = host.port.toString();
      _usernameController.text = host.username;
      _authMethod = host.authMethod;
      _selectedGroup = host.group;
      _selectedColorLabel = host.colorLabel;
      _startupCommandController.text = host.startupCommand ?? '';
      _jumpHostId = host.jumpHostId;
      _advanced = HostAdvancedOptions.of(host);
      _certificate = host.certificate;
      _aiEdit = HostAiEdit.of(host);
      if (widget.host != null) _loadExistingCredentials(host.id);
    }
    unawaited(_loadGroupNames());
    unawaited(_loadJumpCandidates());
    _pristine = _snapshot();
    for (final controller in _textControllers) {
      controller.addListener(_onTextEdited);
    }
  }

  /// The form's text fields, which [_onTextEdited] listens to.
  List<TextEditingController> get _textControllers => [
        _labelController,
        _hostController,
        _portController,
        _usernameController,
        _passwordController,
        _keyController,
        _passphraseController,
        _startupCommandController,
      ];

  /// Everything the form would save, as one value that compares equal only
  /// when nothing in it has changed.
  Object _snapshot() => (
        _labelController.text,
        _hostController.text,
        _portController.text,
        _usernameController.text,
        _passwordController.text,
        _keyController.text,
        _passphraseController.text,
        _startupCommandController.text,
        _authMethod,
        _selectedGroup,
        _selectedColorLabel,
        _jumpHostId,
        _advanced,
        _certificate,
        _aiEdit.signature,
      );

  bool get _isDirty => _snapshot() != _pristine;

  void _onTextEdited() {
    if (_isDirty != _builtDirty) setState(() {});
  }

  Future<void> _loadGroupNames() async {
    final names = await widget.hostStore.groupNames();
    if (!mounted) return;
    setState(() {
      _groupNames = names;
      _loadingGroups = false;
    });
  }

  Future<void> _loadJumpCandidates() async {
    final hosts = await widget.hostStore.all();
    if (!mounted) return;
    setState(() {
      // A host may never be its own jump host. Excluding it from the list is
      // the first of the two guards; `JumpHostChain` catches the rest — a
      // loop through a third host, and a reference left dangling by a
      // deletion — at connect time, where the whole chain is visible.
      final selfId = widget.host?.id ?? _savedHostId;
      _jumpCandidates = [
        for (final host in hosts)
          if (host.id != selfId) host,
      ];
      _loadingJumpCandidates = false;
    });
  }

  Future<void> _loadExistingCredentials(String hostId) async {
    setState(() => _loadingCredentials = true);
    final saved = await widget.credentialStore.load(hostId);
    if (!mounted) return;
    setState(() {
      _loadingCredentials = false;
      if (saved != null) {
        // What was already saved is not an edit: unless something else was
        // changed while it loaded, the form is as unchanged as it opened.
        final edited = _isDirty;
        _passwordController.text = saved.password ?? '';
        _keyController.text = saved.privateKeyPem ?? '';
        _passphraseController.text = saved.passphrase ?? '';
        if (!edited) _pristine = _snapshot();
      }
    });
  }

  @override
  void dispose() {
    _labelController.dispose();
    _hostController.dispose();
    _hostFocusNode.dispose();
    _portController.dispose();
    _usernameController.dispose();
    _passwordController.dispose();
    _keyController.dispose();
    _passphraseController.dispose();
    _passphraseFocusNode.dispose();
    _startupCommandController.dispose();
    _screenFocus.dispose();
    super.dispose();
  }

  /// Moves a pasted `user@host:port` into the fields it belongs in. A no-op
  /// for anything that is only a host, including a bare IPv6 address — see
  /// [parseHostField], which owns the rule and shares it with the
  /// quick-connect bar.
  void _splitHostAndPort() {
    final entry = parseHostField(_hostController.text);
    if (entry.hostname == _hostController.text && !entry.hasParts) return;
    setState(() {
      _hostController.text = entry.hostname;
      final port = entry.port;
      if (port != null) _portController.text = port.toString();
      // Only into an empty Username field: a paste is more specific than a
      // default, but not more specific than something the user typed.
      final username = entry.username;
      if (username != null && _usernameController.text.trim().isEmpty) {
        _usernameController.text = username;
      }
    });
  }

  Host _buildHost() {
    final existing = widget.host;
    final startupCommand = _startupCommandController.text.trim();
    final built = Host(
      id: existing?.id ?? _savedHostId ?? widget.hostStore.newId(),
      label: _labelController.text.trim(),
      hostname: _hostController.text.trim(),
      port: int.tryParse(_portController.text.trim()) ?? 22,
      username: _usernameController.text.trim(),
      authMethod: _authMethod,
      lastConnectedAt: existing?.lastConnectedAt,
      group: _selectedGroup,
      colorLabel: _selectedColorLabel,
      startupCommand: startupCommand.isEmpty ? null : startupCommand,
      jumpHostId: _jumpHostId,
      legacyAlgorithms: _advanced.legacyAlgorithms,
      agentForwarding: _advanced.agentForwarding,
      x11Forwarding: _advanced.x11Forwarding,
      persistentSession: _advanced.persistentSession,
      // Kept even while a password is chosen, where it is not shown or
      // used: switching back to the key should find it still there.
      certificate: _certificate,
      transport: _advanced.transport,
      // Where the switch is not shown, this is still what the host had, so
      // an edit never changes what an assistant may reach by accident.
      aiAccess: existing?.aiAccess ?? HostAiAccess.off,
      aiAllowedCommands: existing?.aiAllowedCommands ?? const <String>[],
      aiTerminal: existing?.aiTerminal ?? false,
      aiDesktop: existing?.aiDesktop ?? false,
    );
    return _aiEdit.applyTo(built);
  }

  /// [built] with what an assistant may do taken from [stored], the host as
  /// the store holds it now, not as it was when this form opened: access
  /// switched off or stepped down elsewhere meanwhile (the shared-hosts
  /// list, an approval card) must not come back because an unrelated field
  /// was saved here. Each of the four AI controls (share, request changes,
  /// allowed commands, terminal) is written only if the user changed it on
  /// this form; see [HostAiEdit.applyTo].
  Host _withStoredAiGrants(Host built, Host stored) {
    final applied = _aiEdit.applyTo(stored);
    return built.copyWith(
      aiAccess: applied.aiAccess,
      aiAllowedCommands: applied.aiAllowedCommands,
      aiTerminal: applied.aiTerminal,
      aiDesktop: applied.aiDesktop,
    );
  }

  /// The public half of the key in the form, for checking the certificate
  /// against — remembered, because the certificate row rebuilds on every
  /// keystroke in the key fields.
  Uint8List? _keyBlob() {
    final pem = _keyController.text;
    final passphrase = _passphraseController.text;
    final cached = _keyBlobCache;
    if (cached != null && cached.$1 == pem && cached.$2 == passphrase) {
      return cached.$3;
    }
    final blob = publicKeyBlobOfPem(pem, passphrase: passphrase);
    _keyBlobCache = (pem, passphrase, blob);
    return blob;
  }

  /// The certificate row, kept current with the key, passphrase and user
  /// name it is checked against as they are typed.
  Widget _buildCertificateField() {
    return ListenableBuilder(
      listenable: Listenable.merge([
        _keyController,
        _passphraseController,
        _usernameController,
      ]),
      builder: (context, _) => HostCertificateField(
        certificate: _certificate,
        onChanged: (value) => setState(() => _certificate = value),
        deviceStorage: _deviceStorage,
        username: _usernameController.text,
        keyBlob: _authMethod == SshAuthMethod.privateKey && _certificate != null
            ? _keyBlob()
            : null,
        signsWithAgent: _authMethod == SshAuthMethod.agent,
      ),
    );
  }

  SshCredentials _buildCredentials() {
    return SshCredentials(
      password:
          _authMethod == SshAuthMethod.password ? _passwordController.text : null,
      privateKeyPem:
          _authMethod == SshAuthMethod.privateKey ? _keyController.text : null,
      passphrase: _authMethod == SshAuthMethod.privateKey
          ? _passphraseController.text
          : null,
    );
  }

  /// The tidy-up and validation all three actions run first, so none of them
  /// can act on a form the others would have refused. False means the form is
  /// not fit to act on and the caller stops.
  bool _prepare() {
    // Not while the saved credential is still loading: its field is a
    // spinner until then, so nothing would validate it, and a Ctrl+S in that
    // moment would save the host over its password with an empty one.
    if (_saving || _connecting || _loadingCredentials) return false;
    // Before validation, so a pasted `host:2022` is already two fields by the
    // time the Port validator looks at it.
    _splitHostAndPort();
    final form = _formKey.currentState;
    if (form == null) return false;
    final invalid = form.validateGranularly();
    if (invalid.isNotEmpty) {
      _revealFirstInvalid(invalid);
      return false;
    }
    // To the screen itself rather than out of it: that still closes the soft
    // keyboard, and leaves Ctrl+S in reach for another try if this one fails.
    _screenFocus.requestFocus();
    setState(() {
      _error = null;
      _errorDetails = null;
      _credentialNotice = null;
    });
    return true;
  }

  /// Scrolls the topmost field that failed validation into view.
  ///
  /// A refusal whose reason is off screen reads as a button that did
  /// nothing: Save tapped at the foot of the form, with Host left empty at
  /// its head, changed nothing the user could see.
  void _revealFirstInvalid(Set<FormFieldState<Object?>> invalid) {
    BuildContext? first;
    var firstTop = double.infinity;
    for (final field in invalid) {
      final box = field.context.findRenderObject();
      if (box is! RenderBox || !box.hasSize) continue;
      final top = box.localToGlobal(Offset.zero).dy;
      if (top < firstTop) {
        firstTop = top;
        first = field.context;
      }
    }
    final target = first;
    if (target == null) return;
    // After the frame, once the error line validation has just added under
    // the field is laid out: the field and its reason both have to show.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!target.mounted) return;
      // Each policy scrolls only when the field is past its own edge, so
      // between them a field above the view comes down to its top, one below
      // comes up to its bottom, and one already in view stays where it is.
      for (final policy in const [
        ScrollPositionAlignmentPolicy.keepVisibleAtStart,
        ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      ]) {
        unawaited(Scrollable.ensureVisible(
          target,
          alignmentPolicy: policy,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        ));
      }
    });
  }

  /// Asks before a back gesture or button throws a changed form away. The
  /// barrier, like "Keep editing", keeps it: the answer that loses nothing.
  Future<void> _confirmDiscard() async {
    final discard = await showDialog<bool>(
      context: context,
      builder: (context) {
        final l10n = context.l10n;
        return AlertDialog(
          title: Text(l10n.hostEditDiscardTitle),
          content: Text(
            l10n.hostEditDiscardBody,
            style: const TextStyle(height: 1.35),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(l10n.editorUnsavedKeepEditing),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: Theme.of(context).colorScheme.error,
              ),
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(l10n.editorUnsavedDiscard),
            ),
          ],
        );
      },
    );
    // A plain pop, which the PopScope in [build] does not stand in the way
    // of: it only stops the back gestures and buttons that ask first.
    if (discard == true && mounted) Navigator.of(context).pop();
  }

  /// Writes the host and its credential, and returns the host that was
  /// written — or null when the host record itself could not be, which is
  /// the only genuine failure here and the only one that sets [_error].
  ///
  /// A credential that could not be kept is not one: the host is in the list
  /// either way, and [_credentialNotice] says the rest calmly.
  Future<Host?> _persistHost() async {
    var host = _buildHost();
    try {
      if (widget.isEditing || _savedHostId != null) {
        final stored = await widget.hostStore.get(host.id);
        if (stored != null) host = _withStoredAiGrants(host, stored);
        await widget.hostStore.update(host);
        _aiEdit = HostAiEdit.of(host);
      } else {
        await widget.hostStore.add(host);
        _aiEdit = HostAiEdit.of(host);
      }
      _savedHostId = host.id;
      if (host.authMethod.storesNoSecret) {
        // Agent auth keeps nothing of its own to save, and the delete matters
        // rather than being tidiness: switching a host that used to hold a
        // password over to the agent must not leave that password sitting in
        // secure storage for a method that will never read it.
        await widget.credentialStore.delete(host.id);
      } else {
        await widget.credentialStore.save(host.id, _buildCredentials());
      }
      _pristine = _snapshot();
      return host;
    } on SecureStorageUnavailableException catch (e) {
      // Saved as far as it can be, and the notice below says what was not:
      // leaving now throws away nothing that staying could keep.
      _pristine = _snapshot();
      // Only the secret could not be protected, and an install with no
      // keyring at all no longer gets here — it encrypts the credential and
      // succeeds (see `composite_secure_storage.dart`). What is left is a
      // store that exists and is shut: a keyring this machine has and has
      // locked, or a 1.4.1 vault whose prompt was cancelled. Either way the
      // host is saved, so this is one calm line and not a red banner.
      //
      // The message comes through verbatim because the backend composed it
      // knowing things this screen does not — a snap install gets the exact
      // `snap connect` command that fixes it, and re-writing that here as
      // "your keyring is locked" is how a user loses the one line that would
      // have helped.
      if (mounted) {
        setState(() {
          _credentialNotice = context.l10n.hostCredentialNotSaved(e.message);
        });
      }
      return host;
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = context.l10n.hostEditSaveFailed;
          _errorDetails = e.toString();
        });
      }
      return null;
    }
  }

  Future<void> _save() async {
    if (!_prepare()) return;
    setState(() => _saving = true);
    final host = await _persistHost();
    if (!mounted) return;
    setState(() => _saving = false);
    // Staying put when there is a line to read: the host is saved either way,
    // and popping would take the explanation with it.
    if (host == null || _credentialNotice != null) return;
    Navigator.of(context).pop(true);
  }

  Future<void> _saveAndConnect() async {
    if (!_prepare()) return;
    setState(() => _saving = true);
    final host = await _persistHost();
    if (!mounted) return;
    if (host == null) {
      setState(() => _saving = false);
      return;
    }
    setState(() {
      _saving = false;
      _connecting = true;
    });
    await _openSession(host, _buildCredentials());
  }

  /// Connects on the values currently in the form and persists none of them.
  ///
  /// Nothing at all is written on this route: no host record, no credential,
  /// and therefore nothing that could make the app decide how to protect
  /// one — no keyring write, no vault, no notice. On an existing host it
  /// means "try these edits without committing them", and the saved record is
  /// left exactly as it was. The password lives in memory for as long as the
  /// session does and goes no further.
  Future<void> _connectWithoutSaving() async {
    if (!_prepare()) return;
    setState(() => _connecting = true);
    await _openSession(_buildHost(), _buildCredentials());
  }

  Future<void> _openSession(Host host, SshCredentials credentials) async {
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

      setState(() => _connecting = false);
      widget.sessions.open(connection);
      // Popping rather than pushing the sessions screen from here: the host
      // list below owns that route, and stacking a second copy of it over this
      // form is how a back gesture ends up somewhere nobody expects.
      if (mounted) Navigator.of(context).pop(true);
    } on SshConnectionException catch (e) {
      if (!mounted) return;
      setState(() {
        _connecting = false;
        _error = e.message;
        _errorDetails = e.details;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _connecting = false;
        _error = context.l10n.hostConnectUnexpectedError;
        _errorDetails = e.toString();
      });
    }
  }

  /// Fills the key field with a freshly generated ed25519 key and shows its
  /// public half in a copyable dialog. The private half goes nowhere but this
  /// field — the same one the paste/import flow already fills, saved the
  /// same way through [CredentialStore] when the host is saved.
  Future<void> _generateKey() async {
    if (_generatingKey) return;
    setState(() => _generatingKey = true);
    try {
      final hostLabel = _hostController.text.trim();
      final generated = SshKeygen.generateEd25519(
        comment: 'secureshellgo@${hostLabel.isEmpty ? 'host' : hostLabel}',
      );
      if (!mounted) return;
      setState(() {
        _keyController.text = generated.privateKeyPem;
        _passphraseController.clear();
      });
      await showGeneratedPublicKeyDialog(context, generated.publicKeyLine);
    } finally {
      if (mounted) setState(() => _generatingKey = false);
    }
  }

  /// Pushes the current key field's public half to this server's
  /// `authorized_keys`, over a live session for this host if one is open, or
  /// a fresh password-authenticated connection otherwise. See
  /// `public_key_push.dart` — only the public line is ever built into a
  /// command here.
  Future<void> _installPublicKey() async {
    if (_installingKey) return;

    final pem = _keyController.text.trim();
    if (pem.isEmpty) {
      await _showKeyImportError(null, context.l10n.hostEditKeyMissing);
      return;
    }

    final String publicKeyLine;
    try {
      publicKeyLine = SshKeygen.publicLineFromPem(
        pem,
        passphrase:
            _passphraseController.text.isEmpty ? null : _passphraseController.text,
        comment: 'secureshellgo@${_hostController.text.trim()}',
      );
    } catch (_) {
      await _showKeyImportError(null, context.l10n.hostEditKeyUnreadable);
      return;
    }

    final host = _buildHost();
    final live = widget.sessions.liveForHost(host.id);

    setState(() => _installingKey = true);
    try {
      if (live.isNotEmpty) {
        await const PublicKeyPushService().installOverTransport(
          transport: live.first.controller.connection,
          publicKeyLine: publicKeyLine,
        );
      } else {
        if (!mounted) return;
        final password = await promptForPushPassword(context, host.target);
        if (password == null || password.isEmpty) return;
        if (!mounted) return;
        await const PublicKeyPushService().installWithPassword(
          sshService: widget.sshService,
          host: host,
          password: password,
          publicKeyLine: publicKeyLine,
          verifyHostKey: (prompt) async {
            if (!mounted) return false;
            return showHostKeyDialog(context, prompt);
          },
          answerPrompts: LoginDialogs(this).answer,
        );
      }
      if (!mounted) return;
      showReplacingSnack(context, context.l10n.hostEditKeyInstalled);
    } on PublicKeyPushFailure catch (e) {
      if (!mounted) return;
      await _showKeyImportError(null, e.message);
    } catch (_) {
      if (!mounted) return;
      await _showKeyImportError(null, context.l10n.hostEditKeyInstallFailed);
    } finally {
      if (mounted) setState(() => _installingKey = false);
    }
  }

  /// Thin alias kept so the "Install public key" error paths above read the
  /// same as they always did — the dialog itself now lives in
  /// `import_key_file_button.dart`, shared with [ImportKeyFileButton]'s own
  /// rejections.
  Future<void> _showKeyImportError(String? fileName, String message) =>
      showKeyFileErrorDialog(context, fileName, message);

  /// Asks for a new group's name; null means the dialog was cancelled. Only
  /// trims and checks non-blank here — [_pickGroup] is the one that decides
  /// what to do with the result, so this stays reusable if group creation is
  /// ever offered from somewhere other than the dropdown.
  Future<String?> _promptNewGroupName() {
    return showDialog<String>(
      context: context,
      builder: (context) => const _NewGroupDialog(),
    );
  }

  /// Handles every selection the group dropdown can produce, including
  /// intercepting [_newGroupSentinel] to prompt for a name instead of
  /// assigning that placeholder itself as the group.
  Future<void> _pickGroup(String? value) async {
    if (value != _newGroupSentinel) {
      setState(() => _selectedGroup = value);
      return;
    }
    final created = await _promptNewGroupName();
    if (!mounted) return;
    setState(() {
      // Bumped whether or not a name came back. The dropdown has already
      // taken the sentinel as its own value by the time this runs, so a
      // cancel that left [_selectedGroup] untouched would otherwise leave
      // the field reading "New group…" as though it were the chosen group —
      // and, once a real group existed under that value, trip
      // DropdownButtonFormField's one-matching-item assertion.
      _groupFieldEpoch++;
      if (created == null) return;
      _selectedGroup = created;
      if (!_groupNames.contains(created)) {
        _groupNames = [..._groupNames, created]
          ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
      }
    });
  }

  Widget _buildGroupField() {
    // The current selection has to be in `items` even before _groupNames
    // finishes loading (editing a host whose group is not yet in that list)
    // or DropdownButtonFormField's one-matching-item assertion trips.
    final names = <String>{
      ..._groupNames,
      ?_selectedGroup,
    }.toList()
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));

    return DropdownButtonFormField<String?>(
      // Remounts the field's internal FormFieldState whenever the selection
      // changes for a reason other than the user picking straight off this
      // widget — namely _pickGroup landing on a freshly created name after
      // intercepting _newGroupSentinel. DropdownButtonFormField otherwise
      // only reads its value once, at construction (`initialValue`).
      key: ValueKey('$_groupFieldEpoch:${_selectedGroup ?? ''}'),
      initialValue: _selectedGroup,
      // As the jump host field below: as wide as the form, not as its
      // longest group name.
      isExpanded: true,
      decoration: InputDecoration(
        labelText: context.l10n.hostEditGroupLabel,
        prefixIcon: const Icon(Icons.folder_outlined),
      ),
      items: [
        DropdownMenuItem<String?>(
          value: null,
          child: Text(context.l10n.hostEditNoGroup),
        ),
        for (final name in names)
          DropdownMenuItem<String?>(
            value: name,
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        DropdownMenuItem<String?>(
          value: _newGroupSentinel,
          child: Text(context.l10n.hostGroupNewOption),
        ),
      ],
      onChanged: _loadingGroups
          ? null
          : (value) => unawaited(_pickGroup(value)),
    );
  }

  Widget _buildJumpHostField() {
    final selected = _jumpHostId;
    // A saved jumpHostId whose host has since been deleted still has to
    // appear as an item, or DropdownButtonFormField's one-matching-item
    // assertion trips before the user ever gets the chance to fix it. It is
    // shown as missing rather than silently reset to "Direct connection",
    // which would hide a real misconfiguration.
    final dangling = selected != null &&
        !_jumpCandidates.any((host) => host.id == selected);

    return DropdownButtonFormField<String?>(
      key: ValueKey(selected),
      initialValue: selected,
      // The field's width, not the widest host's name: unexpanded, a
      // dropdown is as wide as its longest item, and a long name pushed a
      // 320dp window's field off its right edge.
      isExpanded: true,
      decoration: InputDecoration(
        labelText: context.l10n.hostEditJumpHostLabel,
        prefixIcon: const Icon(Icons.alt_route),
      ),
      items: [
        DropdownMenuItem<String?>(
          value: null,
          child: Text(context.l10n.hostEditDirectConnection),
        ),
        for (final host in _jumpCandidates)
          DropdownMenuItem<String?>(
            value: host.id,
            child: Text(
              host.displayName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        if (dangling)
          DropdownMenuItem<String?>(
            value: selected,
            child: Text(context.l10n.hostEditDeletedJumpHost),
          ),
      ],
      onChanged: _loadingJumpCandidates
          ? null
          : (value) => setState(() => _jumpHostId = value),
    );
  }

  /// The auth methods offered for this host.
  ///
  /// The OS agent only where there can be one: the desktops. Android has no
  /// agent to talk to. The segment still renders when the host already uses
  /// it, so such a host — restored from a desktop's backup, say — can be
  /// changed to something workable instead of tripping SegmentedButton's
  /// assertion that the selected value is one of the segments.
  List<SshAuthMethod> get _offeredAuthMethods => [
        SshAuthMethod.password,
        SshAuthMethod.privateKey,
        if (_osAgentPossible || _authMethod == SshAuthMethod.agent)
          SshAuthMethod.agent,
      ];

  static bool get _osAgentPossible => switch (defaultTargetPlatform) {
        TargetPlatform.linux ||
        TargetPlatform.windows ||
        TargetPlatform.macOS =>
          true,
        _ => false,
      };

  Widget _buildColorField(ThemeData theme) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 14),
          child: Text(
            context.l10n.hostEditColorTag,
            style: theme.textTheme.bodyLarge,
          ),
        ),
        const SizedBox(width: 16),
        Expanded(
          child: Wrap(
            spacing: 12,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _ColorOption(
                colorLabel: null,
                selected: _selectedColorLabel == null,
                onTap: () => setState(() => _selectedColorLabel = null),
              ),
              for (final option in HostColorLabel.values)
                _ColorOption(
                  colorLabel: option,
                  selected: _selectedColorLabel == option,
                  onTap: () => setState(() => _selectedColorLabel = option),
                ),
            ],
          ),
        ),
      ],
    );
  }

  /// The plain save's name, shared by the app bar and the button below:
  /// "Save host" for a new one, "Save changes" for an edit.
  String get _saveLabel => widget.isEditing
      ? context.l10n.hostEditSaveChanges
      : context.l10n.hostSaveHost;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final busy = _saving || _connecting;
    final dirty = _builtDirty = _isDirty;
    // Only where a keyboard is: a phone's own keyboard should not spring up
    // over a form the user has not yet touched.
    final keyboard = InputProfile.of(context).keyboard;

    return PopScope(
      // Asking only when there is something to lose, so a form opened and
      // left untouched still goes back with the system gesture's animation.
      canPop: !dirty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_confirmDiscard());
      },
      child: CallbackShortcuts(
        bindings: <ShortcutActivator, VoidCallback>{
          const SingleActivator(LogicalKeyboardKey.keyS, control: true):
              () => unawaited(_save()),
          const SingleActivator(LogicalKeyboardKey.keyS, meta: true):
              () => unawaited(_save()),
        },
        child: Focus(
          focusNode: _screenFocus,
          // The Host field takes focus itself where there is a keyboard.
          autofocus: !keyboard,
          child: Scaffold(
            appBar: AppBar(
              title: Text(
                widget.isEditing
                    ? context.l10n.hostEditTitleEdit
                    : context.l10n.hostEditTitleAdd,
              ),
              actions: [
                // Where a form's commit usually is, so keeping a change does
                // not mean scrolling a long form to its end. The buttons
                // there stay, for the choices that connect as well.
                IconButton(
                  tooltip: _saveLabel,
                  icon: const Icon(Icons.save_outlined),
                  onPressed: busy ? null : () => unawaited(_save()),
                ),
              ],
            ),
            body: SafeArea(
              child: AbsorbPointer(
                absorbing: busy,
                // A no-op on a phone (the constraint is already narrower than
                // 600dp); on a tablet or DeX window it keeps the form from
                // stretching edge to edge into unreadably long text fields.
                // At the top rather than centred: the form is only as tall as
                // its fields, and a taller window would float it mid-way.
                child: Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 600),
                    child: Form(
                      key: _formKey,
                      child: _buildFormFields(theme, busy, keyboard),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFormFields(ThemeData theme, bool busy, bool keyboard) {
    final l10n = context.l10n;
    // Every field built, not only those near the screen as a ListView would:
    // a field scrolled far out of view was then not in the Form at all, so
    // Save never validated it and there was nothing to scroll back to.
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
      child: ListBody(children: [
        TextFormField(
          controller: _labelController,
          decoration: InputDecoration(
            labelText: l10n.hostEditLabelLabel,
            hintText: l10n.hostEditLabelHint,
            prefixIcon: const Icon(Icons.label_outline),
          ),
          textInputAction: TextInputAction.next,
        ),
        const SizedBox(height: 16),
        _buildGroupField(),
        const SizedBox(height: 16),
        _buildColorField(theme),
        const SizedBox(height: 16),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              flex: 3,
              child: TextFormField(
                controller: _hostController,
                focusNode: _hostFocusNode,
                // The one field every host needs, so typing can start as the
                // form opens; see [build] for why only with a keyboard.
                autofocus: keyboard,
                decoration: InputDecoration(
                  labelText: l10n.hostEditHostLabel,
                  hintText: l10n.hostEditHostHint,
                  prefixIcon: const Icon(Icons.dns_outlined),
                ),
                keyboardType: TextInputType.url,
                autocorrect: false,
                enableSuggestions: false,
                textCapitalization: TextCapitalization.none,
                textInputAction: TextInputAction.next,
                validator: (value) =>
                    (value == null || value.trim().isEmpty)
                        ? l10n.hostFieldRequired
                        : null,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: TextFormField(
                controller: _portController,
                decoration: InputDecoration(labelText: l10n.hostEditPortLabel),
                keyboardType: TextInputType.number,
                inputFormatters: [
                  FilteringTextInputFormatter.digitsOnly,
                ],
                textInputAction: TextInputAction.next,
                validator: (value) {
                  final port = int.tryParse((value ?? '').trim());
                  if (port == null || port < 1 || port > 65535) {
                    return '1-65535';
                  }
                  return null;
                },
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        TextFormField(
          controller: _usernameController,
          decoration: InputDecoration(
            labelText: l10n.hostEditUsernameLabel,
            prefixIcon: const Icon(Icons.person_outline),
          ),
          autocorrect: false,
          enableSuggestions: false,
          textCapitalization: TextCapitalization.none,
          textInputAction: TextInputAction.next,
          validator: (value) => (value == null || value.trim().isEmpty)
              ? l10n.hostFieldRequired
              : null,
        ),
        const SizedBox(height: 16),
        _buildJumpHostField(),
        const SizedBox(height: 20),
        LayoutBuilder(builder: (context, constraints) {
          final methods = _offeredAuthMethods;
          // Three choices with icons do not fit a phone-width window; there
          // they go to labels alone, and anything still too wide (a large
          // text size) is scaled down rather than overflowing.
          final compact = methods.length > 2 && constraints.maxWidth < 440;
          return FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: SegmentedButton<SshAuthMethod>(
              showSelectedIcon: !compact,
              segments: [
                for (final method in methods)
                  ButtonSegment(
                    value: method,
                    icon: compact
                        ? null
                        : Icon(switch (method) {
                            SshAuthMethod.password => Icons.password,
                            SshAuthMethod.privateKey => Icons.key,
                            SshAuthMethod.agent => Icons.badge_outlined,
                          }),
                    label: Text(
                      compact && method == SshAuthMethod.agent
                          ? l10n.hostAuthAgentShort
                          : method.localizedLabel(l10n),
                    ),
                  ),
              ],
              selected: {_authMethod},
              onSelectionChanged: (selection) =>
                  setState(() => _authMethod = selection.first),
            ),
          );
        }),
        const SizedBox(height: 16),
        if (_loadingCredentials)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 24),
            child: Center(
              child: SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
          )
        else if (_authMethod == SshAuthMethod.password)
          TextFormField(
            controller: _passwordController,
            obscureText: _obscurePassword,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: l10n.hostPasswordLabel,
              prefixIcon: const Icon(Icons.lock_outline),
              suffixIcon: IconButton(
                icon: Icon(
                  _obscurePassword
                      ? Icons.visibility_outlined
                      : Icons.visibility_off_outlined,
                ),
                onPressed: () => setState(
                  () => _obscurePassword = !_obscurePassword,
                ),
              ),
            ),
            validator: (value) => (value == null || value.isEmpty)
                ? l10n.hostFieldRequired
                : null,
          )
        // Explicit rather than folded into the trailing `else`, which stays
        // the private-key branch: agent auth has no field to show, because
        // there is deliberately nothing about it to store.
        else if (_authMethod == SshAuthMethod.agent) ...[
          InlineHint(icon: Icons.info_outline, text: l10n.hostEditAgentHint),
          const SizedBox(height: 16),
          _buildCertificateField(),
        ] else ...[
          ImportKeyFileButton(
            deviceStorage: _deviceStorage,
            onImported: (fileName, content, keyType) =>
                setState(() => _keyController.text = content),
            onPassphraseNeeded: () =>
                FocusScope.of(context).requestFocus(_passphraseFocusNode),
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: _generatingKey ? null : _generateKey,
              icon: _generatingKey
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.vpn_key_outlined, size: 18),
              label: Text(
                _generatingKey
                    ? l10n.hostEditGeneratingKey
                    : l10n.hostEditGenerateKey,
              ),
            ),
          ),
          const SizedBox(height: 8),
          TextFormField(
            controller: _keyController,
            minLines: 5,
            maxLines: 10,
            autocorrect: false,
            enableSuggestions: false,
            style: const TextStyle(
              fontFamily: AppTheme.monoFontFamily,
              fontFamilyFallback: AppTheme.monoFontFamilyFallback,
              fontSize: 12,
            ),
            decoration: InputDecoration(
              labelText: l10n.hostPrivateKeyLabel,
              alignLabelWithHint: true,
              hintText: '-----BEGIN OPENSSH PRIVATE KEY-----\n...',
              helperText: l10n.hostPrivateKeyHelper,
              helperMaxLines: 3,
            ),
            validator: (value) {
              final text = (value ?? '').trim();
              if (text.isEmpty) return l10n.hostFieldRequired;
              if (!text.contains('BEGIN') || !text.contains('END')) {
                return l10n.hostPrivateKeyIncomplete;
              }
              return null;
            },
          ),
          const SizedBox(height: 12),
          TextFormField(
            controller: _passphraseController,
            focusNode: _passphraseFocusNode,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: l10n.hostPassphraseLabel,
              prefixIcon: const Icon(Icons.lock_outline),
              helperText: l10n.hostEditPassphraseHelper,
            ),
          ),
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: _installingKey ? null : _installPublicKey,
              icon: _installingKey
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.cloud_upload_outlined, size: 18),
              label: Text(
                _installingKey
                    ? l10n.hostEditInstallingKey
                    : l10n.hostEditInstallKey,
              ),
            ),
          ),
          const SizedBox(height: 16),
          _buildCertificateField(),
        ],
        const SizedBox(height: 20),
        TextFormField(
          controller: _startupCommandController,
          decoration: InputDecoration(
            labelText: l10n.hostEditStartupLabel,
            hintText: 'cd /var/www && ls',
            prefixIcon: const Icon(Icons.play_arrow_outlined),
            helperText: l10n.hostEditStartupHelper,
            helperMaxLines: 3,
          ),
          autocorrect: false,
          enableSuggestions: false,
          textInputAction: TextInputAction.done,
          // The last field a line of text goes in, so Enter here is the
          // form's own submit, the same Save as Ctrl+S and the app bar's.
          onFieldSubmitted: (_) => unawaited(_save()),
          style: const TextStyle(
            fontFamily: AppTheme.monoFontFamily,
            fontFamilyFallback: AppTheme.monoFontFamilyFallback,
            fontSize: 13,
          ),
        ),
        const SizedBox(height: 8),
        HostAdvancedSection(
          options: _advanced,
          onChanged: (value) => setState(() => _advanced = value),
        ),
        if (widget.aiBridgeAvailable)
          HostAiControls(
            edit: _aiEdit,
            onChanged: () => setState(() {}),
            loadStored: widget.host == null && _savedHostId == null
                ? null
                : () => widget.hostStore.get(widget.host?.id ?? _savedHostId!),
          ),
        const SizedBox(height: 12),
        InlineHint(icon: Icons.shield_outlined, text: l10n.hostEditStorageHint),
        if (_credentialNotice != null) ...[
          const SizedBox(height: 12),
          InlineHint(icon: Icons.info_outline, text: _credentialNotice!),
        ],
        if (_error != null) ...[
          const SizedBox(height: 16),
          ErrorBanner(message: _error!, details: _errorDetails),
        ],
        const SizedBox(height: 24),
        // Two equal-weight buttons side by side, and a quiet third below.
        // Saving is what this screen is for, so it is never the one folded
        // away into a menu — "Save & connect" leads only because it saves
        // too and is the commoner intent.
        _buildSaveButtons(busy),
        const SizedBox(height: 8),
        Center(
          child: TextButton.icon(
            onPressed: busy ? null : _connectWithoutSaving,
            icon: const Icon(Icons.terminal, size: 18),
            label: Text(l10n.hostEditConnectWithoutSaving),
          ),
        ),
      ]),
    );
  }

  /// The two save buttons, side by side — or one above the other when
  /// either label would not sit in its half of the row in two lines with
  /// whole words. In German or Russian on a narrow phone, with large text
  /// especially, a button otherwise breaks "verbinden" into "verbinde" and
  /// "n", or stacks "Speichern", "&" and "verbinden" three lines tall.
  Widget _buildSaveButtons(bool busy) {
    final l10n = context.l10n;
    final connectLabel = l10n.hostEditSaveAndConnect;
    final saveLabel = _saveLabel;
    final saveAndConnect = FilledButton.icon(
      onPressed: busy ? null : _saveAndConnect,
      icon: _saving || _connecting
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.play_arrow),
      label: Text(connectLabel),
    );
    final save = FilledButton.tonalIcon(
      onPressed: busy ? null : _save,
      icon: const Icon(Icons.save_outlined),
      label: Text(saveLabel),
    );
    return LayoutBuilder(builder: (context, constraints) {
      // Half the row less the gap, less what the icon, the space after it
      // and the button's own padding take (40 + 18 + 8), with a little
      // over for the ink.
      final labelWidth = (constraints.maxWidth - 12) / 2 - 72;
      final style = Theme.of(context).textTheme.labelLarge;
      final scaler = MediaQuery.textScalerOf(context);
      final direction = Directionality.of(context);
      bool fits(String label) {
        TextPainter painterFor(String text) => TextPainter(
              text: TextSpan(text: text, style: style),
              textDirection: direction,
              textScaler: scaler,
            );
        for (final word in label.split(RegExp(r'\s+'))) {
          final painter = painterFor(word)..layout();
          final width = painter.width;
          painter.dispose();
          if (width > labelWidth) return false;
        }
        final painter = painterFor(label)..layout(maxWidth: labelWidth);
        final lines = painter.computeLineMetrics().length;
        painter.dispose();
        return lines <= 2;
      }

      if (fits(connectLabel) && fits(saveLabel)) {
        return Row(
          children: [
            Expanded(child: saveAndConnect),
            const SizedBox(width: 12),
            Expanded(child: save),
          ],
        );
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [saveAndConnect, const SizedBox(height: 8), save],
      );
    });
  }
}

/// One tappable dot in the colour-tag row, including the leading "no
/// colour" option ([colorLabel] null).
class _ColorOption extends StatelessWidget {
  const _ColorOption({
    required this.colorLabel,
    required this.selected,
    required this.onTap,
  });

  final HostColorLabel? colorLabel;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: colorLabel?.localizedLabel(context.l10n) ?? context.l10n.hostColorNone,
      child: InkWell(
        onTap: onTap,
        customBorder: const CircleBorder(),
        child: Padding(
          padding: const EdgeInsets.all(4),
          child: HostColorDot(
            colorLabel: colorLabel,
            size: 22,
            selected: selected,
          ),
        ),
      ),
    );
  }
}

/// The "New group" prompt, as a widget that owns its own controller.
///
/// The controller cannot be created by the caller and disposed from
/// `showDialog(...).whenComplete(...)`: that future completes the moment the
/// route is popped, while the dialog is still on screen animating out and its
/// `TextField` is still reading the controller — which threw "A
/// TextEditingController was used after being disposed" and took the whole
/// screen down with it. Owning the controller here ties its life to the
/// dialog's own element instead of to the route's future.
class _NewGroupDialog extends StatefulWidget {
  const _NewGroupDialog();

  @override
  State<_NewGroupDialog> createState() => _NewGroupDialogState();
}

class _NewGroupDialogState extends State<_NewGroupDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit(String value) {
    final trimmed = value.trim();
    if (trimmed.isNotEmpty) Navigator.of(context).pop(trimmed);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return AlertDialog(
      title: Text(l10n.hostGroupNewTitle),
      content: TextField(
        controller: _controller,
        autofocus: true,
        textCapitalization: TextCapitalization.words,
        decoration: InputDecoration(labelText: l10n.hostGroupNameLabel),
        onSubmitted: _submit,
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
        ),
        FilledButton(
          onPressed: () => _submit(_controller.text),
          child: Text(l10n.hostGroupCreate),
        ),
      ],
    );
  }
}
