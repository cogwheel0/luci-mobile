import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:luci_mobile/utils/uci_values.dart';
import 'package:luci_mobile/models/client_config.dart';
import 'package:luci_mobile/models/station_info.dart';
import 'package:luci_mobile/models/uci_change.dart';
import 'package:luci_mobile/services/client_alias_store.dart';
import 'package:luci_mobile/services/client_config_planner.dart';
import 'package:luci_mobile/services/secure_storage_service.dart';
import 'package:luci_mobile/services/interfaces/api_service_interface.dart';
import 'package:luci_mobile/services/uci_changeset_service.dart';
import 'package:luci_mobile/services/wol_service.dart';
import 'package:luci_mobile/state/firewall_notifier.dart';
import 'package:luci_mobile/state/app_state_provider.dart';
import 'package:luci_mobile/state/uci_mutation.dart';
import 'package:luci_mobile/state/router_session.dart';
import 'package:luci_mobile/utils/logger.dart';

final clientAliasStoreProvider = Provider<ClientAliasStore>(
  (ref) => ClientAliasStore(SecureStorageService()),
);

/// One [WolService] per API service, so what it learns about the router's
/// Wake-on-LAN backend is kept between wakes.
final wolServiceProvider = Provider<WolService?>((ref) {
  final api = ref.watch(apiServiceProvider);
  return api == null ? null : WolService(api);
});

/// Everything the detail page knows about one client beyond its list entry.
@immutable
class ClientDetail {
  const ClientDetail({
    this.alias,
    this.station,
    this.hostHintName,
    this.hintIpv4 = const [],
    this.hintIpv6 = const [],
    this.host,
    this.blockRule,
    this.zone,
    this.subnets = const [],
    this.pools = const {},
    this.reservedIps = const {},
    this.stationUnavailable = false,
    this.dhcpUnavailable = false,
    this.firewallUnavailable = false,
  });

  /// On-device display name, if the user set one.
  final String? alias;

  /// Live wireless stats, when the client is associated to this router.
  final StationInfo? station;

  final String? hostHintName;
  final List<String> hintIpv4;
  final List<String> hintIpv6;

  final ClientDhcpHost? host;
  final ClientBlockRule? blockRule;

  /// The firewall zone covering this client's network. Null means blocking
  /// cannot be offered, because guessing `lan` breaks guest VLANs.
  final String? zone;

  /// Where a reservation may land: the client's own subnet when known, or
  /// every LAN-side subnet when it is not. Empty when the interfaces could
  /// not be read.
  final List<InterfaceSubnet> subnets;

  /// DHCP pools by network, for the in-pool warning.
  final Map<String, DhcpPool> pools;

  final Set<String> reservedIps;

  /// The assoclist read failed; the signal card degrades on its own rather
  /// than blanking the page.
  final bool stationUnavailable;

  /// `uci.get dhcp` failed, so the reservation controls cannot be trusted
  /// and are disabled. Kept apart from [firewallUnavailable]: a router that
  /// answered for one config still gets that config's controls.
  final bool dhcpUnavailable;

  /// `uci.get firewall` failed, so the blocking controls are disabled.
  final bool firewallUnavailable;

  bool get isBlocked => blockRule != null && blockRule!.enabled;
  bool get hasReservation => host?.hasReservation ?? false;

  ClientDetail copyWith({
    String? alias,
    bool clearAlias = false,
    ClientDhcpHost? host,
    bool clearHost = false,
    ClientBlockRule? blockRule,
    bool clearBlockRule = false,
  }) => ClientDetail(
    alias: clearAlias ? null : (alias ?? this.alias),
    station: station,
    hostHintName: hostHintName,
    hintIpv4: hintIpv4,
    hintIpv6: hintIpv6,
    host: clearHost ? null : (host ?? this.host),
    blockRule: clearBlockRule ? null : (blockRule ?? this.blockRule),
    zone: zone,
    subnets: subnets,
    pools: pools,
    reservedIps: reservedIps,
    stationUnavailable: stationUnavailable,
    dhcpUnavailable: dhcpUnavailable,
    firewallUnavailable: firewallUnavailable,
  );
}

/// Loads one client's router-side configuration.
///
/// Keyed by normalized MAC, and watches [sessionProvider] so switching router
/// re-reads from scratch.
final clientDetailProvider = FutureProvider.family<ClientDetail, String>((
  ref,
  mac,
) {
  return ClientDetailLoader(ref, mac).load();
}, retry: (_, _) => null);

class ClientDetailLoader {
  ClientDetailLoader(this.ref, String rawMac)
    : mac = StationInfo.normalizeMac(rawMac);

  final Ref ref;
  final String mac;

  Future<ClientDetail> load() async {
    final session = ref.watch(sessionProvider);
    if (session == null) return const ClientDetail();

    final api = ref.watch(apiServiceProvider);
    if (api == null) return const ClientDetail();

    // The dashboard snapshot is watched, not AppState as a whole. A detail
    // page opened before the first dashboard fetch lands - or right after a
    // router switch clears it - would otherwise cache a client with no
    // subnets, no zone and no pools for the rest of the session, which
    // greys out blocking and lets the reservation dialog accept an address
    // the router would never serve; and a client that moved network would
    // keep its old zone after a refresh. Only a dashboard fetch replaces
    // the snapshot. AppState also notifies on every throughput tick, and
    // re-reading the router that often flashed the page back to its
    // skeleton every two seconds.
    final dashboard = ref.watch(
      appStateProvider.select((s) => s.dashboardData),
    );
    final alias = await ref
        .read(clientAliasStoreProvider)
        .aliasFor(session.routerId, mac);

    // None of these reads depends on another, so they go out together: a
    // router with several APs would otherwise make the page wait a round
    // trip per interface before showing anything. Each catches its own
    // failure - host hints and the assoclist are enrichment, a failure
    // degrades one card rather than blanking the page.
    final (hints, found, configs) = await (
      _fetchHints(session, api),
      _findStation(session, api, dashboard?['wireless']),
      _fetchConfigs(session, api),
    ).wait;

    final station = found.station;
    final stationNetworks = found.networks;
    final stationFailed = found.failed;
    final dhcp = configs.dhcp ?? const <String, dynamic>{};
    final firewall = configs.firewall ?? const <String, dynamic>{};

    final host = ClientConfigPlanner.findHost(dhcp, mac);
    final hint = hints[mac];

    // Which network the client is on decides the firewall zone and the
    // subnet a reservation is checked against, so it has to come from the
    // client — its addresses, or the AP it is associated to — and not from
    // whichever interface the router happens to list first. Live lease
    // first: host hints remember addresses a client has since moved off.
    final rawDump = dashboard?['interfaceDump'];
    final interfaceDump = rawDump is Map ? rawDump : null;
    // Which interfaces face the internet is the firewall's call; with no
    // firewall to ask, only the name can say.
    final allSubnets = ClientConfigPlanner.interfaceSubnets(
      interfaceDump,
      hints: configs.firewall == null
          ? null
          : ClientConfigPlanner.upstreamHints(firewall),
    );
    final located = ClientConfigPlanner.networkForClient(
      subnets: allSubnets,
      addresses: locationEvidence(
        leasesKnown: dashboard?['dhcpLeases'] is Map,
        leaseAddresses: _leaseAddresses(dashboard),
        reservedAddress: host?.ip,
        hintAddresses: _hintList(hint, 'ipaddrs'),
      ),
      wirelessNetworks: stationNetworks,
    );
    // A reservation is checked against the client's own subnet when it is
    // known, and any other LAN subnet on the same device, which the client
    // can equally be given an address on; otherwise against every LAN-side
    // one, so an address that no interface would ever serve is still
    // refused.
    final ownSubnet = located?.subnet;
    final subnets = ownSubnet != null
        ? [
            ownSubnet,
            for (final s in ClientConfigPlanner.segmentSubnetsOf([
              ownSubnet,
            ], allSubnets))
              if (!identical(s, ownSubnet)) s,
          ]
        : allSubnets.where((s) => !s.upstream).toList();

    return ClientDetail(
      alias: alias,
      station: station,
      hostHintName: hint is Map ? hint['name']?.toString() : null,
      hintIpv4: _hintList(hint, 'ipaddrs'),
      hintIpv6: _hintList(hint, 'ip6addrs'),
      host: host,
      blockRule: ClientConfigPlanner.findBlockRule(firewall, mac),
      zone: ClientConfigPlanner.zoneForClient(firewall, located, allSubnets),
      subnets: subnets,
      pools: ClientConfigPlanner.dhcpPools(dhcp),
      reservedIps: ClientConfigPlanner.reservedIps(
        dhcp,
        exceptSection: host?.section,
      ),
      stationUnavailable: stationFailed,
      dhcpUnavailable: configs.dhcp == null,
      firewallUnavailable: configs.firewall == null,
    );
  }

  // ------------------------------------------------------------------ reads

  Future<Map<String, dynamic>> _fetchHints(
    RouterSession session,
    IApiService api,
  ) async {
    try {
      return await api.fetchHostHints(
        session.ipAddress,
        session.sysauth,
        session.useHttps,
      );
    } catch (e, stack) {
      Logger.exception('Host hints unavailable', e, stack);
      return const {};
    }
  }

  /// Each config, or null when its read failed. Kept apart so that a denied
  /// `dhcp` does not throw away a firewall the router did answer with.
  Future<({Map<String, dynamic>? dhcp, Map<String, dynamic>? firewall})>
  _fetchConfigs(RouterSession session, IApiService api) async {
    // Caught per config, so the log names the RPC that failed rather than
    // the wrapper a joint wait would throw.
    final (dhcp, firewall) = await (
      _configOrNull(session, api, 'dhcp'),
      _configOrNull(session, api, 'firewall'),
    ).wait;
    return (dhcp: dhcp, firewall: firewall);
  }

  Future<Map<String, dynamic>?> _configOrNull(
    RouterSession session,
    IApiService api,
    String config,
  ) async {
    try {
      return await uciConfigValues(api, session, config);
    } catch (e, stack) {
      Logger.exception('Client config $config unavailable', e, stack);
      return null;
    }
  }

  /// The station entry for this client, plus the `network`s of the AP it is
  /// associated to — the most direct evidence of which network it is on.
  ///
  /// Every AP interface is asked at once. [failed] is true when the client
  /// was not found and at least one interface could not be read, because
  /// then "not associated" is not something this router has said.
  Future<({StationInfo? station, List<String> networks, bool failed})>
  _findStation(RouterSession session, IApiService api, Object? wireless) async {
    const none = (station: null, networks: <String>[], failed: false);
    if (wireless is! Map) return none;

    final aps = <({String ifname, List<String> networks})>[];
    for (final radio in wireless.values) {
      if (radio is! Map) continue;
      final interfaces = radio['interfaces'];
      if (interfaces is! List) continue;
      for (final iface in interfaces) {
        if (iface is! Map) continue;
        final config = iface['config'];
        if (config is Map && config['mode'] == 'sta') continue;
        final ifname = iface['ifname']?.toString();
        if (ifname == null) continue;
        aps.add((
          ifname: ifname,
          networks: uciList(config is Map ? config['network'] : null),
        ));
      }
    }
    if (aps.isEmpty) return none;

    var anyFailed = false;
    final lookups = await Future.wait([
      for (final ap in aps)
        () async {
          try {
            final stations = await api.fetchStationDetails(
              session.ipAddress,
              session.sysauth,
              session.useHttps,
              device: ap.ifname,
            );
            return stations[mac];
          } catch (e, stack) {
            anyFailed = true;
            Logger.exception('Stations on ${ap.ifname} unavailable', e, stack);
            return null;
          }
        }(),
    ]);
    for (var i = 0; i < aps.length; i++) {
      final hit = lookups[i];
      if (hit != null) {
        return (station: hit, networks: aps[i].networks, failed: false);
      }
    }
    return (station: null, networks: const <String>[], failed: anyFailed);
  }

  /// The addresses that may place a client on a network, most trusted
  /// first: its live leases, its reservation, then host hints.
  ///
  /// Host hints remember addresses a client has since left. They are a
  /// fallback behind the live lease table - and with no lease table (its
  /// read failed), not evidence at all: placing a client from an old hint
  /// could put its block rule in a zone it is no longer in. Without them
  /// the network stays unknown, and blocking unavailable, instead.
  @visibleForTesting
  static Set<String> locationEvidence({
    required bool leasesKnown,
    required Iterable<String> leaseAddresses,
    required String? reservedAddress,
    required Iterable<String> hintAddresses,
  }) => {
    ...leaseAddresses,
    ?reservedAddress,
    if (leasesKnown) ...hintAddresses,
  };

  /// Addresses the dashboard's lease table holds for this client.
  List<String> _leaseAddresses(Map<String, dynamic>? dashboard) {
    final leases = dashboard?['dhcpLeases'];
    if (leases is! Map) return const [];
    final rows = leases['dhcp_leases'];
    if (rows is! List) return const [];
    return [
      for (final row in rows)
        if (row is Map &&
            StationInfo.normalizeMac(row['macaddr']?.toString() ?? '') == mac &&
            row['ipaddr'] != null)
          row['ipaddr'].toString(),
    ];
  }

  static List<String> _hintList(dynamic hint, String key) {
    if (hint is! Map) return const [];
    final raw = hint[key];
    if (raw is! List) return const [];
    return raw.map((e) => e.toString()).toList();
  }
}

/// Applies client changes, guarded against the session going away mid-write.
class ClientMutations {
  ClientMutations(this.ref, String rawMac)
    : mac = StationInfo.normalizeMac(rawMac);

  final Ref ref;
  final String mac;

  /// Sets the on-device display name. Touches no router config.
  Future<bool> setAlias(String? alias) async {
    final session = ref.read(sessionProvider);
    if (session == null) return false;
    final ok = await ref
        .read(clientAliasStoreProvider)
        .setAlias(session.routerId, mac, alias);
    if (ok && ref.mounted) ref.invalidate(clientDetailProvider(mac));
    return ok;
  }

  /// Stages [ops] and applies them with the router's rollback protection.
  ///
  /// Suspends the app's other router traffic for the duration: rpcd binds the
  /// pending rollback to the session that called `uci.apply`, so a concurrent
  /// re-login would make the confirm fail and the change revert.
  Future<ApplyOutcome?> applyOperations(
    List<UciOperation> ops, {
    BuildContext? context,
    void Function(ApplyPhase phase, Duration remaining)? onPhase,
  }) async {
    final outcome = await applyUciOperations(
      ref,
      ops,
      describe: 'client change',
      context: context,
      onPhase: onPhase,
    );
    if (ref.mounted) {
      ref.invalidate(clientDetailProvider(mac));
      // Blocking a client writes a firewall rule. The firewall screen holds
      // its list for the session, so without this it shows a rule that is
      // gone, or misses one that is there - and acting on the stale row
      // fails against a section that no longer exists.
      if (ops.any((op) => op.config == 'firewall')) {
        ref.invalidate(firewallProvider);
      }
    }
    return outcome;
  }
}

final clientMutationsProvider = Provider.family<ClientMutations, String>(
  ClientMutations.new,
);
