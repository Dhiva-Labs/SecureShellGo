import 'dart:math' as math;
import 'dart:ui' show DisplayFeature;

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';

import '../models/app_settings.dart';
import '../services/display_hinge.dart';

/// Two panes on one screen: [first] left of (or above) [second].
///
/// Where a hinge or a half-open fold runs across this box along [axis], the
/// split is *at* it — each pane gets one side, and nothing is drawn on the
/// hinge itself, which on a dual-screen device is not even screen. Otherwise
/// [first] gets [ratio] of the box, 3:2 unless told otherwise, with a
/// hairline between that [onRatioChanged] turns into a handle.
///
/// `MediaQuery.displayFeatures` are in window coordinates and this box sits
/// somewhere under an app bar, so it measures where it landed after each
/// frame that has a hinge to think about, and rebuilds when that moves. The
/// first frame of a new hinge therefore uses the [ratio] split; the next has
/// it right. A frame is cheaper than every caller having to say where it is.
class HingeSplit extends StatefulWidget {
  const HingeSplit({
    super.key,
    required this.axis,
    required this.first,
    required this.second,
    this.followHinge = true,
    this.ratio = AppSettings.defaultTerminalSplitRatio,
    this.onRatioChanged,
  });

  final HingeAxis axis;
  final Widget first;
  final Widget second;

  /// False ignores hinges: for a box that is already one of several panes.
  final bool followHinge;

  /// [first]'s share of the box, less the hairline, where no hinge splits it.
  final double ratio;

  /// Makes the hairline a handle: dragged, it moves the split; double-clicked,
  /// it puts the split back at 3:2. Called with the new ratio when a drag
  /// ends, not on every frame of one, and after a reset. Null leaves the
  /// split where [ratio] puts it. A split at a hinge never moves.
  final ValueChanged<double>? onRatioChanged;

  /// How narrow a drag may make either pane while the box has room: the
  /// narrowest phone both the terminal and the file browser are laid out to
  /// fit. The browser's own button to put itself away needs a little more,
  /// and leaves itself out below that.
  static const double minPaneExtent = 320;

  /// The handle's thickness, centred on the hairline and over the panes'
  /// edges, so that a one-pixel line can still be taken hold of.
  static const double handleExtent = 8;

  @override
  State<HingeSplit> createState() => _HingeSplitState();
}

class _HingeSplitState extends State<HingeSplit> {
  /// Where this box's top-left corner was in the window, last time it was
  /// measured. Null until a hinge has given a reason to look.
  Offset? _origin;
  bool _measureScheduled = false;

  /// The split on screen: [HingeSplit.ratio], except that a drag moves it
  /// here, ahead of the caller's next value.
  late double _ratio = widget.ratio;

  /// How far along from the hairline the pointer took hold of the handle,
  /// so the line stays under the pointer instead of jumping to it. Null when
  /// no drag is under way.
  double? _grab;

  @override
  void didUpdateWidget(HingeSplit oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.ratio != oldWidget.ratio) _ratio = widget.ratio;
  }

  void _measureAfterFrame() {
    if (_measureScheduled) return;
    _measureScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _measureScheduled = false;
      if (!mounted) return;
      final box = context.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize) return;
      final origin = box.localToGlobal(Offset.zero);
      if (origin != _origin) setState(() => _origin = origin);
    });
  }

  @override
  Widget build(BuildContext context) {
    final features = widget.followHinge
        ? MediaQuery.displayFeaturesOf(context)
        : const <DisplayFeature>[];
    final hinged = features.any(HingeCut.separates);
    if (hinged) _measureAfterFrame();

    return LayoutBuilder(
      builder: (context, constraints) {
        final origin = _origin;
        final cut = hinged && origin != null
            ? HingeCut.within(features, origin & constraints.biggest)
            : null;
        if (cut != null && cut.axis == widget.axis) return _atHinge(cut);
        return _split(constraints);
      },
    );
  }

  Widget _atHinge(HingeCut cut) {
    final sideBySide = widget.axis == HingeAxis.sideBySide;
    final first = sideBySide
        ? SizedBox(width: cut.start, child: widget.first)
        : SizedBox(height: cut.start, child: widget.first);
    // A fold has no width, so mark it; a hinge between two screens is
    // its own divider.
    final gap = cut.extent < 1
        ? (sideBySide
            ? const VerticalDivider(width: 1)
            : const Divider(height: 1))
        : (sideBySide
            ? SizedBox(width: cut.extent)
            : SizedBox(height: cut.extent));
    final second = Expanded(flex: 2, child: widget.second);
    return Flex(
      direction: sideBySide ? Axis.horizontal : Axis.vertical,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [first, gap, second],
    );
  }

  /// The ratios the split may sit at in a box with [available] to share.
  /// The fixed range, narrowed so that neither pane goes under
  /// [HingeSplit.minPaneExtent] — but never past the default, so a box that
  /// is small already is split exactly as it was before the line could move.
  static (double, double) _bounds(double available) {
    const fallback = AppSettings.defaultTerminalSplitRatio;
    final floor = available > 0 ? HingeSplit.minPaneExtent / available : 0.0;
    const lo = AppSettings.minTerminalSplitRatio;
    const hi = AppSettings.maxTerminalSplitRatio;
    return (
      math.max(lo, math.min(floor, fallback)),
      math.min(hi, math.max(1 - floor, fallback)),
    );
  }

  Widget _split(BoxConstraints constraints) {
    final sideBySide = widget.axis == HingeAxis.sideBySide;
    final extent = sideBySide ? constraints.maxWidth : constraints.maxHeight;
    final available = math.max(0.0, extent - 1);
    final (lo, hi) = _bounds(available);
    final firstExtent = available * _ratio.clamp(lo, hi);
    // A box too small to move the line in has no handle to offer.
    final movable = hi - lo > 0.005;

    final panes = Flex(
      direction: sideBySide ? Axis.horizontal : Axis.vertical,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        sideBySide
            ? SizedBox(width: firstExtent, child: widget.first)
            : SizedBox(height: firstExtent, child: widget.first),
        sideBySide
            ? const VerticalDivider(width: 1)
            : const Divider(height: 1),
        Expanded(child: widget.second),
      ],
    );
    if (widget.onRatioChanged == null) return panes;

    final handle = MouseRegion(
      cursor: sideBySide
          ? SystemMouseCursors.resizeColumn
          : SystemMouseCursors.resizeRow,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        // Where the pointer went down, not where the drag was recognised:
        // the line is then exactly under the pointer from the first frame.
        dragStartBehavior: DragStartBehavior.down,
        onHorizontalDragStart: sideBySide
            ? (details) => _startDrag(details.globalPosition, firstExtent)
            : null,
        onHorizontalDragUpdate: sideBySide
            ? (details) => _drag(details.globalPosition, available, lo, hi)
            : null,
        onHorizontalDragEnd: sideBySide ? (_) => _endDrag() : null,
        onHorizontalDragCancel: sideBySide ? _endDrag : null,
        onVerticalDragStart: sideBySide
            ? null
            : (details) => _startDrag(details.globalPosition, firstExtent),
        onVerticalDragUpdate: sideBySide
            ? null
            : (details) => _drag(details.globalPosition, available, lo, hi),
        onVerticalDragEnd: sideBySide ? null : (_) => _endDrag(),
        onVerticalDragCancel: sideBySide ? null : _endDrag,
        onDoubleTap: _reset,
      ),
    );
    final handleStart = firstExtent + 0.5 - HingeSplit.handleExtent / 2;
    // A Stack either way, so the panes keep their place in the tree as a
    // window resize takes the handle away and brings it back.
    return Stack(
      fit: StackFit.expand,
      children: [
        panes,
        if (movable)
          sideBySide
              ? PositionedDirectional(
                  start: handleStart,
                  top: 0,
                  bottom: 0,
                  width: HingeSplit.handleExtent,
                  child: handle,
                )
              : Positioned(
                  top: handleStart,
                  left: 0,
                  right: 0,
                  height: HingeSplit.handleExtent,
                  child: handle,
                ),
      ],
    );
  }

  /// How far [global] is along the split from where [HingeSplit.first]
  /// begins: from the right in a right-to-left layout.
  double _along(Offset global) {
    final box = context.findRenderObject()! as RenderBox;
    final local = box.globalToLocal(global);
    if (widget.axis == HingeAxis.stacked) return local.dy;
    return Directionality.of(context) == TextDirection.rtl
        ? box.size.width - local.dx
        : local.dx;
  }

  void _startDrag(Offset global, double firstExtent) {
    _grab = _along(global) - firstExtent;
  }

  void _drag(Offset global, double available, double lo, double hi) {
    final grab = _grab;
    if (grab == null || available <= 0) return;
    final next = ((_along(global) - grab) / available).clamp(lo, hi);
    if (next != _ratio) setState(() => _ratio = next);
  }

  void _endDrag() {
    if (_grab == null) return;
    _grab = null;
    widget.onRatioChanged?.call(_ratio);
  }

  void _reset() {
    setState(() => _ratio = AppSettings.defaultTerminalSplitRatio);
    widget.onRatioChanged?.call(_ratio);
  }
}
