import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:luci_mobile/services/api_service.dart';
import 'package:luci_mobile/services/mock_api_service.dart';
import 'package:luci_mobile/services/wol_service.dart';
import 'package:luci_mobile/state/router_session.dart';

class _ConfigApi extends MockApiService {
  Map<String, dynamic>? etherwake;
  Map<String, dynamic>? luciWol;
  Object? execReply;
  Object? execError;
  Object readError = Exception('timeout');

  /// Current-layout routers answer `luci.wol stat`; legacy routers do not
  /// have that object. Tests opt into the current layout by setting this.
  Map<String, dynamic>? stat;
  Object statError = const RpcException(
    object: 'luci.wol',
    method: 'stat',
    status: 4,
  );

  int reads = 0;
  int statCalls = 0;
  String? sentObject;
  String? sentMethod;
  String? sentCommand;
  List<String>? sentParams;

  @override
  Future<dynamic> uciGetAll(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String config,
    BuildContext? context,
  }) async {
    reads++;
    final values = config == 'luci-wol' ? luciWol : etherwake;
    if (values == null) throw readError;
    return [
      0,
      {'values': values},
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
    if (object == 'luci.wol' && method == 'stat') {
      statCalls++;
      if (stat == null) throw statError;
      return [0, stat];
    }

    sentObject = object;
    sentMethod = method;
    if (execError != null) throw execError!;
    sentCommand = (params?['name'] ?? params?['command']) as String?;
    final args = params?['args'] ?? params?['params'];
    sentParams = (args as List).cast<String>();
    return execReply ??
        [
          0,
          {'code': 0, 'stdout': 'sent'},
        ];
  }
}

void main() {
  const session = RouterSession(
    routerId: 'r1',
    ipAddress: '192.168.1.1',
    sysauth: 'sid',
    useHttps: false,
    token: 1,
  );

  group('current luci-app-wol layout', () {
    test('uses luci.wol exec and the saved target settings', () async {
      final api = _ConfigApi()
        ..stat = {'etherwake': true, 'wakeonlan': false}
        ..luciWol = {
          'defaults': {'.type': 'wol', 'executable': '/usr/bin/etherwake'},
          'target1': {
            '.type': 'target',
            'name': 'PC',
            'mac': 'AA:BB:CC:DD:EE:FF',
            'iface': 'br-lan',
            'broadcast': '1',
            'password': '00:22:44:66:88:aa',
          },
        };

      expect(await WolService(api).wake(session, 'aa:bb:cc:dd:ee:ff'), isTrue);
      expect(api.sentObject, 'luci.wol');
      expect(api.sentMethod, 'exec');
      expect(api.sentCommand, '/usr/bin/etherwake');
      expect(api.sentParams, [
        '-D',
        '-i',
        'br-lan',
        '-b',
        '-p',
        '00:22:44:66:88:aa',
        'aa:bb:cc:dd:ee:ff',
      ]);
    });

    test('defaults an unsaved target to br-lan broadcast', () async {
      final api = _ConfigApi()
        ..stat = {'etherwake': true, 'wakeonlan': false}
        ..luciWol = {
          'defaults': {'.type': 'wol'},
        };

      expect(await WolService(api).wake(session, 'aa:bb:cc:dd:ee:ff'), isTrue);
      expect(api.sentParams, ['-D', '-i', 'br-lan', '-b', 'aa:bb:cc:dd:ee:ff']);
    });

    test('honours wakeonlan as the configured executable', () async {
      final api = _ConfigApi()
        ..stat = {'etherwake': true, 'wakeonlan': true}
        ..luciWol = {
          'defaults': {'.type': 'wol', 'executable': '/usr/bin/wakeonlan'},
        };

      expect(await WolService(api).wake(session, 'aa:bb:cc:dd:ee:ff'), isTrue);
      expect(api.sentCommand, '/usr/bin/wakeonlan');
      expect(api.sentParams, ['aa:bb:cc:dd:ee:ff']);
    });

    test('does not fall back when no wake utility is installed', () async {
      final api = _ConfigApi()..stat = {'etherwake': false, 'wakeonlan': false};

      expect(await WolService(api).wake(session, 'aa:bb:cc:dd:ee:ff'), isFalse);
      expect(api.sentObject, isNull);
    });

    // Utility availability is re-asked on every wake: installing wakeonlan
    // (and configuring it as the executable) between taps must take effect
    // without restarting the app.
    test('utility availability is refreshed on each wake', () async {
      final api = _ConfigApi()
        ..stat = {'etherwake': true, 'wakeonlan': false}
        ..luciWol = {
          'defaults': {'.type': 'wol', 'executable': '/usr/bin/wakeonlan'},
        };
      final wol = WolService(api);

      await wol.wake(session, 'aa:bb:cc:dd:ee:ff');
      expect(api.sentCommand, '/usr/bin/etherwake');

      api.stat = {'etherwake': true, 'wakeonlan': true};
      await wol.wake(session, 'aa:bb:cc:dd:ee:ff');
      expect(api.sentCommand, '/usr/bin/wakeonlan');
      expect(api.statCalls, 2);
    });

    // A failed config read is not proof that no target is saved: waking
    // with the unsaved defaults could omit a saved SecureOn password or
    // interface and still report success.
    test('an unreadable luci-wol config fails the wake', () async {
      final api = _ConfigApi()..stat = {'etherwake': true, 'wakeonlan': false};

      expect(await WolService(api).wake(session, 'aa:bb:cc:dd:ee:ff'), isFalse);
      expect(api.sentObject, isNull);
    });

    // A config that does not exist cannot hold a saved target, so the
    // unsaved-target defaults still apply.
    test('a missing luci-wol config still uses the defaults', () async {
      final api = _ConfigApi()
        ..stat = {'etherwake': true, 'wakeonlan': false}
        ..readError = const RpcException(
          object: 'uci',
          method: 'get',
          status: 4,
        );

      expect(await WolService(api).wake(session, 'aa:bb:cc:dd:ee:ff'), isTrue);
      expect(api.sentParams, ['-D', '-i', 'br-lan', '-b', 'aa:bb:cc:dd:ee:ff']);
    });
  });

  // Without `-i`, etherwake sends on eth0 - the switch conduit on a DSA
  // router, where the frame never reaches a LAN port. luci-app-wol's own
  // config says which interface to use.
  test('legacy wake sends on the configured etherwake interface', () async {
    final api = _ConfigApi()
      ..etherwake = {
        'setup': {'.type': 'etherwake', 'interface': 'br-lan'},
      };

    expect(await WolService(api).wake(session, 'aa:bb:cc:dd:ee:ff'), isTrue);
    expect(api.sentObject, 'file');
    expect(api.sentMethod, 'exec');
    expect(api.sentCommand, '/usr/bin/etherwake');
    expect(api.sentParams, ['-D', '-i', 'br-lan', 'aa:bb:cc:dd:ee:ff']);
  });

  test('unreadable legacy etherwake config uses no interface', () async {
    final api = _ConfigApi();

    expect(await WolService(api).wake(session, 'aa:bb:cc:dd:ee:ff'), isTrue);
    expect(api.sentParams, ['-D', 'aa:bb:cc:dd:ee:ff']);
  });

  // Nothing acknowledges a magic packet, so this return value is the only
  // signal the user gets: a reply carrying no exit status is not a send.
  test('a reply with no exit status is not reported as sent', () async {
    final api = _ConfigApi()
      ..etherwake = {
        'setup': {'.type': 'etherwake', 'interface': 'br-lan'},
      }
      ..execReply = [0, 'sent'];

    expect(await WolService(api).wake(session, 'aa:bb:cc:dd:ee:ff'), isFalse);
  });

  // A router without luci-app-wol has no config; that answer is kept, so a
  // second wake does not pay for the same failed round trip.
  test('a missing legacy etherwake config is asked about once', () async {
    final api = _ConfigApi()
      ..readError = const RpcException(object: 'uci', method: 'get', status: 4);
    final wol = WolService(api);

    await wol.wake(session, 'aa:bb:cc:dd:ee:ff');
    await wol.wake(session, 'aa:bb:cc:dd:ee:ff');

    expect(api.reads, 1);
    expect(api.sentParams, ['-D', 'aa:bb:cc:dd:ee:ff']);
  });

  // "No luci.wol object" is not remembered either: installing
  // luci-app-wol mid-session must be discovered by the next wake, without
  // a re-login or an app restart.
  test('RPC absence is re-probed on the next wake', () async {
    final api = _ConfigApi()
      ..etherwake = {
        'setup': {'.type': 'etherwake', 'interface': 'br-lan'},
      };
    final wol = WolService(api);

    await wol.wake(session, 'aa:bb:cc:dd:ee:ff');
    expect(api.sentObject, 'file');
    await wol.wake(session, 'aa:bb:cc:dd:ee:ff');
    expect(api.statCalls, 2);

    api
      ..stat = {'etherwake': true, 'wakeonlan': false}
      ..luciWol = {
        'defaults': {'.type': 'wol'},
      };
    await wol.wake(session, 'aa:bb:cc:dd:ee:ff');
    expect(api.sentObject, 'luci.wol');
    expect(api.statCalls, 3);
  });

  // A transient stat failure says nothing about which backend the router
  // has. Falling through to legacy file.exec would be refused on a
  // current build, or send without the saved target's settings; failing
  // the wake and re-probing on the next tap is the honest answer.
  test('a transient stat failure fails instead of using legacy', () async {
    final api = _ConfigApi()
      ..statError = Exception('timeout')
      ..etherwake = {
        'setup': {'.type': 'etherwake', 'interface': 'br-lan'},
      };

    expect(await WolService(api).wake(session, 'aa:bb:cc:dd:ee:ff'), isFalse);
    expect(api.sentObject, isNull);
  });

  // On a legacy build the LuCI proxy denies the stat probe before it
  // ever looks up the object, because the legacy ACL grants no
  // luci.wol.stat. That denial must select the legacy path, not fail
  // the wake: it is what a 24.10 router answers every time.
  test('a denied stat probe uses the legacy path', () async {
    final api = _ConfigApi()
      ..statError = const RpcException(
        object: 'luci.wol',
        method: 'stat',
        detail: 'Access denied',
      )
      ..etherwake = {
        'setup': {'.type': 'etherwake', 'interface': 'br-lan'},
      };

    expect(await WolService(api).wake(session, 'aa:bb:cc:dd:ee:ff'), isTrue);
    expect(api.sentObject, 'file');
    expect(api.sentParams, ['-D', '-i', 'br-lan', 'aa:bb:cc:dd:ee:ff']);
  });

  // The same denial on a current build leads to a legacy attempt the
  // stock ACL refuses, so the wake still reports failure rather than
  // sending without the saved target's settings.
  test('a denied stat with legacy exec exit failure fails', () async {
    final api = _ConfigApi()
      ..statError = const RpcException(
        object: 'luci.wol',
        method: 'stat',
        status: 6,
      )
      ..etherwake = {
        'setup': {'.type': 'etherwake', 'interface': 'br-lan'},
      }
      ..execReply = [
        0,
        {'code': 1, 'stderr': 'permission denied'},
      ];

    expect(await WolService(api).wake(session, 'aa:bb:cc:dd:ee:ff'), isFalse);
  });

  // An RPC-level refusal of the legacy exec itself - the ACL denying
  // file.exec, as a current build does - is a failed wake, not an
  // exception escaping past the documented false.
  test('an RPC refusal of legacy exec fails the wake', () async {
    final api = _ConfigApi()
      ..statError = const RpcException(
        object: 'luci.wol',
        method: 'stat',
        detail: 'Access denied',
      )
      ..etherwake = {
        'setup': {'.type': 'etherwake', 'interface': 'br-lan'},
      }
      ..execError = const RpcException(
        object: 'file',
        method: 'exec',
        detail: 'Access denied',
      );

    expect(await WolService(api).wake(session, 'aa:bb:cc:dd:ee:ff'), isFalse);
    expect(api.sentObject, 'file');
  });

  // One timeout must not send every later wake on the wrong interface.
  test('a failed config read is retried on the next wake', () async {
    final api = _ConfigApi();
    final wol = WolService(api);

    await wol.wake(session, 'aa:bb:cc:dd:ee:ff');
    expect(api.sentParams, ['-D', 'aa:bb:cc:dd:ee:ff']);

    api.etherwake = {
      'setup': {'.type': 'etherwake', 'interface': 'br-lan'},
    };
    await wol.wake(session, 'aa:bb:cc:dd:ee:ff');
    expect(api.sentParams, ['-D', '-i', 'br-lan', 'aa:bb:cc:dd:ee:ff']);

    // An answer, on the other hand, is kept.
    api.etherwake = null;
    await wol.wake(session, 'aa:bb:cc:dd:ee:ff');
    expect(api.sentParams, ['-D', '-i', 'br-lan', 'aa:bb:cc:dd:ee:ff']);
  });

  group('normalising a MAC for etherwake', () {
    test('accepts the forms the app already holds', () {
      expect(WolService.normaliseMac('AA:BB:CC:11:22:33'), 'aa:bb:cc:11:22:33');
      expect(WolService.normaliseMac('aa-bb-cc-11-22-33'), 'aa:bb:cc:11:22:33');
      expect(
        WolService.normaliseMac('  AA:bb:CC:11:22:33 '),
        'aa:bb:cc:11:22:33',
      );
    });

    // A client with no lease carries the literal 'N/A', and handing that to
    // etherwake would be a shell argument nobody meant to send.
    test('rejects anything that is not a MAC', () {
      expect(WolService.normaliseMac('N/A'), isNull);
      expect(WolService.normaliseMac(''), isNull);
      expect(WolService.normaliseMac('aa:bb:cc:11:22'), isNull);
      expect(WolService.normaliseMac('aa:bb:cc:11:22:33:44'), isNull);
      expect(WolService.normaliseMac('zz:bb:cc:11:22:33'), isNull);
      expect(WolService.normaliseMac('192.168.1.1'), isNull);
    });
  });

  group('building the etherwake call', () {
    test('asks for output, because nothing else reports success', () {
      expect(WolService.argsFor('aa:bb:cc:11:22:33'), [
        '-D',
        'aa:bb:cc:11:22:33',
      ]);
    });

    test('an interface is passed through when known', () {
      expect(WolService.argsFor('aa:bb:cc:11:22:33', device: 'br-lan'), [
        '-D',
        '-i',
        'br-lan',
        'aa:bb:cc:11:22:33',
      ]);
    });

    test('broadcast and password are passed through when set', () {
      expect(
        WolService.argsFor(
          'aa:bb:cc:11:22:33',
          device: 'br-lan',
          broadcast: true,
          password: '00:22:44:66:88:aa',
        ),
        [
          '-D',
          '-i',
          'br-lan',
          '-b',
          '-p',
          '00:22:44:66:88:aa',
          'aa:bb:cc:11:22:33',
        ],
      );
    });

    test('an empty interface is left out rather than passed as blank', () {
      expect(WolService.argsFor('aa:bb:cc:11:22:33', device: ''), [
        '-D',
        'aa:bb:cc:11:22:33',
      ]);
    });
  });
}
