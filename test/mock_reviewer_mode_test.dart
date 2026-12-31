import 'package:flutter_test/flutter_test.dart';

import 'package:luci_mobile/models/router_capabilities.dart';
import 'package:luci_mobile/models/wireguard_config.dart';
import 'package:luci_mobile/services/api_service.dart';
import 'package:luci_mobile/services/capability_service.dart';
import 'package:luci_mobile/services/package_install_service.dart';
import 'package:luci_mobile/state/router_session.dart';
import 'package:luci_mobile/utils/uci_values.dart';
import 'package:luci_mobile/services/client_config_planner.dart';
import 'package:luci_mobile/services/mock_api_service.dart';

/// Reviewer mode is what App Store review sees. Every gap here ships as an
/// empty screen or a control that snaps back, so these are checked as
/// carefully as the real paths.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<Map<String, dynamic>> uciValues(
    MockApiService api,
    String config,
  ) async {
    final raw = await api.uciGetAll('h', 't', false, config: config);
    return Map<String, dynamic>.from((raw as List)[1]['values'] as Map);
  }

  group('fixtures are params-aware', () {
    // The lookup used to key on object.method alone, so uci.get for *any*
    // config handed back the wireless one.
    test('uci.get serves the config that was asked for', () async {
      final api = MockApiService();

      final dhcp = await uciValues(api, 'dhcp');
      expect(dhcp.keys, contains('lan'));
      expect(
        uciSections(dhcp, 'host'),
        isNotEmpty,
        reason: 'dhcp fixture should contain static leases',
      );

      final firewall = await uciValues(api, 'firewall');
      expect(uciSections(firewall, 'zone'), isNotEmpty);
      expect(dhcp.keys, isNot(contains('radio0')));

      // `network` used to fall through to the wireless-shaped default.
      final network = await uciValues(api, 'network');
      expect(
        network.keys,
        containsAll(['lan', 'wan', 'wan6', 'wanb', 'guest', 'wg0']),
      );
      expect(
        uciSections(network, 'interface').map((e) => e.key),
        contains('wg0'),
      );
      expect(network.keys, isNot(contains('radio0')));
    });

    // file.exec was mapped to the DHCP lease fixture, so every shell-out came
    // back as lease text.
    test(
      'file.exec does not return lease text for an unrelated command',
      () async {
        final api = MockApiService();
        final result = await api.call(
          'h',
          't',
          false,
          object: 'file',
          method: 'exec',
          params: {'command': '/sbin/logread'},
        );
        final data = (result as List)[1];
        final asText = data.toString();
        expect(asText, isNot(contains('192.168.1.100')));
      },
    );
  });

  group('station fixtures line up with the client list', () {
    // Previously the assoclist fixture used MACs that appeared in no DHCP
    // lease, so every client showed "no signal data".
    test('every associated station matches a real lease', () async {
      final api = MockApiService();

      final leaseResult = await api.call(
        'h',
        't',
        false,
        object: 'luci-rpc',
        method: 'getDHCPLeases',
      );
      final leases = ((leaseResult as List)[1]['dhcp_leases'] as List)
          .map((l) => (l['macaddr'] as String).toUpperCase())
          .toSet();
      expect(leases, isNotEmpty);

      var seen = 0;
      for (final device in ['wlan0', 'wlan1']) {
        final stations = await api.fetchStationDetails(
          'h',
          't',
          false,
          device: device,
        );
        expect(stations, isNotEmpty, reason: device);
        for (final mac in stations.keys) {
          expect(leases, contains(mac), reason: '$mac has no DHCP lease');
          seen++;
        }
      }
      expect(seen, greaterThan(10));
    });

    test('station rows carry the fields the detail page renders', () async {
      final api = MockApiService();
      final stations = await api.fetchStationDetails(
        'h',
        't',
        false,
        device: 'wlan1',
      );
      final s = stations.values.first;
      expect(s.signal, isNotNull);
      expect(s.noise, isNotNull);
      expect(s.snr, isNotNull);
      expect(s.rxRateKbps, isNotNull);
      expect(s.txBytes, isNotNull);
      expect(s.connectedSeconds, isNotNull);
      expect(s.qualityPercent, inInclusiveRange(0, 100));
    });

    test('host hints cover the leases', () async {
      final api = MockApiService();
      final hints = await api.fetchHostHints('h', 't', false);
      expect(hints, isNotEmpty);
      expect(hints.keys.first, matches(RegExp(r'^[0-9A-F:]{17}$')));
    });

    // Not every mock client is wireless, so the wired path is demoable too.
    test('some clients are wired', () async {
      final api = MockApiService();
      final wireless = <String>{};
      for (final macs in (await api.fetchAssociatedStations()).values) {
        wireless.addAll(macs.map((m) => m.toUpperCase()));
      }
      final leaseResult = await api.call(
        'h',
        't',
        false,
        object: 'luci-rpc',
        method: 'getDHCPLeases',
      );
      final leases = ((leaseResult as List)[1]['dhcp_leases'] as List)
          .map((l) => (l['macaddr'] as String).toUpperCase())
          .toSet();
      expect(leases.difference(wireless), isNotEmpty);
    });
  });

  group('wireguard fixtures and module scenario', () {
    test('network fixture parses into the mock tunnel and peers', () async {
      final api = MockApiService();
      final raw = await api.uciGetAll('h', 't', false, config: 'network');
      final config = WireGuardConfig.parse(uciValuesOf(raw, config: 'network'));

      expect(config.tunnels, hasLength(1));
      final wg0 = config.tunnels.single;
      expect(wg0.name, 'wg0');
      expect(wg0.section, 'wg0');
      expect(wg0.listenPort, 51820);
      expect(wg0.addresses, ['10.10.0.1/24']);
      expect(wg0.publicKey, isNull); // not stored in UCI
      expect(wg0.privateKey, isNotEmpty);
      expect(wg0.peers, hasLength(3));
      expect(
        wg0.peers.map((p) => p.description),
        containsAll(['Laptop', 'Phone', 'Tablet (disabled)']),
      );
      final laptop = wg0.peers.first;
      expect(laptop.allowedIps, ['10.10.0.2/32']);
      expect(laptop.endpointHost, '192.168.1.150');
      expect(laptop.endpointPort, 51821);
      expect(laptop.persistentKeepalive, 25);
      expect(laptop.routeAllowedIps, isTrue);
      final tablet = wg0.peers.last;
      expect(tablet.disabled, isTrue);
    });

    test(
      'getWgInstances fixture uses the real ucode shape and merges live state',
      () async {
        final api = MockApiService();
        final live = await api.fetchWireGuardInstances(
          ipAddress: 'h',
          sysauth: 't',
          useHttps: false,
        );
        expect(live.keys, ['wg0']);
        final wg0 = live['wg0']!;
        expect(wg0.publicKey, isNotEmpty);
        expect(wg0.listenPort, 51820);
        expect(wg0.peers, hasLength(3));
        final laptop = wg0.peers.firstWhere((p) => p.name == 'Laptop');
        expect(laptop.lastHandshake, greaterThan(0));
        expect(laptop.transferRx, 1234567);

        // Combined with the network config, the configured peers pick up live
        // handshake/traffic while preserving UCI fields such as section names.
        final raw = await api.uciGetAll('h', 't', false, config: 'network');
        final config = WireGuardConfig.parse(
          uciValuesOf(raw, config: 'network'),
        );
        final tunnels = WireGuardConfig.merge(config, live: live);
        expect(tunnels, hasLength(1));
        expect(tunnels.single.isLive, isTrue);
        expect(tunnels.single.peers.first.section, 'wgclient1');
        expect(tunnels.single.peers.first.lastHandshake, greaterThan(0));
      },
    );

    test(
      'legacy fetchWireGuardPeers still returns the peer-group payload',
      () async {
        final api = MockApiService();
        final all = await api.fetchWireGuardPeers(
          ipAddress: 'h',
          sysauth: 't',
          useHttps: false,
          interface: '',
        );
        expect(all, isNotNull);
        final wg0 = all!['wg0'] as Map<String, dynamic>;
        expect(wg0['interface'], 'wg0');
        final peers = wg0['peers'] as Map<String, dynamic>;
        expect(peers, hasLength(3));
        final laptop = peers.values.firstWhere(
          (p) => (p as Map)['name'] == 'Laptop',
        ) as Map<String, dynamic>;
        expect(laptop['endpoint'], '192.168.1.150:51821');
        expect(laptop['last_handshake'], isA<int>());
        expect(laptop['allowed_ips'], ['10.10.0.2/32']);

        final one = await api.fetchWireGuardPeers(
          ipAddress: 'h',
          sysauth: 't',
          useHttps: false,
          interface: 'wg0',
        );
        expect(one!['interface'], 'wg0');
      },
    );

    test(
      'session ACL includes luci.wireguard in the normal scenario',
      () async {
        final acl = await MockApiService().fetchSessionAcl('h', 't', false);
        expect(acl, isNotNull);
        expect(acl!.containsKey('luci.wireguard'), isTrue);
      },
    );

    test(
      'missing-module scenario hides luci.wireguard but keeps wg0 config',
      () async {
        final api = MockApiService(
          scenario: MockScenario.wireGuardModuleMissing,
        );
        // The configured tunnel still exists...
        final raw = await api.uciGetAll('h', 't', false, config: 'network');
        final config = WireGuardConfig.parse(
          uciValuesOf(raw, config: 'network'),
        );
        expect(config.tunnels.single.name, 'wg0');

        // ...but the module RPC fails with ubus 4 and the ACL has no object.
        await expectLater(
          api.fetchWireGuardInstances(
            ipAddress: 'h',
            sysauth: 't',
            useHttps: false,
          ),
          throwsA(
            isA<RpcException>()
                .having((e) => e.status, 'status', 4)
                .having(
                  (e) => e.requiredPackage,
                  'package',
                  'luci-proto-wireguard',
                ),
          ),
        );
        final acl = await api.fetchSessionAcl('h', 't', false);
        expect(acl!.containsKey('luci.wireguard'), isFalse);
        expect(
          await api.checkUbusAccess(
            'h',
            't',
            false,
            object: 'luci.wireguard',
            function: 'getWgInstances',
          ),
          isFalse,
        );
      },
    );

    test(
      'installing the package flips the missing-module scenario to present',
      () async {
        final api = MockApiService(
          scenario: MockScenario.wireGuardModuleMissing,
        );
        final session = const RouterSession(
          routerId: 'reviewer',
          ipAddress: 'h',
          sysauth: 't',
          useHttps: false,
          token: 1,
        );
        final service = CapabilityService(api);
        var caps = await service.probe(session);
        expect(caps.wireguardModule, WireGuardModuleState.missing);

        // Run the install through the real service the UI uses.
        final install = await PackageInstallService(
          api,
        ).install(session, 'luci-proto-wireguard', manager: PackageManager.apk);
        expect(install.succeeded, isTrue);

        caps = await service.probe(session);
        expect(caps.wireguardModule, WireGuardModuleState.present);
        expect(caps.of(RouterFeature.wireguardInspect).available, isTrue);
        expect(caps.of(RouterFeature.wireguardManage).available, isTrue);
      },
    );
  });

  group('mock safety and envelope', () {
    test('mock fixture keys fail looksLikeWireGuardKey', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      Future<void> checkKeys(dynamic node) async {
        if (node is Map) {
          for (final entry in node.entries) {
            if (entry.key == 'public_key' ||
                entry.key == 'private_key' ||
                entry.key == 'preshared_key') {
              final value = entry.value.toString();
              expect(
                looksLikeWireGuardKey(value),
                isFalse,
                reason: 'fixture key must be fake: $value',
              );
            }
            await checkKeys(entry.value);
          }
        } else if (node is List) {
          for (final item in node) {
            await checkKeys(item);
          }
        }
      }

      final api = MockApiService();
      final network = await api.uciGetAll('h', 't', false, config: 'network');
      await checkKeys(network);
      final live = await api.call(
        'h',
        't',
        false,
        object: 'luci.wireguard',
        method: 'getWgInstances',
        params: const {},
      );
      await checkKeys(live);
    });

    test('successful file.exec returns the structured envelope', () async {
      final api = MockApiService();
      final result = await api.systemExec(
        'h',
        't',
        false,
        command: '/usr/libexec/package-manager-call',
        params: const ['install', 'luci-proto-wireguard'],
      );
      final list = result as List;
      expect(list[0], 0);
      final data = list[1] as Map;
      expect(data['code'], 0);
      expect(data['stdout'], isA<String>());
      expect(data['stderr'], isA<String>());
    });

    test('getWgInstances fixture fwmark off normalizes to null', () async {
      final api = MockApiService();
      final live = await api.fetchWireGuardInstances(
        ipAddress: 'h',
        sysauth: 't',
        useHttps: false,
      );
      expect(live['wg0']!.fwmark, isNull);
    });
  });

  group('writes round-trip through the overlay', () {
    // Without this a reviewer taps Block and watches the switch snap back.
    test('a set is visible on the next get', () async {
      final api = MockApiService();
      await uciValues(api, 'dhcp'); // seed

      await api.uciSet(
        'h',
        't',
        false,
        config: 'dhcp',
        section: 'lan',
        values: {'leasetime': '24h'},
      );

      final after = await uciValues(api, 'dhcp');
      expect((after['lan'] as Map)['leasetime'], '24h');
    });

    test('an add creates a readable section and reports its name', () async {
      final api = MockApiService();
      final result = await api.uciAdd(
        'h',
        't',
        false,
        config: 'dhcp',
        type: 'host',
        values: {'mac': 'AA:BB:CC:11:22:33', 'ip': '192.168.1.77'},
      );
      final section = (result as List)[1] as String;

      final after = await uciValues(api, 'dhcp');
      expect(after[section], isNotNull);
      final host = ClientConfigPlanner.findHost(after, 'aa:bb:cc:11:22:33');
      expect(host, isNotNull);
      expect(host!.ip, '192.168.1.77');
    });

    test('a delete removes the section', () async {
      final api = MockApiService();
      final before = await uciValues(api, 'firewall');
      final rule = ClientConfigPlanner.findBlockRule(
        before,
        'CC:DD:EE:98:76:54',
      );
      expect(rule, isNotNull, reason: 'fixture should ship one block rule');

      await api.uciDelete(
        'h',
        't',
        false,
        config: 'firewall',
        section: rule!.section,
      );

      final after = await uciValues(api, 'firewall');
      expect(
        ClientConfigPlanner.findBlockRule(after, 'CC:DD:EE:98:76:54'),
        isNull,
      );
    });

    test('revert restores the pre-write state', () async {
      final api = MockApiService();
      await uciValues(api, 'dhcp');
      await api.uciSet(
        'h',
        't',
        false,
        config: 'dhcp',
        section: 'lan',
        values: {'leasetime': '1h'},
      );
      await api.uciRevert('h', 't', false, config: 'dhcp');

      final after = await uciValues(api, 'dhcp');
      expect((after['lan'] as Map)['leasetime'], '12h');
    });

    test('staged changes are reported, then cleared by confirm', () async {
      final api = MockApiService();
      await uciValues(api, 'dhcp');
      await api.uciSet(
        'h',
        't',
        false,
        config: 'dhcp',
        section: 'lan',
        values: {'leasetime': '6h'},
      );

      expect(await api.uciChanges('h', 't', false), isNotEmpty);

      await api.uciApply('h', 't', false, rollback: true, timeoutSeconds: 90);
      expect(api.applyAwaitingConfirm, isTrue);

      await api.uciConfirm('h', 't', false);
      expect(api.applyAwaitingConfirm, isFalse);
      expect(await api.uciChanges('h', 't', false), isEmpty);
      // Confirm makes it the new baseline, so the value survives.
      final after = await uciValues(api, 'dhcp');
      expect((after['lan'] as Map)['leasetime'], '6h');
    });
  });
}
