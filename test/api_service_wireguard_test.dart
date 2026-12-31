import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:luci_mobile/services/api_service.dart';

/// Serves the given ubus `result` for every call, recording requests.
Future<(String host, List<Map<String, dynamic>> requests)> _serve(
  dynamic result,
) async {
  final requests = <Map<String, dynamic>>[];
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen((request) async {
    final payload = jsonDecode(await utf8.decoder.bind(request).join());
    requests.add(Map<String, dynamic>.from(payload));
    request.response.headers.contentType = ContentType.json;
    request.response.write(
      jsonEncode({'jsonrpc': '2.0', 'id': 1, 'result': result}),
    );
    await request.response.close();
  });
  return ('127.0.0.1:${server.port}', requests);
}

void main() {
  group('fetchWireGuardInstances', () {
    test(
      'sends luci.wireguard.getWgInstances and parses the real ucode shape',
      () async {
        final (host, requests) = await _serve([
          0,
          {
            'wg0': {
              'name': 'wg0',
              'public_key': 'SERVERpublickeyAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
              'listen_port': '51820',
              'fwmark': '',
              'peers': [
                {
                  'name': 'client1 full-tunnel',
                  'public_key': 'PEERpublickeyAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
                  'endpoint': '192.168.1.45:54561',
                  'allowed_ips': ['10.10.0.2/32'],
                  'latest_handshake': '1766937600',
                  'transfer_rx': '4096',
                  'transfer_tx': '8192',
                  'persistent_keepalive': 'off',
                },
              ],
            },
            // zero-peer interface is kept with metadata
            'wg1': {
              'name': 'wg1',
              'public_key': 'WG1publickeyAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
              'listen_port': '51830',
              'fwmark': '0x100',
              'peers': [],
            },
          },
        ]);

        final instances = await RealApiService().fetchWireGuardInstances(
          ipAddress: host,
          sysauth: 'token',
          useHttps: false,
        );

        final params = requests.single['params'] as List<dynamic>;
        expect(params[1], 'luci.wireguard');
        expect(params[2], 'getWgInstances');
        expect(params[3], isEmpty);

        expect(instances.keys, ['wg0', 'wg1']);
        final wg0 = instances['wg0']!;
        expect(wg0.publicKey, 'SERVERpublickeyAAAAAAAAAAAAAAAAAAAAAAAAAAAA=');
        expect(wg0.listenPort, 51820);
        expect(wg0.peers.single.name, 'client1 full-tunnel');
        expect(wg0.peers.single.lastHandshake, 1766937600);
        // An explicit live "off" normalizes to 0 (Off), not null, so it does
        // not fall back to the configured keepalive.
        expect(wg0.peers.single.persistentKeepalive, 0);
        expect(wg0.peers.single.transferRx, 4096);
        expect(wg0.peers.single.transferTx, 8192);

        final wg1 = instances['wg1']!;
        expect(wg1.peers, isEmpty);
        expect(wg1.listenPort, 51830);
        expect(wg1.fwmark, '0x100');
      },
    );

    test('parses the legacy map-of-peers shape with last_handshake', () async {
      final (host, _) = await _serve([
        0,
        {
          'wg0': {
            'interface': 'wg0',
            'public_key': 'server',
            'listen_port': 51820,
            'peers': {
              'peer_public_key_laptop': {
                'public_key': 'peer_public_key_laptop',
                'name': 'Laptop',
                'endpoint': '192.168.1.150:51821',
                'last_handshake': 1700000000,
                'allowed_ips': ['10.0.0.2/32'],
                'transfer_rx': 123,
                'transfer_tx': 456,
                'persistent_keepalive': 25,
              },
            },
          },
        },
      ]);

      final instances = await RealApiService().fetchWireGuardInstances(
        ipAddress: host,
        sysauth: 'token',
        useHttps: false,
      );
      final wg0 = instances['wg0']!;
      expect(wg0.peers.single.publicKey, 'peer_public_key_laptop');
      expect(wg0.peers.single.lastHandshake, 1700000000);
      expect(wg0.peers.single.persistentKeepalive, 25);
    });

    test('an empty {} is a successful empty result, not an error', () async {
      final (host, _) = await _serve([0, <String, dynamic>{}]);

      final instances = await RealApiService().fetchWireGuardInstances(
        ipAddress: host,
        sysauth: 'token',
        useHttps: false,
      );
      expect(instances, isEmpty);
    });

    test(
      'ubus status 4 (not found) throws RpcException -> luci-proto-wireguard',
      () async {
        final (host, _) = await _serve([4, 'Command failed: Not found']);

        await expectLater(
          RealApiService().fetchWireGuardInstances(
            ipAddress: host,
            sysauth: 'token',
            useHttps: false,
          ),
          throwsA(
            isA<RpcException>()
                .having((e) => e.status, 'status', 4)
                .having((e) => e.isUnavailable, 'isUnavailable', isTrue)
                .having(
                  (e) => e.requiredPackage,
                  'requiredPackage',
                  'luci-proto-wireguard',
                ),
          ),
        );
        final info = describeApiError(
          const RpcException(
            object: 'luci.wireguard',
            method: 'getWgInstances',
            status: 4,
          ),
        );
        expect(info.kind, ApiErrorKind.missingPackage);
        expect(info.package, 'luci-proto-wireguard');
      },
    );

    test('ubus status 3 (method not found) also maps to the package', () async {
      final (host, _) = await _serve([3, 'Method not found']);
      await expectLater(
        RealApiService().fetchWireGuardInstances(
          ipAddress: host,
          sysauth: 'token',
          useHttps: false,
        ),
        throwsA(
          isA<RpcException>().having(
            (e) => e.requiredPackage,
            'requiredPackage',
            'luci-proto-wireguard',
          ),
        ),
      );
    });

    test('ubus status 8 (not supported) is not a missing package', () async {
      final (host, _) = await _serve([8, 'Operation not supported']);
      try {
        await RealApiService().fetchWireGuardInstances(
          ipAddress: host,
          sysauth: 'token',
          useHttps: false,
        );
        fail('expected RpcException');
      } on RpcException catch (e) {
        // Status 8 is not "module missing": the WireGuard probe reports it
        // as probeFailed and offers no install.
        expect(e.status, 8);
        expect(e.isMissingModule, isFalse);
        expect(e.isUnavailable, isTrue);
      }
    });

    test('ubus status 6 is access denied, not a missing package', () async {
      final (host, _) = await _serve([6, 'Access denied']);
      try {
        await RealApiService().fetchWireGuardInstances(
          ipAddress: host,
          sysauth: 'token',
          useHttps: false,
        );
        fail('expected RpcException');
      } on RpcException catch (e) {
        expect(e.status, 6);
        expect(e.isAccessDenied, isTrue);
        expect(e.requiredPackage, isNull);
        expect(describeApiError(e).kind, ApiErrorKind.noPermission);
      }
    });

    test(
      'a non-map success body is a parse failure, not valid empty',
      () async {
        final (host, _) = await _serve([0, 'oops']);
        await expectLater(
          RealApiService().fetchWireGuardInstances(
            ipAddress: host,
            sysauth: 'token',
            useHttps: false,
          ),
          throwsA(isA<RpcException>()),
        );
      },
    );

    test('non-object interface or non-list peers is a parse failure', () async {
      for (final body in [
        {'wg0': 'not a map'},
        {
          'wg0': {'peers': 'oops'},
        },
      ]) {
        final (host, _) = await _serve([0, body]);
        await expectLater(
          RealApiService().fetchWireGuardInstances(
            ipAddress: host,
            sysauth: 'token',
            useHttps: false,
          ),
          throwsA(isA<RpcException>()),
          reason: '$body',
        );
      }
    });

    test('a malformed JSON-RPC envelope throws RpcException', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        await request.drain<void>();
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({'jsonrpc': '2.0', 'id': 1}));
        await request.response.close();
      });
      await expectLater(
        RealApiService().fetchWireGuardInstances(
          ipAddress: '127.0.0.1:${server.port}',
          sysauth: 'token',
          useHttps: false,
        ),
        throwsA(isA<RpcException>()),
      );
    });
  });

  group('legacy fetchWireGuardPeers shares normalization', () {
    test(
      'returns the Interfaces page payload for the real ucode shape',
      () async {
        final (host, _) = await _serve([
          0,
          {
            'wg0': {
              'name': 'wg0',
              'public_key': 'server',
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
            'wg1': {'name': 'wg1', 'listen_port': '51830', 'peers': []},
          },
        ]);

        final all = await RealApiService().fetchWireGuardPeers(
          ipAddress: host,
          sysauth: 'token',
          useHttps: false,
          interface: '',
        );
        expect(all!.keys, ['wg0']); // zero-peer wg1 omitted as before
        final peers = (all['wg0'] as Map)['peers'] as Map<String, dynamic>;
        final peer =
            peers['PEERpublickeyAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=']
                as Map<String, dynamic>;
        expect(peer['name'], 'Laptop');
        expect(peer['endpoint'], '203.0.113.7:51821');
        expect(peer['last_handshake'], 1766937600);
        expect(peer['allowed_ips'], ['10.10.0.2/32']);
        expect(peer['transfer_rx'], 10);

        final one = await RealApiService().fetchWireGuardPeers(
          ipAddress: host,
          sysauth: 'token',
          useHttps: false,
          interface: 'wg0',
        );
        expect(one!['interface'], 'wg0');
      },
    );

    test('swallows errors as null, preserving the legacy contract', () async {
      final (host, _) = await _serve([4, 'Command failed: Not found']);
      final result = await RealApiService().fetchWireGuardPeers(
        ipAddress: host,
        sysauth: 'token',
        useHttps: false,
        interface: '',
      );
      expect(result, isNull);
    });
  });

  group('ubusListObjects', () {
    test(
      'sends method list with empty params and reads LuCI nested names',
      () async {
        final (host, requests) = await _serve([
          ['uci', 'luci.wireguard', 'system'],
        ]);
        final objects = await RealApiService().ubusListObjects(
          ipAddress: host,
          sysauth: 'token',
          useHttps: false,
        );
        expect(objects, {'uci', 'luci.wireguard', 'system'});
        expect(requests.single['method'], 'list');
        // `params` must be empty: the names are in the reply. Passing the
        // session token would ask for an object named after the token and
        // yield an empty map.
        expect(requests.single['params'], isEmpty);
      },
    );

    test('flat name list (Lua-based LuCI) is accepted', () async {
      final (host, _) = await _serve(['uci', 'luci.wireguard', 'system']);
      final objects = await RealApiService().ubusListObjects(
        ipAddress: host,
        sysauth: 'token',
        useHttps: false,
      );
      expect(objects, {'uci', 'luci.wireguard', 'system'});
    });

    test('flat name list without luci.wireguard lacks the name', () async {
      final (host, _) = await _serve(['uci', 'system']);
      final objects = await RealApiService().ubusListObjects(
        ipAddress: host,
        sysauth: 'token',
        useHttps: false,
      );
      expect(objects.contains('luci.wireguard'), isFalse);
    });

    test('nested reply without luci.wireguard lacks the name', () async {
      final (host, _) = await _serve([
        ['uci', 'system'],
      ]);
      final objects = await RealApiService().ubusListObjects(
        ipAddress: host,
        sysauth: 'token',
        useHttps: false,
      );
      expect(objects.contains('luci.wireguard'), isFalse);
    });

    test('unexpected reply shape is rejected, not read as empty', () async {
      final (host, _) = await _serve('not-a-list-or-map');
      await expectLater(
        RealApiService().ubusListObjects(
          ipAddress: host,
          sysauth: 'token',
          useHttps: false,
        ),
        throwsA(isA<RpcException>()),
      );
    });
  });
}
