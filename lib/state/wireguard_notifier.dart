import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:luci_mobile/models/wireguard_config.dart';
import 'package:luci_mobile/services/interfaces/api_service_interface.dart';
import 'package:luci_mobile/state/router_session.dart';
import 'package:luci_mobile/state/app_state_provider.dart';
import 'package:luci_mobile/utils/uci_values.dart';

/// WireGuard read providers.
///
/// Three layers, each separately observable so a screen can degrade one
/// without blanking the others:
///
/// - [wireguardConfigProvider] reads `uci.get network` and parses the
///   configured tunnels and peers. This is the authority for *what exists*
///   (including disabled peers and zero-peer tunnels). Its errors are the
///   screen's error state when the config cannot be read.
/// - [wireguardLiveProvider] reads `luci.wireguard.getWgInstances` through the
///   typed API and returns the live instances. A failure here is kept as part
///   of the value ([WireGuardLiveStatus.error] / [unavailable]) so the config
///   still renders — a missing module or denied read must not hide the
///   configured tunnels.
/// - [wireguardTunnelsProvider] combines the two into [WireGuardTunnel]s with
///   live status merged when available.
///
/// All three watch [sessionProvider] and [apiServiceProvider], so a router
/// switch, re-login or reviewer-mode toggle rebuilds them. `retry` is disabled
/// because Riverpod's exponential retry would turn an unreachable router into
/// a stream of probes.

/// Result of the live-status read. Never throws: failures are carried so the
/// UI can distinguish "couldn't read live status" from "no interfaces up".
@immutable
class WireGuardLiveStatus {
  const WireGuardLiveStatus({
    this.instances = const {},
    this.unavailable = false,
    this.error,
    this.interfaceUp,
  });

  /// Live instances keyed by interface name. Empty when the read failed or
  /// there are no active interfaces.
  final Map<String, WireGuardLiveInstance> instances;

  /// The live read failed (missing module, denied, transport). When false the
  /// read succeeded and [instances] is authoritative (possibly empty).
  final bool unavailable;

  /// The failure that made [unavailable] true, for diagnostics/screens.
  final Object? error;

  /// Administrative link state from `network.interface dump`, keyed by
  /// interface name and kernel device. Null when the dump could not be read;
  /// a successful dump that omits an entry also leaves it unknown.
  final Map<String, bool>? interfaceUp;

  static const WireGuardLiveStatus empty = WireGuardLiveStatus();
}

/// Configured WireGuard tunnels parsed from `uci.get network`.
///
/// Errors propagate as an [AsyncError] so the screen can show the router's
/// error without mistaking it for "no tunnels".
final wireguardConfigProvider = FutureProvider<WireGuardConfig>((ref) async {
  final session = ref.watch(sessionProvider);
  final api = ref.watch(apiServiceProvider);
  if (session == null || api == null) return WireGuardConfig.empty;

  final values = await uciConfigValues(api, session, 'network');
  return WireGuardConfig.parse(values);
}, retry: (_, _) => null);

/// Live WireGuard status from `luci.wireguard.getWgInstances`.
///
/// Errors are caught and carried in the value rather than throwing: the
/// configured tunnels remain usable without live status, and the combined
/// provider marks each tunnel `liveUnavailable`.
final wireguardLiveProvider = FutureProvider<WireGuardLiveStatus>((ref) async {
  final session = ref.watch(sessionProvider);
  final api = ref.watch(apiServiceProvider);
  if (session == null || api == null) return WireGuardLiveStatus.empty;

  try {
    final results = await Future.wait([
      api.fetchWireGuardInstances(
        ipAddress: session.ipAddress,
        sysauth: session.sysauth,
        useHttps: session.useHttps,
      ),
      _fetchInterfaceLinkState(api, session),
    ]);
    final instances = results[0] as Map<String, WireGuardLiveInstance>;
    final interfaceUp = results[1] as Map<String, bool>?;
    return WireGuardLiveStatus(instances: instances, interfaceUp: interfaceUp);
  } catch (e) {
    return WireGuardLiveStatus(unavailable: true, error: e);
  }
}, retry: (_, _) => null);

/// Best-effort `network.interface dump` link states (`interface` and
/// `device`/`l3_device` -> `up`). Null when the dump is unavailable or
/// denied; the live read still works without it.
Future<Map<String, bool>?> _fetchInterfaceLinkState(
  IApiService api,
  RouterSession session,
) async {
  try {
    final dump = await api.networkInterfaceDump(
      ipAddress: session.ipAddress,
      sysauth: session.sysauth,
      useHttps: session.useHttps,
    );
    final list = dump['interface'];
    if (list is! List) return null;
    final out = <String, bool>{};
    for (final raw in list) {
      if (raw is! Map || raw['up'] is! bool) continue;
      final up = raw['up'] as bool;
      for (final key in [raw['interface'], raw['device'], raw['l3_device']]) {
        if (key != null && key.toString().isNotEmpty) {
          out[key.toString()] = up;
        }
      }
    }
    return out;
  } catch (_) {
    return null;
  }
}

/// Configured tunnels merged with live status, ready for the list/detail
/// screens.
///
/// Waits for both sources. If the config read fails this provider throws that
/// error (the screen shows it). If the live read fails, the configured
/// tunnels are still returned with `liveUnavailable: true` — the live
/// provider carries errors in its value rather than throwing, so this never
/// rejects because of live status alone.
final wireguardTunnelsProvider = FutureProvider<List<WireGuardTunnel>>((
  ref,
) async {
  // Fetch the UCI config and live kernel state concurrently; the config read
  // and the live probe are independent network round-trips.
  final configFuture = ref.watch(wireguardConfigProvider.future);
  final liveFuture = ref.watch(wireguardLiveProvider.future);
  final config = await configFuture;
  final live = await liveFuture;
  return WireGuardConfig.merge(
    config,
    live: live.instances,
    liveUnavailable: live.unavailable,
    interfaceUp: live.interfaceUp,
  );
}, retry: (_, _) => null);
