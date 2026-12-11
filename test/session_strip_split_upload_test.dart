import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:secure_shell_go/models/app_settings.dart';
import 'package:secure_shell_go/models/remote_entry.dart';
import 'package:secure_shell_go/screens/file_browser_pane.dart';
import 'package:secure_shell_go/screens/session_screen.dart';
import 'package:secure_shell_go/screens/terminal_pane.dart';
import 'package:secure_shell_go/services/backup_payload.dart';
import 'package:secure_shell_go/services/device_storage.dart';
import 'package:secure_shell_go/services/display_hinge.dart';
import 'package:secure_shell_go/services/input_profile.dart';
import 'package:secure_shell_go/services/keep_awake.dart';
import 'package:secure_shell_go/services/session_controller.dart';
import 'package:secure_shell_go/services/session_foreground.dart';
import 'package:secure_shell_go/services/session_manager.dart';
import 'package:secure_shell_go/services/settings_store.dart';
import 'package:secure_shell_go/services/sftp_service.dart';
import 'package:secure_shell_go/services/terminal_workspace.dart';
import 'package:secure_shell_go/theme.dart';
import 'package:secure_shell_go/widgets/hinge_split.dart';

import 'support/fake_transport.dart';
import 'support/link_transport.dart';
import 'support/settle.dart';
import 'support/temp_dir.dart';

/// Getting round many sessions and a busy page: a tab strip that scrolls and
/// keeps the session in front in view, a line between terminal and files
/// that can be dragged and is remembered, a way to put the files away from
/// the files themselves, and uploads started from the session's menu.

/// An empty home directory, for the file browser.
class EmptyFs implements RemoteFileSystem {
  @override
  Future<String> home() async => '/home/dev';

  @override
  Future<String> resolve(String path) async => path;

  @override
  Future<List<RemoteEntry>> list(String path) async => const [];

  @override
  Future<int?> sizeOf(String path) async => 0;

  @override
  Future<bool> exists(String path) async => false;

  @override
  Future<bool> isDirectory(String path) async => false;

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName} is not faked');
}

/// Hands back whatever the test says the user picked, or fails as told.
class PickingStorage implements DeviceStorage {
  List<PickedLocalFile> picked = const [];
  Object? failure;
  var asked = 0;

  /// Set to keep the picker up until the test completes it.
  Completer<List<PickedLocalFile>>? held;

  @override
  Future<bool> ensurePermission() async => true;

  @override
  Future<List<PickedLocalFile>> pickFiles() async {
    asked++;
    final failure = this.failure;
    if (failure != null) throw failure;
    final held = this.held;
    if (held != null) return held.future;
    return picked;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName} is not faked');
}

class SilentForeground implements SessionForegroundChannel {
  @override
  Future<void> start(String label) async {}

  @override
  Future<void> stop() async {}
}

class NoopKeepAwake implements KeepAwakeController {
  @override
  Future<void> setEnabled(bool enabled) async {}
}

InputProfile profileOf(
  List<PointerDeviceKind> pointers, {
  bool keyboard = false,
}) {
  final profile = InputProfile();
  for (final kind in pointers) {
    profile.notePointer(kind);
  }
  if (keyboard) profile.noteHardwareKey();
  return profile;
}

LinkTransport link(String id, String label) =>
    LinkTransport(host: FakeTransportBase.hostFor(id: id, label: label));

ThemeData appTheme({TargetPlatform platform = TargetPlatform.linux}) =>
    AppTheme.themeFor(UiStyle.aurora, Brightness.dark)
        .copyWith(platform: platform);

/// Frames enough for the async hops a session's own changes take. Not
/// `pumpAndSettle`: a connecting terminal can keep something animating.
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.pump();
  }
  await tester.pump(const Duration(seconds: 1));
  await tester.pump();
}

const pickedFile =
    PickedLocalFile(path: '/tmp/notes.txt', name: 'notes.txt', size: 3);

/// The keyboard focus of [entry]'s terminal, on screen or not.
FocusNode terminalFocusOf(WidgetTester tester, ManagedSession entry) => tester
    .widget<TerminalPane>(
      find.byWidgetPredicate(
        (w) => w is TerminalPane && identical(w.session, entry.controller),
        skipOffstage: false,
      ),
    )
    .focusNode!;

void main() {
  late PickingStorage storage;
  late SessionManager manager;
  late TerminalWorkspace workspace;
  late Directory dir;
  late File settingsFile;
  late SettingsStore settings;

  setUp(() async {
    storage = PickingStorage();
    manager = SessionManager(
      foreground: SessionForegroundController(channel: SilentForeground()),
      createController: (connection, resolve, resolveCreds) =>
          SessionController(
        connection: connection,
        storage: storage,
        openFileSystem: () async => EmptyFs(),
        resolveRemoteTarget: resolve,
        resolveDestinationCredentials: resolveCreds,
        keepaliveScheduler: (_, tick) => CrankTimer(tick),
      ),
    );
    workspace = TerminalWorkspace();
    dir = await Directory.systemTemp.createTemp('ssgo_session_ux_');
    settingsFile = File('${dir.path}/settings.json');
    settings = SettingsStore(file: settingsFile);
    await settings.ensureLoaded();
  });

  tearDown(() async {
    await workspace.dispose();
    await manager.dispose();
    settings.dispose();
    await deleteTempDir(dir);
  });

  Future<void> pumpScreen(
    WidgetTester tester, {
    Size size = const Size(1280, 800),
    InputProfile? profile,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final input = profile ?? profileOf([PointerDeviceKind.touch]);
    await tester.pumpWidget(MaterialApp(
      theme: appTheme(),
      builder: (context, child) =>
          InputProfileScope(profile: input, child: child!),
      home: SessionsScreen(
        sessions: manager,
        settingsStore: settings,
        workspace: workspace,
        keepAwake: NoopKeepAwake(),
      ),
    ));
    await settle(tester);
  }

  /// [count] sessions, far more than a strip shows at once.
  List<ManagedSession> openMany(int count) => [
        for (var i = 0; i < count; i++)
          manager.open(link('h$i', 'Server number $i')),
      ];

  group('the tab strip', () {
    final strip = find.byType(SessionTabStrip);
    final scrollable =
        find.descendant(of: strip, matching: find.byType(Scrollable));

    double offset(WidgetTester tester) =>
        tester.state<ScrollableState>(scrollable).position.pixels;

    /// Whether [label]'s tab is wholly inside the strip's visible part.
    bool shows(WidgetTester tester, String label) {
      final view = tester.getRect(scrollable);
      final tab = tester.getRect(
        find
            .ancestor(of: find.text(label), matching: find.byType(InkWell))
            .first,
      );
      return tab.left >= view.left - 0.5 && tab.right <= view.right + 0.5;
    }

    Future<void> pumpStrip(
      WidgetTester tester, {
      required String? activeId,
      void Function(String id)? onSelect,
      void Function(ManagedSession entry)? onClose,
      List<ManagedSession>? only,
    }) async {
      await tester.pumpWidget(MaterialApp(
        theme: appTheme(),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 600,
              child: SessionTabStrip(
                sessions: only ?? manager.sessions,
                activeId: activeId,
                compact: false,
                onSelect: onSelect ?? (_) {},
                onClose: onClose ?? (_) {},
                onAdd: () {},
              ),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
    }

    group('the wheel over it', () {
      late List<ManagedSession> sessions;
      late List<String> picked;
      late String active;

      Future<void> pump(WidgetTester tester) => pumpStrip(
            tester,
            activeId: active,
            onSelect: (id) {
              picked.add(id);
              active = id;
            },
          );

      Future<TestPointer> pointAtStrip(
        WidgetTester tester, {
        PointerDeviceKind kind = PointerDeviceKind.mouse,
      }) async {
        final pointer = TestPointer(1, kind);
        await tester.sendEventToBinding(
          pointer.hover(tester.getCenter(find.text('Server number 1'))),
        );
        return pointer;
      }

      Future<void> wheel(
        WidgetTester tester,
        TestPointer pointer,
        Offset delta,
      ) async {
        await tester.sendEventToBinding(pointer.scroll(delta));
        await pump(tester);
      }

      setUp(() {
        sessions = openMany(12);
        picked = [];
        active = sessions[1].id;
      });

      testWidgets('moves to the next tab and back, as over a browser\'s '
          'tabs, and stops at either end', (tester) async {
        await pump(tester);
        final mouse = await pointAtStrip(tester);

        await wheel(tester, mouse, const Offset(0, 53));
        expect(picked, [sessions[2].id]);

        await wheel(tester, mouse, const Offset(0, -53));
        await wheel(tester, mouse, const Offset(0, -53));
        expect(picked, [sessions[2].id, sessions[1].id, sessions[0].id]);

        // Up from the first tab: nowhere to go, and no wrapping round.
        await wheel(tester, mouse, const Offset(0, -53));
        expect(picked, hasLength(3));
        expect(active, sessions[0].id);
      });

      testWidgets('one notch is one tab, however big the notch', (
        tester,
      ) async {
        await pump(tester);
        final mouse = await pointAtStrip(tester);

        await wheel(tester, mouse, const Offset(0, 400));
        expect(picked, [sessions[2].id]);
      });

      testWidgets('the small steps of a fine wheel add up to one tab', (
        tester,
      ) async {
        await pump(tester);
        final mouse = await pointAtStrip(tester);

        await wheel(tester, mouse, const Offset(0, 8));
        await wheel(tester, mouse, const Offset(0, 8));
        expect(picked, isEmpty);
        await wheel(tester, mouse, const Offset(0, 8));
        expect(picked, [sessions[2].id]);

        // Turned back, it starts again from nothing.
        await wheel(tester, mouse, const Offset(0, 8));
        await wheel(tester, mouse, const Offset(0, -8));
        await wheel(tester, mouse, const Offset(0, -8));
        expect(picked, [sessions[2].id]);
        await wheel(tester, mouse, const Offset(0, -8));
        expect(picked, [sessions[2].id, sessions[1].id]);
      });

      testWidgets('a trackpad has to travel further for each tab', (
        tester,
      ) async {
        await pump(tester);
        final pad = await pointAtStrip(tester, kind: PointerDeviceKind.trackpad);

        await wheel(tester, pad, const Offset(0, 25));
        await wheel(tester, pad, const Offset(0, 25));
        expect(picked, isEmpty);
        await wheel(tester, pad, const Offset(0, 25));
        expect(picked, [sessions[2].id]);
      });

      testWidgets('sideways still scrolls the strip, without changing tabs', (
        tester,
      ) async {
        await pump(tester);
        final mouse = await pointAtStrip(tester);
        final before = offset(tester);

        await wheel(tester, mouse, const Offset(80, 0));
        expect(offset(tester), before + 80);
        expect(picked, isEmpty);
      });

      testWidgets('Shift with the wheel scrolls the strip, as far as it goes, '
          'without changing tabs', (tester) async {
        await pump(tester);
        final mouse = await pointAtStrip(tester);
        final before = offset(tester);

        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await wheel(tester, mouse, const Offset(0, 120));
        expect(offset(tester), before + 120);
        await wheel(tester, mouse, const Offset(0, -5000));
        expect(offset(tester), 0);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        expect(picked, isEmpty);
      });
    });

    testWidgets('a mouse drags it, and a click is still a click',
        (tester) async {
      final sessions = openMany(12);
      final selected = <String>[];
      final closed = <String>[];
      await pumpStrip(
        tester,
        activeId: sessions.first.id,
        onSelect: selected.add,
        onClose: (entry) => closed.add(entry.id),
      );

      await tester.tap(find.text('Server number 1'),
          kind: PointerDeviceKind.mouse);
      expect(selected, [sessions[1].id]);
      await tester.tap(
        find.byTooltip('Disconnect Server number 0'),
        kind: PointerDeviceKind.mouse,
      );
      expect(closed, [sessions[0].id]);

      await tester.dragFrom(
        tester.getCenter(find.text('Server number 1')),
        const Offset(-300, 0),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      expect(offset(tester), greaterThan(250));
      expect(selected, hasLength(1), reason: 'a drag is not a tap');
    });

    testWidgets('a click whose mouse drifts a few pixels is still a click',
        (tester) async {
      final sessions = openMany(12);
      final selected = <String>[];
      final closed = <String>[];
      await pumpStrip(
        tester,
        activeId: sessions.first.id,
        onSelect: selected.add,
        onClose: (entry) => closed.add(entry.id),
      );

      Future<void> drifting(Finder target, Offset drift) async {
        final gesture = await tester.startGesture(
          tester.getCenter(target),
          kind: PointerDeviceKind.mouse,
        );
        await tester.pump(const Duration(milliseconds: 40));
        await gesture.moveBy(drift);
        await tester.pump(const Duration(milliseconds: 40));
        await gesture.up();
        await tester.pumpAndSettle();
      }

      await drifting(find.text('Server number 1'), const Offset(-3, 1));
      expect(selected, [sessions[1].id]);
      await drifting(find.text('Server number 0'), const Offset(6, 0));
      expect(selected, [sessions[1].id, sessions[0].id]);
      await drifting(
        find.byTooltip('Disconnect Server number 0'),
        const Offset(2, -1),
      );
      expect(closed, [sessions[0].id]);
      expect(offset(tester), 0);
    });

    testWidgets('a long press on the foot of a tab picks it, and leaves the '
        'strip where it was', (tester) async {
      final sessions = openMany(12);
      final selected = <String>[];
      await pumpStrip(
        tester,
        activeId: sessions.first.id,
        onSelect: selected.add,
      );

      final tab = tester.getRect(
        find
            .ancestor(
              of: find.text('Server number 1'),
              matching: find.byType(InkWell),
            )
            .first,
      );
      final gesture = await tester.startGesture(
        Offset(tab.center.dx, tab.bottom - 1),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump(const Duration(milliseconds: 300));
      expect(offset(tester), 0, reason: 'the scrollbar did not page it');
      await gesture.up();
      await tester.pumpAndSettle();
      expect(selected, [sessions[1].id]);
      expect(offset(tester), 0);
    });

    testWidgets('the scrollbar thumb still drags it', (tester) async {
      final sessions = openMany(12);
      final selected = <String>[];
      await pumpStrip(
        tester,
        activeId: sessions.first.id,
        onSelect: selected.add,
      );

      final view = tester.getRect(scrollable);
      await tester.dragFrom(
        Offset(view.left + 10, view.bottom - 1.5),
        const Offset(150, 0),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      expect(offset(tester), greaterThan(150));
      expect(selected, isEmpty);
    });

    testWidgets('a thin scrollbar shows with a mouse, only when it overflows',
        (tester) async {
      ScrollbarPainter painter() => tester
          .widget<CustomPaint>(
            find.descendant(
              of: strip,
              matching: find.byWidgetPredicate(
                (w) =>
                    w is CustomPaint && w.foregroundPainter is ScrollbarPainter,
              ),
            ),
          )
          .foregroundPainter! as ScrollbarPainter;
      void paintBar(Canvas canvas) =>
          painter().paint(canvas, tester.getSize(scrollable));

      final sessions = openMany(12);
      await pumpStrip(tester, activeId: sessions.first.id);
      final bar = tester.widget<Scrollbar>(
        find.descendant(of: strip, matching: find.byType(Scrollbar)),
      );
      expect(bar.thumbVisibility, isTrue);
      expect(bar.thickness, lessThanOrEqualTo(4));
      expect(paintBar, paints..rrect());
      // Wholly inside the tabs' bottom margin, so it covers none of a tab.
      final tabs = tester.getRect(
        find
            .ancestor(
              of: find.text('Server number 0'),
              matching: find.byType(InkWell),
            )
            .first,
      );
      final view = tester.getRect(scrollable);
      expect(painter().hitTestInteractive(
        Offset(tabs.center.dx - view.left, tabs.bottom - view.top - 0.5),
        PointerDeviceKind.mouse,
      ), isFalse);
      // The strip keeps its height.
      expect(tester.getSize(strip).height, 46);

      // Two tabs fit: nothing to scroll, no thumb.
      await pumpStrip(
        tester,
        activeId: sessions.first.id,
        only: sessions.take(2).toList(),
      );
      expect(paintBar, paintsNothing);
      expect(tester.getSize(strip).height, 46);
    });

    testWidgets('the tab in front is scrolled into view when it changes',
        (tester) async {
      final sessions = openMany(12);
      await pumpStrip(tester, activeId: sessions.first.id);
      expect(shows(tester, 'Server number 11'), isFalse);

      await pumpStrip(tester, activeId: sessions.last.id);
      expect(shows(tester, 'Server number 11'), isTrue);
      expect(offset(tester),
          tester.state<ScrollableState>(scrollable).position.maxScrollExtent);

      // One already in view moves nothing.
      final before = offset(tester);
      final visible = sessions.firstWhere(
        (s) => s != sessions.last && shows(tester, s.host.displayName),
      );
      await pumpStrip(tester, activeId: visible.id);
      expect(offset(tester), before);

      // And back to the first, all the way to the start.
      await pumpStrip(tester, activeId: sessions.first.id);
      expect(offset(tester), 0);
    });

    testWidgets('Ctrl+Shift+Tab round to the last tab brings it into view',
        (tester) async {
      final sessions = openMany(12);
      manager.select(sessions.first.id);
      await pumpScreen(
        tester,
        size: const Size(900, 700),
        profile: profileOf([PointerDeviceKind.touch], keyboard: true),
      );
      expect(shows(tester, 'Server number 11'), isFalse);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await settle(tester);

      expect(manager.activeId, sessions.last.id);
      expect(shows(tester, 'Server number 11'), isTrue);
    });

    testWidgets('a session opened past the edge is brought into view',
        (tester) async {
      openMany(12);
      manager.select(manager.sessions.first.id);
      await pumpScreen(tester, size: const Size(900, 700));

      manager.open(link('h99', 'The newest one'));
      await settle(tester);
      expect(shows(tester, 'The newest one'), isTrue);
    });
  });

  group('the line between terminal and files', () {
    double terminalWidth(WidgetTester tester) =>
        tester.getSize(find.byType(TerminalPane)).width;

    testWidgets('drags, is saved when let go, and a double-click resets it',
        (tester) async {
      manager.open(link('h1', 'Alpha'));
      await pumpScreen(tester);
      final split = tester.getRect(find.byType(HingeSplit));
      final share = split.width - 1;
      expect(terminalWidth(tester), moreOrLessEquals(share * 0.6));
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is MouseRegion &&
              w.cursor == SystemMouseCursors.resizeColumn,
        ),
        findsOneWidget,
      );

      Offset line() => Offset(
            split.left + terminalWidth(tester) + 0.5,
            split.center.dy,
          );

      // Taken hold of a couple of pixels off the line, which the handle
      // still covers.
      final gesture = await tester.startGesture(
        line() + const Offset(2, 0),
        kind: PointerDeviceKind.mouse,
      );
      await gesture.moveBy(const Offset(-100, 0));
      await tester.pump();
      await gesture.moveBy(const Offset(-100, 0));
      await tester.pump();
      expect(terminalWidth(tester), moreOrLessEquals(share * 0.6 - 200));
      expect(settings.current.terminalSplitRatio, 0.6,
          reason: 'saved when the drag ends, not on every frame');

      await gesture.up();
      await tester.pump();
      final dragged = (share * 0.6 - 200) / share;
      expect(settings.current.terminalSplitRatio, moreOrLessEquals(dragged));

      // Written to disk, for the next run.
      await checkEventually(tester, () async {
        final reloaded = SettingsStore(file: settingsFile);
        await reloaded.ensureLoaded();
        expect(
          reloaded.current.terminalSplitRatio,
          moreOrLessEquals(dragged),
        );
      });

      final at = line();
      await tester.tapAt(at, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tapAt(at, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 400));
      expect(terminalWidth(tester), moreOrLessEquals(share * 0.6));
      expect(settings.current.terminalSplitRatio, 0.6);
    });

    testWidgets('stops short of squeezing either pane, toolbar intact',
        (tester) async {
      // A server with `find`, so the toolbar has every button it can have.
      manager.open(
        link('h1', 'Alpha')..probeAnswer = 'tool find gnu\nend\n',
      );
      await pumpScreen(tester);
      expect(find.byTooltip('Search on the server'), findsOneWidget);
      final split = tester.getRect(find.byType(HingeSplit));
      final share = split.width - 1;

      Future<void> dragBy(double dx) async {
        await tester.dragFrom(
          Offset(split.left + terminalWidth(tester) + 0.5, split.center.dy),
          Offset(dx, 0),
          kind: PointerDeviceKind.mouse,
        );
        // Past the double-click's window, which a press on the line opens.
        await tester.pump(const Duration(milliseconds: 400));
      }

      await dragBy(2000);
      final files = tester.getSize(find.byType(FileBrowserPane)).width;
      expect(files, moreOrLessEquals(HingeSplit.minPaneExtent, epsilon: 0.5));
      expect(terminalWidth(tester) / share, greaterThan(0.74));
      // Every button in the files' toolbar still on screen. The one that
      // puts them away needs more room than that and leaves itself out;
      // the app bar's button still does it.
      for (final button in ['Search on the server', 'New folder', 'Refresh']) {
        expect(find.byTooltip(button), findsOneWidget);
        expect(
          tester.getRect(find.byTooltip(button)).right,
          lessThanOrEqualTo(split.right + 0.5),
        );
      }
      expect(find.byTooltip('Hide file browser'), findsNothing);
      expect(find.byTooltip('Terminal full width'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await dragBy(-3000);
      expect(terminalWidth(tester) / share,
          greaterThanOrEqualTo(AppSettings.minTerminalSplitRatio - 0.001));
      expect(terminalWidth(tester),
          greaterThanOrEqualTo(HingeSplit.minPaneExtent - 0.5));
      expect(find.byTooltip('Hide file browser'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('in the app\'s first window the terminal can take 70%',
        (tester) async {
      manager.open(
        link('h1', 'Alpha')..probeAnswer = 'tool find gnu\nend\n',
      );
      // The size the desktop builds open at.
      await pumpScreen(tester, size: const Size(1100, 720));
      final split = tester.getRect(find.byType(HingeSplit));
      final share = split.width - 1;
      await tester.dragFrom(
        Offset(split.left + terminalWidth(tester) + 0.5, split.center.dy),
        const Offset(2000, 0),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump(const Duration(milliseconds: 400));
      expect(terminalWidth(tester) / share, greaterThan(0.7));
      expect(tester.takeException(), isNull);
    });

    testWidgets('a window too narrow for the hide button leaves it out, '
        'rather than push the toolbar off the edge', (tester) async {
      manager.open(
        link('h1', 'Alpha')..probeAnswer = 'tool find gnu\nend\n',
      );
      await pumpScreen(tester, size: const Size(680, 850));
      expect(find.byType(FileBrowserPane), findsOneWidget);
      expect(find.byTooltip('Search on the server'), findsOneWidget);
      expect(find.byTooltip('Hide file browser'), findsNothing);
      // The app bar's own button still does it.
      expect(find.byTooltip('Terminal full width'), findsOneWidget);
    });

    testWidgets('a smaller window than the saved split allows is not '
        'squeezed past the panes\' minimum', (tester) async {
      await tester.runAsync(
        () => settings.save(
          settings.current.copyWith(terminalSplitRatio: 0.85),
        ),
      );
      manager.open(link('h1', 'Alpha'));
      await pumpScreen(tester, size: const Size(900, 700));
      expect(
        tester.getSize(find.byType(FileBrowserPane)).width,
        greaterThanOrEqualTo(HingeSplit.minPaneExtent - 0.5),
      );
    });

    testWidgets('a box with no room to move the line in offers no handle',
        (tester) async {
      Future<void> pumpSplit(double height) async {
        await tester.pumpWidget(MaterialApp(
          theme: appTheme(),
          home: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 400,
              height: height,
              child: HingeSplit(
                axis: HingeAxis.stacked,
                followHinge: false,
                first: const Text('above', key: ValueKey('above')),
                second: const SizedBox.expand(),
                onRatioChanged: (_) {},
              ),
            ),
          ),
        ));
      }

      final handle = find.byWidgetPredicate(
        (w) => w is MouseRegion && w.cursor == SystemMouseCursors.resizeRow,
      );
      await pumpSplit(500);
      expect(handle, findsNothing);
      final above = tester.element(find.byKey(const ValueKey('above')));
      await pumpSplit(1000);
      expect(handle, findsOneWidget);
      // The pane itself stays put in the tree as the handle comes and goes.
      expect(tester.element(find.byKey(const ValueKey('above'))), above);
    });
  });

  group('hiding the files', () {
    final hide = find.byTooltip('Hide file browser');

    testWidgets('beside the terminal, the files can put themselves away, '
        'and stay away', (tester) async {
      manager.open(link('h1', 'Alpha'));
      await pumpScreen(tester);
      expect(hide, findsOneWidget);

      await tester.tap(hide);
      await tester.pump();
      expect(tester.getSize(find.byType(TerminalPane)).width, 1280);
      expect(hide, findsNothing);
      expect(settings.current.terminalFullWidth, isTrue);
      await checkEventually(tester, () async {
        final reloaded = SettingsStore(file: settingsFile);
        await reloaded.ensureLoaded();
        expect(reloaded.current.terminalFullWidth, isTrue);
      });

      // The next visit to the sessions starts the same way.
      await tester.pumpWidget(const SizedBox());
      await pumpScreen(tester);
      expect(tester.getSize(find.byType(TerminalPane)).width, 1280);

      // The app bar's button brings them back, and that is kept too.
      await tester.tap(find.byTooltip('Show files beside the terminal'));
      await tester.pump();
      expect(hide, findsOneWidget);
      expect(settings.current.terminalFullWidth, isFalse);
    });

    testWidgets('put away with a mouse, the keyboard goes back to the '
        'terminal', (tester) async {
      final alpha = manager.open(link('h1', 'Alpha'));
      await pumpScreen(
        tester,
        profile: profileOf([PointerDeviceKind.mouse], keyboard: true),
      );
      expect(terminalFocusOf(tester, alpha).hasFocus, isTrue);

      // Pressing the button gives the browser the keyboard first, as any
      // click into it does.
      await tester.tap(hide, kind: PointerDeviceKind.mouse);
      await settle(tester);
      expect(tester.getSize(find.byType(TerminalPane)).width, 1280);
      expect(terminalFocusOf(tester, alpha).hasFocus, isTrue);
    });

    testWidgets('taking turns with the terminal, there is no such button',
        (tester) async {
      manager.open(link('h1', 'Alpha'));
      await pumpScreen(tester, size: const Size(412, 900));
      await tester.tap(find.byTooltip('Browse files'));
      await settle(tester);
      expect(find.byType(FileBrowserPane), findsOneWidget);
      expect(hide, findsNothing);
    });

    // Beside the terminal an upload sends its tab to the files without that
    // showing; put away from another tab, the files must not come back as
    // all that tab shows.
    for (final mouse in [false, true]) {
      final kind = mouse ? PointerDeviceKind.mouse : PointerDeviceKind.touch;
      final how = mouse ? 'with a mouse' : 'by touch';

      /// Alpha and Beta open, Beta in front, with Upload files… from its menu
      /// done and a file picked.
      Future<(ManagedSession, ManagedSession)> uploadOnBeta(
        WidgetTester tester,
      ) async {
        final alpha = manager.open(link('h1', 'Alpha'));
        final beta = manager.open(link('h2', 'Beta'));
        storage.picked = const [pickedFile];
        await pumpScreen(
          tester,
          profile: profileOf([kind], keyboard: mouse),
        );
        expect(manager.activeId, beta.id);
        await tester.tap(find.byTooltip('More'), kind: kind);
        await settle(tester);
        await tester.tap(find.text('Upload files…'), kind: kind);
        await settle(tester);
        expect(beta.controller.pendingUpload?.count, 1);
        expect(beta.view, SessionView.files);
        return (alpha, beta);
      }

      Future<void> tapTab(WidgetTester tester, String label) async {
        await tester.tap(
          find.descendant(
            of: find.byType(SessionTabStrip),
            matching: find.text(label),
          ),
          kind: kind,
        );
        await settle(tester);
      }

      Finder terminalOf(ManagedSession entry) => find.byWidgetPredicate(
            (w) => w is TerminalPane && identical(w.session, entry.controller),
          );
      Finder filesOf(ManagedSession entry) => find.byWidgetPredicate(
            (w) =>
                w is FileBrowserPane && identical(w.session, entry.controller),
          );

      testWidgets('put away from another tab, $how, a tab an upload went to '
          'shows its terminal', (tester) async {
        final (_, beta) = await uploadOnBeta(tester);
        await tester.tap(find.byTooltip('Dismiss'), kind: kind);
        await settle(tester);
        expect(beta.controller.pendingUpload, isNull);
        expect(beta.view, SessionView.files,
            reason: 'beside the terminal, nothing has sent it back');

        await tapTab(tester, 'Alpha');
        // A page with no pane of its own is built too, out of sight.
        await tester.tap(hide.hitTestable(), kind: kind);
        await settle(tester);
        await tapTab(tester, 'Beta');

        expect(manager.activeId, beta.id);
        expect(beta.view, SessionView.terminal);
        expect(tester.getSize(terminalOf(beta)).width, 1280);
        expect(filesOf(beta), findsNothing);
      });

      testWidgets('put away from another tab, $how, a tab with an upload still '
          'waiting keeps its files', (tester) async {
        final (_, beta) = await uploadOnBeta(tester);

        await tapTab(tester, 'Alpha');
        // A page with no pane of its own is built too, out of sight.
        await tester.tap(hide.hitTestable(), kind: kind);
        await settle(tester);
        await tapTab(tester, 'Beta');

        expect(beta.view, SessionView.files);
        expect(tester.getSize(filesOf(beta)).width, 1280);
        expect(find.text('Upload 1 here').hitTestable(), findsOneWidget);
      });
    }

    testWidgets('put away with an upload waiting, the files stay and the '
        'terminal behind them does not take the keys', (tester) async {
      final alpha = manager.open(link('h1', 'Alpha'));
      storage.picked = const [pickedFile];
      await pumpScreen(
        tester,
        profile: profileOf([PointerDeviceKind.mouse], keyboard: true),
      );
      await tester.tap(find.byTooltip('More'), kind: PointerDeviceKind.mouse);
      await settle(tester);
      await tester.tap(
        find.text('Upload files…'),
        kind: PointerDeviceKind.mouse,
      );
      await settle(tester);
      expect(alpha.controller.pendingUpload?.count, 1);

      await tester.tap(hide, kind: PointerDeviceKind.mouse);
      await settle(tester);

      expect(settings.current.terminalFullWidth, isTrue);
      expect(alpha.view, SessionView.files);
      expect(find.text('Upload 1 here').hitTestable(), findsOneWidget);
      expect(terminalFocusOf(tester, alpha).hasFocus, isFalse);
    });
  });

  group('coming back to the sessions with a mouse', () {
    InputProfile mouse() =>
        profileOf([PointerDeviceKind.mouse], keyboard: true);

    /// Back to the host list: the route goes, the workspace stays.
    Future<void> leave(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await settle(tester);
    }

    testWidgets('a session picked on the host list is the one in the pane',
        (tester) async {
      final alpha = manager.open(link('h1', 'Alpha'));
      await pumpScreen(tester, profile: mouse());
      expect(workspace.focusedSessionId, alpha.id);
      await leave(tester);
      final beta = manager.open(link('h2', 'Beta'));
      await pumpScreen(tester, profile: mouse());
      expect(workspace.visibleSessionIds, [beta.id]);
      await leave(tester);

      // Upload files… on Alpha's row of the host list does this, then
      // opens the sessions.
      alpha.controller.requestUpload(const [pickedFile]);
      manager.select(alpha.id);
      manager.showView(alpha.id, SessionView.files);
      await pumpScreen(tester, profile: mouse());

      expect(manager.activeId, alpha.id);
      expect(workspace.focusedSessionId, alpha.id);
      expect(workspace.visibleSessionIds, [alpha.id]);
      expect(find.text('Upload 1 here').hitTestable(), findsOneWidget);
    });

    testWidgets('one already in a pane of a split gets the keyboard, and '
        'nothing moves', (tester) async {
      final alpha = manager.open(link('h1', 'Alpha'));
      final beta = manager.open(link('h2', 'Beta'));
      await pumpScreen(tester, profile: mouse());
      workspace.splitFocused(WorkspaceAxis.row);
      await settle(tester);
      final layout = workspace.visibleSessionIds;
      expect(layout, [beta.id, alpha.id]);
      workspace.focusPane(workspace.paneForSession(beta.id)!.id);
      await settle(tester);
      expect(manager.activeId, beta.id);
      await leave(tester);

      manager.select(alpha.id);
      await pumpScreen(tester, profile: mouse());

      expect(manager.activeId, alpha.id);
      expect(workspace.focusedPaneId, workspace.paneForSession(alpha.id)!.id);
      expect(workspace.visibleSessionIds, layout);
    });

    testWidgets('only as the screen comes up: a pane emptied after stays '
        'empty', (tester) async {
      final alpha = manager.open(link('h1', 'Alpha'));
      final beta = manager.open(link('h2', 'Beta'));
      await pumpScreen(tester, profile: mouse());
      expect(workspace.focusedSessionId, beta.id);

      workspace.clearPane(workspace.focusedPaneId);
      await settle(tester);
      manager.showView(alpha.id, SessionView.files);
      await settle(tester);

      expect(manager.activeId, beta.id);
      expect(workspace.focusedSessionId, isNull);
    });

    /// A route over the sessions, which stay mounted under it, as they do
    /// under the share sheet.
    ///
    /// A dialog's route rather than a page's: every file browser's upload
    /// button has the default hero tag, so two sessions' browsers under a
    /// page trip the duplicate-hero check in a debug build. The screen sees
    /// the same thing either way: a route over it, then gone.
    Future<NavigatorState> cover(WidgetTester tester) async {
      final navigator = tester.state<NavigatorState>(find.byType(Navigator));
      unawaited(navigator.push(DialogRoute<void>(
        context: navigator.context,
        builder: (_) => const Scaffold(),
      )));
      await settle(tester);
      return navigator;
    }

    testWidgets('a share to a host already open, with the sessions up under '
        'the share sheet, is the one in the pane', (tester) async {
      final alpha = manager.open(link('h1', 'Alpha'));
      final beta = manager.open(link('h2', 'Beta'));
      await pumpScreen(tester, profile: mouse());
      expect(workspace.visibleSessionIds, [beta.id]);
      final navigator = await cover(tester);

      // What the share sheet does for an open host, all in one go: no frame
      // between the select and the pop.
      alpha.controller.requestUpload(const [pickedFile]);
      manager.select(alpha.id);
      manager.showView(alpha.id, SessionView.files);
      navigator.pop();
      await settle(tester);

      expect(manager.activeId, alpha.id);
      expect(workspace.focusedSessionId, alpha.id);
      expect(workspace.visibleSessionIds, [alpha.id]);
      expect(find.text('Upload 1 here').hitTestable(), findsOneWidget);
    });

    testWidgets('coming back from under a route that picked nothing leaves '
        'an emptied pane empty', (tester) async {
      manager.open(link('h1', 'Alpha'));
      final beta = manager.open(link('h2', 'Beta'));
      await pumpScreen(tester, profile: mouse());
      workspace.clearPane(workspace.focusedPaneId);
      await settle(tester);

      final navigator = await cover(tester);
      navigator.pop();
      await settle(tester);

      expect(manager.activeId, beta.id);
      expect(workspace.focusedSessionId, isNull);
    });

    testWidgets('the session in front closed under a route leaves its pane '
        'empty, not filled with the next one', (tester) async {
      final alpha = manager.open(link('h1', 'Alpha'));
      final beta = manager.open(link('h2', 'Beta'));
      await pumpScreen(tester, profile: mouse());
      expect(workspace.visibleSessionIds, [beta.id]);

      final navigator = await cover(tester);
      await tester.runAsync(() => manager.close(beta.id));
      navigator.pop();
      await settle(tester);

      expect(manager.activeId, alpha.id);
      expect(workspace.focusedSessionId, isNull);
      expect(workspace.visibleSessionIds, isEmpty);
    });

    testWidgets('a mouse turning up later brings the session in front into '
        'the pane', (tester) async {
      final alpha = manager.open(link('h1', 'Alpha'));
      final beta = manager.open(link('h2', 'Beta'));
      // Left showing Beta on some earlier visit.
      workspace.syncSessions([alpha.id, beta.id], activeId: beta.id);
      manager.select(alpha.id);
      final input = profileOf([PointerDeviceKind.touch]);
      await pumpScreen(tester, profile: input);
      expect(workspace.focusedSessionId, beta.id,
          reason: 'touch alone leaves the workspace be');

      input.notePointer(PointerDeviceKind.mouse);
      await settle(tester);

      expect(manager.activeId, alpha.id);
      expect(workspace.focusedSessionId, alpha.id);
    });
  });

  group('the settings behind them', () {
    test('round-trip through JSON and a backup', () {
      const chosen = AppSettings(
        terminalFullWidth: true,
        terminalSplitRatio: 0.7,
      );
      final restored = AppSettings.fromJson(chosen.toJson());
      expect(restored.terminalFullWidth, isTrue);
      expect(restored.terminalSplitRatio, 0.7);

      const payload = BackupPayload(
        hosts: [],
        snippets: [],
        tunnels: [],
        bookmarks: [],
        settings: chosen,
        includesCredentials: false,
      );
      final imported = BackupPayload.decode(payload.encode()).settings;
      expect(imported.terminalFullWidth, isTrue);
      expect(imported.terminalSplitRatio, 0.7);
    });

    test('a settings file from before reads as files beside, split 3:2', () {
      final old = AppSettings.fromJson(const {'terminalFontSize': 14});
      expect(old.terminalFullWidth, isFalse);
      expect(old.terminalSplitRatio, AppSettings.defaultTerminalSplitRatio);
    });

    test('a ratio out of range, or not a number, falls back', () {
      expect(
        AppSettings.fromJson(const {'terminalSplitRatio': 0.99})
            .terminalSplitRatio,
        AppSettings.maxTerminalSplitRatio,
      );
      expect(
        AppSettings.fromJson(const {'terminalSplitRatio': 0})
            .terminalSplitRatio,
        AppSettings.minTerminalSplitRatio,
      );
      final mangled = AppSettings.fromJson(const {
        'terminalSplitRatio': 'wide',
        'terminalFullWidth': 'yes',
      });
      expect(mangled.terminalSplitRatio, AppSettings.defaultTerminalSplitRatio);
      expect(mangled.terminalFullWidth, isFalse);
      expect(
        const AppSettings().copyWith(terminalSplitRatio: 2).terminalSplitRatio,
        AppSettings.maxTerminalSplitRatio,
      );
      expect(
        const AppSettings()
            .copyWith(terminalSplitRatio: double.nan)
            .terminalSplitRatio,
        AppSettings.defaultTerminalSplitRatio,
      );
    });
  });

  group('Upload files… in the session menu', () {
    Future<void> openMenu(WidgetTester tester) async {
      await tester.tap(find.byTooltip('More'));
      await settle(tester);
    }

    testWidgets('is near the top, and lands the files in the browser to be '
        'placed', (tester) async {
      final alpha = manager.open(link('h1', 'Alpha'));
      storage.picked = const [pickedFile];
      await pumpScreen(tester, size: const Size(412, 900));

      await openMenu(tester);
      expect(
        tester.getTopLeft(find.text('Upload files…')).dy,
        lessThan(tester.getTopLeft(find.text('Find in terminal')).dy),
      );
      await tester.tap(find.text('Upload files…'));
      await settle(tester);

      expect(storage.asked, 1);
      expect(alpha.controller.pendingUpload?.count, 1);
      expect(alpha.view, SessionView.files);
      expect(find.text('Upload 1 here'), findsOneWidget);
    });

    testWidgets('picking nothing changes nothing', (tester) async {
      final alpha = manager.open(link('h1', 'Alpha'));
      await pumpScreen(tester, size: const Size(412, 900));

      await openMenu(tester);
      await tester.tap(find.text('Upload files…'));
      await settle(tester);

      expect(storage.asked, 1);
      expect(alpha.controller.pendingUpload, isNull);
      expect(alpha.view, SessionView.terminal);
    });

    testWidgets('a picker that fails says so', (tester) async {
      final alpha = manager.open(link('h1', 'Alpha'));
      storage.failure =
          const DeviceStorageException('Could not open the file picker.');
      await pumpScreen(tester, size: const Size(412, 900));

      await openMenu(tester);
      await tester.tap(find.text('Upload files…'));
      await settle(tester);

      expect(
        find.descendant(
          of: find.byType(SnackBar),
          matching: find.text('Could not open the file picker.'),
        ),
        findsOneWidget,
      );
      expect(alpha.view, SessionView.terminal);
    });

    testWidgets('is off on a session that has ended', (tester) async {
      final transport = link('h1', 'Alpha');
      final alpha = manager.open(transport);
      await pumpScreen(tester, size: const Size(412, 900));
      transport.drop(const SocketException('Connection reset'));
      await settle(tester);
      expect(alpha.isClosed, isTrue);

      await openMenu(tester);
      final item = tester.widget<PopupMenuItem<dynamic>>(
        find.ancestor(
          of: find.text('Upload files…'),
          matching: find.byWidgetPredicate((w) => w is PopupMenuItem),
        ),
      );
      expect(item.enabled, isFalse);
    });

    testWidgets('a session that ends while the picker is up says so',
        (tester) async {
      final transport = link('h1', 'Alpha');
      final alpha = manager.open(transport);
      storage.held = Completer();
      await pumpScreen(tester, size: const Size(412, 900));

      await openMenu(tester);
      await tester.tap(find.text('Upload files…'));
      await settle(tester);
      transport.drop(const SocketException('Connection reset'));
      await settle(tester);
      expect(alpha.isClosed, isTrue);
      storage.held!.complete(const [pickedFile]);
      await settle(tester);

      expect(alpha.controller.pendingUpload, isNull);
      expect(
        find.descendant(
          of: find.byType(SnackBar),
          matching: find.text(
            'The session closed while the files were being chosen. '
            'Reconnect, then upload them again.',
          ),
        ),
        findsOneWidget,
      );
    });

    testWidgets('beside the terminal, the keyboard is the terminal\'s again '
        'when its tab comes back', (tester) async {
      final alpha = manager.open(link('h1', 'Alpha'));
      final beta = manager.open(link('h2', 'Beta'));
      manager.select(alpha.id);
      storage.picked = const [pickedFile];
      await pumpScreen(
        tester,
        profile: profileOf([PointerDeviceKind.mouse], keyboard: true),
      );
      expect(terminalFocusOf(tester, alpha).hasFocus, isTrue);

      await tester.tap(find.byTooltip('More'), kind: PointerDeviceKind.mouse);
      await settle(tester);
      await tester.tap(
        find.text('Upload files…'),
        kind: PointerDeviceKind.mouse,
      );
      await settle(tester);
      expect(alpha.controller.pendingUpload?.count, 1);
      expect(find.text('Upload 1 here'), findsOneWidget);
      // Still on screen beside the files, so it keeps the keys.
      expect(terminalFocusOf(tester, alpha).hasFocus, isTrue);

      Future<void> ctrlTab() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await settle(tester);
      }

      await ctrlTab();
      expect(manager.activeId, beta.id);
      expect(terminalFocusOf(tester, beta).hasFocus, isTrue);
      await ctrlTab();
      expect(manager.activeId, alpha.id);
      expect(terminalFocusOf(tester, alpha).hasFocus, isTrue);

      // Narrowed to one pane at a time, the files it was sent to come to the
      // front, and the terminal now behind them gives up the keys.
      tester.view.physicalSize = const Size(560, 800);
      await settle(tester);
      expect(find.text('Upload 1 here'), findsOneWidget);
      expect(terminalFocusOf(tester, alpha).hasFocus, isFalse);
    });
  });

  testWidgets('a page that opens on an upload already waiting shows the files',
      (tester) async {
    final alpha = manager.open(link('h1', 'Alpha'));
    // Connected and on screen once, so that coming back finds a session with
    // nothing new to say: only the upload waiting on it.
    await pumpScreen(tester, size: const Size(412, 900));
    await tester.pumpWidget(const SizedBox());
    await settle(tester);

    // A share to this host from the host list, while the sessions are not up.
    alpha.controller.requestUpload(const [pickedFile]);
    expect(alpha.view, SessionView.terminal);

    await pumpScreen(tester, size: const Size(412, 900));

    expect(alpha.view, SessionView.files);
    expect(find.text('Upload 1 here'), findsOneWidget);
  });
}
