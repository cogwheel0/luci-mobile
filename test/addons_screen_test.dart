import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:luci_mobile/models/router_capabilities.dart';
import 'package:luci_mobile/screens/addons_screen.dart';
import 'package:luci_mobile/state/feature_providers.dart';
import 'package:luci_mobile/widgets/luci_hub_tile.dart';
import 'package:luci_mobile/widgets/platform_ui/platform_ui.dart';
import 'package:material_ui/material_ui.dart';

Future<void> _pumpAddons(
  WidgetTester tester, {
  Map<RouterFeature, FeatureAvailability> gates = const {},
}) async {
  tester.view
    ..physicalSize = const Size(1800, 3600)
    ..devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        for (final feature in RouterFeature.values)
          featureProvider(feature).overrideWithValue(
            gates[feature] ?? const FeatureAvailability.available(),
          ),
      ],
      child: const MaterialApp(home: AddonsScreen()),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  tearDown(PlatformUiCapabilities.resetDebugOverrides);

  testWidgets('unavailable add-on stays visible with reason and an Install '
      'action', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await _pumpAddons(
      tester,
      gates: {
        RouterFeature.sqm: const FeatureAvailability.unavailable(
          UnavailableReason.missingPackage,
          requiredPackage: 'sqm-scripts',
        ),
      },
    );

    final tile = tester.widget<LuciHubTile>(
      find.widgetWithText(LuciHubTile, 'SQM / QoS'),
    );
    expect(tile.enabled, isFalse);
    expect(
      find.text(
        'sqm-scripts is missing on the router. '
        'Install it to use this feature.',
      ),
      findsOneWidget,
    );
    expect(find.text('Install'), findsOneWidget);
    // Tapping the gated row opens the add-on screen (which carries the
    // missing-package explanation and install path).
    final addonTile = tester.widget<LuciHubTile>(
      find.widgetWithText(LuciHubTile, 'SQM / QoS'),
    );
    expect(addonTile.onTap, isNotNull);
  });

  testWidgets('every missing-package add-on gate exposes its requiredPackage '
      'and an Install affordance', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await _pumpAddons(
      tester,
      gates: {
        RouterFeature.sqm: const FeatureAvailability.unavailable(
          UnavailableReason.missingPackage,
          requiredPackage: 'sqm-scripts',
        ),
        RouterFeature.adblock: const FeatureAvailability.unavailable(
          UnavailableReason.missingPackage,
          requiredPackage: 'adblock',
        ),
        RouterFeature.upnp: const FeatureAvailability.unavailable(
          UnavailableReason.missingPackage,
          requiredPackage: 'miniupnpd',
        ),
        RouterFeature.ddns: const FeatureAvailability.unavailable(
          UnavailableReason.missingPackage,
          requiredPackage: 'ddns-scripts',
        ),
        RouterFeature.trafficAccounting: const FeatureAvailability.unavailable(
          UnavailableReason.missingPackage,
          requiredPackage: 'nlbwmon',
        ),
      },
    );
    // 4 catalog add-ons plus the Traffic history (nlbwmon) tile: each gated
    // row shows the Install action.
    expect(find.text('Install'), findsNWidgets(5));
    for (final package in const [
      'sqm-scripts',
      'adblock',
      'miniupnpd',
      'ddns-scripts',
      'nlbwmon',
    ]) {
      expect(
        find.textContaining('$package is missing on the router'),
        findsWidgets,
        reason: package,
      );
    }
  });

  testWidgets('a permission-gated add-on offers no Install action', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await _pumpAddons(
      tester,
      gates: {
        RouterFeature.sqm: const FeatureAvailability.unavailable(
          UnavailableReason.noPermission,
        ),
      },
    );
    expect(find.text('Requires an administrator account'), findsOneWidget);
    expect(find.text('Install'), findsNothing);
  });

  testWidgets('available add-ons keep no Install action and open normally', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await _pumpAddons(tester);
    expect(find.text('Install'), findsNothing);
    final tiles = tester
        .widgetList<LuciHubTile>(find.byType(LuciHubTile))
        .toList();
    expect(tiles.every((t) => t.enabled), isTrue);
  });

  testWidgets('gated AddonScreen destinations carry the Install action', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await _pumpAddons(
      tester,
      gates: {
        RouterFeature.sqm: const FeatureAvailability.unavailable(
          UnavailableReason.missingPackage,
          requiredPackage: 'sqm-scripts',
        ),
      },
    );
    // Tap the tile (opens the gated add-on screen).
    await tester.tap(find.text('SQM / QoS'));
    await tester.pumpAndSettle();
    expect(find.text('Install'), findsOneWidget);
  });
}
