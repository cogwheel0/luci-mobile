// Contract adapter for the WireGuard screens.
//
// The screens and widgets are written against the small view models and
// providers declared here, mapped from the backend's WireGuard models
// (`lib/models/wireguard_config.dart`) and read providers
// (`lib/state/wireguard_notifier.dart`). Keeping this mapping in one place
// means the screens do not depend on the backend's exact field shapes.

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:luci_mobile/models/router_capabilities.dart';
import 'package:luci_mobile/models/wireguard_config.dart';
import 'package:luci_mobile/state/feature_providers.dart';
import 'package:luci_mobile/state/wireguard_notifier.dart';

/// A WireGuard interface as the list and detail screens render it.
///
/// Configuration from `uci.network` merged with live kernel state from
/// `luci.wireguard.getWgInstances` when it is available.
@immutable
class WireGuardTunnelView {
  const WireGuardTunnelView({
    required this.name,
    this.description,
    this.addresses = const [],
    this.listenPort,
    this.publicKey,
    this.privateKeySet = false,
    this.disabled = false,
    this.up = false,
    this.statusKnown = true,
    this.liveStatusAvailable = false,
    this.liveStatusUnavailable = false,
    this.fwmark,
    this.mtu,
    this.peers = const [],
  });

  /// Interface name, such as `wg0`.
  final String name;

  /// Optional interface description.
  final String? description;

  /// Configured addresses, already formatted (`10.10.0.1/24`).
  final List<String> addresses;

  final int? listenPort;

  /// Server public key, derived from UCI or reported live.
  final String? publicKey;

  /// Whether the interface has a private key configured (value redacted).
  final bool privateKeySet;

  final bool disabled;

  /// Whether the interface is up according to live status.
  final bool up;

  /// Whether [up] is known. False when the live read failed and the tunnel is
  /// not confirmed by the kernel, so the UI says "Unavailable" rather than
  /// claiming the tunnel is down.
  final bool statusKnown;

  /// Whether live kernel status for this interface was available.
  final bool liveStatusAvailable;

  /// Whether the live read failed (for this tunnel or globally).
  final bool liveStatusUnavailable;

  final String? fwmark;

  final int? mtu;

  final List<WireGuardPeerView> peers;

  int get peerCount => peers.length;

  int get connectedPeerCount =>
      peers.where((p) => p.connected && !p.disabled).length;
}

/// A WireGuard peer: configured values from UCI plus live handshake and
/// transfer counters when the kernel reports them.
@immutable
class WireGuardPeerView {
  const WireGuardPeerView({
    required this.publicKey,
    this.description,
    this.allowedIps = const [],
    this.endpoint,
    this.lastHandshake,
    this.rxBytes,
    this.txBytes,
    this.persistentKeepalive,
    this.disabled = false,
    this.connected = false,
    this.statusKnown = true,
    this.liveOnly = false,
  });

  final String publicKey;
  final String? description;
  final List<String> allowedIps;
  final String? endpoint;

  /// When the last handshake happened, if the kernel reported one.
  final DateTime? lastHandshake;

  final int? rxBytes;
  final int? txBytes;

  /// Persistent keepalive in seconds; zero/null means off.
  final int? persistentKeepalive;

  final bool disabled;

  /// Live status says the peer recently completed a handshake.
  final bool connected;

  /// Whether live status is available for this peer. False after a failed
  /// live read, when [connected] and [lastHandshake] are unknown rather than
  /// "disconnected" and "never".
  final bool statusKnown;

  /// The peer was reported by the kernel but has no matching UCI section.
  final bool liveOnly;

  String get displayName {
    final name = description?.trim();
    if (name != null && name.isNotEmpty) return name;
    return publicKey;
  }
}

/// The WireGuard screen data: tunnels plus whether live status was obtained.
@immutable
class WireGuardOverview {
  const WireGuardOverview({this.tunnels = const [], this.liveStatusError});

  final List<WireGuardTunnelView> tunnels;

  /// The error from live status, if the RPC failed while UCI loaded. Tunnels
  /// still list, with their live fields absent.
  final Object? liveStatusError;

  bool get liveStatusUnavailable => liveStatusError != null;

  WireGuardTunnelView? byName(String name) {
    for (final tunnel in tunnels) {
      if (tunnel.name == name) return tunnel;
    }
    return null;
  }
}

/// Combined configuration + live-status provider.
///
/// Loads tunnels from `uci.get network` and live status from
/// `luci.wireguard.getWgInstances`. A live-status failure degrades to
/// [WireGuardOverview.liveStatusError] instead of failing the load.
final wireGuardOverviewProvider = Provider<AsyncValue<WireGuardOverview>>((
  ref,
) {
  final tunnels = ref.watch(wireguardTunnelsProvider);
  final live = ref.watch(wireguardLiveProvider).value;
  final liveError = live?.error;
  final nowSeconds = ref.watch(wireGuardNowSecondsProvider)();
  return tunnels.when(
    data: (list) => AsyncValue.data(
      WireGuardOverview(
        tunnels: [
          for (final t in list)
            _toView(
              t,
              nowSeconds: nowSeconds,
              liveStatusUnavailable: live?.unavailable ?? false,
            ),
        ],
        liveStatusError: liveError,
      ),
    ),
    loading: () => const AsyncValue.loading(),
    error: (error, stack) => AsyncValue.error(error, stack),
  );
});

/// Current time in epoch seconds, used to decide whether a peer's last
/// handshake is recent enough to count as connected. Overridable in tests.
final wireGuardNowSecondsProvider = Provider<int Function()>((ref) {
  return () => DateTime.now().millisecondsSinceEpoch ~/ 1000;
});

/// Per-tunnel view, for the detail screen.
final wireGuardTunnelProvider =
    Provider.family<AsyncValue<WireGuardTunnelView?>, String>((ref, name) {
      return ref
          .watch(wireGuardOverviewProvider)
          .whenData((overview) => overview.byName(name));
    });

/// Whether this login may edit WireGuard configuration.
final wireGuardManageProvider = Provider<FeatureAvailability>((ref) {
  return ref.watch(featureProvider(RouterFeature.wireguardManage));
});

/// Whether the WireGuard module can be inspected.
final wireGuardInspectProvider = Provider<FeatureAvailability>((ref) {
  return ref.watch(featureProvider(RouterFeature.wireguardInspect));
});

/// Package that supplies the LuCI WireGuard RPC.
const String wireGuardRequiredPackage = wireGuardLuCiPackage;

/// Invalidate the WireGuard providers after a change or install.
///
/// Accepts both `WidgetRef` (from a screen) and `Ref` (from a provider).
void invalidateWireGuard(dynamic ref) {
  ref.invalidate(wireguardConfigProvider);
  ref.invalidate(wireguardLiveProvider);
  ref.invalidate(wireguardTunnelsProvider);
}

WireGuardTunnelView _toView(
  WireGuardTunnel tunnel, {
  required int nowSeconds,
  required bool liveStatusUnavailable,
}) {
  final live = tunnel.live;
  final liveAvailable = live != null;
  final unavailable = tunnel.liveUnavailable || liveStatusUnavailable;
  return WireGuardTunnelView(
    name: tunnel.name,
    description: tunnel.description,
    addresses: tunnel.addresses,
    // An unconfigured port stays unknown (null) instead of showing the
    // implicit 51820 default.
    listenPort: tunnel.listenPortKnown ? tunnel.effectiveListenPort : null,
    publicKey: tunnel.effectivePublicKey,
    privateKeySet:
        tunnel.privateKey != null && tunnel.privateKey!.trim().isNotEmpty,
    disabled: tunnel.disabled,
    // With live data, the kernel reporting the interface means it is up.
    // Without it, a successful live read that omitted the interface means it
    // is down; a failed live read leaves the status unknown.
    up: liveAvailable,
    statusKnown: liveAvailable || !unavailable,
    liveStatusAvailable: liveAvailable,
    liveStatusUnavailable: unavailable,
    // With live data present, its value (including null for an explicit
    // `off`) wins; only fall back to UCI when there is no live instance.
    fwmark: live != null ? live.fwmark : tunnel.fwmark,
    mtu: tunnel.mtu,
    peers: [
      for (final p in tunnel.peers)
        _peerToView(
          p,
          nowSeconds: nowSeconds,
          liveStatusKnown: liveAvailable || !unavailable,
        ),
    ],
  );
}

WireGuardPeerView _peerToView(
  WireGuardPeerStatus peer, {
  required int nowSeconds,
  required bool liveStatusKnown,
}) {
  final handshakeEpoch = peer.lastHandshake;
  final DateTime? handshake = handshakeEpoch != null && handshakeEpoch > 0
      ? DateTime.fromMillisecondsSinceEpoch(handshakeEpoch * 1000)
      : null;
  return WireGuardPeerView(
    publicKey: peer.publicKey,
    description: peer.description,
    allowedIps: peer.allowedIps,
    endpoint: peer.effectiveEndpoint,
    lastHandshake: handshake,
    rxBytes: peer.transferRx,
    txBytes: peer.transferTx,
    persistentKeepalive: peer.effectivePersistentKeepalive,
    disabled: peer.disabled,
    connected: liveStatusKnown && peer.isConnectedAt(nowSeconds),
    statusKnown: liveStatusKnown,
    liveOnly: peer.origin == WireGuardPeerOrigin.liveOnly,
  );
}
