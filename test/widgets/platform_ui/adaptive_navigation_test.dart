import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoPageScaffold;
import 'package:flutter_test/flutter_test.dart';
import 'package:luci_mobile/widgets/platform_ui/platform_ui.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  tearDown(PlatformUiCapabilities.resetDebugOverrides);

  testWidgets('pushAdaptivePage pushes a page that can be popped', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => pushAdaptivePage<void>(
                context,
                (_) => const Scaffold(body: Text('Pushed')),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.text('Pushed'), findsOneWidget);
  });

  testWidgets('AdaptiveLuciScaffold uses Material on Android and Cupertino on '
      'iOS', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await tester.pumpWidget(
      MaterialApp(
        home: AdaptiveLuciScaffold(
          appBar: AppBar(title: const Text('Title')),
          body: const Text('Body'),
        ),
      ),
    );
    expect(find.byType(Scaffold), findsOneWidget);
    expect(find.text('Body'), findsOneWidget);

    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    await tester.pumpWidget(
      MaterialApp(
        home: AdaptiveLuciScaffold(
          appBar: AppBar(title: const Text('Title')),
          body: const Text('Body'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(CupertinoPageScaffold), findsOneWidget);
    expect(find.text('Body'), findsOneWidget);
  });

  testWidgets('AdaptivePressable and AdaptiveSelectableText render on both '
      'platforms', (tester) async {
    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      PlatformUiCapabilities.debugPlatformOverride = platform;
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                AdaptivePressable(
                  onTap: () {},
                  child: const Text('Tap target'),
                ),
                const AdaptiveSelectableText('Value'),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Tap target'), findsOneWidget);
      expect(find.text('Value'), findsOneWidget);
      expect(
        find.byType(InkWell),
        platform == TargetPlatform.android ? findsOneWidget : findsNothing,
      );
      expect(
        find.byType(SelectionArea),
        platform == TargetPlatform.iOS ? findsOneWidget : findsNothing,
      );
    }
  });
}
