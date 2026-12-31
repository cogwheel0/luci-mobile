/// WireGuard configuration and live-status models.
///
/// Two sources feed these:
///
/// 1. `uci.get network` — authoritative for what is configured: tunnel
///    interfaces (`proto=wireguard`), their peer sections (type
///    `wireguard_<ifaceSection>`), disabled peers, stored export keys,
///    addresses, listen ports and MTU. See [WireGuardConfig.parse].
/// 2. `luci.wireguard.getWgInstances` — live kernel state: which interfaces
///    are up, the derived public key, actual peers, handshake epoch and
///    traffic counters. See [WireGuardLiveInstance] / [WireGuardLivePeer].
///
/// [WireGuardTunnel] and [WireGuardPeerStatus] are the two merged into the
/// immutable shape the screens render. Live data is optional: a tunnel exists
/// because UCI says so, not because the kernel reports it.
///
/// Every model redacts private and preshared keys from [toString] so a stray
/// log or exception message never carries a secret.
library;

import 'package:flutter/foundation.dart';

import 'package:luci_mobile/utils/uci_values.dart';

/// Default listen port when none is configured (`wg` uses 51820).
const int wireGuardDefaultListenPort = 51820;

/// How long after a handshake a peer still counts as connected. Mirrors
/// WireGuard's `REKEY_AFTER_TIME` (3 minutes): a peer that has not completed
/// a handshake within this window is treated as disconnected.
const Duration wireGuardHandshakeFreshness = Duration(minutes: 3);

/// Package that ships the `luci.wireguard` rpcd object.
const String wireGuardLuCiPackage = 'luci-proto-wireguard';

/// How one peer came to exist in the config or live state.
enum WireGuardPeerOrigin {
  /// Configured in UCI; live status, when present, is merged in.
  configured,

  /// Known to the kernel but with no matching UCI peer section, e.g. a
  /// section the config parser could not match or a page that only loaded
  /// live status.
  liveOnly,
}

/// A configured WireGuard tunnel (`config interface '<name>'` with
/// `proto=wireguard`) or a live-only instance.
@immutable
class WireGuardTunnel {
  const WireGuardTunnel({
    required this.name,
    this.section,
    this.device,
    this.description,
    this.publicKey,
    this.privateKey,
    this.listenPort,
    this.addresses = const [],
    this.mtu,
    this.fwmark,
    this.nohostroute = false,
    this.tunlink,
    this.ip6prefix = const [],
    this.disabled = false,
    this.peers = const [],
    this.live,
    this.liveUnavailable = false,
    this.linkUp,
  });

  /// The interface name (`wg0`). Also the UCI section name for interfaces
  /// created by LuCI; [section] is the actual UCI section when it differs.
  final String name;

  /// The UCI section holding the interface. Null for a live-only instance.
  final String? section;

  /// The kernel interface name (`option device` / `option ifname`), e.g.
  /// `wg0`. The live kernel state is keyed by this, not by the UCI section
  /// name: `config interface 'vpn'` with `option device 'wg0'` shows up in
  /// `getWgInstances` as `wg0`.
  final String? device;

  /// Optional human description.
  final String? description;

  /// Server public key: stored in UCI on some setups, otherwise derived from
  /// [privateKey] (PR2) or read from [live].
  final String? publicKey;

  /// Server private key, as stored in UCI. Never printed by [toString].
  final String? privateKey;

  /// Configured `listen_port`, or null when UCI has no `listen_port` (the
  /// kernel default is 51820 but the port is not explicitly configured).
  /// [effectiveListenPort] falls back to [wireGuardDefaultListenPort].
  final int? listenPort;
  final List<String> addresses;
  final int? mtu;
  final String? fwmark;
  final bool nohostroute;
  final String? tunlink;
  final List<String> ip6prefix;
  final bool disabled;

  /// Peers configured under this tunnel, each with live status merged when
  /// available.
  final List<WireGuardPeerStatus> peers;

  /// Live kernel state, when [liveUnavailable] is false and the interface is
  /// present in `getWgInstances`.
  final WireGuardLiveInstance? live;

  /// Administrative link state from `network.interface dump` (`up`), when
  /// known. `getWgInstances` only lists interfaces present in the kernel,
  /// which includes ones an operator lowered with `ip link set wg0 down`.
  final bool? linkUp;

  /// The live status read failed (permission, transport). Distinct from a
  /// successful read that simply did not mention this interface: the UI
  /// should say "live status unavailable", not "interface is down".
  final bool liveUnavailable;

  bool get isLive => live != null;

  /// True when the config has a real `proto=wireguard` interface section.
  bool get isConfigured => section != null;

  /// Public key to display: live value wins because it is what the kernel
  /// actually uses, then the configured one.
  String? get effectivePublicKey => live?.publicKey ?? publicKey;

  /// Listen port the kernel actually bound, falling back to the configured
  /// one.
  int get effectiveListenPort =>
      live?.listenPort ?? listenPort ?? wireGuardDefaultListenPort;

  /// True when the listen port is explicitly known from UCI or live state
  /// (not merely the implicit 51820 default).
  bool get listenPortKnown => live?.listenPort != null || listenPort != null;

  /// Peers with a recent-or-any live handshake, i.e. configured peers that
  /// the kernel also reports.
  Iterable<WireGuardPeerStatus> get connectedPeers =>
      peers.where((p) => p.lastHandshake != null && p.lastHandshake! > 0);

  int get peerCount => peers.length;

  /// Whether this interface is up. When the network interface dump reported
  /// the link state, that wins; otherwise the kernel reporting the interface
  /// in `getWgInstances` is the best signal available.
  bool get isUp => linkUp ?? (live != null);

  /// Whether [isUp] is known. False when the live read failed and the tunnel
  /// is not confirmed by the kernel, so the UI says "Unavailable" rather than
  /// claiming the tunnel is down. A successful live read that omitted the
  /// interface means it is down.
  bool get statusKnown => live != null || !liveUnavailable;

  /// Displayed firewall mark: with live data present, its value (including
  /// null for an explicit `off`) wins; only fall back to UCI when there is no
  /// live instance.
  String? get displayedFwmark => live != null ? live!.fwmark : fwmark;

  /// Peers enabled and connected right now; 0 when live status is unknown.
  int connectedPeerCountAt(int nowSeconds) => statusKnown
      ? peers.where((p) => !p.disabled && p.isConnectedAt(nowSeconds)).length
      : 0;

  WireGuardTunnel copyWith({
    String? name,
    String? section,
    String? device,
    String? description,
    String? publicKey,
    String? privateKey,
    int? listenPort,
    List<String>? addresses,
    int? mtu,
    String? fwmark,
    bool? nohostroute,
    String? tunlink,
    List<String>? ip6prefix,
    bool? disabled,
    List<WireGuardPeerStatus>? peers,
    WireGuardLiveInstance? live,
    bool? liveUnavailable,
    bool? linkUp,
  }) => WireGuardTunnel(
    name: name ?? this.name,
    section: section ?? this.section,
    device: device ?? this.device,
    description: description ?? this.description,
    publicKey: publicKey ?? this.publicKey,
    privateKey: privateKey ?? this.privateKey,
    listenPort: listenPort ?? this.listenPort,
    addresses: addresses ?? this.addresses,
    mtu: mtu ?? this.mtu,
    fwmark: fwmark ?? this.fwmark,
    nohostroute: nohostroute ?? this.nohostroute,
    tunlink: tunlink ?? this.tunlink,
    ip6prefix: ip6prefix ?? this.ip6prefix,
    disabled: disabled ?? this.disabled,
    peers: peers ?? this.peers,
    live: live ?? this.live,
    liveUnavailable: liveUnavailable ?? this.liveUnavailable,
    linkUp: linkUp ?? this.linkUp,
  );

  @override
  String toString() =>
      'WireGuardTunnel(name: $name, section: $section, device: $device, '
      'description: $description, listenPort: $listenPort, '
      'addresses: $addresses, mtu: $mtu, disabled: $disabled, '
      'peers: ${peers.length}, live: ${live != null}, '
      'liveUnavailable: $liveUnavailable, '
      'publicKey: ${_redactKey(effectivePublicKey)}, '
      'privateKey: ${_redactKey(privateKey)})';
}

/// A configured peer (`config wireguard_<iface>`) merged with its live state.
@immutable
class WireGuardPeerStatus {
  const WireGuardPeerStatus({
    required this.publicKey,
    this.section,
    this.interfaceSection,
    this.description,
    this.privateKey,
    this.presharedKey,
    this.allowedIps = const [],
    this.routeAllowedIps = false,
    this.endpointHost,
    this.endpointPort,
    this.persistentKeepalive,
    this.disabled = false,
    this.origin = WireGuardPeerOrigin.configured,
    this.live,
  });

  /// The peer's public key. Empty only for a malformed config section.
  final String publicKey;

  /// UCI section name of the peer, e.g. `wgclient1`. Null for a live-only
  /// peer.
  final String? section;

  /// The interface section this peer belongs to (`wg0`). Null when the peer
  /// is live-only.
  final String? interfaceSection;

  /// `description` from UCI, or the live peer's `name`.
  final String? description;

  /// Stored client private key (LuCI keeps it so a config can be re-shown).
  /// Never printed by [toString].
  final String? privateKey;

  /// Optional preshared key. Never printed by [toString].
  final String? presharedKey;

  /// `allowed_ips` from UCI; the live peer's list when the config has none
  /// (ucode suppresses `allowed_ips` for peers with endpoint `(none)`).
  final List<String> allowedIps;

  final bool routeAllowedIps;
  final String? endpointHost;
  final int? endpointPort;

  /// Parsed keepalive interval in seconds; null means `off` / unset.
  final int? persistentKeepalive;

  final bool disabled;
  final WireGuardPeerOrigin origin;

  /// Live kernel data for this peer, when present.
  final WireGuardLivePeer? live;

  bool get isConfigured => origin == WireGuardPeerOrigin.configured;

  /// Human-readable name: description, else a shortened key.
  String get displayName {
    final d = description?.trim();
    if (d != null && d.isNotEmpty) return d;
    return shortKey(publicKey);
  }

  /// Live `endpoint` (`host:port` or `[v6]:port`), or the configured host and
  /// port joined. Null when neither knows one.
  String? get effectiveEndpoint {
    final liveEndpoint = live?.endpoint;
    if (liveEndpoint != null && liveEndpoint.isNotEmpty) return liveEndpoint;
    final host = endpointHost;
    if (host == null || host.isEmpty) return null;
    final port = endpointPort;
    if (port == null) return host;
    return host.contains(':') ? '[$host]:$port' : '$host:$port';
  }

  /// Live handshake epoch in seconds since the Unix epoch, 0 when never
  /// accepted, null when there is no live data.
  int? get lastHandshake => live?.lastHandshake;

  /// True when the kernel has seen a handshake from this peer at all
  /// (positive epoch). Does not consider how old it is; see [isConnectedAt].
  bool get hasHandshake {
    final h = lastHandshake;
    return h != null && h > 0;
  }

  /// True when the peer completed a handshake within
  /// [wireGuardHandshakeFreshness] before [now] (epoch seconds). An epoch of
  /// 0 (never) or an older handshake is not connected; a clock that lags
  /// the router (handshake in the future) is treated as recent.
  bool isConnectedAt(int nowSeconds) {
    final h = lastHandshake;
    if (h == null || h <= 0) return false;
    final age = nowSeconds - h;
    return age <= wireGuardHandshakeFreshness.inSeconds;
  }

  int? get transferRx => live?.transferRx;
  int? get transferTx => live?.transferTx;

  /// When the last handshake happened, or null if never / no live data.
  DateTime? get lastHandshakeTime {
    final h = lastHandshake;
    if (h == null || h <= 0) return null;
    return DateTime.fromMillisecondsSinceEpoch(h * 1000);
  }

  /// Keepalive to show: the live value when reported (including an explicit
  /// `0` for `off`), else the configured one.
  int? get effectivePersistentKeepalive {
    final livePeer = live;
    if (livePeer != null && livePeer.persistentKeepalive != null) {
      return livePeer.persistentKeepalive;
    }
    return persistentKeepalive;
  }

  WireGuardPeerStatus copyWith({
    String? publicKey,
    String? section,
    String? interfaceSection,
    String? description,
    String? privateKey,
    String? presharedKey,
    List<String>? allowedIps,
    bool? routeAllowedIps,
    String? endpointHost,
    int? endpointPort,
    int? persistentKeepalive,
    bool? disabled,
    WireGuardPeerOrigin? origin,
    WireGuardLivePeer? live,
    bool clearPrivateKey = false,
  }) => WireGuardPeerStatus(
    publicKey: publicKey ?? this.publicKey,
    section: section ?? this.section,
    interfaceSection: interfaceSection ?? this.interfaceSection,
    description: description ?? this.description,
    privateKey: clearPrivateKey ? null : (privateKey ?? this.privateKey),
    presharedKey: presharedKey ?? this.presharedKey,
    allowedIps: allowedIps ?? this.allowedIps,
    routeAllowedIps: routeAllowedIps ?? this.routeAllowedIps,
    endpointHost: endpointHost ?? this.endpointHost,
    endpointPort: endpointPort ?? this.endpointPort,
    persistentKeepalive: persistentKeepalive ?? this.persistentKeepalive,
    disabled: disabled ?? this.disabled,
    origin: origin ?? this.origin,
    live: live ?? this.live,
  );

  @override
  String toString() =>
      'WireGuardPeerStatus(section: $section, '
      'publicKey: ${_redactKey(publicKey)}, description: $description, '
      'allowedIps: $allowedIps, endpoint: $effectiveEndpoint, '
      'disabled: $disabled, lastHandshake: $lastHandshake, '
      'rx: $transferRx, tx: $transferTx, '
      'privateKey: ${_redactKey(privateKey)}, '
      'presharedKey: ${_redactKey(presharedKey)})';
}

/// One live peer from `luci.wireguard.getWgInstances`.
@immutable
class WireGuardLivePeer {
  const WireGuardLivePeer({
    required this.publicKey,
    this.name,
    this.endpoint,
    this.allowedIps = const [],
    this.lastHandshake = 0,
    this.transferRx,
    this.transferTx,
    this.persistentKeepalive,
  });

  final String publicKey;
  final String? name;

  /// `host:port`, `[v6]:port`, or `(none)`.
  final String? endpoint;
  final List<String> allowedIps;

  /// Seconds since the Unix epoch; 0 when no handshake has happened.
  final int lastHandshake;
  final int? transferRx;
  final int? transferTx;

  /// Seconds; 0 for an explicit `off`, null when the kernel did not report
  /// a value (or it was unparseable).
  final int? persistentKeepalive;

  @override
  String toString() =>
      'WireGuardLivePeer(publicKey: ${_redactKey(publicKey)}, name: $name, '
      'endpoint: $endpoint, lastHandshake: $lastHandshake, '
      'rx: $transferRx, tx: $transferTx, '
      'keepalive: $persistentKeepalive)';
}

/// One live interface from `luci.wireguard.getWgInstances`.
@immutable
class WireGuardLiveInstance {
  const WireGuardLiveInstance({
    required this.name,
    this.publicKey,
    this.listenPort,
    this.fwmark,
    this.peers = const [],
  });

  /// The map key in the RPC response, e.g. `wg0`.
  final String name;
  final String? publicKey;
  final int? listenPort;
  final String? fwmark;
  final List<WireGuardLivePeer> peers;

  WireGuardLivePeer? peerByKey(String publicKey) {
    for (final p in peers) {
      if (p.publicKey == publicKey) return p;
    }
    return null;
  }

  @override
  String toString() =>
      'WireGuardLiveInstance(name: $name, '
      'publicKey: ${_redactKey(publicKey)}, listenPort: $listenPort, '
      'fwmark: $fwmark, peers: ${peers.length})';
}

/// The parsed `network` config: every WireGuard tunnel with its configured
/// peers, independent of live state.
@immutable
class WireGuardConfig {
  const WireGuardConfig({this.tunnels = const []});

  static const WireGuardConfig empty = WireGuardConfig();

  final List<WireGuardTunnel> tunnels;

  bool get isEmpty => tunnels.isEmpty;
  bool get isNotEmpty => tunnels.isNotEmpty;

  /// Parses a `uci.get network` `values` map.
  ///
  /// - Interfaces are sections with `.type == 'interface'` and
  ///   `proto == 'wireguard'`. Their section name is usually the interface
  ///   name (`wg0`); both are kept.
  /// - Peer sections have `.type == 'wireguard_<ifaceSection>'` — the literal
  ///   section name, not a fixed type. Peers whose interface section does not
  ///   exist are ignored rather than invented as tunnels.
  /// - Peer sections with no usable `public_key` cannot match a live peer
  ///   and are dropped silently.
  /// - UCI list options may arrive as a list or a space-separated string;
  ///   `uciList` handles both.
  static WireGuardConfig parse(Map<String, dynamic> values) {
    final tunnels = <String, WireGuardTunnel>{};
    final peersByTunnel = <String, List<WireGuardPeerStatus>>{};

    for (final entry in values.entries) {
      final raw = entry.value;
      if (raw is! Map) continue;
      final section = Map<String, dynamic>.from(raw);
      if (section['.type'] != 'interface') continue;
      if (section['proto']?.toString().trim().toLowerCase() != 'wireguard') {
        continue;
      }
      tunnels[entry.key] = WireGuardTunnel(
        name: uciText(section['.name']) ?? entry.key,
        section: entry.key,
        device: uciText(section['device']) ?? uciText(section['ifname']),
        description: uciText(section['description']),
        publicKey: uciText(section['public_key']),
        privateKey: uciText(section['private_key']),
        listenPort: _intOrNull(section['listen_port']),
        addresses: uciList(section['addresses']),
        mtu: _intOrNull(section['mtu']),
        fwmark: normalizeWireGuardFwmark(section['fwmark']),
        nohostroute: uciBool(section['nohostroute']),
        tunlink: uciText(section['tunlink']),
        ip6prefix: uciList(section['ip6prefix']),
        disabled: uciBool(section['disabled']),
      );
      peersByTunnel[entry.key] = <WireGuardPeerStatus>[];
    }

    if (tunnels.isEmpty) return const WireGuardConfig();

    for (final entry in values.entries) {
      final raw = entry.value;
      if (raw is! Map) continue;
      final section = Map<String, dynamic>.from(raw);
      final type = section['.type']?.toString();
      if (type == null || !type.startsWith('wireguard_')) continue;
      final ifaceSection = type.substring('wireguard_'.length);
      final peers = peersByTunnel[ifaceSection];
      if (peers == null) continue;

      final publicKey = uciText(section['public_key']);
      if (publicKey == null || publicKey.isEmpty) continue;

      final keepaliveRaw = section['persistent_keepalive'];
      final keepaliveText = uciText(keepaliveRaw)?.toLowerCase();
      final keepalive = keepaliveText == null || keepaliveText == 'off'
          ? null
          : int.tryParse(keepaliveText);

      peers.add(
        WireGuardPeerStatus(
          publicKey: publicKey,
          section: entry.key,
          interfaceSection: ifaceSection,
          description: uciText(section['description']),
          privateKey: uciText(section['private_key']),
          presharedKey: uciText(section['preshared_key']),
          allowedIps: uciList(section['allowed_ips']),
          routeAllowedIps: uciBool(section['route_allowed_ips']),
          endpointHost: uciText(section['endpoint_host']),
          endpointPort: _intOrNull(section['endpoint_port']),
          persistentKeepalive: keepalive,
          disabled: uciBool(section['disabled']),
        ),
      );
    }

    return WireGuardConfig(
      tunnels: List.unmodifiable([
        for (final entry in tunnels.entries)
          entry.value.copyWith(
            peers: List.unmodifiable(peersByTunnel[entry.key]!),
          ),
      ]),
    );
  }

  /// Merges the UCI config with live status.
  ///
  /// - Tunnels keep their UCI order; live-only instances are appended in RPC
  ///   order.
  /// - Live peers are matched to configured peers by public key. Configured
  ///   peers with no live match keep their config data (they may simply be
  ///   down); live peers with no config section become
  ///   [WireGuardPeerOrigin.liveOnly].
  /// - When [live] is null and [liveUnavailable] is true, every tunnel is
  ///   marked [WireGuardTunnel.liveUnavailable].
  static List<WireGuardTunnel> merge(
    WireGuardConfig config, {
    Map<String, WireGuardLiveInstance>? live,
    bool liveUnavailable = false,
    Map<String, bool>? interfaceUp,
  }) {
    final liveByName = live ?? const <String, WireGuardLiveInstance>{};
    final matchedLive = <String>{};
    final out = <WireGuardTunnel>[];

    for (final tunnel in config.tunnels) {
      // Match by kernel device/ifname first (the live RPC is keyed by the
      // kernel name, e.g. `option device 'wg0'` while the section may be
      // `vpn`), then the section name, then the configured name.
      final candidates = <String>[
        if ((tunnel.device ?? '').trim().isNotEmpty) tunnel.device!.trim(),
        if ((tunnel.section ?? '').trim().isNotEmpty) tunnel.section!.trim(),
        tunnel.name,
      ];
      WireGuardLiveInstance? instance;
      String? matchedKey;
      for (final key in candidates) {
        if (matchedLive.contains(key)) continue;
        final found = liveByName[key];
        if (found != null) {
          instance = found;
          matchedKey = key;
          break;
        }
      }
      if (matchedKey != null) matchedLive.add(matchedKey);

      final peers = <WireGuardPeerStatus>[];
      final seenKeys = <String>{};
      for (final peer in tunnel.peers) {
        seenKeys.add(peer.publicKey);
        final livePeer = instance?.peerByKey(peer.publicKey);
        peers.add(
          livePeer == null
              ? peer
              : peer.copyWith(
                  // UCI descriptions win; the live name is LuCI's description
                  // at the time the kernel synced, so it is a fallback.
                  description: peer.description ?? _nonEmpty(livePeer.name),
                  allowedIps: peer.allowedIps.isNotEmpty
                      ? peer.allowedIps
                      : livePeer.allowedIps,
                  live: livePeer,
                ),
        );
      }
      if (instance != null) {
        for (final livePeer in instance.peers) {
          if (seenKeys.contains(livePeer.publicKey)) continue;
          peers.add(
            WireGuardPeerStatus(
              publicKey: livePeer.publicKey,
              description: _nonEmpty(livePeer.name),
              allowedIps: livePeer.allowedIps,
              origin: WireGuardPeerOrigin.liveOnly,
              live: livePeer,
            ),
          );
        }
      }

      out.add(
        tunnel.copyWith(
          live: instance,
          liveUnavailable: liveUnavailable && instance == null,
          linkUp: interfaceUp == null
              ? null
              : (interfaceUp[matchedKey] ??
                    interfaceUp[tunnel.device] ??
                    interfaceUp[tunnel.name]),
          peers: peers,
        ),
      );
    }

    for (final entry in liveByName.entries) {
      if (matchedLive.contains(entry.key)) continue;
      // Also skip an instance whose own name matches a matched live key
      // (e.g. map keyed differently from the instance's `name`).
      if (matchedLive.contains(entry.value.name)) continue;
      final instance = entry.value;
      out.add(
        WireGuardTunnel(
          name: instance.name,
          publicKey: instance.publicKey,
          listenPort: instance.listenPort,
          live: instance,
          linkUp: interfaceUp == null
              ? null
              : (interfaceUp[instance.name] ?? interfaceUp[entry.key]),
          peers: [
            for (final p in instance.peers)
              WireGuardPeerStatus(
                publicKey: p.publicKey,
                description: _nonEmpty(p.name),
                allowedIps: p.allowedIps,
                origin: WireGuardPeerOrigin.liveOnly,
                live: p,
              ),
          ],
        ),
      );
    }

    return List.unmodifiable(out);
  }
}

int? _intOrNull(dynamic value) {
  if (value == null) return null;
  if (value is int) return value;
  if (value is num) return value.toInt();
  final text = value is List && value.isNotEmpty
      ? value.first.toString()
      : value.toString();
  return int.tryParse(text.trim());
}

/// Normalizes a UCI or live `fwmark` value: `off`, `(none)`, `""` and
/// `0`/`0x0` mean "unset" (null). Returns the trimmed original otherwise.
String? normalizeWireGuardFwmark(Object? value) {
  final text = _nonEmpty(value?.toString());
  if (text == null) return null;
  final lower = text.toLowerCase();
  if (lower == 'off' || lower == '(none)' || lower == '0' || lower == '0x0') {
    return null;
  }
  return text;
}

/// Normalizes an `allowed_ips` value: accepts a list of CIDRs or a single
/// scalar string (possibly space-separated, as UCI stores list options).
List<String> normalizeWireGuardAllowedIps(Object? allowed) {
  final out = <String>[];
  final tokens = switch (allowed) {
    List() => [
      for (final item in allowed)
        if (item != null) item.toString(),
    ],
    String() => allowed.split(RegExp(r'\s+')),
    _ => const <String>[],
  };
  for (final token in tokens) {
    for (final part in token.trim().split(RegExp(r'\s+'))) {
      final s = part.trim();
      if (s.isEmpty || s == '(none)' || s == 'N/A') continue;
      out.add(s);
    }
  }
  return out;
}

/// Parses live `luci.wireguard.getWgInstances` data into the typed live
/// instance first, throwing [FormatException] on a malformed shape (non-map
/// root, non-object interface, bad `peers` type, non-object peer entry).
///
/// Accepts both response shapes: real LuCI (ucode) with `peers` as a **list**
/// of maps carrying `public_key` and `latest_handshake`, and the older
/// map-of-public-key -> peer shape with `last_handshake`. Peer keys fall back
/// to the map key, zero-peer interfaces keep their metadata, and `(none)` /
/// empty entries are dropped from `allowed_ips` and `endpoint`.
Map<String, WireGuardLiveInstance> parseWireGuardInstances(dynamic data) {
  if (data is! Map) {
    throw const FormatException('getWgInstances: expected an object');
  }
  final out = <String, WireGuardLiveInstance>{};

  for (final entry in data.entries) {
    final name = entry.key.toString();
    final raw = entry.value;
    if (raw is! Map) {
      throw FormatException(
        'getWgInstances: interface "$name" is not an object',
      );
    }
    final map = Map<String, dynamic>.from(raw);
    final rawPeers = map['peers'];
    final peers = <String, WireGuardLivePeer>{};
    if (rawPeers is List) {
      for (final peer in rawPeers) {
        if (peer is! Map) {
          throw const FormatException('getWgInstances: peer is not an object');
        }
        final peerMap = Map<String, dynamic>.from(peer);
        final key = _nonEmptyString(peerMap['public_key']);
        // Malformed peer entry: skip it rather than failing the instance.
        if (key == null || peers.containsKey(key)) continue;
        peers[key] = _parseLivePeer(key, peerMap);
      }
    } else if (rawPeers is Map) {
      for (final peerEntry in rawPeers.entries) {
        final peer = peerEntry.value;
        if (peer is! Map) {
          throw const FormatException(
            'getWgInstances: legacy peer entry is not an object',
          );
        }
        final peerMap = Map<String, dynamic>.from(peer);
        final key =
            _nonEmptyString(peerMap['public_key']) ??
            _nonEmptyString(peerEntry.key.toString());
        if (key == null || peers.containsKey(key)) continue;
        peers[key] = _parseLivePeer(key, peerMap);
      }
    } else if (rawPeers != null) {
      throw const FormatException(
        'getWgInstances: peers is not a list or object',
      );
    }

    final instanceName =
        _nonEmptyString(map['interface']) ??
        _nonEmptyString(map['name']) ??
        name;
    out[instanceName] = WireGuardLiveInstance(
      name: instanceName,
      publicKey: _nonEmptyString(map['public_key']),
      listenPort: _parseInt(map['listen_port']),
      fwmark: normalizeWireGuardFwmark(map['fwmark']),
      peers: List.unmodifiable(peers.values),
    );
  }
  return out;
}

WireGuardLivePeer _parseLivePeer(String publicKey, Map<String, dynamic> raw) {
  final endpoint = _nonEmptyString(raw['endpoint']);
  return WireGuardLivePeer(
    publicKey: publicKey,
    name: _nonEmptyString(raw['name']),
    endpoint: endpoint == null || endpoint == '(none)' || endpoint == 'N/A'
        ? null
        : endpoint,
    allowedIps: List.unmodifiable(
      normalizeWireGuardAllowedIps(raw['allowed_ips']),
    ),
    lastHandshake:
        _parseInt(raw['latest_handshake']) ??
        _parseInt(raw['last_handshake']) ??
        0,
    transferRx: _parseInt(raw['transfer_rx']),
    transferTx: _parseInt(raw['transfer_tx']),
    persistentKeepalive: _parseKeepalive(raw['persistent_keepalive']),
  );
}

String? _nonEmptyString(Object? value) {
  if (value == null) return null;
  final text = value.toString().trim();
  return text.isEmpty ? null : text;
}

int? _parseInt(Object? value) {
  if (value == null) return null;
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse(value.toString().trim());
}

/// Parses a live `persistent_keepalive`: `off` (and `0`) normalize to `0`
/// so an explicit off is distinguishable from a missing/unparseable value
/// (null), which falls back to the configured keepalive.
int? _parseKeepalive(Object? value) {
  if (value == null) return null;
  if (value is num) return value.toInt();
  final text = value.toString().trim().toLowerCase();
  if (text.isEmpty) return null;
  if (text == 'off') return 0;
  return int.tryParse(text);
}

String? _nonEmpty(String? value) {
  final trimmed = value?.trim();
  return trimmed == null || trimmed.isEmpty ? null : trimmed;
}

/// Shortens a WireGuard key for display: first 8 and last 8 characters.
String shortKey(String key) {
  final k = key.trim();
  if (k.isEmpty) return 'Unknown';
  if (k.length <= 16) return k;
  return '${k.substring(0, 8)}...${k.substring(k.length - 8)}';
}

/// Never prints a key's contents; only whether one is set.
String _redactKey(String? key) {
  if (key == null || key.isEmpty) return 'null';
  return '<redacted ${key.length} chars>';
}

/// Convenience for tests and callers: whether [key] looks like a 44-char
/// Base64 WireGuard key.
bool looksLikeWireGuardKey(String key) =>
    RegExp(r'^[A-Za-z0-9+/]{43}=$').hasMatch(key);

/// The legacy, Interfaces/dashboard-shaped payload built from live instances:
/// `interface -> {interface, peers: {public_key -> {...}}}`.
///
/// Unlike [parseWireGuardInstances] this keeps the old behaviour of omitting
/// an interface with no live peers, because the Interfaces page renders peer
/// groups only when there are peers to show.
Map<String, dynamic>? wireGuardPeersPayload(
  Map<String, WireGuardLiveInstance> instances, {
  required String interface,
}) {
  final wireguardData = <String, dynamic>{};
  for (final entry in instances.entries) {
    final peers = <String, dynamic>{};
    for (final peer in entry.value.peers) {
      peers[peer.publicKey] = wireGuardPeerPayload(peer);
    }
    if (peers.isEmpty) continue;
    wireguardData[entry.key] = {'interface': entry.key, 'peers': peers};
  }
  if (interface.isEmpty) return wireguardData;
  final target = wireguardData[interface];
  return target is Map<String, dynamic> ? target : null;
}

/// One live peer in the legacy Interfaces/dashboard payload shape.
Map<String, dynamic> wireGuardPeerPayload(WireGuardLivePeer peer) => {
  'public_key': peer.publicKey,
  'endpoint': peer.endpoint ?? 'N/A',
  'last_handshake': peer.lastHandshake,
  if (peer.name != null && peer.name!.isNotEmpty) 'name': peer.name,
  'allowed_ips': normalizeWireGuardAllowedIps(peer.allowedIps),
  'transfer_rx': ?peer.transferRx,
  'transfer_tx': ?peer.transferTx,
  'persistent_keepalive': ?peer.persistentKeepalive,
};
