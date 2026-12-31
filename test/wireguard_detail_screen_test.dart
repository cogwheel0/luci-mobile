import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:luci_mobile/models/router_capabilities.dart';
import 'package:luci_mobile/models/wireguard_config.dart';
import 'package:luci_mobile/screens/wireguard_tunnel_screen.dart';
import 'package:luci_mobile/state/feature_providers.dart';
import 'package:luci_mobile/state/wireguard_notifier.dart';
import 'package:luci_mobile/state/wireguard_ui.dart';
import 'package:luci_mobile/widgets/platform_ui/platform_ui.dart';
import 'package:luci_mobile/widgets/wireguard_widgets.dart';
import 'package:material_ui/material_ui.dart';

const _serverKey = 'SERVERPUBLICKEY00000000000000000000000000=';
const _peerKey = 'PEERPUBLICKEY0000000000000000000000000000=';
const _peer2Key = 'PEER2PUBLICKEY000000000000000000000000000=';

final _tunnel = WireGuardTunnel(
  name: 'wg0',
  section: 'wg0',
  addresses: const ['10.10.0.1/24', 'fd00::1/64'],
  listenPort: 51820,
  publicKey: _serverKey,
  privateKey: 'SERVERPRIVATEKEY0000000000000000000000000=',
  mtu: 1420,
  fwmark: '0x1',
  peers: const [
    WireGuardPeerStatus(
      publicKey: _peerKey,
      section: 'wgclient1',
      interfaceSection: 'wg0',
      description: 'Phone',
      allowedIps: ['10.10.0.2/32'],
      endpointHost: '198.51.100.2',
      endpointPort: 51820,
      persistentKeepalive: 25,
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

final _liveOk = WireGuardLiveStatus(
  instances: {
    'wg0': const WireGuardLiveInstance(
      name: 'wg0',
      publicKey: _serverKey,
      listenPort: 51820,
      fwmark: '0x1',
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
  },
);

Future<void> _pumpDetail(
  WidgetTester tester, {
  List<WireGuardTunnel>? tunnels,
  WireGuardLiveStatus live = WireGuardLiveStatus.empty,
  FeatureAvailability manage = const FeatureAvailability.available(),
  String tunnelName = 'wg0',
}) async {
  tester.view
    ..physicalSize = const Size(1800, 4200)
    ..devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        featureProvider(RouterFeature.wireguardInspect)
            .overrideWithValue(const FeatureAvailability.available()),
        featureProvider(RouterFeature.wireguardManage)
            .overrideWithValue(manage),
        wireguardConfigProvider.overrideWith(
          (ref) async => WireGuardConfig(tunnels: tunnels ?? [_tunnel]),
        ),
        wireguardLiveProvider.overrideWith((ref) async => live),
        // Pin the clock just after the fixture handshake so the peer is
        // recent enough to count as connected.
        wireGuardNowSecondsProvider.overrideWithValue(() => 1700000060),
      ],
      child: MaterialApp(home: WireGuardTunnelScreen(tunnelName: tunnelName)),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  tearDown(PlatformUiCapabilities.resetDebugOverrides);

  testWidgets('Android: server settings and peers merged with live status', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await _pumpDetail(tester, live: _liveOk);

    expect(find.text('Server'), findsOneWidget);
    expect(find.textContaining(_serverKey), findsOneWidget);
    expect(find.textContaining('10.10.0.1/24'), findsOneWidget);
    expect(find.textContaining('51820'), findsWidgets);
    expect(find.textContaining('1420'), findsOneWidget);

    // Peer rows.
    expect(find.text('Phone'), findsOneWidget);
    expect(find.text('Laptop'), findsOneWidget);
    expect(find.textContaining(_peerKey), findsOneWidget);
    expect(find.textContaining('10.10.0.2/32'), findsOneWidget);
    expect(find.textContaining('198.51.100.2:51820'), findsOneWidget);
    expect(find.text('Connected'), findsWidgets);
    expect(find.text('Disabled'), findsWidgets);
    // Allowed IPs label (not Addresses) and fwmark label. Two peers (one
    // disabled) each carry Allowed IPs.
    expect(find.text('Allowed IPs'), findsNWidgets(2));
    expect(find.text('Addresses'), findsOneWidget);
    expect(find.text('Firewall mark'), findsOneWidget);
    // Traffic and keepalive use localized seconds formatting.
    expect(find.textContaining('1.00 KB'), findsOneWidget);
    expect(find.textContaining('2.00 KB'), findsOneWidget);
    expect(find.text('25 s'), findsOneWidget);
    // Unavailable values are plain labels, not copyable rows.
    expect(find.byTooltip('Copy Received'), findsNothing);
  });

  testWidgets('Android: non-selectable rows have no copy control; selectable '
      'rows do, with a 48dp target and semantic label', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    final handle = tester.ensureSemantics();
    await _pumpDetail(tester, live: _liveOk);
    // Material icon-only buttons expose their semantic label as a tooltip.
    expect(find.byTooltip('Copy Public key'), findsWidgets);
    expect(find.byTooltip('Copy Addresses'), findsOneWidget);
    // Non-selectable rows (status, timestamps, keepalive) have no copy
    // control.
    expect(find.byTooltip('Copy Status'), findsNothing);
    expect(find.byTooltip('Copy Last Handshake'), findsNothing);
    expect(find.byTooltip('Copy Persistent keepalive'), findsNothing);
    // Selectable copy button has a 48dp touch target.
    final copyPublicKey = find.byTooltip('Copy Public key').first;
    final rect = tester.getRect(copyPublicKey);
    expect(rect.height, greaterThanOrEqualTo(48));
    expect(rect.width, greaterThanOrEqualTo(48));
    handle.dispose();
  });

  testWidgets('iOS: grouped sections for the server and each peer', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    await _pumpDetail(tester, live: _liveOk);

    expect(find.byType(AdaptiveFormSection), findsNWidgets(3));
    // iOS group headers are uppercase, as iOS Settings titles them.
    expect(find.text('SERVER'), findsOneWidget);
    expect(find.byType(AdaptiveFormValueRow), findsWidgets);
    expect(find.textContaining(_peerKey), findsOneWidget);
  });

  testWidgets('live-status failure falls back to saved configuration with a '
      'clear hint', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await _pumpDetail(
      tester,
      live: WireGuardLiveStatus(
        unavailable: true,
        error: StateError('live failed'),
      ),
    );

    expect(find.text('wg0'), findsOneWidget);
    expect(find.text('Server'), findsOneWidget);
    expect(
      find.text('Live status is unavailable; showing saved configuration.'),
      findsOneWidget,
    );
    // Live-only values read unavailable, config values remain.
    expect(find.text('Unavailable'), findsWidgets);
    expect(find.textContaining('198.51.100.2:51820'), findsOneWidget);
    // Peer status is unknown after a failed live read, not "Disconnected";
    // the disabled peer keeps its configured "Disabled" status.
    expect(find.text('Disconnected'), findsNothing);
    expect(find.text('Disabled'), findsWidgets);
    // The enabled Phone peer's status row reads Unavailable.
    final rows = tester.widgetList<WireGuardCopyRow>(
      find.byType(WireGuardCopyRow),
    );
    final statusRows = [
      for (final row in rows)
        if (row.label == 'Status') row.value,
    ];
    // Server status, then Phone (enabled) and Laptop (disabled) peers.
    expect(statusRows, ['Unavailable', 'Unavailable', 'Disabled']);
    // Live-only values (handshake, traffic) are also Unavailable.
    expect(find.text('Unavailable'), findsWidgets);
  });

  testWidgets('read-only login shows the read-only banner', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    await _pumpDetail(
      tester,
      live: _liveOk,
      manage: const FeatureAvailability.unavailable(
        UnavailableReason.noPermission,
      ),
    );
    expect(find.textContaining('Read-only'), findsOneWidget);
  });

  testWidgets('unknown tunnel shows a not-found message', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await _pumpDetail(tester, live: _liveOk, tunnelName: 'wg9');
    expect(find.text('Tunnel wg9 was not found.'), findsOneWidget);
    // The tunnel's server details are not shown.
    expect(find.text('Server'), findsNothing);
    expect(find.textContaining(_serverKey), findsNothing);
  });
}
