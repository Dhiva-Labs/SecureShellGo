import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:secure_shell_go/services/sensitive_clipboard.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  String? clip;

  setUp(() {
    clip = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      switch (call.method) {
        case 'Clipboard.setData':
          clip = (call.arguments as Map)['text'] as String?;
          return null;
        case 'Clipboard.getData':
          return clip == null ? null : <String, dynamic>{'text': clip};
      }
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  testWidgets('copies at once and clears after a minute', (tester) async {
    await tester.runAsync(() => SensitiveClipboard.copy('tok-123'));
    // The timer is created inside runAsync's real zone; copy again under the
    // test's fake clock for the timing assertions.
    await SensitiveClipboard.copy('tok-123');
    expect(clip, 'tok-123');

    await tester.pump(const Duration(seconds: 59));
    expect(clip, 'tok-123');

    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(clip, '');
  });

  testWidgets('leaves alone what the user copied in the meantime',
      (tester) async {
    await SensitiveClipboard.copy('tok-123');
    clip = 'something else';
    await tester.pump(SensitiveClipboard.clearAfter);
    await tester.pump();
    expect(clip, 'something else');
  });

  testWidgets('a newer copy gets its own full minute', (tester) async {
    await SensitiveClipboard.copy('first');
    await tester.pump(const Duration(seconds: 40));
    await SensitiveClipboard.copy('second');
    await tester.pump(const Duration(seconds: 30));
    expect(clip, 'second', reason: 'the first timer must not clear it');
    await tester.pump(const Duration(seconds: 31));
    await tester.pump();
    expect(clip, '');
  });

  testWidgets('a clipboard that cannot be read is left as it is',
      (tester) async {
    await SensitiveClipboard.copy('tok');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') {
        throw PlatformException(code: 'denied');
      }
      return null;
    });
    await tester.pump(SensitiveClipboard.clearAfter);
    await tester.pump();
    expect(clip, 'tok');
  });
}
