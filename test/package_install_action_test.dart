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
  int refreshes = 0;

  @override
  Future<RouterCapabilities> build() async => caps;

  @override
  Future<void> refresh() async {
    refreshes++;
  }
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

  testWidgets('iOS 26: native alert flow opens the confirmation', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    await _pump(
      tester,
      caps: _caps(),
      outcome: _outcome(PackageInstallOutcomeKind.installed),
    );
    await tester.tap(find.text('Install'));
    await tester.pumpAndSettle();
    expect(find.byType(AdaptiveButton), findsWidgets);
  });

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
}
