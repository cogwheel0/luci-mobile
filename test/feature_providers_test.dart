import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:luci_mobile/models/router_capabilities.dart';
import 'package:luci_mobile/services/capability_service.dart';
import 'package:luci_mobile/services/mock_api_service.dart';
import 'package:luci_mobile/services/mock_auth_service.dart';
import 'package:luci_mobile/state/app_state.dart';
import 'package:luci_mobile/state/app_state_provider.dart';
import 'package:luci_mobile/state/feature_providers.dart';
import 'package:luci_mobile/state/router_session.dart';

const _routerA = RouterSession(
  routerId: 'a',
  ipAddress: '192.168.1.1',
  sysauth: 'sid-a',
  useHttps: false,
  token: 1,
);

const _routerB = RouterSession(
  routerId: 'b',
  ipAddress: '192.168.2.1',
  sysauth: 'sid-b',
  useHttps: false,
  token: 2,
);

class _RawCapabilities implements RouterCapabilities {
  _RawCapabilities(this.wireguardModule);

  @override
  final WireGuardModuleState wireguardModule;

  @override
  FeatureAvailability of(RouterFeature feature) => switch (feature) {
    RouterFeature.wireguardInspect => FeatureAvailability.unavailable(
      UnavailableReason.missingPackage,
      requiredPackage: wireguardPackage,
    ),
    RouterFeature.wireguardManage => FeatureAvailability.unavailable(
      UnavailableReason.notProbed,
    ),
    _ => FeatureAvailability.unavailable(UnavailableReason.notProbed),
  };

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SessionAppState extends AppState {
  _SessionAppState(this._session)
    : super.forTesting(
        apiService: MockApiService(),
        authService: MockAuthService(),
      ) {
    _session.addListener(notifyListeners);
  }

  final ValueNotifier<RouterSession?> _session;

  @override
  RouterSession? get currentSession => _session.value;

  @override
  void dispose() {
    _session.removeListener(notifyListeners);
    super.dispose();
  }
}

class _GatedCapabilityService implements CapabilityService {
  Completer<RouterCapabilities> bProbe = Completer<RouterCapabilities>();

  @override
  Future<RouterCapabilities> probe(
    RouterSession session, {
    BuildContext? context,
  }) async {
    if (session.routerId == _routerB.routerId) return bProbe.future;
    // The first probe is held too so the caller can observe it in flight.
    return aProbe.future;
  }

  Completer<RouterCapabilities> aProbe = Completer<RouterCapabilities>();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('router switch shows notProbed while the new probe runs, while a '
      'refresh keeps the previous verdict', () async {
    final service = _GatedCapabilityService();
    final session = ValueNotifier<RouterSession?>(_routerA);
    addTearDown(session.dispose);
    final container = ProviderContainer(
      overrides: [
        appStateProvider.overrideWith((ref) => _SessionAppState(session)),
        capabilityServiceProvider.overrideWithValue(service),
      ],
    );
    addTearDown(container.dispose);

    // Keep the provider listened to so its state survives across reads.
    final sub = container.listen(
      capabilitiesProvider,
      (_, _) {},
      fireImmediately: true,
    );
    addTearDown(sub.close);
    final gateSub = container.listen(
      featureProvider(RouterFeature.wireguardInspect),
      (_, _) {},
      fireImmediately: true,
    );
    addTearDown(gateSub.close);
    service.aProbe.complete(_RawCapabilities(WireGuardModuleState.missing));
    await container.read(capabilitiesProvider.future);
    expect(
      container.read(featureProvider(RouterFeature.wireguardInspect)).reason,
      UnavailableReason.missingPackage,
    );

    // Router switch: the new probe is in flight; do not show A's verdict.
    service.aProbe = Completer<RouterCapabilities>();
    session.value = _routerB;
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    // Riverpod's ref.watch reload reports isLoading without isRefreshing.
    final loading = container.read(capabilitiesProvider);
    expect(loading.isLoading, isTrue, reason: '$loading');
    expect(loading.isRefreshing, isFalse, reason: '$loading');
    expect(
      container.read(featureProvider(RouterFeature.wireguardInspect)).reason,
      UnavailableReason.notProbed,
    );

    service.bProbe.complete(_RawCapabilities(WireGuardModuleState.missing));
    await container.read(capabilitiesProvider.future);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(
      container
          .read(capabilitiesProvider)
          .value!
          .of(RouterFeature.wireguardInspect)
          .reason,
      UnavailableReason.missingPackage,
    );
  });
}
