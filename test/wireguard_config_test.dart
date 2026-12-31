import 'package:flutter_test/flutter_test.dart';

import 'package:luci_mobile/models/wireguard_config.dart';
import 'package:luci_mobile/services/api_service.dart';

const _serverPrivate = 'SERVERprivatekeyAAAAAAAAAAAAAAAAAAAAAAAAAAA=';
const _serverPublic = 'SERVERpublickeyAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';
const _peerPublic = 'PEERpublickeyAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';
const _peerPrivate = 'PEERprivatekeyAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';
const _peerPsk = 'PEERpresharedkeyAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';

Map<String, dynamic> _uciNetwork() => {
  'lan': {
    '.type': 'interface',
    '.name': 'lan',
    'proto': 'static',
    'device': 'br-lan',
  },
  'wg0': {
    '.type': 'interface',
    '.name': 'wg0',
    'description': 'Road Warrior',
    'proto': 'wireguard',
    'private_key': _serverPrivate,
    'listen_port': '51820',
    'addresses': ['10.10.0.1/24'],
    'ip6prefix': ['fd10:10::/64'],
    'mtu': '1420',
    'fwmark': '0x100',
    'nohostroute': '1',
  },
  'wgclient1': {
    '.type': 'wireguard_wg0',
    '.name': 'wgclient1',
    'description': 'Laptop',
    'public_key': _peerPublic,
    'private_key': _peerPrivate,
    'preshared_key': _peerPsk,
    'allowed_ips': ['10.10.0.2/32'],
    'route_allowed_ips': '1',
    'endpoint_host': '203.0.113.7',
    'endpoint_port': '51821',
    'persistent_keepalive': '25',
  },
  'wgclient2': {
    '.type': 'wireguard_wg0',
    '.name': 'wgclient2',
    'description': 'Disabled phone',
    'public_key': 'PHONEpublickeyAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
    'allowed_ips': '10.10.0.3/32 10.10.0.9/32',
    'disabled': '1',
    'persistent_keepalive': 'off',
    'endpoint_host': '2001:db8::5',
    'endpoint_port': 51822,
  },
  // A peer whose interface does not exist must not invent a tunnel.
  'orphan': {
    '.type': 'wireguard_wgmissing',
    '.name': 'orphan',
    'public_key': 'ORPHANpublickeyAAAAAAAAAAAAAAAAAAAAAAAAAA=',
  },
};

Map<String, dynamic> _ucodeLive() => {
  'wg0': {
    'name': 'wg0',
    'public_key': _serverPublic,
    'listen_port': '51820',
    'fwmark': '0',
    'peers': [
      {
        'name': 'Laptop',
        'public_key': _peerPublic,
        'endpoint': '203.0.113.7:51821',
        'allowed_ips': ['10.10.0.2/32'],
        'latest_handshake': '1766937600',
        'transfer_rx': '1024',
        'transfer_tx': '2048',
        'persistent_keepalive': '25',
      },
      {
        'name': 'Ghost',
        'public_key': 'GHOSTpublickeyAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
        'endpoint': '(none)',
        'allowed_ips': ['(none)'],
        'latest_handshake': '0',
        'transfer_rx': '0',
        'transfer_tx': '0',
        'persistent_keepalive': 'off',
      },
    ],
  },
  // Zero-peer live interface: kept with metadata.
  'wg1': {
    'name': 'wg1',
    'public_key': 'WG1publickeyAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
    'listen_port': '51830',
    'fwmark': '',
    'peers': [],
  },
};

void main() {
  group('WireGuardConfig.parse', () {
    test('finds only proto=wireguard interfaces with fields', () {
      final config = WireGuardConfig.parse(_uciNetwork());

      expect(config.tunnels, hasLength(1));
      final wg0 = config.tunnels.single;
      expect(wg0.name, 'wg0');
      expect(wg0.section, 'wg0');
      expect(wg0.device, isNull);
      expect(wg0.description, 'Road Warrior');
      expect(wg0.privateKey, _serverPrivate);
      expect(wg0.listenPort, 51820);
      expect(wg0.addresses, ['10.10.0.1/24']);
      expect(wg0.ip6prefix, ['fd10:10::/64']);
      expect(wg0.mtu, 1420);
      expect(wg0.fwmark, '0x100');
      expect(wg0.nohostroute, isTrue);
      expect(wg0.disabled, isFalse);
    });

    test('parses peers by literal wireguard_<section> type', () {
      final wg0 = WireGuardConfig.parse(_uciNetwork()).tunnels.single;
      expect(wg0.peers, hasLength(2));

      final laptop = wg0.peers.first;
      expect(laptop.publicKey, _peerPublic);
      expect(laptop.section, 'wgclient1');
      expect(laptop.interfaceSection, 'wg0');
      expect(laptop.description, 'Laptop');
      expect(laptop.privateKey, _peerPrivate);
      expect(laptop.presharedKey, _peerPsk);
      expect(laptop.allowedIps, ['10.10.0.2/32']);
      expect(laptop.routeAllowedIps, isTrue);
      expect(laptop.endpointHost, '203.0.113.7');
      expect(laptop.endpointPort, 51821);
      expect(laptop.persistentKeepalive, 25);
      expect(laptop.disabled, isFalse);
      expect(laptop.origin, WireGuardPeerOrigin.configured);

      final phone = wg0.peers.last;
      expect(phone.disabled, isTrue);
      expect(phone.persistentKeepalive, isNull);
      // A space-separated scalar list option still parses.
      expect(phone.allowedIps, ['10.10.0.3/32', '10.10.0.9/32']);
      // IPv6 endpoint host is stored bare in UCI; formatting brackets it.
      expect(phone.endpointHost, '2001:db8::5');
      expect(phone.endpointPort, 51822);
      expect(phone.effectiveEndpoint, '[2001:db8::5]:51822');
    });

    test('ignores peer sections whose interface section is absent', () {
      final config = WireGuardConfig.parse(_uciNetwork());
      expect(config.tunnels.map((t) => t.name), ['wg0']);
      expect(
        config.tunnels.single.peers.map((p) => p.section),
        isNot(contains('orphan')),
      );
    });

    test('keeps a zero-peer interface and its metadata', () {
      final config = WireGuardConfig.parse({
        'wg10': {
          '.type': 'interface',
          '.name': 'wg10',
          'proto': 'wireguard',
          'listen_port': '51899',
          'addresses': '10.99.0.1/24',
        },
      });
      expect(config.tunnels, hasLength(1));
      final t = config.tunnels.single;
      expect(t.peers, isEmpty);
      expect(t.listenPort, 51899);
      expect(t.addresses, ['10.99.0.1/24']);
    });

    test('defaults listen port when absent and reads boolean spellings', () {
      final config = WireGuardConfig.parse({
        'wg0': {
          '.type': 'interface',
          '.name': 'wg0',
          'proto': 'WireGuard',
          'disabled': 'yes',
          'nohostroute': 'true',
          'addresses': [],
        },
        'p': {
          '.type': 'wireguard_wg0',
          'public_key': _peerPublic,
          'route_allowed_ips': '0',
          'disabled': 'no',
        },
      });
      final t = config.tunnels.single;
      // listen_port absent in UCI is not silently claimed as 51820: the
      // configured port is null (unknown), while the effective port helper
      // still falls back for display/compat.
      expect(t.listenPort, isNull);
      expect(t.listenPortKnown, isFalse);
      expect(t.effectiveListenPort, wireGuardDefaultListenPort);
      expect(t.disabled, isTrue);
      expect(t.nohostroute, isTrue);
      expect(t.addresses, isEmpty);
      final p = t.peers.single;
      expect(p.routeAllowedIps, isFalse);
      expect(p.disabled, isFalse);
    });

    test('empty or non-WireGuard config yields no tunnels', () {
      expect(WireGuardConfig.parse(const {}).isEmpty, isTrue);
      expect(
        WireGuardConfig.parse(_uciNetwork()..remove('wg0')).isEmpty,
        isTrue,
      );
    });

    test('uses the section name for the tunnel when .name differs', () {
      final config = WireGuardConfig.parse({
        'wg_renamed': {
          '.type': 'interface',
          '.name': 'wg0',
          'proto': 'wireguard',
        },
        'p': {'.type': 'wireguard_wg_renamed', 'public_key': _peerPublic},
      });
      final t = config.tunnels.single;
      expect(t.name, 'wg0');
      expect(t.section, 'wg_renamed');
      expect(t.peers.single.interfaceSection, 'wg_renamed');
    });
  });

  group('merge with live status', () {
    test('merges live peers into configured ones and keeps metadata', () {
      final config = WireGuardConfig.parse(_uciNetwork());
      final live = RealApiService.parseWireGuardInstances(_ucodeLive());
      final tunnels = WireGuardConfig.merge(config, live: live);

      // wg0 (configured) followed by wg1 (live-only).
      expect(tunnels.map((t) => t.name), ['wg0', 'wg1']);

      final wg0 = tunnels.first;
      expect(wg0.isLive, isTrue);
      expect(wg0.liveUnavailable, isFalse);
      expect(wg0.effectivePublicKey, _serverPublic);
      expect(wg0.effectiveListenPort, 51820);
      expect(wg0.peers, hasLength(3));

      final laptop = wg0.peers.first;
      expect(laptop.lastHandshake, 1766937600);
      expect(laptop.hasHandshake, isTrue);
      expect(laptop.transferRx, 1024);
      expect(laptop.transferTx, 2048);
      expect(laptop.effectiveEndpoint, '203.0.113.7:51821');

      // Configured disabled peer with no live entry keeps its config only.
      final phone = wg0.peers[1];
      expect(phone.section, 'wgclient2');
      expect(phone.lastHandshake, isNull);
      expect(phone.hasHandshake, isFalse);
      expect(phone.disabled, isTrue);

      // Live-only peer is appended, marked liveOnly, `(none)` dropped.
      final ghost = wg0.peers.last;
      expect(ghost.origin, WireGuardPeerOrigin.liveOnly);
      expect(ghost.publicKey, 'GHOSTpublickeyAAAAAAAAAAAAAAAAAAAAAAAAAAA=');
      expect(ghost.effectiveEndpoint, isNull);
      expect(ghost.allowedIps, isEmpty);

      final wg1 = tunnels.last;
      expect(wg1.isLive, isTrue);
      expect(wg1.peers, isEmpty);
      expect(wg1.live!.listenPort, 51830);
    });

    test('live-only tunnel is exposed when config has none', () {
      final tunnels = WireGuardConfig.merge(
        WireGuardConfig.empty,
        live: RealApiService.parseWireGuardInstances(_ucodeLive()),
      );
      expect(tunnels.map((t) => t.name), ['wg0', 'wg1']);
      expect(tunnels.first.isConfigured, isFalse);
      expect(tunnels.first.peers.first.origin, WireGuardPeerOrigin.liveOnly);
    });

    test('liveUnavailable marks configured tunnels but does not hide them', () {
      final config = WireGuardConfig.parse(_uciNetwork());
      final tunnels = WireGuardConfig.merge(
        config,
        live: null,
        liveUnavailable: true,
      );
      expect(tunnels, hasLength(1));
      expect(tunnels.single.liveUnavailable, isTrue);
      expect(tunnels.single.isLive, isFalse);
      expect(tunnels.single.peers, hasLength(2));
      expect(tunnels.single.peers.first.lastHandshake, isNull);
    });

    test('live data with no matching interface is not liveUnavailable', () {
      final config = WireGuardConfig.parse({
        'wg0': {'.type': 'interface', '.name': 'wg0', 'proto': 'wireguard'},
      });
      final tunnels = WireGuardConfig.merge(
        config,
        live: const {},
        liveUnavailable: false,
      );
      expect(tunnels.single.live, isNull);
      expect(tunnels.single.liveUnavailable, isFalse);
    });
  });

  group('parseWireGuardInstances shapes', () {
    test('real ucode shape: list peers, string values, latest_handshake', () {
      final live = RealApiService.parseWireGuardInstances(_ucodeLive());
      expect(live.keys, ['wg0', 'wg1']);

      final wg0 = live['wg0']!;
      expect(wg0.name, 'wg0');
      expect(wg0.publicKey, _serverPublic);
      expect(wg0.listenPort, 51820);
      expect(wg0.peers, hasLength(2));

      final laptop = wg0.peers.first;
      expect(laptop.publicKey, _peerPublic);
      expect(laptop.name, 'Laptop');
      expect(laptop.endpoint, '203.0.113.7:51821');
      expect(laptop.allowedIps, ['10.10.0.2/32']);
      expect(laptop.lastHandshake, 1766937600);
      expect(laptop.transferRx, 1024);
      expect(laptop.transferTx, 2048);
      expect(laptop.persistentKeepalive, 25);

      final ghost = wg0.peers.last;
      // `(none)` endpoint and allowed_ips are normalized to absent.
      expect(ghost.endpoint, isNull);
      expect(ghost.allowedIps, isEmpty);
      expect(ghost.lastHandshake, 0);
      // An explicit live `off` normalizes to 0 (not null) so the UI can show
      // Off instead of falling back to the configured keepalive.
      expect(ghost.persistentKeepalive, 0);

      final wg1 = live['wg1']!;
      expect(wg1.peers, isEmpty);
      expect(wg1.listenPort, 51830);
      expect(wg1.publicKey, 'WG1publickeyAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=');
    });

    test('legacy map-of-peers shape with last_handshake', () {
      final live = RealApiService.parseWireGuardInstances({
        'wg0': {
          'interface': 'wg0',
          'public_key': 'server',
          'listen_port': 51820,
          'peers': {
            'peerA': {
              'public_key': 'peerA',
              'name': 'Laptop',
              'endpoint': '192.168.1.150:51821',
              'last_handshake': 1700000000,
              'allowed_ips': ['10.0.0.2/32'],
              'persistent_keepalive': 25,
              'transfer_rx': 123,
              'transfer_tx': 456,
            },
          },
        },
      });
      final wg0 = live['wg0']!;
      expect(wg0.peers, hasLength(1));
      expect(wg0.peers.first.publicKey, 'peerA');
      expect(wg0.peers.first.lastHandshake, 1700000000);
      expect(wg0.peers.first.persistentKeepalive, 25);
    });

    test('peer map key is used when public_key is missing', () {
      final live = RealApiService.parseWireGuardInstances({
        'wg0': {
          'peers': {
            'keyFromMap': {'endpoint': '1.2.3.4:5'},
          },
        },
      });
      expect(live['wg0']!.peers.single.publicKey, 'keyFromMap');
    });

    test('empty map yields empty; non-map is a parse failure', () {
      expect(RealApiService.parseWireGuardInstances(const {}), isEmpty);
      expect(
        () => RealApiService.parseWireGuardInstances(<dynamic>[]),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => RealApiService.parseWireGuardInstances(null),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => RealApiService.parseWireGuardInstances({'wg0': 'oops'}),
        throwsA(isA<FormatException>()),
      );
    });

    test('scalar allowed_ips and fwmark off/(none) are normalized', () {
      final live = RealApiService.parseWireGuardInstances({
        'wg0': {
          'fwmark': 'off',
          'peers': [
            {'public_key': 'peerA', 'allowed_ips': '10.0.0.2/32 10.0.0.9/32'},
          ],
        },
        'wg1': {'fwmark': '(none)', 'peers': []},
        'wg2': {'fwmark': '0x42', 'peers': []},
      });
      expect(live['wg0']!.fwmark, isNull);
      expect(live['wg0']!.peers.single.allowedIps, [
        '10.0.0.2/32',
        '10.0.0.9/32',
      ]);
      expect(live['wg1']!.fwmark, isNull);
      expect(live['wg2']!.fwmark, '0x42');

      // Scalar list option in a UCI peer also parses.
      final config = WireGuardConfig.parse({
        'wg0': {
          '.type': 'interface',
          '.name': 'wg0',
          'proto': 'wireguard',
          'fwmark': 'off',
        },
        'p': {
          '.type': 'wireguard_wg0',
          'public_key': _peerPublic,
          'allowed_ips': '10.0.0.2/32 10.0.0.9/32',
        },
      });
      expect(config.tunnels.single.fwmark, isNull);
    });

    test('malformed peer without public_key is skipped and reported', () {
      final result = WireGuardConfig.parseWithDiagnostics({
        'wg0': {'.type': 'interface', '.name': 'wg0', 'proto': 'wireguard'},
        'good': {'.type': 'wireguard_wg0', 'public_key': _peerPublic},
        'bad': {'.type': 'wireguard_wg0', 'description': 'no key'},
      });
      expect(result.config.tunnels.single.peers.map((p) => p.publicKey), [
        _peerPublic,
      ]);
      expect(result.skippedPeers, ['bad']);
    });

    test('live interface matches by kernel device before section/name', () {
      // UCI section is `vpn`, interface name `wg0`, kernel device `wg-kernel`
      // (the live RPC key). Without device matching this would create a
      // duplicate live-only entry.
      final config = WireGuardConfig.parse({
        'vpn': {
          '.type': 'interface',
          '.name': 'wg0',
          'proto': 'wireguard',
          'device': 'wg-kernel',
        },
        'p': {'.type': 'wireguard_vpn', 'public_key': _peerPublic},
      });
      expect(config.tunnels.single.device, 'wg-kernel');
      final live = RealApiService.parseWireGuardInstances({
        'wg-kernel': {
          'name': 'wg-kernel',
          'public_key': _serverPublic,
          'peers': [],
        },
        'wg-device-only': {
          'public_key': 'OTHERpublickeyAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
          'peers': [],
        },
      });
      final tunnels = WireGuardConfig.merge(config, live: live);
      expect(tunnels.map((t) => t.name), ['wg0', 'wg-device-only']);
      expect(tunnels.first.isLive, isTrue);
      expect(tunnels.first.live!.name, 'wg-kernel');
      expect(tunnels.first.effectivePublicKey, _serverPublic);
    });

    test('legacy peers payload keeps interface names and normalized peers', () {
      final live = RealApiService.parseWireGuardInstances(_ucodeLive());
      final all = RealApiService.wireGuardPeersPayload(live, interface: '')!;
      // wg1 has no live peers, so the legacy Interfaces page shape omits it.
      expect(all.keys, ['wg0']);
      final wg0 = all['wg0'] as Map<String, dynamic>;
      final peers = wg0['peers'] as Map<String, dynamic>;
      expect(peers.keys, contains(_peerPublic));
      final peer = peers[_peerPublic] as Map<String, dynamic>;
      expect(peer['name'], 'Laptop');
      expect(peer['endpoint'], '203.0.113.7:51821');
      expect(peer['last_handshake'], 1766937600);
      expect(peer['allowed_ips'], ['10.10.0.2/32']);
      expect(peer['transfer_rx'], 1024);

      final ghost =
          peers['GHOSTpublickeyAAAAAAAAAAAAAAAAAAAAAAAAAAA=']
              as Map<String, dynamic>;
      expect(ghost['endpoint'], 'N/A');
      expect(ghost['allowed_ips'], isEmpty);

      final single = RealApiService.wireGuardPeersPayload(
        live,
        interface: 'wg0',
      );
      expect(single, isNotNull);
      expect((single!['peers'] as Map).keys, peers.keys);
      expect(
        RealApiService.wireGuardPeersPayload(live, interface: 'wg1'),
        isNull,
      );
    });
  });

  group('secret redaction', () {
    test('toString never contains private or preshared keys', () {
      final config = WireGuardConfig.parse(_uciNetwork());
      final tunnel = config.tunnels.single;
      final peer = tunnel.peers.first;
      final live = RealApiService.parseWireGuardInstances(_ucodeLive());

      for (final text in [
        tunnel.toString(),
        peer.toString(),
        live['wg0']!.toString(),
        live['wg0']!.peers.first.toString(),
      ]) {
        expect(text, isNot(contains(_serverPrivate)));
        expect(text, isNot(contains(_peerPrivate)));
        expect(text, isNot(contains(_peerPsk)));
      }
      expect(tunnel.toString(), contains('redacted'));
      expect(peer.toString(), contains('redacted'));
    });
  });

  group('helpers', () {
    test('shortKey shortens long keys and leaves unknown as Unknown', () {
      expect(shortKey(''), 'Unknown');
      expect(shortKey('short'), 'short');
      // 44-char key -> first 8 + "..." + last 8.
      final key = '${'A' * 43}=';
      expect(key.length, 44);
      expect(shortKey(key), 'AAAAAAAA...AAAAAAA=');
    });

    test('looksLikeWireGuardKey validates 44-char Base64 keys', () {
      expect(looksLikeWireGuardKey(_peerPublic), isTrue);
      expect(looksLikeWireGuardKey('short'), isFalse);
      expect(looksLikeWireGuardKey('${'A' * 43}!'), isFalse);
      expect(
        looksLikeWireGuardKey('AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='),
        isTrue,
      );
    });
  });

  group('keepalive normalization', () {
    test('explicit live off (0) overrides a configured keepalive', () {
      final peer = WireGuardPeerStatus(
        publicKey: _peerPublic,
        persistentKeepalive: 25,
        live: const WireGuardLivePeer(
          publicKey: _peerPublic,
          persistentKeepalive: 0,
        ),
      );
      expect(peer.effectivePersistentKeepalive, 0);
    });

    test('missing live keepalive falls back to configured', () {
      final peer = WireGuardPeerStatus(
        publicKey: _peerPublic,
        persistentKeepalive: 25,
        live: const WireGuardLivePeer(publicKey: _peerPublic),
      );
      expect(peer.effectivePersistentKeepalive, 25);
    });

    test('invalid live keepalive parses as null, off as 0', () {
      final live = RealApiService.parseWireGuardInstances({
        'wg0': {
          'peers': [
            {'public_key': 'p', 'persistent_keepalive': 'bogus'},
            {'public_key': 'q', 'persistent_keepalive': 'off'},
            {'public_key': 'r', 'persistent_keepalive': '25'},
          ],
        },
      });
      expect(live['wg0']!.peers[0].persistentKeepalive, isNull);
      expect(live['wg0']!.peers[1].persistentKeepalive, 0);
      expect(live['wg0']!.peers[2].persistentKeepalive, 25);
    });
  });

  group('handshake freshness', () {
    test('recent handshake is connected, expired is not, epoch 0 never', () {
      final t = WireGuardConfig.parse({
        'wg0': {'.type': 'interface', '.name': 'wg0', 'proto': 'wireguard'},
        'p': {'.type': 'wireguard_wg0', 'public_key': _peerPublic},
      }).tunnels.single;
      const now = 1767000000;
      WireGuardPeerStatus withHandshake(int epoch) => t.peers.single.copyWith(
        live: WireGuardLivePeer(publicKey: _peerPublic, lastHandshake: epoch),
      );

      // 30 seconds ago: connected.
      expect(withHandshake(now - 30).isConnectedAt(now), isTrue);
      // exactly at the window edge: still connected.
      expect(
        withHandshake(now - wireGuardHandshakeFreshness.inSeconds)
            .isConnectedAt(now),
        isTrue,
      );
      // one second past the window: disconnected.
      expect(
        withHandshake(now - wireGuardHandshakeFreshness.inSeconds - 1)
            .isConnectedAt(now),
        isFalse,
      );
      // days ago: disconnected.
      expect(withHandshake(now - 3 * 86400).isConnectedAt(now), isFalse);
      // never (epoch 0 / no live peer): disconnected.
      expect(withHandshake(0).isConnectedAt(now), isFalse);
      expect(t.peers.single.isConnectedAt(now), isFalse);
    });
  });
}
