import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:luci_mobile/models/wireguard_config.dart';
import 'package:luci_mobile/services/api_service.dart';
import 'package:luci_mobile/services/mock_api_service.dart';
import 'package:luci_mobile/state/app_state_provider.dart';
import 'package:luci_mobile/state/router_session.dart';
import 'package:luci_mobile/state/wireguard_notifier.dart';

const _session = RouterSession(
  routerId: 'r1',
  ipAddress: '192.168.1.1',
  sysauth: 'sid',
  useHttps: false,
  token: 1,
);

class _FakeApi extends MockApiService {
  _FakeApi();

  Object? networkError;
  Object? liveError;
  Map<String, dynamic> network = {
    'wg0': {
      '.type': 'interface',
      '.name': 'wg0',
      'proto': 'wireguard',
      'listen_port': '51820',
      'addresses': ['10.10.0.1/24'],
    },
    'wgclient1': {
      '.type': 'wireguard_wg0',
      '.name': 'wgclient1',
      'description': 'Laptop',
      'public_key': 'PEERpublickeyAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
      'allowed_ips': ['10.10.0.2/32'],
    },
  };
  Map<String, dynamic>? live;
  Map<String, dynamic>? interfaceDump = {
    'interface': [
      {'interface': 'wg0', 'up': true},
    ],
  };
  Object? interfaceDumpError;

  @override
  Future<Map<String, dynamic>> networkInterfaceDump({
    required String ipAddress,
    required String sysauth,
    required bool useHttps,
    BuildContext? context,
  }) async {
    if (interfaceDumpError != null) throw interfaceDumpError!;
    return interfaceDump ?? const {};
  }

  int networkCalls = 0;
  int liveCalls = 0;
  Completer<void>? liveGate;

  @override
  Future<dynamic> uciGetAll(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String config,
    BuildContext? context,
  }) async {
    if (config == 'network') {
      networkCalls++;
      if (networkError != null) throw networkError!;
      return [
        0,
        {'values': network},
      ];
    }
    return super.uciGetAll(
      ipAddress,
      sysauth,
      useHttps,
      config: config,
      context: context,
    );
  }

  @override
  Future<Map<String, WireGuardLiveInstance>> fetchWireGuardInstances({
    required String ipAddress,
    required String sysauth,
    required bool useHttps,
    BuildContext? context,
  }) async {
    liveCalls++;
    if (liveGate != null) await liveGate!.future;
    if (liveError != null) throw liveError!;
    return parseWireGuardInstances(
      live ??
          {
            'wg0': {
              'name': 'wg0',
              'public_key': 'SERVERpublickeyAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
              'listen_port': '51820',
              'peers': [
                {
                  'name': 'Laptop',
                  'public_key': 'PEERpublickeyAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
                  'endpoint': '203.0.113.7:51821',
                  'allowed_ips': ['10.10.0.2/32'],
                  'latest_handshake': '1766937600',
                  'transfer_rx': '10',
                  'transfer_tx': '20',
                },
              ],
            },
          },
    );
  }
}

class _ConcurrentApi extends _FakeApi {
  _ConcurrentApi(
    this.delegate, {
    required this.networkStarted,
    required this.networkGate,
    required this.liveStarted,
    required this.concurrentLiveGate,
  });

  final _FakeApi delegate;
  final Completer<void> networkStarted;
  final Completer<void> networkGate;
  final Completer<void> liveStarted;
  final Completer<void> concurrentLiveGate;

  @override
  Future<dynamic> uciGetAll(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String config,
    BuildContext? context,
  }) async {
    if (config == 'network') {
      networkStarted.complete();
      await networkGate.future;
    }
    return delegate.uciGetAll(
      ipAddress,
      sysauth,
      useHttps,
      config: config,
      context: context,
    );
  }

  @override
  Future<Map<String, WireGuardLiveInstance>> fetchWireGuardInstances({
    required String ipAddress,
    required String sysauth,
    required bool useHttps,
    BuildContext? context,
  }) async {
    liveStarted.complete();
    await concurrentLiveGate.future;
    return delegate.fetchWireGuardInstances(
      ipAddress: ipAddress,
      sysauth: sysauth,
      useHttps: useHttps,
      context: context,
    );
  }
}

class _DumpErrorApi extends _FakeApi {
  _DumpErrorApi() {
    interfaceDumpError = Exception('denied');
  }
}

ProviderContainer _container(_FakeApi api, {RouterSession? session}) {
  final container = ProviderContainer(
    overrides: [
      apiServiceProvider.overrideWithValue(api),
      sessionProvider.overrideWithValue(session ?? _session),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

void main() {
  test(
    'config provider parses uci.get network and exposes zero-peer tunnels',
    () async {
      final api = _FakeApi()
        ..network = {
          'wg0': {
            '.type': 'interface',
            '.name': 'wg0',
            'proto': 'wireguard',
            'listen_port': '51820',
          },
        };
      final container = _container(api);
      final config = await container.read(wireguardConfigProvider.future);
      expect(config.tunnels.single.name, 'wg0');
      expect(config.tunnels.single.peers, isEmpty);
      expect(api.networkCalls, 1);
    },
  );

  test('config provider propagates a network read error', () async {
    final api = _FakeApi()
      ..networkError = const RpcException(
        object: 'uci',
        method: 'get',
        status: 6,
      );
    final container = _container(api);
    await expectLater(
      container.read(wireguardConfigProvider.future),
      throwsA(isA<RpcException>()),
    );
  });

  test(
    'live provider carries a missing-module error instead of throwing',
    () async {
      final api = _FakeApi()
        ..liveError = const RpcException(
          object: 'luci.wireguard',
          method: 'getWgInstances',
          status: 4,
        );
      final container = _container(api);
      final live = await container.read(wireguardLiveProvider.future);
      expect(live.unavailable, isTrue);
      expect(live.error, isA<RpcException>());
      expect(live.instances, isEmpty);
    },
  );

  test(
    'live provider returns instances on success, empty {} is not failure',
    () async {
      final api = _FakeApi()..live = const {};
      final container = _container(api);
      final live = await container.read(wireguardLiveProvider.future);
      expect(live.unavailable, isFalse);
      expect(live.instances, isEmpty);
    },
  );

  test(
    'combined provider merges live status into configured tunnels',
    () async {
      final api = _FakeApi();
      final container = _container(api);

      final tunnels = await container.read(wireguardTunnelsProvider.future);
      expect(tunnels, hasLength(1));
      final wg0 = tunnels.single;
      expect(wg0.isLive, isTrue);
      expect(
        wg0.effectivePublicKey,
        'SERVERpublickeyAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
      );
      expect(wg0.peers.single.description, 'Laptop');
      expect(wg0.peers.single.lastHandshake, 1766937600);
      expect(wg0.peers.single.transferRx, 10);
    },
  );

  test('combined provider marks a kernel-present tunnel down when the '
      'interface dump reports it down', () async {
    final api = _FakeApi()
      ..interfaceDump = {
        'interface': [
          {'interface': 'wg0', 'up': false},
        ],
      };
    final container = _container(api);

    final tunnels = await container.read(wireguardTunnelsProvider.future);
    final wg0 = tunnels.single;
    expect(wg0.isLive, isTrue);
    expect(wg0.isUp, isFalse);
    expect(wg0.statusKnown, isTrue);
  });

  test('combined provider falls back to live presence when the interface dump '
      'is unavailable', () async {
    final container = _container(_DumpErrorApi());

    final tunnels = await container.read(wireguardTunnelsProvider.future);
    expect(tunnels.single.isLive, isTrue);
    expect(tunnels.single.isUp, isTrue);
  });

  test(
    'combined provider keeps tunnels with liveUnavailable when live fails',
    () async {
      final api = _FakeApi()
        ..liveError = const RpcException(
          object: 'luci.wireguard',
          method: 'getWgInstances',
          status: 6,
        );
      final container = _container(api);

      final tunnels = await container.read(wireguardTunnelsProvider.future);
      expect(tunnels, hasLength(1));
      expect(tunnels.single.liveUnavailable, isTrue);
      expect(tunnels.single.peers, hasLength(1));
      expect(tunnels.single.peers.single.lastHandshake, isNull);
    },
  );

  test('combined provider throws when config fails', () async {
    final api = _FakeApi()
      ..networkError = const RpcException(
        object: 'uci',
        method: 'get',
        status: 6,
      );
    final container = _container(api);
    await expectLater(
      container.read(wireguardTunnelsProvider.future),
      throwsA(isA<RpcException>()),
    );
  });

  test(
    'no session yields empty config/live without touching the API',
    () async {
      final api = _FakeApi();
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(api),
          sessionProvider.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);

      expect(
        await container.read(wireguardConfigProvider.future),
        isA<WireGuardConfig>(),
      );
      final live = await container.read(wireguardLiveProvider.future);
      expect(live.unavailable, isFalse);
      expect(api.networkCalls, 0);
      expect(api.liveCalls, 0);
    },
  );

  test('switching the session re-reads both sources', () async {
    final api = _FakeApi();
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        sessionProvider.overrideWithValue(_session),
      ],
    );
    addTearDown(container.dispose);

    await container.read(wireguardTunnelsProvider.future);
    expect(api.networkCalls, 1);
    expect(api.liveCalls, 1);

    container.updateOverrides([
      apiServiceProvider.overrideWithValue(api),
      sessionProvider.overrideWithValue(
        const RouterSession(
          routerId: 'r2',
          ipAddress: '192.168.1.2',
          sysauth: 'sid2',
          useHttps: false,
          token: 2,
        ),
      ),
    ]);
    await container.read(wireguardTunnelsProvider.future);
    expect(api.networkCalls, 2);
    expect(api.liveCalls, 2);
  });

  test('config is usable while live status is still in flight', () async {
    final api = _FakeApi();
    api.liveGate = Completer<void>();
    final container = _container(api);

    final config = await container.read(wireguardConfigProvider.future);
    expect(config.tunnels, hasLength(1));
    // Live is pending: the config provider resolved independently.
    expect(container.read(wireguardLiveProvider).isLoading, isTrue);

    final pending = container.read(wireguardTunnelsProvider.future);
    api.liveGate!.complete();
    final tunnels = await pending;
    expect(tunnels.single.isLive, isTrue);
  });

  test('config and live are fetched concurrently', () async {
    final api = _FakeApi();
    final liveStarted = Completer<void>();
    final liveGate = Completer<void>();
    final networkStarted = Completer<void>();
    final networkGate = Completer<void>();
    final concurrent = _ConcurrentApi(
      api,
      networkStarted: networkStarted,
      networkGate: networkGate,
      liveStarted: liveStarted,
      concurrentLiveGate: liveGate,
    );
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(concurrent),
        sessionProvider.overrideWithValue(_session),
      ],
    );
    addTearDown(container.dispose);

    final pending = container.read(wireguardTunnelsProvider.future);
    // Both requests must be in flight before either is allowed to finish.
    await Future.wait([networkStarted.future, liveStarted.future])
        .timeout(const Duration(seconds: 1));
    networkGate.complete();
    liveGate.complete();
    final tunnels = await pending;
    expect(tunnels.single.isLive, isTrue);
  });

  test('invalidating the providers re-reads both sources', () async {
    final api = _FakeApi();
    final container = _container(api);
    await container.read(wireguardTunnelsProvider.future);
    expect(api.networkCalls, 1);

    container.invalidate(wireguardConfigProvider);
    container.invalidate(wireguardLiveProvider);
    await container.read(wireguardTunnelsProvider.future);
    expect(api.networkCalls, 2);
    expect(api.liveCalls, 2);
  });
}
