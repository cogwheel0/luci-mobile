import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoPageRoute;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:luci_mobile/models/router_capabilities.dart';
import 'package:luci_mobile/screens/network_screen.dart';
import 'package:luci_mobile/screens/wireguard_screen.dart';
import 'package:luci_mobile/services/mock_api_service.dart';
import 'package:luci_mobile/services/mock_auth_service.dart';
import 'package:luci_mobile/state/app_state.dart';
import 'package:luci_mobile/state/app_state_provider.dart';
import 'package:luci_mobile/state/feature_providers.dart';
import 'package:luci_mobile/widgets/luci_hub_tile.dart';
import 'package:luci_mobile/widgets/platform_ui/platform_ui.dart';
import 'package:material_ui/material_ui.dart';

class _Router extends AppState {
  _Router()
    : super.forTesting(
        apiService: MockApiService(),
        authService: MockAuthService(),
      );

  @override
  Map<String, dynamic>? get dashboardData => {
    'interfaceDump': {
      'interface': [
        {'interface': 'lan', 'up': true},
      ],
    },
  };
}

Future<void> _pumpHub(
  WidgetTester tester, {
  FeatureAvailability wireguard = const FeatureAvailability.available(),
}) async {
  tester.view
    ..physicalSize = const Size(1800, 3600)
    ..devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        appStateProvider.overrideWith((ref) => _Router()),
        featureProvider(RouterFeature.wirelessScan)
            .overrideWithValue(const FeatureAvailability.available()),
        featureProvider(RouterFeature.wireguardInspect)
            .overrideWithValue(wireguard),
      ],
      child: const MaterialApp(home: NetworkScreen()),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  tearDown(PlatformUiCapabilities.resetDebugOverrides);

  testWidgets('shows the WireGuard hub tile after Firewall on Android', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await _pumpHub(tester);

    expect(find.text('WireGuard VPN'), findsOneWidget);
    expect(find.text('Tunnels, peers and live status'), findsOneWidget);

    // Ordered after Firewall and before Add-ons.
    final tiles = tester
        .widgetList<LuciHubTile>(find.byType(LuciHubTile))
        .toList();
    final titles = [for (final t in tiles) t.title];
    final firewall = titles.indexOf('Firewall');
    final wireguard = titles.indexOf('WireGuard VPN');
    final addons = titles.indexOf('Add-ons');
    expect(firewall, greaterThanOrEqualTo(0));
    expect(wireguard, firewall + 1);
    expect(addons, greaterThan(wireguard));
  });

  testWidgets('iOS: WireGuard is an inset row that opens the screen via a '
      'Cupertino page route (swipe back)', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    await _pumpHub(tester);

    expect(
      find.widgetWithText(AdaptiveListRow, 'WireGuard VPN'),
      findsOneWidget,
    );
    await tester.tap(find.text('WireGuard VPN'));
    await tester.pumpAndSettle();
    expect(find.byType(WireGuardScreen), findsOneWidget);
    // Pushed as a Cupertino page so the iOS edge swipe back works.
    final route = ModalRoute.of(tester.element(find.byType(WireGuardScreen)));
    expect(route, isA<CupertinoPageRoute<void>>());
  });

  testWidgets('missing package: tile is enabled with reason and Install '
      'action; tapping row opens the gated screen', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await _pumpHub(
      tester,
      wireguard: const FeatureAvailability.unavailable(
        UnavailableReason.missingPackage,
        requiredPackage: 'luci-proto-wireguard',
      ),
    );

    final tile = tester.widget<LuciHubTile>(
      find.widgetWithText(LuciHubTile, 'WireGuard VPN'),
    );
    // The row stays actionable (not dimmed/disabled-looking) and the Install
    // button is visible/enabled.
    expect(tile.enabled, isTrue);
    expect(tile.onTap, isNotNull);
    expect(
      find.text(
        'luci-proto-wireguard is missing on the router. '
        'Install it to use this feature.',
      ),
      findsOneWidget,
    );
    expect(find.text('Install'), findsOneWidget);

    // Tapping the row opens the gated WireGuard screen with the explanation
    // and the Install + Check again actions.
    await tester.tap(find.text('WireGuard VPN'));
    await tester.pumpAndSettle();
    expect(find.byType(WireGuardScreen), findsOneWidget);
    expect(find.text('WireGuard unavailable'), findsOneWidget);
    expect(find.text('Install'), findsOneWidget);
    expect(find.text('Check again'), findsOneWidget);
  });

  testWidgets('missing package on iOS: tile keeps Install enabled and opens '
      'the gated screen', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    await _pumpHub(
      tester,
      wireguard: const FeatureAvailability.unavailable(
        UnavailableReason.missingPackage,
        requiredPackage: 'luci-proto-wireguard',
      ),
    );
    expect(find.text('Install'), findsOneWidget);
    await tester.tap(find.text('WireGuard VPN'));
    await tester.pumpAndSettle();
    expect(find.byType(WireGuardScreen), findsOneWidget);
  });

  testWidgets('no permission: tile shows the permission reason, no Install '
      'action, and stays non-navigable', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await _pumpHub(
      tester,
      wireguard: const FeatureAvailability.unavailable(
        UnavailableReason.noPermission,
      ),
    );
    expect(find.text('Requires an administrator account'), findsOneWidget);
    expect(find.text('Install'), findsNothing);
    final tile = tester.widget<LuciHubTile>(
      find.widgetWithText(LuciHubTile, 'WireGuard VPN'),
    );
    expect(tile.enabled, isFalse);
    expect(tile.trailing, isNull);
    // Tapping a non-installable tile does not open the screen.
    await tester.tap(find.text('WireGuard VPN'));
    await tester.pumpAndSettle();
    expect(find.byType(WireGuardScreen), findsNothing);
  });
}
