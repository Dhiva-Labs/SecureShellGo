import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:secure_shell_go/screens/remote_desktop_launch.dart';
import 'package:secure_shell_go/screens/remote_desktop_screen.dart';
import 'package:secure_shell_go/services/remote_desktop/csrd_client.dart';
import 'package:secure_shell_go/services/remote_desktop/csrd_messages.dart';
import 'package:secure_shell_go/widgets/remote_desktop/remote_key_bar.dart';
import 'package:secure_shell_go/widgets/remote_desktop/remote_toolbar.dart';
import 'package:secure_shell_go/widgets/remote_desktop/remote_viewer.dart';

import 'remote_desktop_screen_support.dart';

/// A 20:9 phone, as most are now, both ways round.
const _upright = Size(412, 915);
const _sideways = Size(915, 412);

/// Makes the window [size], in logical pixels, as the app sees it.
Future<void> _useSize(WidgetTester tester, Size size) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
}

/// Turns the phone: the window changes size under the open screen.
Future<void> _turn(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  await settleFrames(tester);
}

/// Opens a 1920×1080 desktop, as a laptop or a widescreen monitor is.
Future<FakeRemoteScreenSession> _openWidescreen(WidgetTester tester) =>
    openDesktop(tester, FakeOpener(), width: 1920, height: 1080);

/// The scale the desktop is drawn at, fitted to the viewer.
double _fitScale(WidgetTester tester) {
  final r = viewerRect(tester);
  final w = r.width / 1920;
  final h = r.height / 1080;
  return w < h ? w : h;
}

void main() {
  test('sideways is a short, wide window: a phone held sideways, or a '
      'desktop window as short as one', () {
    expect(RemoteDesktopScreen.sideways(_sideways), isTrue);
    expect(RemoteDesktopScreen.sideways(const Size(1200, 480)), isTrue);
    expect(RemoteDesktopScreen.sideways(_upright), isFalse);
    expect(RemoteDesktopScreen.sideways(const Size(1280, 800)), isFalse);
    expect(RemoteDesktopScreen.sideways(const Size(800, 600)), isFalse);
  });

  group('on a phone held sideways', () {
    testWidgets('the controls go down the sides and the desktop gets the '
        'full height', (tester) async {
      FakePlatform(tester);
      await _useSize(tester, _sideways);
      await _openWidescreen(tester);

      expect(find.byType(AppBar), findsNothing);
      expect(
        tester.widget<RemoteToolbar>(find.byType(RemoteToolbar)).axis,
        Axis.vertical,
      );
      expect(
        tester.widget<RemoteKeyBar>(find.byType(RemoteKeyBar)).axis,
        Axis.vertical,
      );
      expect(viewerRect(tester).height, _sideways.height);
      // The toolbar on the left, the keys on the right, the desktop between.
      expect(
        tester.getRect(find.byType(RemoteToolbar)).right,
        lessThanOrEqualTo(viewerRect(tester).left),
      );
      expect(
        tester.getRect(find.byType(RemoteKeyBar)).left,
        greaterThanOrEqualTo(viewerRect(tester).right),
      );
    });

    testWidgets('turning the phone moves between the layouts, keeps the '
        'viewer, and nearly doubles the desktop', (tester) async {
      FakePlatform(tester);
      await _useSize(tester, _upright);
      await _openWidescreen(tester);
      expect(find.byType(AppBar), findsOneWidget);
      final viewer = tester.state(find.byType(RemoteViewer));
      final uprightScale = _fitScale(tester);

      await _turn(tester, _sideways);
      expect(find.byType(AppBar), findsNothing);
      expect(tester.state(find.byType(RemoteViewer)), same(viewer));
      expect(_fitScale(tester), greaterThan(uprightScale * 1.7));

      await _turn(tester, _upright);
      expect(find.byType(AppBar), findsOneWidget);
      expect(tester.state(find.byType(RemoteViewer)), same(viewer));
    });

    testWidgets('on Android the system bars go, and come back upright', (
      tester,
    ) async {
      final platform = FakePlatform(tester);
      await _useSize(tester, _sideways);
      await _openWidescreen(tester);
      expect(platform.uiModes, ['SystemUiMode.immersiveSticky']);

      await _turn(tester, _upright);
      expect(platform.uiModes.last, 'SystemUiMode.edgeToEdge');
    });

    testWidgets('a desktop window as short as a phone leaves the system bars '
        'alone', (tester) async {
      final platform = FakePlatform(tester);
      await _useSize(tester, const Size(1200, 480));
      await openDesktop(
        tester,
        FakeOpener(),
        platform: TargetPlatform.linux,
        width: 1920,
        height: 1080,
      );
      expect(find.byType(AppBar), findsNothing);
      expect(platform.uiModes, isEmpty);
    });

    testWidgets('the side column has Disconnect and Focus mode, with 48 dp '
        'targets', (tester) async {
      FakePlatform(tester);
      await _useSize(tester, _sideways);
      await _openWidescreen(tester);
      for (final tip in [
        'Disconnect',
        'Focus mode',
        'View only (send no input)',
        'Paste to remote',
        'Show keyboard',
      ]) {
        final size = tester.getSize(find.byTooltip(tip));
        expect(size.width, greaterThanOrEqualTo(48), reason: tip);
        expect(size.height, greaterThanOrEqualTo(48), reason: tip);
      }
    });

    testWidgets('focus mode drops the toolbar column and keeps the keys', (
      tester,
    ) async {
      FakePlatform(tester);
      await _useSize(tester, _sideways);
      await _openWidescreen(tester);
      final before = viewerRect(tester).width;

      await tester.tap(find.byTooltip('Focus mode'));
      await tester.pump();
      expect(find.byType(RemoteToolbar), findsNothing);
      expect(find.byType(RemoteKeyBar), findsOneWidget);
      expect(viewerRect(tester).width, greaterThan(before));

      await tester.tap(find.byTooltip('Show controls'));
      await tester.pump();
      expect(find.byType(RemoteToolbar), findsOneWidget);
    });

    testWidgets('a notice floats over the desktop instead of shrinking it', (
      tester,
    ) async {
      FakePlatform(tester);
      await _useSize(tester, _sideways);
      final session = await _openWidescreen(tester);
      final before = viewerRect(tester);

      session.emit(
        const CsrdNoticeEvent(CsrdNoticeLevel.warn, 'Capture is slow'),
      );
      await tester.pump();
      await tester.pump();
      expect(find.text('Capture is slow'), findsOneWidget);
      expect(viewerRect(tester), before);
    });

    testWidgets('a tablet held sideways keeps the bars above and below', (
      tester,
    ) async {
      FakePlatform(tester);
      await _useSize(tester, const Size(1280, 800));
      await _openWidescreen(tester);
      expect(find.byType(AppBar), findsOneWidget);
      expect(
        tester.widget<RemoteToolbar>(find.byType(RemoteToolbar)).axis,
        Axis.horizontal,
      );
    });
  });

  group('with the soft keyboard up on a phone held sideways', () {
    RemoteViewer viewerWidget(WidgetTester tester) =>
        tester.widget<RemoteViewer>(find.byType(RemoteViewer));

    testWidgets('the desktop keeps its size in what is left, and comes back '
        'fitted when the keyboard goes', (tester) async {
      FakePlatform(tester);
      await _useSize(tester, _sideways);
      await openDesktop(tester, FakeOpener(), width: 1328, height: 720);
      final viewport = viewerWidget(tester).viewport;
      final before = viewport.scale;

      // The keyboard takes half the screen.
      tester.view.viewInsets = const FakeViewPadding(bottom: 206);
      await settleFrames(tester);
      expect(viewerRect(tester).height, closeTo(_sideways.height - 206, 1));
      expect(viewport.scale, closeTo(before, 1e-6));
      expect(viewport.canPan, isTrue);

      tester.view.resetViewInsets();
      await settleFrames(tester);
      expect(viewerRect(tester).height, _sideways.height);
      expect(viewport.scale, closeTo(viewport.fitScale, 1e-6));
      expect(viewport.isHeld, isFalse);
    });
  });

  group('a virtual desktop started from a phone', () {
    test('is the shape the phone held sideways has for it, 720 tall', () {
      // The whole screen.
      expect(sidewaysDesktopSize(_upright), (1600, 720));
      expect(sidewaysDesktopSize(const Size(360, 640)), (1280, 720));
      // Less the two columns and a small camera cutout, either way round.
      expect(sidewaysDesktopSize(_upright, besides: 132 + 24), (1328, 720));
      expect(sidewaysDesktopSize(_sideways, besides: 132 + 24), (1328, 720));
    });

    testWidgets('at the size suggested, it fills the height between the '
        'columns', (tester) async {
      FakePlatform(tester);
      await _useSize(tester, _sideways);
      final (w, h) = sidewaysDesktopSize(_sideways, besides: 132)!;
      await openDesktop(tester, FakeOpener(), width: w, height: h);
      final r = viewerRect(tester);
      final scale = r.width / w < r.height / h ? r.width / w : r.height / h;
      expect(scale * h, closeTo(_sideways.height, 1));
      expect(scale * w, closeTo(r.width, 2));
    });

    test('is not suggested for a tablet or a computer', () {
      expect(sidewaysDesktopSize(const Size(800, 1280)), isNull);
      expect(sidewaysDesktopSize(const Size(1920, 1080)), isNull);
    });
  });
}
