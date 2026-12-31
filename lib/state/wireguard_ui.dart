// WireGuard feature providers consumed by the screens: capability gates,
// the combined config + live-status overview, and the per-tunnel lookup.
//
// The models themselves live in `lib/models/wireguard_config.dart`; the read
// providers are in `lib/state/wireguard_notifier.dart`.

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:luci_mobile/models/router_capabilities.dart';
import 'package:luci_mobile/models/wireguard_config.dart';
import 'package:luci_mobile/state/feature_providers.dart';
import 'package:luci_mobile/state/wireguard_notifier.dart';

/// The WireGuard screen data: tunnels plus whether live status was obtained.
class WireGuardOverview {
  const WireGuardOverview({this.tunnels = const [], this.liveStatusError});

  final List<WireGuardTunnel> tunnels;

  /// The error from live status, if the RPC failed while UCI loaded. Tunnels
  /// still list, with their live fields absent.
  final Object? liveStatusError;

  bool get liveStatusUnavailable => liveStatusError != null;

  WireGuardTunnel? byName(String name) {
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
  return tunnels.when(
    data: (list) => AsyncValue.data(
      WireGuardOverview(tunnels: list, liveStatusError: live?.error),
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

/// Per-tunnel lookup, for the detail screen.
final wireGuardTunnelProvider =
    Provider.family<AsyncValue<WireGuardTunnel?>, String>((ref, name) {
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

/// Package that supplies the LuCI WireGuard RPC, used for the missing-module
/// gate and its install action.
const String wireGuardRequiredPackage = wireGuardLuCiPackage;

/// Invalidate the WireGuard providers after a change or install.
///
/// Accepts both `WidgetRef` (from a screen) and `Ref` (from a provider).
void invalidateWireGuard(dynamic ref) {
  ref.invalidate(wireguardConfigProvider);
  ref.invalidate(wireguardLiveProvider);
  ref.invalidate(wireguardTunnelsProvider);
}
