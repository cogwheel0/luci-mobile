import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoPageRoute;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:luci_mobile/models/router_capabilities.dart';
import 'package:luci_mobile/models/wireguard_config.dart';
import 'package:luci_mobile/screens/wireguard_screen.dart';
import 'package:luci_mobile/state/feature_providers.dart';
import 'package:luci_mobile/state/wireguard_notifier.dart';
import 'package:luci_mobile/state/wireguard_ui.dart';
import 'package:luci_mobile/widgets/luci_loading_states.dart';
import 'package:luci_mobile/widgets/platform_ui/platform_ui.dart';
import 'package:material_ui/material_ui.dart';

const _serverKey = 'SERVERPUBLICKEY00000000000000000000000000=';
const _peerKey = 'PEERPUBLICKEY0000000000000000000000000000=';
const _peer2Key = 'PEER2PUBLICKEY000000000000000000000000000=';

/// A config-only tunnel with one connected peer and one disabled peer.
final _wg0 = WireGuardTunnel(
  name: 'wg0',
  section: 'wg0',
  addresses: const ['10.10.0.1/24'],
  listenPort: 51820,
  publicKey: _serverKey,
  privateKey: 'SERVERPRIVATEKEY0000000000000000000000000=',
  peers: const [
    WireGuardPeerStatus(
      publicKey: _peerKey,
      section: 'wgclient1',
      interfaceSection: 'wg0',
      description: 'Phone',
      allowedIps: ['10.10.0.2/32'],
    ),
    WireGuardPeerStatus(
      publicKey: _peer2Key,
      section: 'wgclient2',
      interfaceSection: 'wg0',
      description: 'Laptop',
      allowedIps: ['10.10.0.3/32'],
      disabled: true,
    ),
  ],
);

WireGuardLiveStatus _live(Map<String, WireGuardLiveInstance> instances) =>
    WireGuardLiveStatus(instances: instances);

final _liveOk = _live({
  'wg0': const WireGuardLiveInstance(
    name: 'wg0',
    publicKey: _serverKey,
    listenPort: 51820,
    peers: [
      WireGuardLivePeer(
        publicKey: _peerKey,
        name: 'Phone',
        endpoint: '198.51.100.2:51820',
        allowedIps: ['10.10.0.2/32'],
        lastHandshake: 1700000000,
        transferRx: 1024,
        transferTx: 2048,
      ),
    ],
  ),
});

Future<void> _pumpScreen(
  WidgetTester tester, {
  List<WireGuardTunnel> tunnels = const [],
  bool hasTunnels = true,
  WireGuardLiveStatus live = WireGuardLiveStatus.empty,
  FeatureAvailability inspect = const FeatureAvailability.available(),
  FeatureAvailability manage = const FeatureAvailability.available(),
}) async {
  tester.view
    ..physicalSize = const Size(1800, 3600)
    ..devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        featureProvider(RouterFeature.wireguardInspect)
            .overrideWithValue(inspect),
        featureProvider(RouterFeature.wireguardManage)
            .overrideWithValue(manage),
        wireguardConfigProvider.overrideWith(
          (ref) async => WireGuardConfig(
            tunnels: hasTunnels
                ? (tunnels.isEmpty ? [_wg0] : tunnels)
                : const [],
          ),
        ),
        wireguardLiveProvider.overrideWith((ref) async => live),
        wireGuardNowSecondsProvider.overrideWithValue(() => 1700000060),
      ],
      child: const MaterialApp(home: WireGuardScreen()),
    ),
  );
  await tester.pump();
  await tester.pump();
}

void main() {
  tearDown(PlatformUiCapabilities.resetDebugOverrides);

  testWidgets('Android: lists tunnels with addresses, port, peers, connected '
      'count and public key', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await _pumpScreen(tester, live: _liveOk);
    await tester.pumpAndSettle();

    expect(find.byType(LuciCardSkeleton), findsNothing);
    expect(find.text('wg0'), findsOneWidget);
    expect(find.textContaining('10.10.0.1/24'), findsOneWidget);
    expect(find.textContaining('Port 51820'), findsOneWidget);
    expect(find.textContaining('2 peers'), findsOneWidget);
    expect(find.textContaining('1 of 2 connected'), findsOneWidget);
    expect(find.textContaining(_serverKey), findsOneWidget);
    expect(find.text('Up'), findsOneWidget);
    // Android list uses Material cards/tiles.
    expect(find.byType(ListTile), findsNothing);
    expect(find.byType(AdaptiveFormSection), findsNothing);
  });

  testWidgets('iOS: grouped list rows with the same info', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    await _pumpScreen(tester, live: _liveOk);
    await tester.pumpAndSettle();

    expect(find.byType(AdaptiveGroupedListView), findsOneWidget);
    expect(find.byType(AdaptiveListRow), findsOneWidget);
    expect(find.text('wg0'), findsOneWidget);
    expect(find.textContaining('1 of 2 connected'), findsOneWidget);
    expect(find.textContaining(_serverKey), findsOneWidget);
  });

  testWidgets('shows a skeleton while loading', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    final completer = Completer<WireGuardConfig>();
    tester.view
      ..physicalSize = const Size(1800, 3600)
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          featureProvider(RouterFeature.wireguardInspect)
              .overrideWithValue(const FeatureAvailability.available()),
          featureProvider(RouterFeature.wireguardManage)
              .overrideWithValue(const FeatureAvailability.available()),
          wireguardConfigProvider.overrideWith((ref) => completer.future),
          wireguardLiveProvider.overrideWith(
            (ref) async => WireGuardLiveStatus.empty,
          ),
          wireGuardNowSecondsProvider.overrideWithValue(() => 1700000060),
        ],
        child: const MaterialApp(home: WireGuardScreen()),
      ),
    );
    await tester.pump();
    expect(find.byType(LuciCardSkeleton), findsWidgets);
    completer.complete(WireGuardConfig(tunnels: [_wg0]));
    await tester.pumpAndSettle();
    expect(find.text('wg0'), findsOneWidget);
  });

  testWidgets('shows an error with retry when config read fails', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    tester.view
      ..physicalSize = const Size(1800, 3600)
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          featureProvider(RouterFeature.wireguardInspect)
              .overrideWithValue(const FeatureAvailability.available()),
          featureProvider(RouterFeature.wireguardManage)
              .overrideWithValue(const FeatureAvailability.available()),
          wireguardConfigProvider.overrideWith(
            (ref) async => throw StateError('network config denied'),
          ),
          wireguardLiveProvider.overrideWith(
            (ref) async => WireGuardLiveStatus.empty,
          ),
          wireGuardNowSecondsProvider.overrideWithValue(() => 1700000060),
        ],
        child: const MaterialApp(home: WireGuardScreen()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text("Couldn't load WireGuard"), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
  });

  testWidgets('shows an empty state when no tunnels are configured', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await _pumpScreen(tester, hasTunnels: false);
    await tester.pumpAndSettle();
    expect(find.text('No WireGuard tunnels'), findsOneWidget);
    expect(
      find.text('No WireGuard interfaces are configured on this router.'),
      findsOneWidget,
    );
  });

  testWidgets('a live-status failure degrades to config-only rows with a '
      'banner', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await _pumpScreen(
      tester,
      live: WireGuardLiveStatus(
        unavailable: true,
        error: StateError('live denied'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('wg0'), findsOneWidget);
    // Localized banner copy, not the raw error as title text.
    expect(
      find.text('Live status is unavailable; showing saved configuration.'),
      findsWidgets,
    );
    expect(find.textContaining('live denied'), findsNothing);
    expect(find.text('Technical details'), findsOneWidget);
    // The tunnel still shows its configured peer count, not a connected count.
    expect(find.textContaining('2 peers'), findsOneWidget);
    expect(find.textContaining('connected'), findsNothing);
  });

  testWidgets('the live-status banner shows raw error only behind Technical '
      'details', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await _pumpScreen(
      tester,
      live: WireGuardLiveStatus(
        unavailable: true,
        error: StateError('live denied'),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Technical details'));
    await tester.pumpAndSettle();
    expect(find.textContaining('live denied'), findsOneWidget);
  });

  testWidgets('read-only login shows the read-only hint on both platforms', (
    tester,
  ) async {
    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      PlatformUiCapabilities.debugPlatformOverride = platform;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
      await _pumpScreen(
        tester,
        live: _liveOk,
        manage: const FeatureAvailability.unavailable(
          UnavailableReason.noPermission,
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Read-only'),
        findsOneWidget,
        reason: platform.name,
      );
    }
  });

  testWidgets('missing package shows the gate with an Install action and '
      'recheck', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await _pumpScreen(
      tester,
      inspect: const FeatureAvailability.unavailable(
        UnavailableReason.missingPackage,
        requiredPackage: 'luci-proto-wireguard',
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('WireGuard unavailable'), findsOneWidget);
    expect(
      find.text(
        'luci-proto-wireguard is missing on the router. '
        'Install it to use this feature.',
      ),
      findsOneWidget,
    );
    expect(find.text('Install'), findsOneWidget);
    expect(find.text('Check again'), findsOneWidget);
  });

  testWidgets('status pill exposes a semantic label and does not rely on '
      'colour alone', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    final handle = tester.ensureSemantics();
    await _pumpScreen(tester, live: _liveOk);
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('Up'), findsOneWidget);
    expect(find.text('Up'), findsOneWidget);
    handle.dispose();
  });

  testWidgets('text scale 2.0 renders the list and detail without overflow', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    tester.platformDispatcher.textScaleFactorTestValue = 2.0;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await _pumpScreen(tester, live: _liveOk);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('wg0'), findsOneWidget);

    // Open the detail screen at the same scale and check it too.
    await tester.tap(find.text('wg0'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Server'), findsOneWidget);
    expect(find.text('Phone'), findsOneWidget);
  });

  testWidgets('tapping a tunnel opens its detail screen', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await _pumpScreen(tester, live: _liveOk);
    await tester.pumpAndSettle();
    await tester.tap(find.text('wg0'));
    await tester.pumpAndSettle();
    expect(find.text('Server'), findsOneWidget);
  });

  testWidgets('iOS: tunnel pushes a Cupertino page route (swipe back)', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    await _pumpScreen(tester, live: _liveOk);
    await tester.pumpAndSettle();
    await tester.tap(find.text('wg0'));
    await tester.pumpAndSettle();
    // iOS group headers are uppercased.
    expect(find.text('SERVER'), findsOneWidget);
    final route = ModalRoute.of(tester.element(find.text('SERVER')));
    expect(route, isA<CupertinoPageRoute<void>>());
  });

  testWidgets('peer summary does not repeat the total awkwardly', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await _pumpScreen(tester, live: _liveOk);
    await tester.pumpAndSettle();
    // "2 peers · 1 of 2 connected" — clean ordering.
    expect(find.textContaining('2 peers · 1 of 2 connected'), findsOneWidget);
    expect(find.textContaining('1 · 1 of'), findsNothing);
  });
}
