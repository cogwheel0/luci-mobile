import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:luci_mobile/models/router_capabilities.dart';
import 'package:luci_mobile/models/wireguard_config.dart';
import 'package:luci_mobile/services/api_service.dart';
import 'package:luci_mobile/services/capability_service.dart';
import 'package:luci_mobile/services/mock_api_service.dart';
import 'package:luci_mobile/services/package_install_service.dart';
import 'package:luci_mobile/state/router_session.dart';

const _session = RouterSession(
  routerId: 'r1',
  ipAddress: '192.168.1.1',
  sysauth: 'sid-abc',
  useHttps: false,
  token: 1,
);

class _ProbeApi extends MockApiService {
  final List<String> calls = <String>[];

  List<String>? configs = const ['dhcp', 'firewall', 'network', 'wireless'];
  Map<String, dynamic>? featureMap = const {'firewall4': true, 'wifi': true};
  Map<String, Set<String>>? acl = const {
    'uci': {'*'},
  };

  Object? configsError;
  Object? featuresError;
  Object? aclError;

  /// Configs this router actually has, for the per-config fallback.
  Set<String> presentConfigs = const {
    'dhcp',
    'firewall',
    'network',
    'wireless',
  };

  /// session.access answers, keyed "object.function". Missing means denied.
  Set<String> accessGrants = const {};
  bool accessErrors = false;

  /// Probes that throw, keyed "object.function".
  Set<String> accessErrorsFor = const {};

  int get accessCalls => calls.where((c) => c.startsWith('access ')).length;

  @override
  Future<List<String>> uciConfigs(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async {
    calls.add('configs');
    if (configsError != null) throw configsError!;
    return configs!;
  }

  @override
  Future<dynamic> uciGetAll(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String config,
    BuildContext? context,
  }) async {
    calls.add('get $config');
    if (!presentConfigs.contains(config)) {
      throw RpcException(
        object: 'uci',
        method: 'get',
        status: 4,
        detail: config,
      );
    }
    return [
      0,
      {'values': <String, dynamic>{}},
    ];
  }

  @override
  Future<Map<String, dynamic>> luciGetFeatures(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async {
    calls.add('features');
    if (featuresError != null) throw featuresError!;
    return featureMap!;
  }

  @override
  Future<Map<String, Set<String>>?> fetchSessionAcl(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async {
    calls.add('acl');
    if (aclError != null) throw aclError!;
    return acl;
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
    calls.add('access $object.$function');
    if (accessErrors || accessErrorsFor.contains('$object.$function')) {
      throw Exception('denied');
    }
    return accessGrants.contains('$object.$function');
  }

  /// `luci.wireguard.getWgInstances` probe: default present (empty map).
  Object? wireGuardError;
  Map<String, dynamic> wireGuardData = const {};

  bool? wireGuardObjectListed = true;
  Object? objectListError;

  @override
  Future<Set<String>> ubusListObjects({
    required String ipAddress,
    required String sysauth,
    required bool useHttps,
    BuildContext? context,
  }) async {
    calls.add('list');
    if (objectListError != null) throw objectListError!;
    return {
      'uci',
      'system',
      if (wireGuardObjectListed == true) 'luci.wireguard',
    };
  }

  @override
  Future<Map<String, WireGuardLiveInstance>> fetchWireGuardInstances({
    required String ipAddress,
    required String sysauth,
    required bool useHttps,
    BuildContext? context,
  }) async {
    calls.add('wireguard');
    if (wireGuardError != null) throw wireGuardError!;
    return parseWireGuardInstances(wireGuardData);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  CapabilityService build(_ProbeApi api) =>
      CapabilityService(api, clock: () => DateTime.utc(2026, 1, 1));

  group('happy path', () {
    test('costs exactly four RPCs and no per-function probes', () async {
      final api = _ProbeApi();

      final caps = await build(api).probe(_session);

      // The three original probes plus the luci.wireguard module probe.
      expect(api.calls, ['configs', 'features', 'acl', 'wireguard']);
      expect(api.accessCalls, 0);
      expect(caps.isProbed, isTrue);
      expect(caps.probeFailed, isFalse);
      expect(caps.uciConfigs, {'dhcp', 'firewall', 'network', 'wireless'});
      expect(caps.feature('firewall4'), isTrue);
      expect(caps.allows('uci', 'apply'), isTrue);
      expect(caps.wireguardModule, WireGuardModuleState.present);
    });

    test(
      'an empty {} from luci.wireguard still means the module is present',
      () async {
        final api = _ProbeApi()..wireGuardData = const {};

        final caps = await build(api).probe(_session);

        expect(caps.wireguardModule, WireGuardModuleState.present);
      },
    );
  });

  group('wireguard module probe', () {
    test('ubus status 4 (object not found) reports missing module', () async {
      final api = _ProbeApi()
        ..wireGuardError = const RpcException(
          object: 'luci.wireguard',
          method: 'getWgInstances',
          status: 4,
          detail: 'Command failed: Not found',
        );

      final caps = await build(api).probe(_session);

      expect(caps.probeFailed, isFalse);
      expect(caps.wireguardModule, WireGuardModuleState.missing);
      final inspect = caps.of(RouterFeature.wireguardInspect);
      expect(inspect.available, isFalse);
      expect(inspect.reason, UnavailableReason.missingPackage);
      expect(inspect.requiredPackage, 'luci-proto-wireguard');
      expect(
        caps.of(RouterFeature.wireguardManage).reason,
        UnavailableReason.missingPackage,
      );
    });

    test('ubus status 3 (method not found) reports missing module', () async {
      final api = _ProbeApi()
        ..wireGuardError = const RpcException(
          object: 'luci.wireguard',
          method: 'getWgInstances',
          status: 3,
        );

      final caps = await build(api).probe(_session);
      expect(caps.wireguardModule, WireGuardModuleState.missing);
    });

    test('ubus status 6 reports denied, not missing package', () async {
      final api = _ProbeApi()
        ..wireGuardError = const RpcException(
          object: 'luci.wireguard',
          method: 'getWgInstances',
          status: 6,
        );

      final caps = await build(api).probe(_session);

      expect(caps.probeFailed, isFalse);
      expect(caps.wireguardModule, WireGuardModuleState.denied);
      expect(
        caps.of(RouterFeature.wireguardInspect).reason,
        UnavailableReason.noPermission,
      );
      expect(
        caps.of(RouterFeature.wireguardManage).reason,
        UnavailableReason.noPermission,
      );
    });

    test('access denied with luci.wireguard absent from ubus list reports '
        'missing module', () async {
      final api = _ProbeApi()
        ..wireGuardError = const RpcException(
          object: 'luci.wireguard',
          method: 'getWgInstances',
          detail: 'Access denied',
        )
        ..wireGuardObjectListed = false;

      final caps = await build(api).probe(_session);

      expect(api.calls, contains('list'));
      expect(caps.wireguardModule, WireGuardModuleState.missing);
      expect(
        caps.of(RouterFeature.wireguardInspect).reason,
        UnavailableReason.missingPackage,
      );
    });

    test(
      'access denied with luci.wireguard present in ubus list stays denied',
      () async {
        final api = _ProbeApi()
          ..wireGuardError = const RpcException(
            object: 'luci.wireguard',
            method: 'getWgInstances',
            detail: 'Access denied',
          )
          ..wireGuardObjectListed = true;

        final caps = await build(api).probe(_session);

        expect(api.calls, contains('list'));
        expect(caps.wireguardModule, WireGuardModuleState.denied);
        expect(
          caps.of(RouterFeature.wireguardInspect).reason,
          UnavailableReason.noPermission,
        );
      },
    );

    test('access denied with ubus list unavailable stays denied', () async {
      final api = _ProbeApi()
        ..wireGuardError = const RpcException(
          object: 'luci.wireguard',
          method: 'getWgInstances',
          detail: 'Access denied',
        )
        ..objectListError = Exception('list not supported');

      final caps = await build(api).probe(_session);

      expect(caps.wireguardModule, WireGuardModuleState.denied);
    });

    test(
      'a transport failure reports probeFailed, not missing package',
      () async {
        final api = _ProbeApi()..wireGuardError = Exception('timeout');

        final caps = await build(api).probe(_session);

        expect(caps.probeFailed, isFalse);
        expect(caps.wireguardModule, WireGuardModuleState.probeFailed);
        expect(
          caps.of(RouterFeature.wireguardInspect).reason,
          UnavailableReason.probeFailed,
        );
      },
    );

    test('ubus status 8 or text-only not-found is probeFailed, not missing package', () async {
      for (final error in const [
        RpcException(
          object: 'luci.wireguard',
          method: 'getWgInstances',
          status: 8,
          detail: 'Operation not supported',
        ),
        RpcException(
          object: 'luci.wireguard',
          method: 'getWgInstances',
          detail: 'Command failed: Not found',
        ),
      ]) {
        final api = _ProbeApi()..wireGuardError = error;
        final caps = await build(api).probe(_session);
        expect(
          caps.wireguardModule,
          WireGuardModuleState.probeFailed,
          reason: error.toString(),
        );
        final inspect = caps.of(RouterFeature.wireguardInspect);
        expect(inspect.reason, UnavailableReason.probeFailed);
        expect(inspect.requiredPackage, isNull);
      }
    });

    test('a malformed success payload reports probeFailed', () async {
      final api = _ProbeApi()
        ..wireGuardError = const RpcException(
          object: 'luci.wireguard',
          method: 'getWgInstances',
          detail: 'getWgInstances: expected an object',
        );
      final caps = await build(api).probe(_session);
      expect(caps.wireguardModule, WireGuardModuleState.probeFailed);
      expect(
        caps.of(RouterFeature.wireguardInspect).reason,
        UnavailableReason.probeFailed,
      );
    });

    test(
      'a present module still needs the ACL/write grants for manage',
      () async {
        final api = _ProbeApi()
          ..acl = const {
            'luci.wireguard': {'getWgInstances'},
            'uci': {'get', 'changes'},
          };

        final caps = await build(api).probe(_session);

        expect(caps.of(RouterFeature.wireguardInspect).available, isTrue);
        expect(
          caps.of(RouterFeature.wireguardManage).reason,
          UnavailableReason.noPermission,
        );
      },
    );

    test(
      'full write ACL enables manage while insert remains separate',
      () async {
        final api = _ProbeApi()
          ..acl = const {
            'luci.wireguard': {'getWgInstances'},
            'uci': {
              'get',
              'set',
              'add',
              'delete',
              'changes',
              'apply',
              'confirm',
            },
          };

        final caps = await build(api).probe(_session);

        expect(caps.of(RouterFeature.wireguardInspect).available, isTrue);
        expect(caps.of(RouterFeature.wireguardManage).available, isTrue);
        // Rollback stays its own gate and is not granted here.
        expect(
          caps.of(RouterFeature.uciApplyRollback).reason,
          UnavailableReason.noPermission,
        );
      },
    );

    test('manage requires apply and confirm in addition to writes', () async {
      final api = _ProbeApi()
        ..acl = const {
          'luci.wireguard': {'getWgInstances'},
          'uci': {'get', 'changes', 'set', 'add', 'delete'},
        };

      final caps = await build(api).probe(_session);

      expect(caps.of(RouterFeature.wireguardInspect).available, isTrue);
      expect(
        caps.of(RouterFeature.wireguardManage).reason,
        UnavailableReason.noPermission,
      );
    });
  });

  group('degradation', () {
    // Only when *both* routes to the config list fail have we genuinely
    // learned nothing; reporting every package-gated feature as missing would
    // be worse than admitting that.
    test('the probe fails only when every config read also fails', () async {
      final api = _ProbeApi()
        ..configsError = Exception('timeout')
        ..presentConfigs = const {};

      final caps = await build(api).probe(_session);

      expect(caps.probeFailed, isTrue);
      expect(caps.of(RouterFeature.sqm).reason, UnavailableReason.probeFailed);
    });

    // rpcd-mod-ucode is absent on some builds; that must not fail the probe.
    test(
      'a missing luci.getFeatures still yields usable capabilities',
      () async {
        final api = _ProbeApi()
          ..featuresError = const RpcException(
            object: 'luci',
            method: 'getFeatures',
            status: 4,
          );

        final caps = await build(api).probe(_session);

        expect(caps.probeFailed, isFalse);
        expect(caps.features, isEmpty);
        expect(caps.feature('wifi'), isNull);
        // firewall gating falls back to the config being present.
        expect(caps.of(RouterFeature.clientBlocking).available, isTrue);
      },
    );

    test('a denied session.list falls back to session.access probes', () async {
      final api = _ProbeApi()
        ..acl = null
        ..accessGrants = const {
          'uci.set',
          'uci.apply',
          'uci.confirm',
          'uci.rollback',
          'system.reboot',
        };

      final caps = await build(api).probe(_session);

      expect(api.accessCalls, greaterThan(1));
      expect(caps.probeFailed, isFalse);
      expect(caps.of(RouterFeature.uciApplyRollback).available, isTrue);
      expect(caps.of(RouterFeature.reboot).available, isTrue);
      expect(
        caps.of(RouterFeature.serviceControl).reason,
        UnavailableReason.noPermission,
      );
    });

    test(
      'fallback probes cover luci.wireguard and uci read/write functions',
      () async {
        final api = _ProbeApi()
          ..acl = null
          ..accessGrants = const {
            'uci.get',
            'uci.changes',
            'uci.set',
            'uci.add',
            'uci.delete',
            'uci.apply',
            'uci.confirm',
            'luci.wireguard.getWgInstances',
          };

        final caps = await build(api).probe(_session);

        // A restricted login granted these must not be read as denied.
        expect(caps.allows('uci', 'get'), isTrue);
        expect(caps.allows('uci', 'changes'), isTrue);
        expect(caps.allows('uci', 'add'), isTrue);
        expect(caps.allows('uci', 'delete'), isTrue);
        expect(caps.allows('luci.wireguard', 'getWgInstances'), isTrue);
        expect(caps.of(RouterFeature.wireguardInspect).available, isTrue);
        expect(caps.of(RouterFeature.wireguardManage).available, isTrue);
        expect(api.calls, contains('access luci.wireguard.getWgInstances'));
        expect(api.calls, contains('access uci.add'));
        expect(api.calls, contains('access uci.delete'));
        expect(api.calls, contains('access uci.get'));
        expect(api.calls, contains('access uci.changes'));
        expect(api.calls, contains('access uci.apply'));
        expect(api.calls, contains('access uci.confirm'));
      },
    );

    test(
      'fallback probes include file.exec so install permission is measured',
      () async {
        final api = _ProbeApi()
          ..acl = null
          ..accessGrants = const {'uci.get', 'file.exec'};

        final caps = await build(api).probe(_session);

        expect(api.calls, contains('access file.exec'));
        expect(caps.allows('file', 'exec'), isTrue);
        expect(
          PackageInstallService.likelyAllowed(
            acl: caps.ubusAcl,
            unprobedFunctions: caps.unprobedFunctions,
          ),
          isTrue,
        );
      },
    );

    test(
      'a successful module probe enables inspect despite partial fallback ACL',
      () async {
        final api = _ProbeApi()
          ..acl = null
          ..accessGrants = const {'uci.get'};
        final caps = await build(api).probe(_session);
        expect(caps.wireguardModule, WireGuardModuleState.present);
        // The fallback ACL lacks luci.wireguard, but the probe succeeded.
        expect(caps.allows('luci.wireguard', 'getWgInstances'), isFalse);
        expect(caps.of(RouterFeature.wireguardInspect).available, isTrue);
      },
    );

    // Measured against stock OpenWrt 24.10: a root session gets apply and
    // confirm but NOT rollback, and in that state an unconfirmed apply stayed
    // committed rather than reverting. Reporting rollback protection there
    // would have the app promise a safety net it does not have.
    test('apply+confirm without rollback is not rollback protection', () async {
      final api = _ProbeApi()
        ..acl = const {
          'uci': {'get', 'set', 'add', 'delete', 'changes', 'apply', 'confirm'},
        };

      final caps = await build(api).probe(_session);

      expect(caps.allows('uci', 'apply'), isTrue);
      expect(caps.allows('uci', 'confirm'), isTrue);
      expect(caps.allows('uci', 'rollback'), isFalse);
      expect(
        caps.of(RouterFeature.uciApplyRollback).reason,
        UnavailableReason.noPermission,
      );
      // The plain writes stay available - only the safety claim is withdrawn.
      expect(caps.of(RouterFeature.dhcpReservations).available, isTrue);
    });

    // Measured on stock OpenWrt 24.10: a root LuCI session is granted uci
    // get/set/add/delete/changes/apply/confirm but NOT `configs`. Failing the
    // whole probe on that would report every package-backed feature as
    // "couldn't check" on a default install.
    test('a denied uci.configs falls back to reading each config', () async {
      final api = _ProbeApi()
        ..configsError = const RpcException(
          object: 'uci',
          method: 'configs',
          status: 6,
        );

      final caps = await build(api).probe(_session);

      expect(caps.probeFailed, isFalse);
      expect(caps.uciConfigs, contains('dhcp'));
      expect(caps.uciConfigs, contains('firewall'));
      expect(caps.of(RouterFeature.dhcpReservations).available, isTrue);
      expect(caps.of(RouterFeature.clientBlocking).available, isTrue);
      // The mock has no sqm config, so that one is still correctly absent.
      expect(
        caps.of(RouterFeature.sqm).reason,
        UnavailableReason.missingPackage,
      );
    });

    test('a throwing session.list also falls back', () async {
      final api = _ProbeApi()
        ..aclError = Exception('nope')
        ..accessGrants = const {'uci.set'};

      final caps = await build(api).probe(_session);

      expect(api.accessCalls, greaterThan(1));
      expect(caps.allows('uci', 'set'), isTrue);
      expect(caps.allows('uci', 'apply'), isFalse);
    });

    // A probe that timed out is not a denial. Reading it as one on
    // `uci.rollback` would have the next change committed without rollback
    // protection over a blip.
    test('an unanswered access probe reads as unknown, not denied', () async {
      final api = _ProbeApi()
        ..acl = null
        ..accessGrants = const {'uci.set', 'uci.apply', 'uci.confirm'}
        ..accessErrorsFor = const {'uci.rollback'};

      final caps = await build(api).probe(_session);

      expect(caps.unprobedFunctions, {'uci.rollback'});
      expect(caps.allows('uci', 'rollback'), isTrue);
      final rollback = caps.of(RouterFeature.uciApplyRollback);
      expect(rollback.available, isTrue);
      // ...but not on the strength of a measurement, and a countdown to a
      // rollback must not promise one on a guess.
      expect(rollback.verified, isFalse);
      expect(caps.of(RouterFeature.reboot).verified, isTrue);
      // A measured denial still counts.
      expect(caps.allows('system', 'reboot'), isFalse);
    });

    // If not one access probe answers we know nothing about permissions, so
    // assume permitted rather than hiding every write.
    test('unanswerable access probes leave the ACL unknown', () async {
      final api = _ProbeApi()
        ..acl = null
        ..accessErrors = true;

      final caps = await build(api).probe(_session);

      expect(caps.probeFailed, isFalse);
      expect(caps.ubusAcl, isNull);
      expect(caps.allows('uci', 'apply'), isTrue);
      final rollback = caps.of(RouterFeature.uciApplyRollback);
      expect(rollback.available, isTrue);
      // Permitted by assumption is not permitted by measurement.
      expect(rollback.verified, isFalse);
    });
  });

  group('reviewer mode', () {
    test('the mock backend probes as a fully-capable router', () async {
      final caps = await CapabilityService(MockApiService()).probe(_session);

      expect(caps.probeFailed, isFalse);
      expect(caps.of(RouterFeature.uciApplyRollback).available, isTrue);
      expect(caps.of(RouterFeature.dhcpReservations).available, isTrue);
      expect(caps.of(RouterFeature.clientBlocking).available, isTrue);
      // Enough add-ons are present that the add-ons hub is not a screen of
      // greyed-out rows, which a reviewer reads as broken...
      expect(caps.of(RouterFeature.sqm).available, isTrue);
      expect(caps.of(RouterFeature.adblock).available, isTrue);
      expect(caps.of(RouterFeature.upnp).available, isTrue);
      expect(caps.of(RouterFeature.trafficAccounting).available, isTrue);
      // WireGuard is installed and readable in reviewer mode.
      expect(caps.of(RouterFeature.wireguardInspect).available, isTrue);
      expect(caps.of(RouterFeature.wireguardManage).available, isTrue);
      // ...but one is deliberately absent, so the "install this" path is
      // demoed too.
      expect(
        caps.of(RouterFeature.ddns).reason,
        UnavailableReason.missingPackage,
      );
    });

    test(
      'the missing-module scenario reports luci-proto-wireguard missing',
      () async {
        final mock = MockApiService(
          scenario: MockScenario.wireGuardModuleMissing,
        );
        final caps = await CapabilityService(mock).probe(_session);

        expect(caps.probeFailed, isFalse);
        expect(caps.uciConfigs, contains('network'));
        expect(caps.wireguardModule, WireGuardModuleState.missing);
        final inspect = caps.of(RouterFeature.wireguardInspect);
        expect(inspect.available, isFalse);
        expect(inspect.reason, UnavailableReason.missingPackage);
        expect(inspect.requiredPackage, 'luci-proto-wireguard');
      },
    );
  });
}
