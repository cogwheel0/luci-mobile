import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:luci_mobile/models/router_capabilities.dart';
import 'package:luci_mobile/services/package_install_service.dart';
import 'package:luci_mobile/state/app_state_provider.dart';
import 'package:luci_mobile/state/feature_providers.dart';
import 'package:luci_mobile/state/router_session.dart';

/// The [PackageInstallService] for the active API service.
final packageInstallServiceProvider = Provider<PackageInstallService?>((ref) {
  final api = ref.watch(apiServiceProvider);
  return api == null ? null : PackageInstallService(api);
});

/// The package manager to use for the active router.
///
/// Reads `luci.getFeatures` (`apk` vs `opkg`). Null when the feature map is
/// not loaded, failed or does not name a manager: callers must not assume
/// opkg (an apk router would be sent the wrong direct command). The
/// `package-manager-call` helper path and the generic hint still work when
/// the manager is unknown.
final packageManagerProvider = Provider<PackageManager?>((ref) {
  final caps = ref.watch(capabilitiesProvider).value;
  return PackageInstallService.managerFromFeatures(caps?.features);
});

/// Installs a package on the active router, returning a result the caller can
/// render (success, manual-install hint with command, or failure).
///
/// The caller refreshes [capabilitiesProvider] and its feature provider on
/// success via [PackageInstallController.installAndRefresh]; this controller
/// stays stateless so it can be shared by every missing-package gate.
final packageInstallControllerProvider = Provider<PackageInstallController>((
  ref,
) {
  return PackageInstallController(ref);
});

class PackageInstallController {
  PackageInstallController(this._ref);

  final Ref _ref;

  /// Installs [package] on [session] (defaults to the active session).
  ///
  /// Returns null when there is no active session or API service to install
  /// with (for example before start-up), otherwise the router's outcome.
  /// When the package manager is unknown the service returns
  /// [PackageInstallOutcomeKind.unsupported] with a manual hint.
  Future<PackageInstallResult?> install(
    String package, {
    RouterSession? session,
    String? binaryPath,
  }) async {
    final service = _ref.read(packageInstallServiceProvider);
    final target = session ?? _ref.read(sessionProvider);
    if (service == null || target == null) return null;
    final manager = _ref.read(packageManagerProvider);
    final caps = _ref.read(capabilitiesProvider).value;
    return service.install(
      target,
      package,
      manager: manager,
      ubusAcl: caps?.ubusAcl,
      unprobedFunctions: caps?.unprobedFunctions ?? const {},
      binaryPath: binaryPath,
    );
  }

  /// Installs [package] and, on success, refreshes capabilities so feature
  /// gates re-evaluate (the missing package disappears).
  ///
  /// Returns a [PackageInstallRefreshOutcome] carrying:
  /// - [PackageInstallRefreshOutcome.result]: the install result (null when
  ///   no session/API was available);
  /// - [PackageInstallRefreshOutcome.capabilities]: the refreshed snapshot
  ///   when the probe produced one;
  /// - [PackageInstallRefreshOutcome.refreshFailed] / `refreshError`: when
  ///   the post-install probe threw (not swallowed silently);
  /// - [PackageInstallRefreshOutcome.packageStillMissing]: true when the
  ///   install succeeded but the refreshed capabilities still report
  ///   [package] as missing (e.g. rpcd has not reloaded `luci.wireguard`
  ///   yet). The UI should then guide the user to restart rpcd / reconnect
  ///   and retry.
  ///
  /// Never throws for install or refresh failures; inspect the returned
  /// outcome.
  Future<PackageInstallRefreshOutcome> installAndRefresh(
    String package, {
    RouterSession? session,
    String? binaryPath,
  }) async {
    final result = await install(
      package,
      session: session,
      binaryPath: binaryPath,
    );
    if (result == null) {
      return const PackageInstallRefreshOutcome(result: null);
    }
    final uncertain = result.kind == PackageInstallOutcomeKind.uncertain;
    if (!result.succeeded && !uncertain) {
      return PackageInstallRefreshOutcome(result: result);
    }

    // After a timeout the router-side operation may still be running, so
    // re-probe capabilities before the UI offers another install or claims a
    // failure.
    RouterCapabilities? caps;
    Object? refreshError;
    var refreshFailed = false;
    try {
      final notifier = _ref.read(capabilitiesProvider.notifier);
      await notifier.refresh();
      caps = _ref.read(capabilitiesProvider).value;
    } catch (e) {
      refreshFailed = true;
      refreshError = e;
    }

    final stillMissing =
        caps != null && (uncertain || packageStillMissing(caps, package));
    return PackageInstallRefreshOutcome(
      result: result,
      capabilities: caps,
      refreshFailed: refreshFailed,
      refreshError: refreshError,
      packageStillMissing: stillMissing,
    );
  }

  /// Re-probes capabilities without installing anything.
  ///
  /// Returns null on success, or the error the probe threw. The UI uses this
  /// for a "check again" action after an install that left the feature
  /// gated (typically until rpcd reloads its module).
  Future<Object?> refresh() async {
    try {
      final notifier = _ref.read(capabilitiesProvider.notifier);
      await notifier.refresh();
      return null;
    } catch (e) {
      return e;
    }
  }

  /// Whether [caps] still gate [package] as missing.
  ///
  /// Walks every feature so any gate that names [package] as its
  /// `requiredPackage` and is not available counts, regardless of which
  /// feature the calling screen is for.
  static bool packageStillMissing(RouterCapabilities caps, String package) {
    if (caps.probeFailed) return true;
    for (final feature in RouterFeature.values) {
      final availability = caps.of(feature);
      if (!availability.available &&
          availability.reason == UnavailableReason.missingPackage &&
          availability.requiredPackage == package) {
        return true;
      }
    }
    // The WireGuard module probe is authoritative separately from the ACL
    // map: if it still says the module is missing, the feature isn't ready.
    if (package == wireguardPackage &&
        (caps.wireguardModule == WireGuardModuleState.missing ||
            caps.wireguardModule == WireGuardModuleState.unknown ||
            caps.wireguardModule == WireGuardModuleState.probeFailed)) {
      // An inconclusive probe is not evidence the package became available.
      return true;
    }
    return false;
  }
}

/// Whether a missing-package gate's Install action should try in-app first.
///
/// Requires a known package manager (`apk` or `opkg`) and an ACL that either
/// is unknown (attempt; the call reports refusal) or grants `file.exec`.
bool canOfferInAppInstall(RouterCapabilities caps, String package) {
  final manager = PackageInstallService.managerFromFeatures(caps.features);
  if (manager == null) return false;
  return PackageInstallService.likelyAllowed(
    acl: caps.ubusAcl,
    unprobedFunctions: caps.unprobedFunctions,
  );
}

/// The command hint to show for [package] on the active router.
///
/// Known manager -> `apk add` / `opkg install`; unknown manager -> the
/// manager-agnostic `package-manager-call install <package>` helper, never a
/// guessed `opkg` command.
String packageInstallCommandHint(Ref ref, String package) {
  return PackageInstallService.displayCommandFor(
    package,
    manager: ref.read(packageManagerProvider),
  );
}
