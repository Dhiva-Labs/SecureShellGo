import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:intl/intl.dart';

import '../l10n/l10n.dart';
import '../models/app_settings.dart';
import '../models/host.dart';
import '../services/host_grouping.dart';
import '../services/input_profile.dart';
import '../services/layout_breakpoints.dart';
import 'host_color_dot.dart';

/// The callbacks every presentation variant below needs. One bundle instead
/// of five loose parameters on every section builder — `host_list_screen.dart`
/// still owns what each of these actually does (persisting a collapsed set,
/// pushing the edit screen, opening the bottom sheet); this file only ever
/// calls them.
class HostListActions {
  const HostListActions({
    required this.onToggleSection,
    required this.onRenameGroup,
    required this.onDeleteGroup,
    required this.onConnect,
    required this.onHostMenu,
    this.onHostContextMenu,
    this.onToggleSelect,
    this.onSelectAllInGroup,
    this.onRunCommandInGroup,
    this.onConnectAllInGroup,
    this.onPushFilesToGroup,
  });

  final void Function(HostSection section) onToggleSection;
  final void Function(String group) onRenameGroup;
  final void Function(String group) onDeleteGroup;
  final void Function(Host host) onConnect;
  final void Function(Host host) onHostMenu;

  /// The host's actions as a menu anchored to [anchor], in global
  /// coordinates, rather than the sheet a long-press opens: where a
  /// right-click landed (a rect of no size), or the ⋮ button itself when a
  /// mouse clicked it. Null falls back to [onHostMenu].
  final void Function(Host host, Rect anchor)? onHostContextMenu;

  /// Flips one host's checked state while selection mode is on. Null (the
  /// default) is what every existing caller gets, and is indistinguishable
  /// from "selection mode is off" as far as this file's widgets are
  /// concerned — see [HostListPresentation.buildSectionSlivers]'s
  /// `selectionMode` parameter, which is the actual gate.
  final void Function(Host host)? onToggleSelect;

  /// The group header's own checkbox: select (or clear) every host in that
  /// section at once.
  final void Function(HostSection section)? onSelectAllInGroup;

  /// "Run command on group…" in a named group's menu. Null leaves it out.
  final void Function(HostSection section)? onRunCommandInGroup;

  /// "Connect all" in a named group's menu. Null leaves it out.
  final void Function(HostSection section)? onConnectAllInGroup;

  /// "Push files…" in a named group's menu. Null leaves it out.
  final void Function(HostSection section)? onPushFilesToGroup;
}

/// Chooses and builds the saved-hosts list's per-section slivers.
///
/// A phone-width (or split-screen-narrow) window always gets the plain
/// one-column list regardless of [UiStyle] — see [_listSection]'s doc. Only a
/// desktop-width window (`WindowSizeClass.isAtLeastMedium`, the same gate
/// `session_screen.dart` uses for its own desktop-only split view) picks a
/// structural idiom by style: aurora keeps today's grouped-headers-plus-
/// responsive-grid look exactly, and aws/gcp/azure each get their own console-
/// inspired layout. `host_list_screen.dart` hands this already-built
/// [HostSection] list and a callback bundle; nothing here reaches back into
/// stores or navigation.
class HostListPresentation {
  const HostListPresentation._();

  static List<Widget> buildSectionSlivers({
    required List<HostSection> sections,
    required UiStyle style,
    required double width,
    required bool searching,
    required bool Function(HostSection section) isCollapsed,
    required String? connectingHostId,
    required HostListActions actions,
    /// Whether the list is showing checkboxes instead of connect-on-tap.
    /// False everywhere except while a fleet push is being set up — see
    /// `host_list_screen.dart`. Every existing caller leaves this at the
    /// default, which renders identically to before this parameter existed.
    bool selectionMode = false,
    Set<String> selectedHostIds = const <String>{},
    /// Hosts with a live session: their avatar carries a small dot.
    Set<String> liveHostIds = const <String>{},
    /// The text scale in force, so a grid cell grows with the text in it
    /// instead of clipping it. 1.0 is the system default.
    double textScale = 1.0,
  }) {
    final slivers = _buildSlivers(
      sections: sections,
      style: style,
      width: width,
      searching: searching,
      isCollapsed: isCollapsed,
      connectingHostId: connectingHostId,
      actions: actions,
      selectionMode: selectionMode,
      selectedHostIds: selectedHostIds,
      textScale: textScale,
    );
    if (liveHostIds.isEmpty) return slivers;
    return [for (final sliver in slivers) _LiveHosts(ids: liveHostIds, child: sliver)];
  }

  static List<Widget> _buildSlivers({
    required List<HostSection> sections,
    required UiStyle style,
    required double width,
    required bool searching,
    required bool Function(HostSection section) isCollapsed,
    required String? connectingHostId,
    required HostListActions actions,
    required bool selectionMode,
    required Set<String> selectedHostIds,
    required double textScale,
  }) {
    final windowClass = WindowSizeClass.forWidth(width);

    if (!windowClass.isAtLeastMedium) {
      return [
        for (final section in sections)
          _listSection(
            section: section,
            collapsed: isCollapsed(section),
            dense: false,
            searching: searching,
            connectingHostId: connectingHostId,
            actions: actions,
            selectionMode: selectionMode,
            selectedHostIds: selectedHostIds,
          ),
      ];
    }

    return switch (style) {
      // From medium width up, not only expanded: a tablet held upright is
      // 600-840dp, and a one-column list there is a strip of rows each
      // wider than a phone with nothing beside them.
      UiStyle.aurora => [
          for (final section in sections)
            _gridSection(
              section: section,
              collapsed: isCollapsed(section),
              searching: searching,
              connectingHostId: connectingHostId,
              actions: actions,
              selectionMode: selectionMode,
              selectedHostIds: selectedHostIds,
              textScale: textScale,
            ),
        ],
      UiStyle.aws => [
          for (final section in sections)
            _awsSection(
              section: section,
              collapsed: isCollapsed(section),
              searching: searching,
              connectingHostId: connectingHostId,
              actions: actions,
              selectionMode: selectionMode,
              selectedHostIds: selectedHostIds,
            ),
        ],
      UiStyle.gcp => [
          for (final section in sections)
            _gcpSection(
              section: section,
              collapsed: isCollapsed(section),
              searching: searching,
              connectingHostId: connectingHostId,
              actions: actions,
              selectionMode: selectionMode,
              selectedHostIds: selectedHostIds,
            ),
        ],
      UiStyle.azure => [
          for (final section in sections)
            _listSection(
              section: section,
              collapsed: isCollapsed(section),
              dense: true,
              searching: searching,
              connectingHostId: connectingHostId,
              actions: actions,
              headerVariant: _HeaderVariant.azure,
              selectionMode: selectionMode,
              selectedHostIds: selectedHostIds,
            ),
        ],
    };
  }
}

/// One collapsible group: its header sliver, then (unless collapsed) its
/// body sliver — the shape every variant below shares, so a bottom margin can
/// sit on the pair without a separate sliver-padding entry per section
/// leaking into `CustomScrollView.slivers`. Lifted from the pre-wave-2
/// `_buildSection` unchanged.
Widget _sectionSliver({
  required Widget header,
  required bool collapsed,
  required Widget Function() body,
}) {
  return SliverPadding(
    padding: const EdgeInsets.only(bottom: 6),
    sliver: SliverMainAxisGroup(
      slivers: [
        SliverToBoxAdapter(child: header),
        if (!collapsed) body(),
      ],
    ),
  );
}

/// Which per-style chrome [_StyledGroupHeader] renders. Not the same axis as
/// [UiStyle] — [_listSection] is reused by mobile (always [aurora]), aurora's
/// own desktop list mode, and azure's desktop list (the one place a list
/// section wants non-aurora chrome) — so it takes its own small enum instead
/// of a full [UiStyle] switch.
enum _HeaderVariant { aurora, aws, gcp, azure }

// ---------------------------------------------------------------------------
// Aurora + mobile: today's grouped header, either a one-column list (any
// style on a phone) or, for aurora from medium width up, a card grid. Ported from
// `host_list_screen.dart`'s pre-wave-2 `_buildSection`/`_GroupHeader`/
// `_buildListSliver`/`_buildGridSliver`/`_HostCard` byte-for-byte in
// substance — only split into reusable pieces and renamed to avoid clashing
// with the screen's own remaining private types.
// ---------------------------------------------------------------------------

/// The plain one-column list: azure's desktop idiom, and — regardless of
/// [UiStyle] — the only thing a phone or a narrow split-
/// screen window ever renders. A phone has no room for a table's columns or
/// a card grid, and the point of wave 2's variants is structural, not
/// colour, which mobile already gets from [AppTheme.themeFor] without any of
/// this. [dense] is azure's one accommodation: its rows are its own
/// [_HeaderVariant.azure], slightly tighter than aurora's, but still this
/// same list, not a bespoke row type.
Widget _listSection({
  required HostSection section,
  required bool collapsed,
  required bool dense,
  required bool searching,
  required String? connectingHostId,
  required HostListActions actions,
  _HeaderVariant headerVariant = _HeaderVariant.aurora,
  bool selectionMode = false,
  Set<String> selectedHostIds = const <String>{},
}) {
  return _sectionSliver(
    header: _StyledGroupHeader(
      section: section,
      collapsed: collapsed,
      variant: headerVariant,
      onToggle: searching ? null : () => actions.onToggleSection(section),
      actions: actions,
      selectionMode: selectionMode,
      selectedHostIds: selectedHostIds,
      onSelectAll: actions.onSelectAllInGroup,
    ),
    collapsed: collapsed,
    body: () => SliverList.separated(
      itemCount: section.hosts.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (context, index) {
        final host = section.hosts[index];
        final selected = selectedHostIds.contains(host.id);
        return _ListHostRow(
          host: host,
          connecting: connectingHostId == host.id,
          dense: dense,
          selectionMode: selectionMode,
          selected: selected,
          onTap: selectionMode
              ? () => actions.onToggleSelect?.call(host)
              : () => actions.onConnect(host),
          onMore: () => actions.onHostMenu(host),
          onMoreAt: _contextMenu(actions, host),
        );
      },
    ),
  );
}

/// Aurora's grid, from medium width up.
///
/// Cards are capped at [_auroraCardMaxWidth] wide, so the column count
/// follows the window — two on a tablet, three at 1366, four or five at
/// 1920 — rather than two very wide cards at any size. Each cell is as tall
/// as [_AuroraHostCard]'s content at the current text scale: a fixed 104
/// left half of every card empty at normal text and would clip it at large.
Widget _gridSection({
  required HostSection section,
  required bool collapsed,
  required bool searching,
  required String? connectingHostId,
  required HostListActions actions,
  bool selectionMode = false,
  Set<String> selectedHostIds = const <String>{},
  double textScale = 1.0,
}) {
  return _sectionSliver(
    header: _StyledGroupHeader(
      section: section,
      collapsed: collapsed,
      variant: _HeaderVariant.aurora,
      onToggle: searching ? null : () => actions.onToggleSection(section),
      actions: actions,
      selectionMode: selectionMode,
      selectedHostIds: selectedHostIds,
      onSelectAll: actions.onSelectAllInGroup,
    ),
    collapsed: collapsed,
    body: () => SliverPadding(
      padding: const EdgeInsets.all(12),
      sliver: SliverGrid(
        gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
          maxCrossAxisExtent: _auroraCardMaxWidth,
          mainAxisSpacing: 12,
          crossAxisSpacing: 12,
          mainAxisExtent: _auroraCardHeight(textScale),
        ),
        delegate: SliverChildBuilderDelegate(
          (context, index) {
            final host = section.hosts[index];
            final selected = selectedHostIds.contains(host.id);
            return _AuroraHostCard(
              host: host,
              connecting: connectingHostId == host.id,
              selectionMode: selectionMode,
              selected: selected,
              onTap: selectionMode
                  ? () => actions.onToggleSelect?.call(host)
                  : () => actions.onConnect(host),
              onMore: () => actions.onHostMenu(host),
              onMoreAt: _contextMenu(actions, host),
            );
          },
          childCount: section.hosts.length,
        ),
      ),
    ),
  );
}

const double _auroraCardMaxWidth = 440;

/// [target] with break opportunities after `@`, `.` and `:`.
///
/// `user@host.example.com` is one word to the line breaker, so a narrow row
/// broke it wherever it ran out of room — `admin@nas.loca` then a lone `l`.
/// Zero-width spaces after the separators let it wrap as `admin@` and
/// `nas.local` instead. Display only: nothing copies or parses this string.
String _breakableTarget(String target) =>
    target.replaceAllMapped(RegExp(r'[@.:]'), (m) => '${m[0]}\u200B');

/// [_AuroraHostCard]'s height: 12 + 12 of padding and a little slack, plus
/// its three lines of text (name, target, last connected, with their gaps),
/// which scale with the text and the padding does not.
double _auroraCardHeight(double textScale) =>
    28 + 58 * textScale.clamp(1.0, 3.0);

// ---------------------------------------------------------------------------
// AWS-inspired: a dense, single-line-per-host table with aligned columns —
// the resource-list feel of that console.
// ---------------------------------------------------------------------------

Widget _awsSection({
  required HostSection section,
  required bool collapsed,
  required bool searching,
  required String? connectingHostId,
  required HostListActions actions,
  bool selectionMode = false,
  Set<String> selectedHostIds = const <String>{},
}) {
  return _sectionSliver(
    header: _StyledGroupHeader(
      section: section,
      collapsed: collapsed,
      variant: _HeaderVariant.aws,
      onToggle: searching ? null : () => actions.onToggleSection(section),
      actions: actions,
      selectionMode: selectionMode,
      selectedHostIds: selectedHostIds,
      onSelectAll: actions.onSelectAllInGroup,
    ),
    collapsed: collapsed,
    body: () => SliverList.separated(
      itemCount: section.hosts.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (context, index) {
        final host = section.hosts[index];
        final selected = selectedHostIds.contains(host.id);
        return _AwsHostRow(
          host: host,
          connecting: connectingHostId == host.id,
          selectionMode: selectionMode,
          selected: selected,
          onTap: selectionMode
              ? () => actions.onToggleSelect?.call(host)
              : () => actions.onConnect(host),
          onMore: () => actions.onHostMenu(host),
          onMoreAt: _contextMenu(actions, host),
        );
      },
    ),
  );
}

/// One table-style row: name, target and last-connected in fixed-flex
/// columns on a single line, so a group reads like a resource list rather
/// than a stack of cards.
class _AwsHostRow extends StatelessWidget {
  const _AwsHostRow({
    required this.host,
    required this.connecting,
    required this.onTap,
    required this.onMore,
    this.onMoreAt,
    this.selectionMode = false,
    this.selected = false,
  });

  final Host host;
  final bool connecting;
  final VoidCallback onTap;
  final VoidCallback onMore;

  /// The menu, anchored where a right-click landed or to the ⋮ button a
  /// mouse clicked. See [HostListActions.onHostContextMenu].
  final void Function(Rect anchor)? onMoreAt;
  final bool selectionMode;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final textStyle = TextStyle(fontSize: 13, color: scheme.onSurface);
    final mutedStyle = theme.textTheme.bodySmall?.copyWith(
      fontFamily: 'monospace',
      color: scheme.onSurfaceVariant,
    );
    final slot =
        InputProfile.of(context).touch ? kMinInteractiveDimension : 28.0;

    return Material(
      color: Colors.transparent,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onSecondaryTapUp: connecting || selectionMode
            ? null
            : (details) => _secondary(onMore, onMoreAt, details),
        child: InkWell(
          onTap: connecting ? null : onTap,
          onLongPress: connecting || selectionMode ? null : onMore,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            child: Row(
              children: [
                if (selectionMode)
                  Checkbox(
                    value: selected,
                    onChanged: (_) => onTap(),
                  )
                else
                  SizedBox(
                    width: 18,
                    child: host.colorLabel == null
                        ? null
                        : HostColorDot(colorLabel: host.colorLabel, size: 8),
                  ),
                Icon(
                  host.authMethod == SshAuthMethod.password
                      ? Icons.password
                      : Icons.key,
                  size: 14,
                  color: scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 3,
                  child: Text(
                    host.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textStyle.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 3,
                  child: Text(
                    host.target,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: mutedStyle,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 2,
                  child: Text(
                    host.lastConnectedAt == null
                        ? '—'
                        : _formatLastConnected(context, host.lastConnectedAt!),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: mutedStyle,
                  ),
                ),
                // One slot for the button, the spinner and the blank alike,
                // so the columns line up down the table whichever a row has.
                // 28 with a mouse is the console's density. On touch it is
                // the 48 a finger needs: a fixed box clips the button's hit
                // area to its own size, whatever padding the theme adds.
                SizedBox(
                  width: slot,
                  height: slot,
                  child: selectionMode
                      ? null
                      : connecting
                          ? Padding(
                              padding: EdgeInsets.all((slot - 18) / 2),
                              child: const CircularProgressIndicator(
                                strokeWidth: 2,
                              ),
                            )
                          : _HostMoreButton(
                              onMore: onMore,
                              onMoreAt: onMoreAt,
                              iconSize: 17,
                              flush: true,
                            ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// GCP-inspired: an airy card grid — larger cards, generous padding, the
// theme's own soft shadow (see `theme.dart`'s `_gcpLight`/`_gcpDark`
// `cardElevation: 2`), light section titles with room to breathe above them.
// ---------------------------------------------------------------------------

Widget _gcpSection({
  required HostSection section,
  required bool collapsed,
  required bool searching,
  required String? connectingHostId,
  required HostListActions actions,
  bool selectionMode = false,
  Set<String> selectedHostIds = const <String>{},
}) {
  return _sectionSliver(
    header: _StyledGroupHeader(
      section: section,
      collapsed: collapsed,
      variant: _HeaderVariant.gcp,
      onToggle: searching ? null : () => actions.onToggleSection(section),
      actions: actions,
      selectionMode: selectionMode,
      selectedHostIds: selectedHostIds,
      onSelectAll: actions.onSelectAllInGroup,
    ),
    collapsed: collapsed,
    body: () => SliverPadding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
      sliver: SliverGrid(
        // Max-extent (not a fixed count) so the grid answers a wider window
        // with more columns on its own, the way aurora's grid only ever
        // answers with a fixed 2 — gcp's whole idiom is "give the cards room",
        // so a card should not have to shrink to fit a rigid column count.
        gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
          maxCrossAxisExtent: 380,
          mainAxisExtent: 144,
          mainAxisSpacing: 16,
          crossAxisSpacing: 16,
        ),
        delegate: SliverChildBuilderDelegate(
          (context, index) {
            final host = section.hosts[index];
            final selected = selectedHostIds.contains(host.id);
            return _GcpHostCard(
              host: host,
              connecting: connectingHostId == host.id,
              selectionMode: selectionMode,
              selected: selected,
              onTap: selectionMode
                  ? () => actions.onToggleSelect?.call(host)
                  : () => actions.onConnect(host),
              onMore: () => actions.onHostMenu(host),
              onMoreAt: _contextMenu(actions, host),
            );
          },
          childCount: section.hosts.length,
        ),
      ),
    ),
  );
}

/// A roomier take on aurora's `_HostCard`: more padding, a bigger avatar, the
/// theme's own elevated `CardThemeData` doing the soft-shadow work.
class _GcpHostCard extends StatelessWidget {
  const _GcpHostCard({
    required this.host,
    required this.connecting,
    required this.onTap,
    required this.onMore,
    this.onMoreAt,
    this.selectionMode = false,
    this.selected = false,
  });

  final Host host;
  final bool connecting;
  final VoidCallback onTap;
  final VoidCallback onMore;

  /// The menu, anchored where a right-click landed or to the ⋮ button a
  /// mouse clicked. See [HostListActions.onHostContextMenu].
  final void Function(Rect anchor)? onMoreAt;
  final bool selectionMode;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onSecondaryTapUp: connecting || selectionMode
          ? null
          : (details) => _secondary(onMore, onMoreAt, details),
      child: Card(
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: connecting ? null : onTap,
          onLongPress: connecting || selectionMode ? null : onMore,
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                selectionMode
                    ? Checkbox(value: selected, onChanged: (_) => onTap())
                    : _hostAvatar(context, host, radius: 22),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        host.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 15,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        host.target,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium,
                      ),
                      if (host.lastConnectedAt != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: Text(
                            _formatLastConnected(
                              context,
                              host.lastConnectedAt!,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                if (selectionMode)
                  const SizedBox.shrink()
                else if (connecting)
                  const Padding(
                    padding: EdgeInsets.all(8),
                    child: SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                else
                  _HostMoreButton(
                    onMore: onMore,
                    onMoreAt: onMoreAt,
                    iconSize: 20,
                    compact: true,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Shared header chrome — background/stripe/padding/text vary by
// [_HeaderVariant], everything else (chevron, count, group menu) is
// identical, so all four idioms stay behaviourally in lock-step.
// ---------------------------------------------------------------------------

class _StyledGroupHeader extends StatelessWidget {
  const _StyledGroupHeader({
    required this.section,
    required this.collapsed,
    required this.variant,
    required this.onToggle,
    required this.actions,
    this.selectionMode = false,
    this.selectedHostIds = const <String>{},
    this.onSelectAll,
  });

  final HostSection section;
  final bool collapsed;
  final _HeaderVariant variant;
  final VoidCallback? onToggle;

  /// Where the group menu's entries come from; see [_GroupOverflowMenu].
  final HostListActions actions;

  /// While true, [onSelectAll] is offered as a tristate checkbox in place of
  /// the collapse chevron's usual neighbour — checked when every host in
  /// this section is selected, indeterminate when only some are, and
  /// unchecked when none are.
  final bool selectionMode;
  final Set<String> selectedHostIds;
  final void Function(HostSection section)? onSelectAll;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final rawName = section.group ?? context.l10n.hostListUngrouped;
    final count = section.hosts.length;

    final EdgeInsets padding;
    final Color? background;
    final Color? leftAccent;
    final TextStyle? titleStyle;
    final double chevronSize;
    final String name;

    switch (variant) {
      case _HeaderVariant.aurora:
        padding = const EdgeInsets.fromLTRB(8, 8, 4, 8);
        background = scheme.surfaceContainerHighest.withValues(alpha: 0.4);
        leftAccent = null;
        chevronSize = 20;
        titleStyle =
            theme.textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w700);
        name = rawName;
      case _HeaderVariant.aws:
        // A tight bar with an all-caps label — the resource-list category
        // header feel that idiom's row density (`_AwsHostRow`) carries on.
        padding = const EdgeInsets.fromLTRB(10, 6, 4, 6);
        background = scheme.surfaceContainerHigh;
        leftAccent = null;
        chevronSize = 16;
        titleStyle = theme.textTheme.labelSmall?.copyWith(
          fontWeight: FontWeight.w700,
          letterSpacing: 0.8,
          color: scheme.onSurface,
        );
        name = rawName.toUpperCase();
      case _HeaderVariant.gcp:
        // No background band at all — "light section title", room above it
        // rather than a bar to set it apart.
        padding = const EdgeInsets.fromLTRB(4, 26, 4, 10);
        background = null;
        leftAccent = null;
        chevronSize = 20;
        titleStyle =
            theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600);
        name = rawName;
      case _HeaderVariant.azure:
        padding = const EdgeInsets.fromLTRB(0, 10, 8, 10);
        background = null;
        leftAccent = scheme.primary;
        chevronSize = 18;
        titleStyle =
            theme.textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600);
        name = rawName;
    }

    final selectedCount =
        section.hosts.where((h) => selectedHostIds.contains(h.id)).length;

    final row = Row(
      children: [
        if (leftAccent != null) ...[
          Container(
            key: const ValueKey('groupHeaderAccentStripe'),
            width: 3,
            height: 18,
            color: leftAccent,
          ),
          const SizedBox(width: 10),
        ],
        if (selectionMode)
          SizedBox(
            width: 32,
            height: 32,
            child: Checkbox(
              value: selectedCount == 0
                  ? false
                  : selectedCount == section.hosts.length
                      ? true
                      : null, // indeterminate: some, not all, selected
              tristate: true,
              onChanged: (_) => onSelectAll?.call(section),
            ),
          )
        else
          Icon(
            collapsed ? Icons.chevron_right : Icons.expand_more,
            size: chevronSize,
            color: scheme.onSurfaceVariant,
          ),
        const SizedBox(width: 4),
        Expanded(
          child: Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: titleStyle,
          ),
        ),
        Text(
          '$count',
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
        _GroupOverflowMenu(section: section, actions: actions),
      ],
    );

    final content = Padding(padding: padding, child: row);

    return Material(
      color: background ?? Colors.transparent,
      child: InkWell(onTap: onToggle, child: content),
    );
  }
}

/// A named group's overflow menu — identical across every variant, never
/// shown for Ungrouped, which has no name to act on. A fixed-width blank
/// there instead, so the count column stays aligned whether or not a given
/// section has the menu.
class _GroupOverflowMenu extends StatelessWidget {
  const _GroupOverflowMenu({required this.section, required this.actions});

  final HostSection section;
  final HostListActions actions;

  @override
  Widget build(BuildContext context) {
    final group = section.group;
    if (group == null) return const SizedBox(width: 40);
    final l10n = context.l10n;
    final connectAll = actions.onConnectAllInGroup;
    final runCommand = actions.onRunCommandInGroup;
    final pushFiles = actions.onPushFilesToGroup;
    return PopupMenuButton<_GroupMenuAction>(
      tooltip: l10n.hostListGroupActions,
      icon: const Icon(Icons.more_vert, size: 20),
      onSelected: (action) => switch (action) {
        _GroupMenuAction.connectAll => connectAll?.call(section),
        _GroupMenuAction.run => runCommand?.call(section),
        _GroupMenuAction.push => pushFiles?.call(section),
        _GroupMenuAction.rename => actions.onRenameGroup(group),
        _GroupMenuAction.delete => actions.onDeleteGroup(group),
      },
      itemBuilder: (context) => [
        if (connectAll != null)
          PopupMenuItem(
            value: _GroupMenuAction.connectAll,
            child: Text(l10n.hostListConnectAll),
          ),
        if (runCommand != null)
          PopupMenuItem(
            value: _GroupMenuAction.run,
            child: Text(l10n.hostListRunCommandOnGroup),
          ),
        if (pushFiles != null)
          PopupMenuItem(
            value: _GroupMenuAction.push,
            child: Text(l10n.hostListPushFilesToGroup),
          ),
        PopupMenuItem(
          value: _GroupMenuAction.rename,
          child: Text(l10n.hostGroupRename),
        ),
        PopupMenuItem(
          value: _GroupMenuAction.delete,
          child: Text(l10n.hostListDeleteGroup),
        ),
      ],
    );
  }
}

enum _GroupMenuAction { connectAll, run, push, rename, delete }

// ---------------------------------------------------------------------------
// Row/card widgets shared or nearly-shared across variants.
// ---------------------------------------------------------------------------

/// The plain list row aurora (compact/medium), mobile and azure all use.
/// [dense] only tightens the vertical padding — azure's "medium-density"
/// ask — everything else about the row is identical, including the actions
/// it exposes.
class _ListHostRow extends StatelessWidget {
  const _ListHostRow({
    required this.host,
    required this.connecting,
    required this.dense,
    required this.onTap,
    required this.onMore,
    this.onMoreAt,
    this.selectionMode = false,
    this.selected = false,
  });

  final Host host;
  final bool connecting;
  final bool dense;
  final VoidCallback onTap;
  final VoidCallback onMore;

  /// The menu, anchored where a right-click landed or to the ⋮ button a
  /// mouse clicked. See [HostListActions.onHostContextMenu].
  final void Function(Rect anchor)? onMoreAt;
  final bool selectionMode;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    // ListTile has no onSecondaryTap of its own, so wrap it: right-click
    // opens the host's actions as a menu at the pointer, where long-press
    // opens them as a sheet. Behind the tile so the ink and hover effects
    // still come from the tile itself, not a bare GestureDetector — same
    // pattern as file_browser_pane.dart's _EntryTile.
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onSecondaryTapUp: connecting || selectionMode
          ? null
          : (details) => _secondary(onMore, onMoreAt, details),
      child: ListTile(
        contentPadding: EdgeInsets.symmetric(
          horizontal: 16,
          vertical: dense ? 6 : 10,
        ),
        leading: selectionMode
            ? Checkbox(value: selected, onChanged: (_) => onTap())
            : _hostAvatar(context, host, radius: 22),
        title: Text(
          host.displayName,
          style: Theme.of(context).textTheme.titleSmall,
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 2),
            Text(
              _breakableTarget(host.target),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            if (host.lastConnectedAt != null)
              Text(
                context.l10n.hostListLastConnected(
                  _formatLastConnected(context, host.lastConnectedAt!),
                ),
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
          ],
        ),
        trailing: selectionMode
            ? null
            : connecting
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : _HostMoreButton(onMore: onMore, onMoreAt: onMoreAt),
        onTap: connecting ? null : onTap,
        onLongPress: connecting || selectionMode ? null : onMore,
      ),
    );
  }
}

/// Aurora's expanded-width grid card. Byte-for-byte the pre-wave-2
/// `_HostCard`.
class _AuroraHostCard extends StatelessWidget {
  const _AuroraHostCard({
    required this.host,
    required this.connecting,
    required this.onTap,
    required this.onMore,
    this.onMoreAt,
    this.selectionMode = false,
    this.selected = false,
  });

  final Host host;
  final bool connecting;
  final VoidCallback onTap;
  final VoidCallback onMore;

  /// The menu, anchored where a right-click landed or to the ⋮ button a
  /// mouse clicked. See [HostListActions.onHostContextMenu].
  final void Function(Rect anchor)? onMoreAt;
  final bool selectionMode;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onSecondaryTapUp: connecting || selectionMode
          ? null
          : (details) => _secondary(onMore, onMoreAt, details),
      child: Card(
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: connecting ? null : onTap,
          onLongPress: connecting || selectionMode ? null : onMore,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                selectionMode
                    ? Checkbox(value: selected, onChanged: (_) => onTap())
                    : _hostAvatar(context, host, radius: 18),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        host.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        host.target,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall,
                      ),
                      if (host.lastConnectedAt != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            _formatLastConnected(
                              context,
                              host.lastConnectedAt!,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                if (selectionMode)
                  const SizedBox.shrink()
                else if (connecting)
                  const Padding(
                    padding: EdgeInsets.all(8),
                    child: SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                else
                  _HostMoreButton(
                    onMore: onMore,
                    onMoreAt: onMoreAt,
                    iconSize: 20,
                    compact: true,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Which hosts have a live session, for the dot on their avatar, without
/// threading a set through every row and card builder.
class _LiveHosts extends InheritedWidget {
  const _LiveHosts({required this.ids, required super.child});

  final Set<String> ids;

  static bool contains(BuildContext context, String id) =>
      context.dependOnInheritedWidgetOfExactType<_LiveHosts>()?.ids.contains(id) ??
      false;

  @override
  bool updateShouldNotify(_LiveHosts old) => !identical(ids, old.ids) &&
      (ids.length != old.ids.length || !ids.containsAll(old.ids));
}

/// The leading avatar for a list row or card: the host's initial, plus a
/// small badge in the corner for [Host.colorLabel] when it has one, and a dot
/// while a session to it is live.
Widget _hostAvatar(
  BuildContext context,
  Host host, {
  required double radius,
}) {
  final theme = Theme.of(context);
  final scheme = theme.colorScheme;
  final name = host.displayName.trim();
  final avatar = CircleAvatar(
    radius: radius,
    backgroundColor: scheme.secondaryContainer,
    foregroundColor: scheme.onSecondaryContainer,
    child: ExcludeSemantics(
      child: Text(
        name.isEmpty ? '?' : name.characters.first.toUpperCase(),
        style: theme.textTheme.titleSmall?.copyWith(
          color: scheme.onSecondaryContainer,
        ),
      ),
    ),
  );

  final live = _LiveHosts.contains(context, host.id);
  if (host.colorLabel == null && !live) return avatar;

  return Stack(
    clipBehavior: Clip.none,
    children: [
      avatar,
      if (host.colorLabel != null)
        Positioned(
          right: -1,
          bottom: -1,
          // The backdrop is what keeps the badge legible against an avatar
          // background close to it in hue.
          child: Container(
            padding: const EdgeInsets.all(2),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: scheme.surfaceContainerHighest,
            ),
            child: HostColorDot(
              colorLabel: host.colorLabel,
              size: radius * 0.64,
            ),
          ),
        ),
      if (live)
        Positioned(
          right: -2,
          top: -2,
          child: Semantics(
            label: context.l10n.hostListConnectedBadge,
            child: Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: scheme.primary,
              ),
            ),
          ),
        ),
    ],
  );
}

/// The row of recently connected hosts above the grouped list: one tap to
/// reconnect, without scrolling to the host's group.
class HostRecentsRow extends StatelessWidget {
  const HostRecentsRow({
    super.key,
    required this.recents,
    required this.onConnect,
    required this.onHostMenu,
    this.onHostContextMenu,
    this.liveHostIds = const <String>{},
  });

  final List<Host> recents;
  final void Function(Host host) onConnect;
  final void Function(Host host) onHostMenu;
  final void Function(Host host, Rect anchor)? onHostContextMenu;
  final Set<String> liveHostIds;

  /// Hosts to show: only worth a row once the list is long enough to need
  /// one (6 hosts, 2 of them ever connected). Newest first; 4 below 600dp,
  /// 6 otherwise. Empty when the row should not show.
  static List<Host> pick(List<Host> hosts, {required double width}) {
    if (hosts.length < 6) return const [];
    final connected = [
      for (final host in hosts)
        if (host.lastConnectedAt != null) host,
    ];
    if (connected.length < 2) return const [];
    connected.sort((a, b) => b.lastConnectedAt!.compareTo(a.lastConnectedAt!));
    final limit = width < WindowSizeClass.mediumBreakpoint ? 4 : 6;
    return connected.take(limit).toList(growable: false);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
    return _LiveHosts(
      ids: liveHostIds,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
            child: Text(
              context.l10n.hostListRecent,
              style: theme.textTheme.labelLarge?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          SizedBox(
            height: 52 * textScale + 20,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              itemCount: recents.length,
              separatorBuilder: (_, _) => const SizedBox(width: 8),
              itemBuilder: (context, index) => _RecentTile(
                host: recents[index],
                onConnect: onConnect,
                onHostMenu: onHostMenu,
                onHostContextMenu: onHostContextMenu,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _RecentTile extends StatelessWidget {
  const _RecentTile({
    required this.host,
    required this.onConnect,
    required this.onHostMenu,
    required this.onHostContextMenu,
  });

  final Host host;
  final void Function(Host host) onConnect;
  final void Function(Host host) onHostMenu;
  final void Function(Host host, Rect anchor)? onHostContextMenu;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SizedBox(
      width: 184,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onSecondaryTapUp: (details) {
          final menu = onHostContextMenu;
          if (menu != null) {
            menu(host, details.globalPosition & Size.zero);
          } else {
            onHostMenu(host);
          }
        },
        child: Card(
          margin: EdgeInsets.zero,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => onConnect(host),
            onLongPress: () => onHostMenu(host),
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Row(
                children: [
                  _hostAvatar(context, host, radius: 14),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          host.displayName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall,
                        ),
                        Text(
                          _formatLastConnected(context, host.lastConnectedAt!),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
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

/// `today at 14:32`, `Jul 26 at 14:32` this year, `Jul 26, 2024` before
/// that, in the current language — ported from `host_list_screen.dart`'s
/// pre-wave-2 top-level function of the same name, used by every row/card
/// variant above.
String _formatLastConnected(BuildContext context, DateTime time) {
  final l10n = context.l10n;
  final local = time.toLocal();
  final now = DateTime.now();
  final hh = local.hour.toString().padLeft(2, '0');
  final mm = local.minute.toString().padLeft(2, '0');

  if (local.year == now.year && local.month == now.month && local.day == now.day) {
    return l10n.hostListLastConnectedToday('$hh:$mm');
  }
  final date = _formatDate(context, local, withYear: local.year != now.year);
  if (local.year == now.year) return l10n.hostListLastConnectedOn(date, '$hh:$mm');
  return date;
}

/// The month and day (and [withYear], the year) the way the current
/// language writes them: `Jul 26`, `26. Juli`, `7月26日`.
///
/// `intl`'s calendar data is loaded, for every language at once, by
/// [GlobalMaterialLocalizations] — the app installs it with its own
/// translations. Without it, as in a widget test's bare MaterialApp, `intl`
/// has none, not even for English, and throws; such a screen is in English
/// anyway, so this writes the date the English way by hand.
String _formatDate(
  BuildContext context,
  DateTime date, {
  required bool withYear,
}) {
  if (MaterialLocalizations.of(context) is GlobalMaterialLocalizations) {
    final locale = context.l10n.localeName;
    return (withYear ? DateFormat.yMMMd(locale) : DateFormat.MMMd(locale))
        .format(date);
  }
  const months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];
  final monthDay = '${months[date.month - 1]} ${date.day}';
  return withYear ? '$monthDay, ${date.year}' : monthDay;
}

/// The menu handler for one host, when the screen has a menu for it.
void Function(Rect anchor)? _contextMenu(HostListActions actions, Host host) {
  final menu = actions.onHostContextMenu;
  return menu == null ? null : (anchor) => menu(host, anchor);
}

void _secondary(
  VoidCallback onMore,
  void Function(Rect anchor)? onMoreAt,
  TapUpDetails details,
) {
  if (onMoreAt != null) {
    onMoreAt(details.globalPosition & Size.zero);
  } else {
    onMore();
  }
}

/// The ⋮ button on a host row or card.
///
/// A finger gets the sheet, whose rows explain themselves. A mouse gets the
/// menu a right-click on the same row opens, dropped from the button: a
/// sheet sliding up from the bottom of a desktop window is a long way from
/// the row that was clicked.
///
/// [compact] and [flush] are the tighter desktop looks the grid cards and the
/// AWS table use. Both are dropped on touch: either one takes the button
/// below the 48dp a fingertip needs, whatever the theme pads it to.
class _HostMoreButton extends StatelessWidget {
  const _HostMoreButton({
    required this.onMore,
    this.onMoreAt,
    this.iconSize,
    this.compact = false,
    this.flush = false,
  });

  final VoidCallback onMore;
  final void Function(Rect anchor)? onMoreAt;
  final double? iconSize;
  final bool compact;
  final bool flush;

  /// Read when pressed rather than when built: the press is what says which
  /// pointer is in hand, and a laptop with a touch screen has both.
  void _press(BuildContext context) {
    final menuAt = onMoreAt;
    final box = context.findRenderObject();
    if (menuAt != null &&
        box is RenderBox &&
        box.hasSize &&
        InputProfile.of(context).pointer == PointerClass.mouse) {
      menuAt(box.localToGlobal(Offset.zero) & box.size);
    } else {
      onMore();
    }
  }

  @override
  Widget build(BuildContext context) {
    final touch = InputProfile.of(context).touch;
    return IconButton(
      tooltip: MaterialLocalizations.of(context).moreButtonTooltip,
      padding: flush && !touch ? EdgeInsets.zero : null,
      iconSize: iconSize,
      visualDensity:
          (compact || flush) && !touch ? VisualDensity.compact : null,
      icon: const Icon(Icons.more_vert),
      onPressed: () => _press(context),
    );
  }
}
