import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:luci_mobile/models/router_capabilities.dart';
import 'package:luci_mobile/services/package_install_service.dart';
import 'package:luci_mobile/state/feature_providers.dart';
import 'package:luci_mobile/state/package_install_notifier.dart';
import 'package:luci_mobile/state/router_session.dart';
import 'package:luci_mobile/widgets/package_install_action.dart';
import 'package:luci_mobile/widgets/platform_ui/platform_ui.dart';
import 'package:material_ui/material_ui.dart';

/// A capability notifier whose value is fixed, counting refreshes.
class _FakeCaps extends CapabilityNotifier {
  _FakeCaps(this.caps);

  RouterCapabilities caps;

  /// When set, the next refresh publishes this snapshot as the new state.
  RouterCapabilities? next;
  int refreshes = 0;

  @override
  Future<RouterCapabilities> build() async => caps;

  @override
  Future<void> refresh() async {
    refreshes++;
    final published = next;
    if (published != null) {
      next = null;
      state = AsyncValue.data(published);
    }
  }
}

/// A capability notifier whose post-install refresh can be held in flight
/// until the test releases it, then flips to an available snapshot.
class _GatedCaps extends CapabilityNotifier {
  _GatedCaps(this.initial);

  RouterCapabilities initial;
  RouterCapabilities? _next;
  Completer<void>? _refreshGate;
  bool _blockNextBuild = false;

  @override
  Future<RouterCapabilities> build() async {
    final gate = _refreshGate;
    if (_blockNextBuild && gate != null) {
      _blockNextBuild = false;
      await gate.future;
    }
    final next = _next;
    if (next != null) return next;
    return initial;
  }

  @override
  Future<void> refresh() async {
    final gate = Completer<void>();
    _refreshGate = gate;
    // Invalidate first, then await a fresh read so the provider is actually
    // loading (isRefreshing, previous value retained) while the gate is held;
    // the build waits on the gate too.
    _blockNextBuild = true;
    ref.invalidateSelf();
    await gate.future;
    _next = _pendingNext;
    ref.invalidateSelf();
    await future;
  }

  RouterCapabilities? _pendingNext;
  int invalidations = 0;

  void release(RouterCapabilities next) {
    _pendingNext = next;
    _refreshGate?.complete();
  }
}

/// A controller whose installAndRefresh runs [_GatedCaps.refresh],
/// mirroring the real controller's success path.
class _GatedController extends PackageInstallController {
  _GatedController(super.ref, this.caps, this.available);

  final _GatedCaps caps;
  final RouterCapabilities available;
  bool refreshStarted = false;

  @override
  Future<PackageInstallRefreshOutcome> installAndRefresh(
    String package, {
    RouterSession? session,
    String? binaryPath,
  }) async {
    // The test releases the refresh explicitly to inspect the in-flight
    // state; until then this awaits the gated refresh.
    final refresh = caps.refresh();
    refreshStarted = true;
    await refresh;
    return PackageInstallRefreshOutcome(
      result: _result(PackageInstallOutcomeKind.installed),
      capabilities: available,
    );
  }

  void release(RouterCapabilities next) => caps.release(next);
}

/// Records the install call and returns a scripted outcome.
class _FakeController extends PackageInstallController {
  _FakeController(super.ref, this.outcome);

  PackageInstallRefreshOutcome outcome;
  final calls = <String>[];

  @override
  Future<PackageInstallRefreshOutcome> installAndRefresh(
    String package, {
    RouterSession? session,
    String? binaryPath,
  }) async {
    calls.add(package);
    return outcome;
  }
}

RouterCapabilities _caps({
  Map<String, dynamic>? features,
  Map<String, Set<String>>? acl,
}) {
  return RouterCapabilities(
    uciConfigs: const {'network'},
    features: features ?? const {'apk': true},
    ubusAcl:
        acl ??
        const {
          'file': {'*'},
        },
    probedAt: DateTime.utc(2026, 1, 1),
  );
}

Finder get dialogInstall => find.descendant(
  of: find.byType(AlertDialog),
  matching: find.widgetWithText(FilledButton, 'Install'),
);

Future<_FakeController> _pump(
  WidgetTester tester, {
  required RouterCapabilities caps,
  PackageInstallRefreshOutcome? outcome,
  String package = 'luci-proto-wireguard',
  VoidCallback? onInstalled,
  void Function(_FakeCaps)? onCaps,
}) async {
  tester.view
    ..physicalSize = const Size(1400, 2200)
    ..devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  late _FakeController controller;
  final capsNotifier = _FakeCaps(caps);
  onCaps?.call(capsNotifier);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        capabilitiesProvider.overrideWith(() => capsNotifier),
        packageInstallControllerProvider.overrideWith((ref) {
          controller = _FakeController(
            ref,
            outcome ??
                PackageInstallRefreshOutcome(
                  result: _result(PackageInstallOutcomeKind.installed),
                  capabilities: caps,
                ),
          );
          return controller;
        }),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: Center(
            child: PackageInstallAction(
              package: package,
              onInstalled: onInstalled ?? () {},
            ),
          ),
        ),
      ),
    ),
  );
  final container = ProviderScope.containerOf(
    tester.element(find.byType(PackageInstallAction)),
  );
  await tester.runAsync(() => container.read(capabilitiesProvider.future));
  await tester.pumpAndSettle();
  // Force creation of the lazily-provided controller.
  container.read(packageInstallControllerProvider);
  return controller;
}

PackageInstallResult _result(
  PackageInstallOutcomeKind kind, {
  String? message,
}) {
  return PackageInstallResult(
    kind: kind,
    command: PackageInstallCommand.forPackage(
      'luci-proto-wireguard',
      manager: PackageManager.apk,
    ),
    message: message,
  );
}

PackageInstallRefreshOutcome _outcome(
  PackageInstallOutcomeKind kind, {
  String? message,
  RouterCapabilities? capabilities,
  bool packageStillMissing = false,
  bool refreshFailed = false,
}) {
  return PackageInstallRefreshOutcome(
    result: _result(kind, message: message),
    capabilities: capabilities,
    packageStillMissing: packageStillMissing,
    refreshFailed: refreshFailed,
  );
}

void main() {
  tearDown(PlatformUiCapabilities.resetDebugOverrides);

  testWidgets('Android: confirmation is required before installing; success '
      'refreshes capabilities and announces it', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    var installedCalled = 0;
    final controller = await _pump(
      tester,
      caps: _caps(),
      outcome: _outcome(PackageInstallOutcomeKind.installed),
      onInstalled: () => installedCalled++,
    );

    final action = find.byType(PackageInstallAction);
    expect(
      tester.getSemantics(
        find.bySemanticsLabel('Install luci-proto-wireguard'),
      ),
      isSemantics(label: 'Install luci-proto-wireguard', isButton: true),
    );
    expect(action, findsOneWidget);

    await tester.tap(find.text('Install'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('Install luci-proto-wireguard?'), findsOneWidget);
    // The confirmation names both the package and the command.
    expect(
      find.textContaining('Install “luci-proto-wireguard”'),
      findsOneWidget,
    );
    expect(find.textContaining('apk add luci-proto-wireguard'), findsOneWidget);

    // Cancelling does nothing.
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(controller.calls, isEmpty);

    await tester.tap(find.text('Install'));
    await tester.pumpAndSettle();
    await tester.tap(dialogInstall);
    await tester.pumpAndSettle();
    expect(controller.calls, ['luci-proto-wireguard']);
    expect(installedCalled, 1);
    expect(find.text('luci-proto-wireguard installed'), findsOneWidget);
  });

  testWidgets('iOS: same confirmed flow with a Cupertino alert', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    final controller = await _pump(
      tester,
      caps: _caps(),
      outcome: _outcome(PackageInstallOutcomeKind.installed),
    );

    await tester.tap(find.text('Install'));
    await tester.pumpAndSettle();
    expect(find.text('Install luci-proto-wireguard?'), findsOneWidget);
    await tester.tap(find.text('Install').last);
    await tester.pumpAndSettle();
    expect(controller.calls, ['luci-proto-wireguard']);
    expect(find.text('luci-proto-wireguard installed'), findsOneWidget);
  });

  testWidgets('iOS 26: native alert flow opens the confirmation with title '
      'and actions; cancelling does not call the controller', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;
    const channel = MethodChannel('cn_alert');
    final messenger = tester.binding.defaultBinaryMessenger;
    Map<Object?, Object?>? sent;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'show') return null;
      sent = (call.arguments as Map).cast<Object?, Object?>();
      return <String, Object?>{'index': 0};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final controller = await _pump(
      tester,
      caps: _caps(),
      outcome: _outcome(PackageInstallOutcomeKind.installed),
    );
    // Tap the native button itself: on iOS 26 the label is inside a
    // CNButton whose fallback layout can clip the text hit area in tests.
    await tester.tap(find.byType(AdaptiveButton));
    await tester.pumpAndSettle();
    // The plugin's Flutter fallback for CNButton overflows in a test host
    // with the test font; it is unrelated to the app's layout.
    tester.takeException();

    expect(sent, isNotNull);
    expect(sent!['title'], 'Install luci-proto-wireguard?');
    expect(
      sent!['message'].toString(),
      contains('apk add luci-proto-wireguard'),
    );
    final actions = (sent!['actions']! as List).cast<Map<Object?, Object?>>();
    expect(
      [for (final action in actions) (action['label'], action['style'])],
      [('Cancel', 'cancel'), ('Install', 'default')],
    );
    expect(controller.calls, isEmpty);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.textContaining('Install luci-proto-wireguard?'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('install success but feature still unavailable shows the '
      'restart/reboot hint and Check again, with no success toast', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    final stillMissing = _caps(
      acl: const {
        'file': {'*'},
      },
    );
    late _FakeCaps capsNotifier;
    await _pump(
      tester,
      caps: stillMissing,
      onCaps: (c) => capsNotifier = c,
      outcome: _outcome(
        PackageInstallOutcomeKind.installed,
        capabilities: stillMissing,
        packageStillMissing: true,
      ),
    );

    await tester.tap(find.text('Install'));
    await tester.pumpAndSettle();
    await tester.tap(dialogInstall);
    await tester.pumpAndSettle();

    expect(
      find.textContaining('was installed, but the feature is not available'),
      findsOneWidget,
    );
    expect(find.textContaining('restart rpcd or reboot'), findsOneWidget);
    expect(find.text('Check again'), findsOneWidget);
    // Not the success toast.
    expect(find.text('luci-proto-wireguard installed'), findsNothing);
    // Busy is cleared.
    expect(find.text('Install'), findsOneWidget);

    await tester.tap(find.text('Check again'));
    await tester.pumpAndSettle();
    expect(capsNotifier.refreshes, 1);
  });

  testWidgets('a denied in-app install shows the command hint with a copy '
      'button instead of failing, and copy is announced after the dialog '
      'closes', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    await _pump(
      tester,
      caps: _caps(),
      outcome: _outcome(
        PackageInstallOutcomeKind.needsManualInstall,
        message: 'This account is not allowed to run the package manager.',
      ),
    );

    await tester.tap(find.text('Install'));
    await tester.pumpAndSettle();
    await tester.tap(dialogInstall);
    await tester.pumpAndSettle();

    expect(
      find.textContaining('not allowed to run the package manager'),
      findsOneWidget,
    );
    // The manual hint copies the ACL helper command, not a root-only
    // `apk add` invocation.
    const helper =
        '/usr/libexec/package-manager-call install '
        'luci-proto-wireguard';
    expect(find.text(helper), findsOneWidget);
    expect(find.text('apk add luci-proto-wireguard'), findsNothing);
    expect(find.text('Copy command'), findsOneWidget);

    await tester.tap(find.text('Copy command'));
    await tester.pumpAndSettle();
    expect(copied, [helper]);
    // Copy feedback is not behind the modal: the dialog closed, and the
    // snackbar is now visible.
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.textContaining('copied to clipboard'), findsOneWidget);
  });

  testWidgets('without file.exec permission the install is skipped and the '
      'command is shown directly', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    final controller = await _pump(
      tester,
      caps: _caps(
        acl: const {
          'uci': {'*'},
        },
      ),
    );

    // No confirmation prompt: the command is shown straight away.
    await tester.tap(find.text('Install'));
    await tester.pumpAndSettle();

    expect(controller.calls, isEmpty);
    expect(find.byType(AlertDialog), findsNothing);
    expect(
      find.textContaining('not allowed to run the package manager'),
      findsOneWidget,
    );
    // Restricted ACL: the hint offers the manager-agnostic ACL helper, not a
    // direct manager binary command that may require root.
    expect(
      find.text(
        '/usr/libexec/package-manager-call install luci-proto-wireguard',
      ),
      findsOneWidget,
    );
    expect(find.text('apk add luci-proto-wireguard'), findsNothing);
    expect(find.text('Copy command'), findsOneWidget);
  });

  testWidgets('unknown package manager never guesses opkg and shows the '
      'generic manual hint', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    final controller = await _pump(
      tester,
      caps: _caps(features: const <String, dynamic>{}),
    );

    await tester.tap(find.text('Install'));
    await tester.pumpAndSettle();

    expect(controller.calls, isEmpty);
    expect(find.byType(AlertDialog), findsNothing);
    expect(
      find.textContaining('did not report a package manager'),
      findsOneWidget,
    );
    expect(find.textContaining('opkg install'), findsNothing);
    expect(find.textContaining('package-manager-call'), findsWidgets);
  });

  testWidgets('a failed install keeps the gate and shows a localized failure '
      'with the command available; raw stderr is not the primary text', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await _pump(
      tester,
      caps: _caps(),
      outcome: _outcome(
        PackageInstallOutcomeKind.failed,
        message: 'ERROR: unable to select packages',
      ),
    );

    await tester.tap(find.text('Install'));
    await tester.pumpAndSettle();
    await tester.tap(dialogInstall);
    await tester.pumpAndSettle();

    expect(find.text('Could not install luci-proto-wireguard'), findsOneWidget);
    // Raw error is collapsed behind Technical details, not primary text.
    expect(find.text('ERROR: unable to select packages'), findsNothing);
    expect(find.text('Technical details'), findsOneWidget);
    await tester.tap(find.text('Technical details'));
    await tester.pumpAndSettle();
    expect(find.text('ERROR: unable to select packages'), findsOneWidget);

    expect(find.text('apk add luci-proto-wireguard'), findsOneWidget);
    // No spinner is left running.
    expect(find.text('Install'), findsOneWidget);
  });

  testWidgets('opkg routers use the opkg command', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    final controller = await _pump(
      tester,
      caps: _caps(
        features: const {'opkg': true},
        acl: const {
          'file': {'*'},
        },
      ),
    );
    await tester.tap(find.text('Install'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('opkg install luci-proto-wireguard'),
      findsOneWidget,
    );
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(controller.calls, isEmpty);
  });

  testWidgets('an invalid package name is rejected before confirmation and '
      'never leaves the button busy', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    final controller = await _pump(
      tester,
      caps: _caps(),
      package: 'bad; rm -rf /',
    );

    await tester.tap(find.text('Install'));
    await tester.pumpAndSettle();

    expect(controller.calls, isEmpty);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('This package name is not valid.'), findsOneWidget);
    // Button is not stuck busy: label is Install and tapping works again.
    expect(find.text('Install'), findsOneWidget);
    expect(find.text('Installing…'), findsNothing);
  });

  testWidgets('install outcome survives a capability refresh in flight', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    final missingCaps = _caps().copyWith(
      wireguardModule: WireGuardModuleState.missing,
    );
    final availableCaps = missingCaps.copyWith(
      wireguardModule: WireGuardModuleState.present,
    );
    var installedCalled = 0;
    final capsNotifier = _GatedCaps(missingCaps);
    late final _GatedController controller;
    tester.view
      ..physicalSize = const Size(1400, 2200)
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          capabilitiesProvider.overrideWith(() => capsNotifier),
          packageInstallControllerProvider.overrideWith((ref) {
            controller = _GatedController(ref, capsNotifier, availableCaps);
            return controller;
          }),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) {
                final gate = ref.watch(
                  featureProvider(RouterFeature.wireguardInspect),
                );
                if (gate.available) {
                  return const Text('feature available');
                }
                // Mirrors the real WireGuard host: the action is shown only
                // for a missing-package gate.
                if (gate.reason == UnavailableReason.missingPackage) {
                  return PackageInstallAction(
                    package: 'luci-proto-wireguard',
                    onInstalled: () => installedCalled++,
                  );
                }
                return const Text('not offered');
              },
            ),
          ),
        ),
      ),
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(Consumer)),
    );
    await tester.runAsync(() => container.read(capabilitiesProvider.future));
    await tester.pumpAndSettle();
    expect(find.byType(PackageInstallAction), findsOneWidget);

    await tester.tap(find.text('Install'));
    await tester.pumpAndSettle();
    await tester.tap(dialogInstall);
    await tester.pump();
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();
    expect(controller.refreshStarted, isTrue);
    // While the refresh is in flight the capability provider is loading and
    // the gate keeps its previous missingPackage verdict, so the action (and
    // its outcome) is not torn down mid-refresh.
    final inFlight = container.read(capabilitiesProvider);
    expect(inFlight.isLoading, isTrue, reason: '$inFlight');
    expect(inFlight.isRefreshing, isTrue, reason: '$inFlight');
    expect(
      container.read(featureProvider(RouterFeature.wireguardInspect)).reason,
      UnavailableReason.missingPackage,
    );
    expect(find.byType(PackageInstallAction), findsOneWidget);
    controller.release(availableCaps);
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pumpAndSettle();

    expect(installedCalled, 1);
    expect(find.text('feature available'), findsOneWidget);
    expect(find.text('luci-proto-wireguard installed'), findsOneWidget);
  });

  testWidgets('unsupported with a known manager offers the manager command, '
      'not the unavailable helper', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    final controller = await _pump(
      tester,
      caps: _caps(),
      outcome: _outcome(
        PackageInstallOutcomeKind.unsupported,
        message: 'file.exec: not found',
      ),
    );
    await tester.tap(find.text('Install'));
    await tester.pumpAndSettle();
    await tester.tap(dialogInstall);
    await tester.pumpAndSettle();
    expect(controller.calls, ['luci-proto-wireguard']);
    expect(find.text('apk add luci-proto-wireguard'), findsOneWidget);
    expect(find.textContaining('package-manager-call'), findsNothing);
  });

  testWidgets('a timed-out install reports an uncertain outcome with Check '
      'again guidance, not a definite failure', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await _pump(
      tester,
      caps: _caps(),
      outcome: _outcome(
        PackageInstallOutcomeKind.uncertain,
        message: 'receive timeout',
      ),
    );
    await tester.tap(find.text('Install'));
    await tester.pumpAndSettle();
    await tester.tap(dialogInstall);
    await tester.pumpAndSettle();
    expect(
      find.textContaining('timed out before the router replied'),
      findsOneWidget,
    );
    expect(find.text('Check again'), findsOneWidget);
    expect(find.textContaining('Could not install'), findsNothing);
  });

  testWidgets('Install stays disabled after an uncertain outcome until Check '
      'again resolves it', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    final missingCaps = _caps().copyWith(
      wireguardModule: WireGuardModuleState.missing,
    );
    final presentCaps = _caps().copyWith(
      wireguardModule: WireGuardModuleState.present,
    );
    final controller = await _pump(
      tester,
      caps: missingCaps,
      outcome: _outcome(
        PackageInstallOutcomeKind.uncertain,
        message: 'receive timeout',
      ),
      onCaps: (caps) => caps.next = presentCaps,
    );
    await tester.tap(find.text('Install'));
    await tester.pumpAndSettle();
    await tester.tap(dialogInstall);
    await tester.pumpAndSettle();

    final installButton = tester.widget<AdaptiveButton>(
      find.ancestor(
        of: find.text('Install'),
        matching: find.byType(AdaptiveButton),
      ),
    );
    expect(installButton.onPressed, isNull);
    expect(find.text('Check again'), findsOneWidget);

    // Check again re-probes and re-enables Install once a conclusive module
    // state confirms the install.
    await tester.tap(find.text('Check again'));
    await tester.pumpAndSettle();
    final afterButton = tester.widget<AdaptiveButton>(
      find.ancestor(
        of: find.text('Install'),
        matching: find.byType(AdaptiveButton),
      ),
    );
    expect(afterButton.onPressed, isNotNull);
    expect(controller.calls, hasLength(1));
  });
}
