import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:luci_mobile/models/router_capabilities.dart';
import 'package:luci_mobile/services/api_service.dart';
import 'package:luci_mobile/services/mock_api_service.dart';
import 'package:luci_mobile/services/mock_auth_service.dart';
import 'package:luci_mobile/services/package_install_service.dart';
import 'package:luci_mobile/state/app_state.dart';
import 'package:luci_mobile/state/app_state_provider.dart';
import 'package:luci_mobile/state/feature_providers.dart';
import 'package:luci_mobile/state/package_install_notifier.dart';
import 'package:luci_mobile/state/router_session.dart';

const _session = RouterSession(
  routerId: 'r1',
  ipAddress: '192.168.1.1',
  sysauth: 'sid',
  useHttps: false,
  token: 1,
);

class _RecordingApi extends MockApiService {
  _RecordingApi();

  final calls = <(String, List<String>)>[];
  final timeouts = <Duration?>[];
  Object? error;
  dynamic reply;
  bool failUpdate = false;
  Object? updateError;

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
    calls.add((command, List<String>.from(params)));
    timeouts.add(receiveTimeout);
    final isUpdate = params.isNotEmpty && params.first == 'update';
    if (isUpdate) {
      if (failUpdate) {
        if (updateError != null) throw updateError!;
        return [
          0,
          {
            'code': 0,
            'stdout':
                '{"code":1,"pkmcmd":"update","stdout":"",'
                '"stderr":"Collected errors: update failed"}',
            'stderr': '',
          },
        ];
      }
      return [
        0,
        {
          'code': 0,
          'stdout': '{"code":0,"pkmcmd":"update","stdout":""}',
          'stderr': '',
        },
      ];
    }
    if (error != null) throw error!;
    return reply ??
        [
          0,
          {'code': 0, 'stdout': '', 'stderr': ''},
        ];
  }
}

void main() {
  group('PackageInstallCommand', () {
    test('apk uses the ACL helper package-manager-call install <package>', () {
      final c = PackageInstallCommand.forPackage(
        'luci-proto-wireguard',
        manager: PackageManager.apk,
      );
      expect(c.command, '/usr/libexec/package-manager-call');
      expect(c.args, ['install', 'luci-proto-wireguard']);
      expect(c.display, 'apk add luci-proto-wireguard');
    });

    test('opkg also uses the helper path with opkg display hint', () {
      final c = PackageInstallCommand.forPackage(
        'luci-proto-wireguard',
        manager: PackageManager.opkg,
      );
      expect(c.command, '/usr/libexec/package-manager-call');
      expect(c.args, ['install', 'luci-proto-wireguard']);
      expect(c.display, 'opkg install luci-proto-wireguard');
    });

    test('unknown manager uses the generic helper hint, never opkg', () {
      final c = PackageInstallCommand.forUnknownManager('sqm-scripts');
      expect(c.command, '/usr/libexec/package-manager-call');
      expect(c.args, ['install', 'sqm-scripts']);
      expect(
        c.display,
        '/usr/libexec/package-manager-call install sqm-scripts',
      );
      expect(c.display, isNot(contains('opkg')));
      expect(
        PackageInstallService.displayCommandFor('sqm-scripts'),
        '/usr/libexec/package-manager-call install sqm-scripts',
      );
      expect(
        PackageInstallService.displayCommandFor(
          'sqm-scripts',
          manager: PackageManager.apk,
        ),
        'apk add sqm-scripts',
      );
    });

    test('binaryPath overrides the helper default', () {
      final c = PackageInstallCommand.forPackage(
        'luci-proto-wireguard',
        manager: PackageManager.opkg,
        binaryPath: '/usr/bin/opkg',
      );
      expect(c.command, '/usr/bin/opkg');
    });

    test('rejects unsafe package names', () {
      for (final bad in [
        '',
        'luci; rm -rf /',
        '--force-overwrite',
        'Pkg',
        'pkg name',
        'pkg\nid',
        '../etc/passwd',
        '\$HOME',
      ]) {
        expect(isValidPackageName(bad), isFalse, reason: bad);
        expect(
          () => PackageInstallCommand.forPackage(
            bad,
            manager: PackageManager.apk,
          ),
          throwsA(isA<InvalidPackageNameException>()),
          reason: bad,
        );
      }
    });

    test('accepts real OpenWrt package names', () {
      for (final good in [
        'luci-proto-wireguard',
        'kmod-wireguard',
        'wireguard-tools',
        'sqm-scripts',
        'ddns-scripts6',
        'libustream-openssl20201210',
        'luci-app-wol',
        'wpad-basic-mbedtls',
      ]) {
        expect(isValidPackageName(good), isTrue, reason: good);
      }
    });

    test('manager detection from luci.getFeatures', () {
      expect(
        PackageInstallService.managerFromFeatures(const {'apk': true}),
        PackageManager.apk,
      );
      expect(
        PackageInstallService.managerFromFeatures(const {'opkg': true}),
        PackageManager.opkg,
      );
      // Both true should not happen; apk is the newer signal and wins.
      expect(
        PackageInstallService.managerFromFeatures(const {
          'apk': true,
          'opkg': true,
        }),
        PackageManager.apk,
      );
      expect(
        PackageInstallService.managerFromFeatures(const {
          'apk': false,
          'opkg': true,
        }),
        PackageManager.opkg,
      );
      expect(PackageInstallService.managerFromFeatures(const {}), isNull);
      expect(PackageInstallService.managerFromFeatures(null), isNull);
    });
  });

  group('PackageInstallService.install', () {
    test(
      'runs the apk command through systemExec with separate args',
      () async {
        final api = _RecordingApi();
        final service = PackageInstallService(api);

        final result = await service.install(
          _session,
          'luci-proto-wireguard',
          manager: PackageManager.apk,
        );

        // Lists are refreshed before the install so an empty opkg index does
        // not fail the install.
        expect(api.calls, hasLength(2));
        expect(api.calls[0].$1, '/usr/libexec/package-manager-call');
        expect(api.calls[0].$2, ['update']);
        expect(api.calls[1].$1, '/usr/libexec/package-manager-call');
        expect(api.calls[1].$2, ['install', 'luci-proto-wireguard']);
        expect(
          api.timeouts,
          everyElement(PackageInstallService.installReceiveTimeout),
        );
        expect(result.kind, PackageInstallOutcomeKind.installed);
        expect(result.command.display, 'apk add luci-proto-wireguard');
        expect(result.succeeded, isTrue);
      },
    );

    test('runs the opkg command', () async {
      final api = _RecordingApi();
      final result = await PackageInstallService(api)
          .install(_session, 'sqm-scripts', manager: PackageManager.opkg);

      expect(api.calls.map((c) => c.$2).toList(), [
        ['update'],
        ['install', 'sqm-scripts'],
      ]);
      expect(result.kind, PackageInstallOutcomeKind.installed);
    });

    test(
      'unknown manager is unsupported with helper hint, no exec sent',
      () async {
        final api = _RecordingApi();
        final result = await PackageInstallService(api)
            .install(_session, 'luci-proto-wireguard');
        expect(api.calls, isEmpty);
        expect(result.kind, PackageInstallOutcomeKind.unsupported);
        expect(result.command.command, '/usr/libexec/package-manager-call');
        expect(result.command.args, ['install', 'luci-proto-wireguard']);
        expect(
          result.command.display,
          contains('package-manager-call install'),
        );
        expect(result.command.display, isNot(contains('opkg')));
      },
    );

    test('package-manager-call JSON exit code is honored', () async {
      final api = _RecordingApi()
        ..reply = [
          0,
          {
            'code': 0,
            'stdout': '{"code":1,"pkmcmd":"apk add foo","stderr":"ERROR: unable to select packages"}',
            'stderr': '',
          },
        ];
      final result = await PackageInstallService(
        api,
      ).install(_session, 'luci-proto-wireguard', manager: PackageManager.apk);
      expect(result.kind, PackageInstallOutcomeKind.failed);
      expect(result.exitCode, 1);
      expect(result.message, contains('unable to select packages'));
    });

    test('package-manager-call JSON code 0 is installed', () async {
      final api = _RecordingApi()
        ..reply = [
          0,
          {
            'code': 0,
            'stdout': '{"code":0,"pkmcmd":"apk add foo"}',
            'stderr': '',
          },
        ];
      final result = await PackageInstallService(
        api,
      ).install(_session, 'luci-proto-wireguard', manager: PackageManager.apk);
      expect(result.kind, PackageInstallOutcomeKind.installed);
      expect(result.exitCode, 0);
    });

    test('legacy plain success string is not treated as installed', () async {
      final api = _RecordingApi()..reply = [0, 'success'];
      final result = await PackageInstallService(
        api,
      ).install(_session, 'luci-proto-wireguard', manager: PackageManager.apk);
      expect(result.kind, PackageInstallOutcomeKind.failed);
      expect(result.succeeded, isFalse);
    });

    test('missing code in exec map is not treated as installed', () async {
      final api = _RecordingApi()
        ..reply = [
          0,
          {'stdout': 'ok'},
        ];
      final result = await PackageInstallService(
        api,
      ).install(_session, 'luci-proto-wireguard', manager: PackageManager.apk);
      expect(result.kind, PackageInstallOutcomeKind.failed);
      expect(result.succeeded, isFalse);
    });

    test('already-installed text in plain string is accepted', () async {
      final api = _RecordingApi()
        ..reply = [0, 'WARNING: luci-proto-wireguard already installed'];
      final result = await PackageInstallService(
        api,
      ).install(_session, 'luci-proto-wireguard', manager: PackageManager.apk);
      expect(result.kind, PackageInstallOutcomeKind.alreadyInstalled);
      expect(result.succeeded, isTrue);
    });

    test('an update failure is reported and stops before install', () async {
      final api = _RecordingApi()..failUpdate = true;
      final result = await PackageInstallService(
        api,
      ).install(_session, 'luci-proto-wireguard', manager: PackageManager.opkg);
      expect(result.kind, PackageInstallOutcomeKind.failed);
      expect(result.message, contains('update failed'));
      expect(api.calls.map((c) => c.$2).toList(), [
        ['update'],
      ]);
    });

    test('an update error exception still stops before install', () async {
      final api = _RecordingApi()
        ..failUpdate = true
        ..updateError = Exception(
          'file.exec failed: Collected errors: update failed',
        );
      final result = await PackageInstallService(
        api,
      ).install(_session, 'luci-proto-wireguard', manager: PackageManager.opkg);
      expect(result.kind, PackageInstallOutcomeKind.failed);
      expect(api.calls.map((c) => c.$2).toList(), [
        ['update'],
      ]);
    });

    test('ubus request timeout (status 7) is uncertain, not failed', () async {
      final api = _RecordingApi()
        ..error = const RpcException(
          object: 'file',
          method: 'exec',
          status: 7,
          detail: 'Request timed out',
        );
      final result = await PackageInstallService(
        api,
      ).install(_session, 'luci-proto-wireguard', manager: PackageManager.apk);
      expect(result.kind, PackageInstallOutcomeKind.uncertain);
    });

    test('a dropped connection is uncertain, not failed', () async {
      final api = _RecordingApi()
        ..error = DioException(
          requestOptions: RequestOptions(path: '/cgi-bin/luci/admin/ubus'),
          type: DioExceptionType.unknown,
          error: const SocketException('Connection reset by peer'),
        );
      final result = await PackageInstallService(
        api,
      ).install(_session, 'luci-proto-wireguard', manager: PackageManager.apk);
      expect(result.kind, PackageInstallOutcomeKind.uncertain);
    });

    test('a receive timeout during install is uncertain, not failed', () async {
      final api = _RecordingApi()
        ..error = DioException(
          requestOptions: RequestOptions(path: '/cgi-bin/luci/admin/ubus'),
          type: DioExceptionType.receiveTimeout,
        );
      final result = await PackageInstallService(
        api,
      ).install(_session, 'luci-proto-wireguard', manager: PackageManager.apk);
      expect(result.kind, PackageInstallOutcomeKind.uncertain);
      expect(result.succeeded, isFalse);
    });

    test('an unsafe name never reaches the router', () async {
      final api = _RecordingApi();
      await expectLater(
        PackageInstallService(api)
            .install(_session, 'x; rm -rf /', manager: PackageManager.apk),
        throwsA(isA<InvalidPackageNameException>()),
      );
      expect(api.calls, isEmpty);
    });

    test(
      'permission denied becomes needsManualInstall with the command',
      () async {
        final api = _RecordingApi()
          ..error = const RpcException(
            object: 'file',
            method: 'exec',
            status: 6,
          );
        final result = await PackageInstallService(api).install(
          _session,
          'luci-proto-wireguard',
          manager: PackageManager.apk,
        );
        expect(result.kind, PackageInstallOutcomeKind.needsManualInstall);
        expect(result.needsManual, isTrue);
        expect(result.succeeded, isFalse);
        expect(result.command.display, 'apk add luci-proto-wireguard');
      },
    );

    test(
      'a missing file.exec object becomes unsupported with command',
      () async {
        final api = _RecordingApi()
          ..error = const RpcException(
            object: 'file',
            method: 'exec',
            status: 4,
          );
        final result = await PackageInstallService(api).install(
          _session,
          'luci-proto-wireguard',
          manager: PackageManager.apk,
        );
        expect(result.kind, PackageInstallOutcomeKind.unsupported);
        expect(result.command.command, '/usr/libexec/package-manager-call');
      },
    );

    test('systemExec non-zero exit surfaces stderr as failed', () async {
      final api = _RecordingApi()
        ..error = Exception(
          'file.exec failed: ERROR: unable to select packages:\n'
          '  luci-proto-wireguard (no such package)',
        );
      final result = await PackageInstallService(
        api,
      ).install(_session, 'luci-proto-wireguard', manager: PackageManager.apk);
      expect(result.kind, PackageInstallOutcomeKind.failed);
      expect(result.message, contains('no such package'));
      expect(result.succeeded, isFalse);
    });

    test('already-installed output is treated as success', () async {
      final api = _RecordingApi()
        ..error = Exception(
          'file.exec failed: WARNING: luci-proto-wireguard already installed',
        );
      final result = await PackageInstallService(
        api,
      ).install(_session, 'luci-proto-wireguard', manager: PackageManager.apk);
      expect(result.kind, PackageInstallOutcomeKind.alreadyInstalled);
      expect(result.succeeded, isTrue);
    });

    test('a structured non-zero exit map is classified from output', () async {
      final api = _RecordingApi()
        ..reply = [
          0,
          {
            'code': 1,
            'stdout': '',
            'stderr': 'Collected errors:\n * opkg_install_cmd: failed',
          },
        ];
      final result = await PackageInstallService(
        api,
      ).install(_session, 'luci-proto-wireguard', manager: PackageManager.opkg);
      expect(result.kind, PackageInstallOutcomeKind.failed);
      expect(result.exitCode, 1);
      expect(result.stderr, contains('opkg_install_cmd'));
    });

    test('an unreachable router is failed, not manual', () async {
      final api = _RecordingApi()..error = Exception('connection refused');
      final result = await PackageInstallService(
        api,
      ).install(_session, 'luci-proto-wireguard', manager: PackageManager.apk);
      // Plain Exception becomes ApiErrorKind.other; it does not succeed.
      expect(result.succeeded, isFalse);
    });
  });

  group('likelyAllowed', () {
    test('unknown ACL allows the attempt', () {
      expect(PackageInstallService.likelyAllowed(acl: null), isTrue);
    });

    test('a known ACL without file exec reports manual-only', () {
      expect(
        PackageInstallService.likelyAllowed(
          acl: const {
            'uci': {'*'},
          },
        ),
        isFalse,
      );
      expect(
        PackageInstallService.likelyAllowed(
          acl: const {
            'file': {'exec'},
          },
        ),
        isTrue,
      );
      // A full-access wildcard grant covers file.exec, matching
      // RouterCapabilities.allows.
      expect(
        PackageInstallService.likelyAllowed(
          acl: const {
            '*': {'*'},
          },
        ),
        isTrue,
      );
      // Wildcard object with a matching function glob.
      expect(
        PackageInstallService.likelyAllowed(
          acl: const {
            'f*': {'ex*'},
          },
        ),
        isTrue,
      );
      // A wildcard object granting only another function does not count.
      expect(
        PackageInstallService.likelyAllowed(
          acl: const {
            '*': {'read'},
          },
        ),
        isFalse,
      );
      // An unprobed file.exec is unknown, not a denial.
      expect(
        PackageInstallService.likelyAllowed(
          acl: const {
            'uci': {'*'},
          },
          unprobedFunctions: const {'file.exec'},
        ),
        isTrue,
      );
    });

    test('helperCommandFor is manager-agnostic and never guesses opkg', () {
      expect(
        PackageInstallService.helperCommandFor('luci-proto-wireguard'),
        '/usr/libexec/package-manager-call install luci-proto-wireguard',
      );
      expect(
        PackageInstallService.helperCommandFor('sqm-scripts'),
        isNot(contains('opkg')),
      );
      expect(
        PackageInstallService.helperCommandFor('bad; rm -rf /'),
        'bad; rm -rf /',
      );
    });

    test('install honors a known denied ACL without an RPC call', () async {
      final api = _RecordingApi();
      final service = PackageInstallService(api);
      final result = await service.install(
        _session,
        'luci-proto-wireguard',
        manager: PackageManager.apk,
        ubusAcl: const {
          'uci': {'*'},
        },
      );
      expect(result.kind, PackageInstallOutcomeKind.needsManualInstall);
      expect(result.needsManual, isTrue);
      expect(api.calls, isEmpty);
    });
  });

  group('PackageInstallController', () {
    late ProviderContainer container;
    late _TestAppState appState;

    setUp(() {
      FlutterSecureStorage.setMockInitialValues({});
      appState = _TestAppState();
      container = ProviderContainer(
        overrides: [appStateProvider.overrideWith((ref) => appState)],
      );
    });

    tearDown(() => container.dispose());

    test(
      'controller reads the manager from capabilities and installs',
      () async {
        final caps = await container.read(capabilitiesProvider.future);
        expect(caps.features['apk'], isTrue);
        final controller = container.read(packageInstallControllerProvider);
        final session = container.read(sessionProvider)!;
        // Mock features say apk; install records the package on MockApiService
        // so the module becomes present in the missing-module scenario.
        final result = await controller.install(
          'luci-proto-wireguard',
          session: session,
        );
        expect(result, isNotNull);
        expect(result!.kind, PackageInstallOutcomeKind.installed);
      },
    );

    test('installAndRefresh refreshes capabilities after install', () async {
      final caps0 = await container.read(capabilitiesProvider.future);
      expect(caps0.wireguardModule, WireGuardModuleState.missing);
      final controller = container.read(packageInstallControllerProvider);
      final outcome = await controller.installAndRefresh(
        'luci-proto-wireguard',
      );
      expect(outcome.result, isNotNull);
      expect(outcome.result!.kind, PackageInstallOutcomeKind.installed);
      expect(outcome.refreshFailed, isFalse);
      expect(outcome.packageStillMissing, isFalse);
      expect(outcome.capabilities, isNotNull);
      expect(
        outcome.capabilities!.wireguardModule,
        WireGuardModuleState.present,
      );
    });

    test('installAndRefresh re-probes capabilities after an uncertain '
        'timeout instead of reporting a definite failure', () async {
      final capsBefore = await container.read(capabilitiesProvider.future);
      var refreshed = 0;
      final c = ProviderContainer(
        overrides: [
          appStateProvider.overrideWith((ref) => appState),
          packageInstallServiceProvider.overrideWith(
            (ref) => _UncertainInstallService(ref),
          ),
        ],
      );
      addTearDown(c.dispose);
      c.listen(capabilitiesProvider, (_, _) => refreshed++);
      await c.read(capabilitiesProvider.future);
      final controller = c.read(packageInstallControllerProvider);
      final outcome = await controller.installAndRefresh(
        'luci-proto-wireguard',
      );
      expect(outcome.result, isNotNull);
      expect(outcome.result!.kind, PackageInstallOutcomeKind.uncertain);
      expect(outcome.result!.succeeded, isFalse);
      // Capabilities were re-probed after the timeout.
      expect(refreshed, greaterThanOrEqualTo(2));
      expect(outcome.capabilities, isNotNull);
      expect(outcome.capabilities!.wireguardModule, capsBefore.wireguardModule);
    });
  });
}

class _TestAppState extends AppState {
  _TestAppState()
    : super.forTesting(
        apiService: MockApiService(
          scenario: MockScenario.wireGuardModuleMissing,
        ),
        authService: MockAuthService(),
      );
}

class _UncertainInstallService extends PackageInstallService {
  _UncertainInstallService(Ref ref) : super(ref.read(apiServiceProvider)!);

  @override
  Future<PackageInstallResult> install(
    RouterSession session,
    String package, {
    PackageManager? manager,
    Map<String, Set<String>>? ubusAcl,
    Set<String> unprobedFunctions = const {},
    String? binaryPath,
    Duration receiveTimeout = PackageInstallService.installReceiveTimeout,
  }) async {
    return PackageInstallResult(
      kind: PackageInstallOutcomeKind.uncertain,
      command: PackageInstallCommand.forPackage(
        package,
        manager: PackageManager.apk,
      ),
      message: 'receive timeout',
    );
  }
}
