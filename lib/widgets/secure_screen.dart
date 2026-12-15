import 'package:flutter/widgets.dart';

import '../services/secure_display_coordinator.dart';

/// Keeps screenshots and the recent-apps thumbnail from capturing [child]
/// while it is on screen (Android `FLAG_SECURE`; nothing on desktop).
///
/// Reference counted through [SecureDisplayCoordinator], so nested or
/// overlapping secure screens do not switch each other off, and the flag is
/// never dropped while the app lock wants it on.
class SecureScreen extends StatefulWidget {
  const SecureScreen({super.key, required this.child, this.coordinator});

  final Widget child;

  /// Defaults to [SecureDisplayCoordinator.shared].
  final SecureDisplayCoordinator? coordinator;

  @override
  State<SecureScreen> createState() => _SecureScreenState();
}

class _SecureScreenState extends State<SecureScreen> {
  late final SecureDisplayCoordinator _coordinator;

  @override
  void initState() {
    super.initState();
    _coordinator = widget.coordinator ?? SecureDisplayCoordinator.shared;
    _coordinator.acquire();
  }

  @override
  void dispose() {
    _coordinator.release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
