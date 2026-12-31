import 'dart:convert';
import 'dart:math';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:luci_mobile/services/interfaces/api_service_interface.dart';
import 'package:luci_mobile/config/app_config.dart';
import 'package:luci_mobile/models/service_status.dart';
import 'package:luci_mobile/models/station_info.dart';
import 'package:luci_mobile/models/wireguard_config.dart';
import 'package:luci_mobile/services/api_service.dart' show RpcException;

/// Reviewer-mode scenarios for the parts a router can be in a different state
/// from the stock demo router.
enum MockScenario {
  /// Everything installed and permitted.
  normal,

  /// `luci-proto-wireguard` is not installed: `luci.wireguard.getWgInstances`
  /// answers ubus status 4 ("Not found") while the `network` config still has
  /// `wg0` and its peers, exactly the state observed on OpenWrt 25.12 before
  /// installing the package. Lets the missing-module gate and Install flow be
  /// exercised without a router.
  wireGuardModuleMissing,
}

/// Reviewer-mode mock backend.
///
/// [scenario] injects a router state that differs from the stock demo router
/// (see [MockScenario]). Tests and reviewer builds can pass it directly;
/// [MockScenario.normal] is the default. Every successful `file.exec` reply
/// has the real rpcd shape `[0, {code, stdout, stderr}]`.
class MockApiService implements IApiService {
  MockApiService({this.scenario = MockScenario.normal});

  final MockScenario scenario;

  /// Packages "installed" through [systemExec] during this mock session.
  /// Installing `luci-proto-wireguard` flips the missing-module scenario to
  /// present, so the Install → refresh → available flow is demoable and
  /// testable end to end.
  final Set<String> _installedPackages = <String>{};

  bool get _wireGuardModuleMissing =>
      scenario == MockScenario.wireGuardModuleMissing &&
      !_installedPackages.contains('luci-proto-wireguard');

  /// Marks [packages] as installed, as a successful package-manager run
  /// would. Exposed for tests that want to simulate an external install.
  @visibleForTesting
  void markPackagesInstalled(Iterable<String> packages) {
    _installedPackages.addAll(packages);
  }

  static final Random _random = Random();
  static int _baseUptime = 86400; // Base uptime of 1 day
  static int _baseRxBytes = 1234567890;
  static int _baseTxBytes = 987654321;
  static int _baseRxPackets = 12345;
  static int _baseTxPackets = 9876;
  // Scan cancellation token — incremented by cancelScan().
  int _scanToken = 0;

  // Staged-but-unapplied UCI changes, config -> rows of
  // [op, section, option?, value?]. Mutated by uciSet/uciAdd/uciDelete and
  // drained by uciApply/uciCommit/uciRevert, so that the unsaved-changes
  // affordance and the apply flow are exercisable in reviewer mode.
  final Map<String, List<List<String>>> _stagedChanges = {};

  // Set between uciApply(rollback: true) and uciConfirm.
  bool _applyAwaitingConfirm = false;

  /// Whether a rollback-protected apply is still waiting for a confirm.
  @visibleForTesting
  bool get applyAwaitingConfirm => _applyAwaitingConfirm;

  int _mockSectionCounter = 0;

  void _stage(String config, List<String> row) {
    _stagedChanges.putIfAbsent(config, () => <List<String>>[]).add(row);
  }

  // An in-memory UCI store: config -> section -> {option: value}. Seeded
  // lazily from the fixtures, then mutated by uciSet/uciAdd/uciDelete and read
  // back by uci.get. Without this a reviewer taps a toggle and watches it snap
  // straight back, because every write would be forgotten.
  final Map<String, Map<String, Map<String, dynamic>>> _uciOverlay = {};

  // Pre-write snapshots so uci.revert can restore.
  final Map<String, Map<String, Map<String, dynamic>>> _uciSnapshots = {};

  static Map<String, Map<String, dynamic>> _deepCopyConfig(
    Map<String, Map<String, dynamic>> src,
  ) => {
    for (final entry in src.entries)
      entry.key: Map<String, dynamic>.from(entry.value),
  };

  /// Loads [config] into the overlay on first touch, from its fixture.
  Future<Map<String, Map<String, dynamic>>?> _loadUciConfig(
    String config,
  ) async {
    final existing = _uciOverlay[config];
    if (existing != null) return existing;

    final file = _getMockDataFile('uci', 'get', {'config': config});
    if (file == null) return null;
    try {
      final raw = jsonDecode(
        await rootBundle.loadString('${AppConfig.mockDataPath}$file'),
      );
      final values = raw is Map ? raw['values'] : null;
      final sections = <String, Map<String, dynamic>>{};
      if (values is Map) {
        for (final entry in values.entries) {
          if (entry.value is Map) {
            sections[entry.key.toString()] = Map<String, dynamic>.from(
              entry.value as Map,
            );
          }
        }
      }
      _uciOverlay[config] = sections;
      return sections;
    } catch (e) {
      debugPrint('MockApiService: failed to seed uci overlay for $config: $e');
      return null;
    }
  }

  /// Captures [config] before its first staged write so revert can undo it.
  void _snapshotUci(String config) {
    final current = _uciOverlay[config];
    if (current == null) return;
    _uciSnapshots.putIfAbsent(config, () => _deepCopyConfig(current));
  }

  void _restoreUci(String config) {
    final snap = _uciSnapshots.remove(config);
    if (snap != null) _uciOverlay[config] = snap;
  }

  /// Serves `uci.get` out of the overlay, or null when this is not a
  /// config-scoped uci.get.
  Future<dynamic> _uciGetFromOverlay(
    String object,
    String method,
    Map<String, dynamic>? params,
  ) async {
    if (object != 'uci' || method != 'get') return null;
    final config = params?['config']?.toString();
    if (config == null) return null;
    final sections = await _loadUciConfig(config);
    if (sections == null) return null;
    return [
      0,
      {
        'values': {
          for (final entry in sections.entries)
            entry.key: Map<String, dynamic>.from(entry.value),
        },
      },
    ];
  }

  static int _baseLanRxBytes = 2345678901;
  static int _baseLanTxBytes = 1876543210;
  static int _baseLanRxPackets = 23456;
  static int _baseLanTxPackets = 18765;
  @override
  Future<String> login(
    String ipAddress,
    String username,
    String password,
    bool useHttps, {
    BuildContext? context,
  }) async {
    // Simulate a short delay for realism
    await Future.delayed(const Duration(milliseconds: 500));

    // Always return a mock sysauth token
    return 'mock_sysauth_token_12345';
  }

  /// Answers `file.exec` for nlbwmon's accounting helper, so the traffic
  /// screen has real-shaped rows in reviewer mode instead of an empty table.
  dynamic _mockNlbwmon(Map<String, dynamic>? params) {
    final args = params?['params'];
    final list = args is List
        ? [for (final a in args) a.toString()]
        : <String>[];
    if (list.isEmpty) return null;
    if (list.first == 'periods') {
      return [
        0,
        {'code': 0, 'stdout': '{ "periods": [ "2026-09-01" ] }', 'stderr': ''},
      ];
    }
    if (list.first != 'download') return null;
    return [
      0,
      {
        'code': 0,
        'stdout':
            '{"columns":["mac","ip","conns","rx_bytes","rx_pkts","tx_bytes",'
            '"tx_pkts"],"data":['
            '["a4:83:e7:2b:11:04","192.168.1.115",412,8402334721,6120044,'
            '412883912,2904113],'
            '["3c:22:fb:91:aa:17","192.168.1.132",188,2140998233,1704221,'
            '98221044,812004],'
            '["dc:a6:32:7f:0c:52","192.168.1.148",76,318442901,264118,'
            '44219883,318442]]}',
        'stderr': '',
      },
    ];
  }

  @override
  Future<dynamic> call(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String object,
    required String method,
    Map<String, dynamic>? params,
    BuildContext? context,
  }) async {
    // Simulate a short delay for realism
    await Future.delayed(const Duration(milliseconds: 200));

    final endpointKey = '$object.$method';

    try {
      // uci.get must reflect writes made this session, so it is served from
      // the overlay rather than straight off the fixture.
      final overlaid = await _uciGetFromOverlay(object, method, params);
      if (overlaid != null) return overlaid;

      if (object == 'luci.wireguard' && _wireGuardModuleMissing) {
        return [4, 'Command failed: Not found'];
      }

      if (object == 'file' &&
          method == 'exec' &&
          (params?['command']?.toString() ?? '').contains('nlbwmon-action')) {
        final nlbw = _mockNlbwmon(params);
        if (nlbw != null) return nlbw;
      }

      // Return appropriate mock data based on object and method
      final mockDataFile = _getMockDataFile(object, method, params);

      if (mockDataFile != null) {
        try {
          final jsonString = await rootBundle.loadString(
            '${AppConfig.mockDataPath}$mockDataFile',
          );
          final jsonData = jsonDecode(jsonString);
          return [0, _formatMockData(endpointKey, jsonData)];
        } catch (e) {
          // Log file loading error and fall back to default data
          debugPrint(
            'MockApiService: Failed to load mock data file "$mockDataFile" for endpoint "$endpointKey": $e',
          );
          return _getDefaultMockData(object, method);
        }
      }

      // No mock file mapped, use default data
      final defaultData = _getDefaultMockData(object, method);
      if (defaultData[1] is Map && (defaultData[1] as Map).isEmpty) {
        debugPrint(
          'MockApiService: No mock data available for endpoint "$endpointKey", returning empty response',
        );
      }
      return defaultData;
    } catch (e) {
      // Catch-all error handler
      debugPrint(
        'MockApiService: Unexpected error for endpoint "$endpointKey": $e',
      );
      return [1, 'Mock service error: $e']; // Return error response
    }
  }

  // Simplified call method for reviewer mode
  @override
  Future<dynamic> callSimple(
    String object,
    String method,
    Map<String, dynamic> params,
  ) async {
    // Simulate a short delay for realism
    await Future.delayed(const Duration(milliseconds: 200));

    final endpointKey = '$object.$method';

    try {
      // uci.get must reflect writes made this session, so it is served from
      // the overlay rather than straight off the fixture.
      final overlaid = await _uciGetFromOverlay(object, method, params);
      if (overlaid != null) return overlaid;

      if (object == 'luci.wireguard' && _wireGuardModuleMissing) {
        return [4, 'Command failed: Not found'];
      }

      if (object == 'file' &&
          method == 'exec' &&
          (params['command']?.toString() ?? '').contains('nlbwmon-action')) {
        final nlbw = _mockNlbwmon(params);
        if (nlbw != null) return nlbw;
      }

      // Return appropriate mock data based on object and method
      final mockDataFile = _getMockDataFile(object, method, params);

      if (mockDataFile != null) {
        try {
          final jsonString = await rootBundle.loadString(
            '${AppConfig.mockDataPath}$mockDataFile',
          );
          final jsonData = jsonDecode(jsonString);
          return [0, _formatMockData(endpointKey, jsonData)];
        } catch (e) {
          // Log file loading error and fall back to default data
          debugPrint(
            'MockApiService: Failed to load mock data file "$mockDataFile" for endpoint "$endpointKey": $e',
          );
          return _getDefaultMockData(object, method);
        }
      }

      // No mock file mapped, use default data
      final defaultData = _getDefaultMockData(object, method);
      if (defaultData[1] is Map && (defaultData[1] as Map).isEmpty) {
        debugPrint(
          'MockApiService: No mock data available for endpoint "$endpointKey", returning empty response',
        );
      }
      return defaultData;
    } catch (e) {
      // Catch-all error handler
      debugPrint(
        'MockApiService: Unexpected error for endpoint "$endpointKey": $e',
      );
      return [1, 'Mock service error: $e']; // Return error response
    }
  }

  @override
  Future<bool> reboot(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async {
    // Simulate a short delay for realism
    await Future.delayed(const Duration(seconds: 1));
    // Mock reboot always succeeds
    return true;
  }

  @override
  Future<Map<String, Set<String>>> fetchAssociatedStations() async {
    // Simulate a short delay for realism
    await Future.delayed(const Duration(milliseconds: 300));

    try {
      final jsonString = await rootBundle.loadString(
        '${AppConfig.mockDataPath}associated_stations.json',
      );
      final jsonData = jsonDecode(jsonString);

      final result = <String, Set<String>>{};
      if (jsonData is Map<String, dynamic>) {
        jsonData.forEach((interface, stations) {
          if (stations is List) {
            result[interface] = stations.map((s) => s.toString()).toSet();
          }
        });
      }
      return result;
    } catch (e) {
      // Log error and return comprehensive default mock data
      // Make sure these MAC addresses match some of the DHCP lease MAC addresses
      debugPrint('MockApiService: Failed to load associated stations data: $e');
      return {
        'wlan0': {
          'aa:bb:cc:11:22:33',
          'aa:bb:cc:44:55:66',
          'aa:bb:cc:77:88:99',
          'bb:cc:dd:11:22:33',
          'bb:cc:dd:44:55:66',
          'bb:cc:dd:77:88:99',
        },
        'wlan1': {
          'aa:bb:cc:aa:bb:cc',
          'aa:bb:cc:dd:ee:ff',
          'aa:bb:cc:12:34:56',
          'bb:cc:dd:aa:bb:cc',
          'bb:cc:dd:dd:ee:ff',
          'aa:bb:cc:65:43:21',
        },
      };
    }
  }

  @override
  Future<Map<String, dynamic>> networkInterfaceDump({
    required String ipAddress,
    required String sysauth,
    required bool useHttps,
    BuildContext? context,
  }) async {
    final result = await call(
      ipAddress,
      sysauth,
      useHttps,
      object: 'network.interface',
      method: 'dump',
      params: const {},
    );
    if (result is List && result.length > 1 && result[0] == 0) {
      final data = result[1];
      if (data is Map) return Map<String, dynamic>.from(data);
    }
    throw const RpcException(
      object: 'network.interface',
      method: 'dump',
      detail: 'invalid response',
    );
  }

  @override
  Future<Set<String>> ubusListObjects({
    required String ipAddress,
    required String sysauth,
    required bool useHttps,
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 50));
    final objects = <String>{
      'uci',
      'system',
      'iwinfo',
      'luci-rpc',
      'luci',
      'rc',
      'file',
      'network.interface',
    };
    if (!_wireGuardModuleMissing) objects.add('luci.wireguard');
    return objects;
  }

  @override
  Future<Map<String, WireGuardLiveInstance>> fetchWireGuardInstances({
    required String ipAddress,
    required String sysauth,
    required bool useHttps,
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 200));
    if (_wireGuardModuleMissing) {
      // Matches OpenWrt 25.12 without luci-proto-wireguard: the object is
      // not registered at all.
      throw const RpcException(
        object: 'luci.wireguard',
        method: 'getWgInstances',
        status: 4,
        detail: 'Command failed: Not found',
      );
    }
    final result = await call(
      ipAddress,
      sysauth,
      useHttps,
      object: 'luci.wireguard',
      method: 'getWgInstances',
      params: const {},
    );
    if (result is List && result.length > 1 && result[0] == 0) {
      try {
        return parseWireGuardInstances(result[1]);
      } on FormatException catch (e) {
        throw RpcException(
          object: 'luci.wireguard',
          method: 'getWgInstances',
          detail: e.message,
        );
      }
    }
    throw const RpcException(
      object: 'luci.wireguard',
      method: 'getWgInstances',
      detail: 'invalid response',
    );
  }

  @override
  Future<Map<String, dynamic>?> fetchWireGuardPeers({
    required String ipAddress,
    required String sysauth,
    required bool useHttps,
    required String interface,
    BuildContext? context,
  }) async {
    // Simulate a short delay for realism
    await Future.delayed(const Duration(milliseconds: 300));

    try {
      final instances = await fetchWireGuardInstances(
        ipAddress: ipAddress,
        sysauth: sysauth,
        useHttps: useHttps,
      );
      return wireGuardPeersPayload(instances, interface: interface);
    } catch (e) {
      // Log error and return comprehensive default mock data
      debugPrint('MockApiService: Failed to load WireGuard peers data: $e');
      return {
        interface: {
          'interface': interface,
          'peers': {
            for (final peer in _defaultWireGuardPeers())
              peer.publicKey: {
                'public_key': peer.publicKey,
                'name': ?peer.name,
                'endpoint': peer.endpoint ?? 'N/A',
                'last_handshake': peer.lastHandshake,
                'allowed_ips': peer.allowedIps,
                'transfer_rx': ?peer.transferRx,
                'transfer_tx': ?peer.transferTx,
                'persistent_keepalive': ?peer.persistentKeepalive,
              },
          },
        },
      };
    }
  }

  List<WireGuardLivePeer> _defaultWireGuardPeers() {
    final now = _getVariedTimestamp();
    return [
      WireGuardLivePeer(
        publicKey: 'mock_peer_public_key_1',
        name: 'Laptop',
        endpoint: '192.168.1.150:51821',
        allowedIps: const ['10.10.0.2/32'],
        lastHandshake: now - _random.nextInt(300) - 30,
        transferRx: _random.nextInt(1000000),
        transferTx: _random.nextInt(500000),
        persistentKeepalive: 25,
      ),
      WireGuardLivePeer(
        publicKey: 'mock_peer_public_key_2',
        name: 'Phone',
        endpoint: '192.168.1.151:51822',
        allowedIps: const ['10.10.0.3/32'],
        lastHandshake: now - _random.nextInt(600) - 60,
        transferRx: _random.nextInt(2000000),
        transferTx: _random.nextInt(1000000),
      ),
    ];
  }

  // No HTTP client creation required for mock service when using Dio

  /// Resolves an endpoint to a fixture file.
  ///
  /// [params] matters: `uci.get` and `file.exec` serve completely different
  /// data depending on the config or command asked for, and ignoring that
  /// hands callers the wrong fixture entirely.
  String? _getMockDataFile(
    String object,
    String method,
    Map<String, dynamic>? params,
  ) {
    switch ('$object.$method') {
      case 'uci.get':
        switch (params?['config']) {
          case 'wireless':
            return 'uci_wireless.json';
          case 'dhcp':
            return 'uci_dhcp.json';
          case 'firewall':
            return 'uci_firewall.json';
          case 'system':
            return 'uci_system.json';
          case 'network':
            return 'uci_network.json';
          case 'sqm':
            return 'uci_sqm.json';
          case 'adblock':
            return 'uci_adblock.json';
          case 'upnpd':
            return 'uci_upnpd.json';
          case 'ddns':
            return 'uci_ddns.json';
          default:
            return null;
        }
      case 'iwinfo.assoclist':
        final device = params?['device']?.toString();
        if (device == null) return null;
        return 'assoclist_$device.json';
      case 'file.exec':
        final command = params?['command']?.toString() ?? '';
        // Only the DHCP-lease shell-out is fixture-backed; everything else
        // must fall through rather than be handed lease text.
        if (command.contains('dnsmasq') || command.contains('dhcp')) {
          return 'dhcp_leases.json';
        }
        return null;
    }

    const mockFileMap = {
      'system.board': 'system_board.json',
      'system.info': 'system_info.json',
      // 'network.device': 'network_devices.json', // Use dynamic data for throughput
      'network.interface': 'interface_dump.json',
      'network.interface.dump': 'interface_dump.json',
      'wireless.devices': 'wireless_devices.json',
      'luci.wireguard.getWgInstances': 'wireguard_peers.json',
      'luci-rpc.getNetworkDevices': 'network_devices.json',
      'luci-rpc.getWirelessDevices': 'wireless_devices.json',
      'luci-rpc.getDHCPLeases': 'dhcp_leases.json',
      'luci-rpc.getHostHints': 'host_hints.json',
    };

    return mockFileMap['$object.$method'];
  }

  dynamic _formatMockData(String endpoint, dynamic data) {
    if (endpoint != 'luci-rpc.getDHCPLeases' || data is! Map) return data;

    final leases = <Map<String, dynamic>>[];
    for (final line in (data['stdout'] as String? ?? '').split('\n')) {
      final parts = line.trim().split(RegExp(r'\s+'));
      if (parts.length < 4) continue;
      leases.add({
        'expires': int.tryParse(parts[0]) ?? 0,
        'macaddr': parts[1],
        'ipaddr': parts[2],
        'hostname': parts[3],
        'activetime': 0,
        'leasetime': int.tryParse(parts[0]) ?? 0,
      });
    }
    return {'dhcp_leases': leases};
  }

  dynamic _getDefaultMockData(String object, String method) {
    // Return default mock data based on object and method
    switch ('$object.$method') {
      case 'system.board':
        return [
          0,
          {
            'hostname': 'MockRouter',
            'model': 'Mock Router Model X',
            'release': {
              'distribution': 'OpenWrt',
              'version': '23.05.0',
              'revision': 'r23497-6637af95aa',
              'target': 'mock/generic',
              'description': 'OpenWrt 23.05.0 Mock',
            },
            'kernel': '5.15.134',
            'board_name': 'mock-router-x',
            'system': 'Mock System',
          },
        ];

      case 'system.info':
        final memory = _getVariedMemory();
        return [
          0,
          {
            'uptime': _getVariedUptime(),
            'load': _getVariedLoadAverages(),
            'memory': memory,
            'localtime': _getVariedTimestamp(),
          },
        ];

      case 'network.device':
        final wanStats = _getVariedNetworkStats('eth0');
        final lanStats = _getVariedNetworkStats('br-lan');
        return [
          0,
          {
            'eth0': {'device': 'eth0', 'up': true, 'stats': wanStats},
            'br-lan': {'device': 'br-lan', 'up': true, 'stats': lanStats},
          },
        ];

      case 'network.interface':
        return [
          0,
          [
            {
              'interface': 'wan',
              'up': true,
              'proto': 'dhcp',
              'ipv4-address': [
                {'address': '192.168.1.100', 'mask': 24},
              ],
              'ipv6-address': [],
              'device': 'eth0',
              'dns-server': ['8.8.8.8', '8.8.4.4'],
              'route': [
                {'target': '0.0.0.0', 'mask': 0, 'nexthop': '192.168.1.1'},
              ],
            },
            {
              'interface': 'lan',
              'up': true,
              'proto': 'static',
              'ipv4-address': [
                {'address': '192.168.10.1', 'mask': 24},
              ],
              'ipv6-address': [],
              'device': 'br-lan',
              'dns-server': [],
              'route': [],
            },
          ],
        ];

      case 'wireless.devices':
        return [
          0,
          {
            'radio0': {
              'up': true,
              'channel': 6,
              'frequency': 2437,
              'txpower': 20,
              'country': 'US',
              'interfaces': [
                {
                  'ifname': 'wlan0',
                  'ssid': 'MockWiFi',
                  'encryption': 'psk2',
                  'key': '********',
                  'network': 'lan',
                },
              ],
            },
          },
        ];

      case 'file.exec':
        // A generic successful exec. Lease-reading commands are routed to the
        // lease fixture by _getMockDataFile; everything else must not be
        // handed lease text.
        return [
          0,
          {'stdout': '', 'stderr': '', 'code': 0},
        ];

      case 'luci-rpc.getDHCPLeases':
        // DHCP leases data
        return [
          0,
          {'stdout': _getVariedDhcpLeases(), 'stderr': '', 'code': 0},
        ];

      case 'network.interface.dump':
        // Network interface dump - returns flat map of interfaces with names as keys
        return [
          0,
          {
            'interface': [
              {
                'interface': 'wan',
                'up': true,
                'pending': false,
                'available': true,
                'autostart': true,
                'dynamic': false,
                'proto': 'dhcp',
                'device': 'eth0',
                'metric': 0,
                'dns_metric': 0,
                'delegation': true,
                'ipv4-address': [
                  {'address': '100.64.0.123', 'mask': 24, 'ptpaddress': ''},
                ],
                'ipv6-address': [],
                'ipv6-prefix': [],
                'ipv6-prefix-assignment': [],
                'route': [
                  {
                    'target': '0.0.0.0',
                    'mask': 0,
                    'nexthop': '100.64.0.1',
                    'source': '',
                  },
                ],
                'dns-server': ['8.8.8.8', '8.8.4.4'],
                'dns-search': [],
                'inactive': {
                  'ipv4-address': [],
                  'ipv6-address': [],
                  'route': [],
                  'dns-server': [],
                  'dns-search': [],
                },
              },
              {
                'interface': 'wan6',
                'up': true,
                'pending': false,
                'available': true,
                'autostart': true,
                'dynamic': false,
                'proto': 'dhcpv6',
                'device': 'eth0',
                'metric': 0,
                'dns_metric': 0,
                'delegation': true,
                'ipv4-address': [],
                'ipv6-address': [
                  {'address': '2001:db8::1', 'mask': 64, 'ptpaddress': ''},
                ],
                'ipv6-prefix': [],
                'ipv6-prefix-assignment': [],
                'route': [],
                'dns-server': ['2001:4860:4860::8888'],
                'dns-search': [],
                'inactive': {
                  'ipv4-address': [],
                  'ipv6-address': [],
                  'route': [],
                  'dns-server': [],
                  'dns-search': [],
                },
              },
              {
                'interface': 'wanb',
                'up': false,
                'pending': false,
                'available': false,
                'autostart': true,
                'dynamic': false,
                'proto': 'pppoe',
                'device': 'eth1',
                'metric': 0,
                'dns_metric': 0,
                'delegation': true,
                'ipv4-address': [],
                'ipv6-address': [],
                'ipv6-prefix': [],
                'ipv6-prefix-assignment': [],
                'route': [],
                'dns-server': [],
                'dns-search': [],
                'inactive': {
                  'ipv4-address': [],
                  'ipv6-address': [],
                  'route': [],
                  'dns-server': [],
                  'dns-search': [],
                },
              },
              {
                'interface': 'lan',
                'up': true,
                'pending': false,
                'available': true,
                'autostart': true,
                'dynamic': false,
                'proto': 'static',
                'device': 'br-lan',
                'metric': 0,
                'dns_metric': 0,
                'delegation': true,
                'ipv4-address': [
                  {'address': '192.168.1.1', 'mask': 24, 'ptpaddress': ''},
                ],
                'ipv6-address': [],
                'ipv6-prefix': [],
                'ipv6-prefix-assignment': [],
                'route': [],
                'dns-server': [],
                'dns-search': [],
                'inactive': {
                  'ipv4-address': [],
                  'ipv6-address': [],
                  'route': [],
                  'dns-server': [],
                  'dns-search': [],
                },
              },
            ],
          },
        ];

      case 'luci-rpc.getNetworkDevices':
        // Network devices data (same structure as network.device)
        final wanStats = _getVariedNetworkStats('eth0');
        final lanStats = _getVariedNetworkStats('br-lan');
        return [
          0,
          {
            'eth0': {'device': 'eth0', 'up': true, 'stats': wanStats},
            'br-lan': {'device': 'br-lan', 'up': true, 'stats': lanStats},
          },
        ];

      case 'luci-rpc.getWirelessDevices':
        // Wireless devices data (same structure as wireless.devices)
        return [
          0,
          {
            'radio0': {
              'up': true,
              'channel': 6,
              'frequency': 2437,
              'txpower': 20,
              'country': 'US',
              'interfaces': [
                {
                  'ifname': 'wlan0',
                  'ssid': 'MockWiFi',
                  'encryption': 'psk2',
                  'key': '********',
                  'network': 'lan',
                },
              ],
            },
            'radio1': {
              'up': true,
              'channel': 36,
              'frequency': 5180,
              'txpower': 23,
              'country': 'US',
              'interfaces': [
                {
                  'ifname': 'wlan1',
                  'ssid': 'MockWiFi_5G',
                  'encryption': 'psk2',
                  'key': '********',
                  'network': 'lan',
                },
              ],
            },
          },
        ];

      case 'luci.wireguard.getWgInstances':
        // Fallback when wireguard_peers.json cannot be loaded: the same real
        // ucode shape as the fixture (list of peers, `latest_handshake`).
        return [
          0,
          {
            'wg0': {
              'name': 'wg0',
              'public_key': 'mock_server_public_key',
              'listen_port': '51820',
              'fwmark': 'off',
              'peers': [
                for (final peer in _defaultWireGuardPeers())
                  {
                    'name': peer.name,
                    'public_key': peer.publicKey,
                    'endpoint': peer.endpoint,
                    'allowed_ips': peer.allowedIps,
                    'latest_handshake': peer.lastHandshake,
                    'transfer_rx': peer.transferRx,
                    'transfer_tx': peer.transferTx,
                    'persistent_keepalive':
                        peer.persistentKeepalive?.toString() ?? 'off',
                  },
              ],
            },
          },
        ];

      case 'iwinfo.assoclist':
        // Associated stations data
        return [
          0,
          {
            'wlan0': {
              'aa:bb:cc:dd:ee:01': {
                'signal': -40 - _random.nextInt(20),
                'noise': -95 - _random.nextInt(5),
                'inactive': _random.nextInt(300),
                'rx_packets': _random.nextInt(10000),
                'tx_packets': _random.nextInt(8000),
                'rx_rate': 144000 + _random.nextInt(100000),
                'tx_rate': 72000 + _random.nextInt(50000),
              },
              'aa:bb:cc:dd:ee:02': {
                'signal': -50 - _random.nextInt(15),
                'noise': -92 - _random.nextInt(8),
                'inactive': _random.nextInt(180),
                'rx_packets': _random.nextInt(15000),
                'tx_packets': _random.nextInt(12000),
                'rx_rate': 108000 + _random.nextInt(80000),
                'tx_rate': 54000 + _random.nextInt(30000),
              },
            },
            'wlan1': {
              'aa:bb:cc:dd:ee:03': {
                'signal': -35 - _random.nextInt(10),
                'noise': -98 - _random.nextInt(3),
                'inactive': _random.nextInt(120),
                'rx_packets': _random.nextInt(20000),
                'tx_packets': _random.nextInt(18000),
                'rx_rate': 200000 + _random.nextInt(200000),
                'tx_rate': 150000 + _random.nextInt(100000),
              },
            },
          },
        ];

      case 'uci.get':
        // UCI configuration data (generic response for various configs)
        return [
          0,
          {
            'wireless': {
              'radio0': {
                '.type': 'wifi-device',
                'type': 'mac80211',
                'channel': '6',
                'hwmode': '11g',
                'path': 'platform/10180000.wmac',
                'htmode': 'HT20',
                'disabled': '0',
              },
              'default_radio0': {
                '.type': 'wifi-iface',
                'device': 'radio0',
                'network': 'lan',
                'mode': 'ap',
                'ssid': 'MockWiFi',
                'encryption': 'psk2',
                'key': 'mock_password',
              },
            },
          },
        ];

      case 'system.exec':
        // System execution results
        return [
          0,
          {'stdout': '', 'stderr': '', 'code': 0},
        ];

      default:
        // Return generic success response for unknown endpoints
        return [0, {}];
    }
  }

  // Helper methods for generating dynamic values
  static int _getVariedUptime() {
    _baseUptime += _random.nextInt(30) + 1; // Increment by 1-30 seconds
    return _baseUptime;
  }

  static List<int> _getVariedLoadAverages() {
    return [
      1000 + _random.nextInt(1000), // 1-2 range
      2000 + _random.nextInt(1000), // 2-3 range
      1500 + _random.nextInt(500), // 1.5-2 range
    ];
  }

  static Map<String, int> _getVariedMemory() {
    const int totalMemory = 268435456; // 256MB fixed
    final int usedVariation = _random.nextInt(20971520); // Up to 20MB variation
    final int freeMemory =
        134217728 - usedVariation; // Base 128MB minus variation

    return {
      'total': totalMemory,
      'free': freeMemory,
      'shared': 1048576 + _random.nextInt(524288), // 1-1.5MB
      'buffered': 10485760 + _random.nextInt(2097152), // 10-12MB
      'cached': 20971520 + _random.nextInt(5242880), // 20-25MB
      'available':
          freeMemory +
          20971520 +
          _random.nextInt(10485760), // Free + some cache
    };
  }

  static Map<String, int> _getVariedNetworkStats(String device) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final seconds =
        (now ~/ 1000) % 3600; // Reset every hour for predictable patterns

    if (device == 'eth0') {
      // Create realistic throughput patterns with sine waves and random noise
      final timeBasedMultiplier =
          1.0 + 0.5 * sin(seconds * 2 * pi / 300); // 5-minute cycles
      final burstMultiplier = _random.nextBool()
          ? (1.0 + _random.nextDouble() * 2)
          : 1.0; // Random bursts

      // Base rates: 50-500 KB/s for download, 10-100 KB/s for upload
      final rxIncrement =
          ((50000 + _random.nextInt(450000)) *
                  timeBasedMultiplier *
                  burstMultiplier)
              .round();
      final txIncrement =
          ((10000 + _random.nextInt(90000)) *
                  timeBasedMultiplier *
                  burstMultiplier *
                  0.3)
              .round();

      _baseRxBytes += rxIncrement;
      _baseTxBytes += txIncrement;
      _baseRxPackets +=
          (rxIncrement / 1500).round() +
          _random.nextInt(50); // ~1500 bytes per packet
      _baseTxPackets += (txIncrement / 1500).round() + _random.nextInt(20);

      return {
        'rx_bytes': _baseRxBytes,
        'tx_bytes': _baseTxBytes,
        'rx_packets': _baseRxPackets,
        'tx_packets': _baseTxPackets,
        'rx_dropped': _random.nextInt(3),
        'tx_dropped': _random.nextInt(2),
        'rx_errors': _random.nextInt(2),
        'tx_errors': _random.nextInt(2),
      };
    } else {
      // For br-lan (LAN interface), simulate local network activity
      final timeBasedMultiplier =
          1.0 + 0.3 * sin(seconds * 2 * pi / 180); // 3-minute cycles
      final localActivity = _random.nextBool()
          ? (1.0 + _random.nextDouble())
          : 0.5;

      // LAN typically has lower but more consistent throughput
      final rxIncrement =
          ((20000 + _random.nextInt(100000)) *
                  timeBasedMultiplier *
                  localActivity)
              .round();
      final txIncrement =
          ((15000 + _random.nextInt(80000)) *
                  timeBasedMultiplier *
                  localActivity)
              .round();

      _baseLanRxBytes += rxIncrement;
      _baseLanTxBytes += txIncrement;
      _baseLanRxPackets += (rxIncrement / 1500).round() + _random.nextInt(20);
      _baseLanTxPackets += (txIncrement / 1500).round() + _random.nextInt(15);

      return {
        'rx_bytes': _baseLanRxBytes,
        'tx_bytes': _baseLanTxBytes,
        'rx_packets': _baseLanRxPackets,
        'tx_packets': _baseLanTxPackets,
        'rx_dropped': _random.nextInt(2),
        'tx_dropped': _random.nextInt(2),
        'rx_errors': _random.nextInt(2),
        'tx_errors': _random.nextInt(2),
      };
    }
  }

  static int _getVariedTimestamp() {
    return DateTime.now().millisecondsSinceEpoch ~/ 1000;
  }

  static String _getVariedDhcpLeases() {
    final now = _getVariedTimestamp();
    final devices = [
      'iPhone-John',
      'MacBook-Pro',
      'Smart-TV-Living-Room',
      'Gaming-PC',
      'Nest-Thermostat',
      'iPad-Sarah',
      'Amazon-Echo',
      'Samsung-Galaxy-S23',
      'Dell-Laptop-Work',
      'Ring-Doorbell',
      'Nintendo-Switch',
      'Philips-Hue-Bridge',
    ];
    final macAddresses = [
      'aa:bb:cc:11:22:33',
      'aa:bb:cc:44:55:66',
      'aa:bb:cc:77:88:99',
      'aa:bb:cc:aa:bb:cc',
      'aa:bb:cc:dd:ee:ff',
      'aa:bb:cc:12:34:56',
      'aa:bb:cc:65:43:21',
      'bb:cc:dd:11:22:33',
      'bb:cc:dd:44:55:66',
      'bb:cc:dd:77:88:99',
      'bb:cc:dd:aa:bb:cc',
      'bb:cc:dd:dd:ee:ff',
    ];
    final ipAddresses = [
      '192.168.1.100',
      '192.168.1.101',
      '192.168.1.102',
      '192.168.1.103',
      '192.168.1.104',
      '192.168.1.105',
      '192.168.1.106',
      '192.168.1.108',
      '192.168.1.109',
      '192.168.1.110',
      '192.168.1.111',
      '192.168.1.112',
    ];

    String leases = '';
    for (int i = 0; i < devices.length; i++) {
      // Vary lease time slightly
      final leaseTime = now + _random.nextInt(3600); // +0 to 1 hour variation
      leases +=
          '$leaseTime ${macAddresses[i]} ${ipAddresses[i]} ${devices[i]} 01:${macAddresses[i]}\n';
    }

    return leases;
  }

  @override
  Future<List<String>> fetchAssociatedStationsWithContext({
    required String ipAddress,
    required String sysauth,
    required bool useHttps,
    required String interface,
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 200));
    // Return mock associated stations
    return ['aa:bb:cc:dd:ee:01', 'aa:bb:cc:dd:ee:02', 'aa:bb:cc:dd:ee:03'];
  }

  @override
  Future<dynamic> uciSet(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String config,
    required String section,
    required Map<String, Object> values,
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 200));
    final sections = await _loadUciConfig(config);
    if (sections != null) {
      _snapshotUci(config);
      final target = sections.putIfAbsent(section, () => <String, dynamic>{});
      target.addAll(values);
    }
    for (final entry in values.entries) {
      final v = entry.value;
      _stage(config, [
        'set',
        section,
        entry.key,
        v is List ? v.join(' ') : v.toString(),
      ]);
    }
    return [0, 'success'];
  }

  @override
  Future<dynamic> uciCommit(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String config,
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 200));
    _uciSnapshots.remove(config);
    _stagedChanges.remove(config);
    return [0, 'success'];
  }

  @override
  Future<dynamic> systemExec(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String command,
    List<String> params = const [],
    BuildContext? context,
    Duration? receiveTimeout,
  }) async {
    await Future.delayed(const Duration(milliseconds: 500));
    // Package-manager calls through `file.exec`: record the installed
    // package so a following capability probe sees the module as present.
    // Both the direct manager subcommands (`add`/`install`) and the ACL
    // helper (`package-manager-call install <pkg>`) are recognized.
    if (params.length > 1 &&
        (params.first == 'add' || params.first == 'install')) {
      _installedPackages.add(params[1]);
    }
    final isUpdate = params.isNotEmpty && params.first == 'update';
    // Realistic rpcd `file.exec` reply: ubus status 0, data is a map with the
    // command's exit code and captured streams. `package-manager-call`
    // returns its own JSON in stdout.
    if (command.contains('package-manager-call')) {
      final pkg = params.length > 1 ? params.last : '';
      return [
        0,
        {
          'code': 0,
          'stdout': jsonEncode({
            'code': 0,
            'pkmcmd': isUpdate ? 'update' : 'install $pkg',
            'stdout': '',
          }),
          'stderr': '',
        },
      ];
    }
    return [
      0,
      {'code': 0, 'stdout': '', 'stderr': ''},
    ];
  }

  @override
  Future<Map<String, Set<String>>> fetchAllAssociatedWirelessMacsWithContext({
    required String ipAddress,
    required String sysauth,
    required bool useHttps,
    BuildContext? context,
  }) async {
    // For mock service, just delegate to fetchAssociatedStations
    return await fetchAssociatedStations();
  }

  @override
  Future<List<Map<String, dynamic>>> scanWirelessNetworks({
    required String ipAddress,
    required String sysauth,
    required bool useHttps,
    required String device,
    BuildContext? context,
  }) async {
    final token = _scanToken;
    await Future.delayed(const Duration(seconds: 2)); // Simulate scan time
    // Return empty list if scan was cancelled before completion.
    if (_scanToken != token) return [];
    return [
      {
        'ssid': 'Neighbor-WiFi',
        'bssid': 'AA:BB:CC:11:22:33',
        'mode': 'Master',
        'channel': 1,
        'signal': -45,
        'quality': 65,
        'quality_max': 70,
        'encryption': {
          'enabled': true,
          'description': 'WPA2 PSK (CCMP)',
          'wep': false,
          'wpa': 2,
          'auth_suites': ['PSK'],
          'pair_ciphers': ['CCMP'],
          'group_ciphers': ['CCMP'],
        },
      },
      {
        'ssid': 'CoffeeShop-Free',
        'bssid': 'DD:EE:FF:44:55:66',
        'mode': 'Master',
        'channel': 6,
        'signal': -62,
        'quality': 48,
        'quality_max': 70,
        'encryption': {
          'enabled': false,
          'description': 'None',
          'wep': false,
          'wpa': 0,
          'auth_suites': <String>[],
          'pair_ciphers': <String>[],
          'group_ciphers': <String>[],
        },
      },
      {
        'ssid': 'Office-5G',
        'bssid': '11:22:33:AA:BB:CC',
        'mode': 'Master',
        'channel': 36,
        'signal': -55,
        'quality': 55,
        'quality_max': 70,
        'encryption': {
          'enabled': true,
          'description': 'WPA2 PSK (CCMP)',
          'wep': false,
          'wpa': 2,
          'auth_suites': ['PSK'],
          'pair_ciphers': ['CCMP'],
          'group_ciphers': ['CCMP'],
        },
      },
      {
        'ssid': 'SmartHome-IoT',
        'bssid': '77:88:99:DD:EE:FF',
        'mode': 'Master',
        'channel': 11,
        'signal': -71,
        'quality': 35,
        'quality_max': 70,
        'encryption': {
          'enabled': true,
          'description': 'WPA3 SAE (CCMP)',
          'wep': false,
          'wpa': 3,
          'auth_suites': ['SAE'],
          'pair_ciphers': ['CCMP'],
          'group_ciphers': ['CCMP'],
        },
      },
      {
        'ssid': 'NETGEAR-Guest',
        'bssid': 'CC:DD:EE:11:22:33',
        'mode': 'Master',
        'channel': 44,
        'signal': -78,
        'quality': 22,
        'quality_max': 70,
        'encryption': {
          'enabled': true,
          'description': 'WPA2 PSK (CCMP)',
          'wep': false,
          'wpa': 2,
          'auth_suites': ['PSK'],
          'pair_ciphers': ['CCMP'],
          'group_ciphers': ['CCMP'],
        },
      },
      {
        'ssid': '',
        'bssid': 'FF:00:11:22:33:44',
        'mode': 'Master',
        'channel': 3,
        'signal': -82,
        'quality': 15,
        'quality_max': 70,
        'encryption': {
          'enabled': true,
          'description': 'WPA2 PSK (CCMP)',
          'wep': false,
          'wpa': 2,
          'auth_suites': ['PSK'],
          'pair_ciphers': ['CCMP'],
          'group_ciphers': ['CCMP'],
        },
      },
    ];
  }

  @override
  Future<dynamic> uciAdd(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String config,
    required String type,
    required Map<String, dynamic> values,
    String? name,
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 300));
    final generated = (++_mockSectionCounter).toString().padLeft(6, '0');
    final section = name ?? 'cfg$generated';
    final sections = await _loadUciConfig(config);
    if (sections != null) {
      _snapshotUci(config);
      sections[section] = <String, dynamic>{
        '.type': type,
        '.name': section,
        '.anonymous': name == null,
        ...values,
      };
    }
    _stage(config, ['add', section, type]);
    for (final entry in values.entries) {
      _stage(config, ['set', section, entry.key, entry.value.toString()]);
    }
    return [0, section];
  }

  @override
  Future<dynamic> uciDelete(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String config,
    required String section,
    String? option,
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 200));
    final sections = await _loadUciConfig(config);
    if (sections != null) {
      _snapshotUci(config);
      if (option == null) {
        sections.remove(section);
      } else {
        sections[section]?.remove(option);
      }
    }
    _stage(
      config,
      option == null ? ['remove', section] : ['remove', section, option],
    );
    return [0, 'success'];
  }

  @override
  Future<dynamic> uciGetAll(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String config,
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 200));
    // Just reuse the call method for uci.get
    return await call(
      ipAddress,
      sysauth,
      useHttps,
      object: 'uci',
      method: 'get',
      params: {'config': config},
      context: context?.mounted == true ? context : null,
    );
  }

  @override
  void cancelScan() {
    _scanToken++; // invalidates any in-flight scan
  }

  @override
  Future<List<String>> uciConfigs(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 150));
    // A plausible OpenWrt set with a few add-ons installed. Some are
    // deliberately absent (`ddns`) so reviewer mode walks the "feature
    // unavailable" path too — but enough are present that the add-ons hub
    // is not a screen of greyed-out rows, which reads as broken.
    return const [
      'adblock',
      'dhcp',
      'dropbear',
      'firewall',
      'luci',
      'network',
      'nlbwmon',
      'rpcd',
      'sqm',
      'system',
      'ucitrack',
      'uhttpd',
      'upnpd',
      'wireless',
    ];
  }

  @override
  Future<Map<String, List<List<String>>>> uciChanges(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    String? config,
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 150));
    if (config == null) {
      return {
        for (final entry in _stagedChanges.entries)
          entry.key: List<List<String>>.from(entry.value),
      };
    }
    final rows = _stagedChanges[config];
    if (rows == null || rows.isEmpty) return const {};
    return {config: List<List<String>>.from(rows)};
  }

  @override
  Future<dynamic> uciRevert(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String config,
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 150));
    _restoreUci(config);
    _stagedChanges.remove(config);
    return [0, 'success'];
  }

  @override
  Future<dynamic> uciApply(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required bool rollback,
    required int timeoutSeconds,
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 300));
    if (rollback) {
      _applyAwaitingConfirm = true;
    } else {
      _uciSnapshots.clear();
      _stagedChanges.clear();
    }
    return [0, 'success'];
  }

  @override
  Future<dynamic> uciConfirm(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 150));
    _applyAwaitingConfirm = false;
    _uciSnapshots.clear();
    _stagedChanges.clear();
    return [0, 'success'];
  }

  @override
  Future<dynamic> uciRollback(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 150));
    _applyAwaitingConfirm = false;
    for (final config in _uciSnapshots.keys.toList()) {
      _restoreUci(config);
    }
    _stagedChanges.clear();
    return [0, 'success'];
  }

  @override
  Future<Map<String, dynamic>> luciGetFeatures(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 150));
    // A modern stock build: fw4, apk, IPv6, wifi present; no swconfig.
    return const {
      'firewall4': true,
      'firewall': false,
      'apk': true,
      'opkg': false,
      'ipv6': true,
      'wifi': true,
      'swconfig': false,
      'offloading': true,
      'dropbear': true,
      'relayd': false,
      'zram': false,
      'sysntpd': true,
      'cabundle': true,
    };
  }

  @override
  Future<Map<String, Set<String>>?> fetchSessionAcl(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 150));
    // Reviewer mode stands in for a full-access (root) login. In the
    // missing-module scenario `luci.wireguard` is absent, matching a router
    // without luci-proto-wireguard.
    return {
      'uci': const {'*'},
      'iwinfo': const {'*'},
      'luci-rpc': const {'*'},
      'luci': const {'*'},
      if (!_wireGuardModuleMissing) 'luci.wireguard': const {'*'},
      'system': const {'*'},
      'file': const {'*'},
      'rc': const {'*'},
      'network.interface': const {'*'},
      'session': const {'*'},
    };
  }

  @override
  Future<Map<String, StationInfo>> fetchStationDetails(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String device,
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 250));
    try {
      final raw = jsonDecode(
        await rootBundle.loadString(
          '${AppConfig.mockDataPath}assoclist_$device.json',
        ),
      );
      final results = raw is Map ? raw['results'] : null;
      if (results is! List) return const <String, StationInfo>{};
      final out = <String, StationInfo>{};
      for (final row in results) {
        if (row is! Map) continue;
        final station = StationInfo.fromJson(
          Map<String, dynamic>.from(row),
          interface: device,
        );
        if (station != null) out[station.macAddress] = station;
      }
      return out;
    } catch (e) {
      debugPrint('MockApiService: no assoclist fixture for $device: $e');
      return const <String, StationInfo>{};
    }
  }

  @override
  Future<Map<String, dynamic>> fetchHostHints(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 200));
    try {
      final raw = jsonDecode(
        await rootBundle.loadString('${AppConfig.mockDataPath}host_hints.json'),
      );
      if (raw is! Map) return const <String, dynamic>{};
      return {
        for (final entry in raw.entries)
          StationInfo.normalizeMac(entry.key.toString()): entry.value,
      };
    } catch (e) {
      debugPrint('MockApiService: failed to load host hints: $e');
      return const <String, dynamic>{};
    }
  }

  @override
  Future<List<List<num>>> luciRealtimeStats(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String mode,
    String? device,
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 200));
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    // 60 samples at 1 Hz, shaped like the mode the caller asked for.
    return [
      for (var i = 59; i >= 0; i--)
        switch (mode) {
          // load: [time, 1min, 5min, 15min] in 1/100 units
          'load' => [
            now - i,
            30 + _random.nextInt(120),
            40 + _random.nextInt(80),
            50 + _random.nextInt(40),
          ],
          // conntrack: [time, count]
          'conntrack' => [now - i, 40 + _random.nextInt(60)],
          // interface: [time, rx_bytes, rx_pkts, tx_bytes, tx_pkts]
          _ => [
            now - i,
            _baseRxBytes + i * 1200,
            _baseRxPackets + i * 8,
            _baseTxBytes + i * 700,
            _baseTxPackets + i * 5,
          ],
        },
    ];
  }

  @override
  Future<Map<String, ServiceStatus>> rcList(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 200));
    return {
      for (final e in _mockServices.entries)
        e.key: ServiceStatus(
          name: e.key,
          enabled: e.value.$1,
          running: e.value.$2,
        ),
    };
  }

  // name -> (enabled, running); mutated so a toggle sticks in reviewer mode.
  final Map<String, (bool, bool)> _mockServices = {
    'dnsmasq': (true, true),
    'dropbear': (true, true),
    'firewall': (true, true),
    'network': (true, true),
    'odhcpd': (true, true),
    'uhttpd': (true, true),
    'cron': (true, false),
    'sysntpd': (true, true),
  };

  @override
  Future<bool> rcInit(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String name,
    required String action,
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 400));
    final current = _mockServices[name];
    if (current == null) return true;
    _mockServices[name] = switch (action) {
      'start' || 'restart' || 'reload' => (current.$1, true),
      'stop' => (current.$1, false),
      'enable' => (true, current.$2),
      'disable' => (false, current.$2),
      _ => current,
    };
    return true;
  }

  @override
  Future<bool> luciSetPassword(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String username,
    required String password,
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 300));
    return true;
  }

  @override
  Future<Map<String, String>> luciTimezones(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 200));
    return const {
      'UTC': 'UTC',
      'Europe/Berlin': 'CET-1CEST,M3.5.0,M10.5.0/3',
      'Europe/London': 'GMT0BST,M3.5.0/1,M10.5.0',
      'America/New_York': 'EST5EDT,M3.2.0,M11.1.0',
      'Asia/Tokyo': 'JST-9',
    };
  }

  @override
  Future<bool?> checkUbusAccess(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String object,
    required String function,
    BuildContext? context,
  }) async {
    await Future.delayed(const Duration(milliseconds: 100));
    if (object == 'luci.wireguard' && _wireGuardModuleMissing) return false;
    return true;
  }
}
