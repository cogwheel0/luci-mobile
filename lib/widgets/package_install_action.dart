import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:luci_mobile/design/luci_design_system.dart';
import 'package:luci_mobile/l10n/failure_text.dart';
import 'package:luci_mobile/l10n/luci_localizations.dart';
import 'package:luci_mobile/models/router_capabilities.dart';
import 'package:luci_mobile/services/package_install_service.dart';
import 'package:luci_mobile/state/feature_providers.dart';
import 'package:luci_mobile/state/package_install_notifier.dart';
import 'package:luci_mobile/widgets/platform_ui/platform_ui.dart';

/// The default hub tile trailing install button for a missing package.
///
/// Returns null unless [gate] is a [UnavailableReason.missingPackage] gate
/// with a non-empty [package].
Widget? packageGateTrailing({
  required FeatureAvailability gate,
  required String package,
  VoidCallback? onInstalled,
}) {
  if (gate.available ||
      gate.reason != UnavailableReason.missingPackage ||
      package.isEmpty) {
    return null;
  }
  return PackageInstallAction(
    package: package,
    onInstalled: onInstalled,
    compact: true,
  );
}

/// Whether [gate] is a missing-package gate that can show an install action.
///
/// Used by hub tiles to tell a missing package with an install affordance
/// (the tile opens the gated screen where the explanation, Install and Check
/// again live) apart from a missing package with no known package name, or
/// any of the non-installable reasons (permission, probe failure).
bool gateHasInstallAction(FeatureAvailability gate, {String? fallback}) {
  if (gate.available) return false;
  if (gate.reason != UnavailableReason.missingPackage) return false;
  final package = gate.requiredPackage ?? fallback;
  return package != null && package.isNotEmpty;
}

/// A small install affordance shown on a gate whose reason is
/// [UnavailableReason.missingPackage].
///
/// Offers a confirmed in-app install with progress and a capability refresh.
/// When this login cannot run the package manager, it reveals the exact
/// command with a copy button instead of failing — no dead end.
class PackageInstallAction extends ConsumerStatefulWidget {
  const PackageInstallAction({
    super.key,
    required this.package,
    this.onInstalled,
    this.compact = false,
    this.onCheckAgain,
  });

  final String package;

  /// Called after a successful install and capability refresh.
  ///
  /// When the install succeeded but the refreshed capability still reports
  /// the package missing, the action shows restart guidance and its own
  /// retry check; [onInstalled] is still called so the host can invalidate
  /// its providers as soon as the package manager finished.
  final VoidCallback? onInstalled;

  /// A compact inline button, for a hub tile trailing slot.
  final bool compact;

  /// Optional extra retry callback (in addition to refreshing capabilities)
  /// used when the feature is still unavailable after a successful install.
  final VoidCallback? onCheckAgain;

  @override
  ConsumerState<PackageInstallAction> createState() =>
      _PackageInstallActionState();
}

class _PackageInstallActionState extends ConsumerState<PackageInstallAction> {
  bool _busy = false;

  /// The command to show for a manual install, when one is needed.
  String? _commandHint;

  /// Localised primary error message (never raw API/stderr text).
  String? _error;

  /// Secondary technical detail, shown only in a collapsible/secondary way.
  String? _detail;

  /// True when the install succeeded but capabilities still report the
  /// package missing; shows restart-rpcd/reboot guidance and "Check again".
  bool _stillUnavailable = false;

  /// Copy feedback announced after a clipboard copy of the command.
  bool _copyConfirmed = false;

  Future<void> _copyCommand(String command) async {
    await Clipboard.setData(ClipboardData(text: command));
    if (!mounted) return;
    setState(() => _copyConfirmed = true);
  }

  Future<void> _install() async {
    if (_busy) return;
    final l10n = context.l10n;
    final package = widget.package;
    // Validate before showing the confirmation or setting _busy: an invalid
    // name must never reach the router and must not leave the button stuck.
    if (!isValidPackageName(package)) {
      setState(() {
        _busy = false;
        _error = l10n.installInvalidPackage;
        _detail = null;
        _commandHint = null;
        _stillUnavailable = false;
      });
      return;
    }

    final manager = ref.read(packageManagerProvider);
    final caps = ref.read(capabilitiesProvider).value;
    // Manager-specific text for the in-app confirmation; the manual hint
    // always uses the manager-agnostic ACL helper command (which works for
    // both apk and opkg and does not require root/direct manager binaries).
    final command = PackageInstallService.displayCommandFor(
      package,
      manager: manager,
    );
    final helperCommand = PackageInstallService.helperCommandFor(package);
    // Known manager -> manager command (`apk add` / `opkg install`); unknown
    // -> the generic helper invocation. A known manager with the helper
    // missing (`unsupported`) must not point at that unavailable helper.
    final manualCommand = manager != null
        ? PackageInstallService.displayCommandFor(package, manager: manager)
        : helperCommand;
    final canTry =
        manager != null &&
        (caps == null || canOfferInAppInstall(caps, package));

    if (!canTry) {
      final hint = manager == null
          ? l10n.installUnknownManagerHint
          : l10n.installPermissionHint;
      await _showManual(command: helperCommand, reason: hint);
      return;
    }

    final confirmed = await AdaptiveAlertDialog.confirm(
      context: context,
      title: l10n.installPackageTitle(package),
      message: l10n.installPackageConfirm(package, command),
      confirmLabel: l10n.install,
      cancelLabel: l10n.cancel,
    );
    if (!confirmed || !mounted) return;

    setState(() {
      _busy = true;
      _error = null;
      _detail = null;
      _commandHint = null;
      _stillUnavailable = false;
    });

    // Keep a navigator-level context so the outcome can still be reported
    // if this action leaves the tree while the capability refresh runs.
    final rootContext = Navigator.maybeOf(
      context,
      rootNavigator: true,
    )?.context;
    final onInstalled = widget.onInstalled;
    void announce(String message, {AdaptiveSnackBarType? type}) {
      final target = rootContext ?? (mounted ? context : null);
      if (target == null) return;
      AdaptiveSnackBar.show(
        target,
        message: message,
        type: type ?? AdaptiveSnackBarType.info,
      );
    }

    try {
      final outcome = await ref
          .read(packageInstallControllerProvider)
          .installAndRefresh(package);
      final result = outcome.result;
      if (result == null) {
        // No active session/API: fall back to the manual hint, not a spinner.
        if (mounted) setState(() => _busy = false);
        await _showManual(command: manualCommand, reason: null);
        return;
      }
      if (result.kind == PackageInstallOutcomeKind.uncertain) {
        // The call timed out; the router may still be installing. Report the
        // unknown outcome and offer "Check again" rather than re-offering
        // Install immediately.
        if (mounted) {
          setState(() {
            _busy = false;
            _stillUnavailable = true;
            _error = l10n.installUncertain;
            _detail = result.message;
            _commandHint = null;
          });
        } else {
          announce(l10n.installUncertain);
        }
        return;
      }
      if (result.succeeded) {
        // The package manager finished. Let the host invalidate/refresh its
        // providers now, then report whether the feature became available.
        onInstalled?.call();
        if (outcome.packageStillMissing || outcome.refreshFailed) {
          if (mounted) {
            setState(() {
              _busy = false;
              _stillUnavailable = true;
              _error = l10n.installStillUnavailable(package);
              _detail = outcome.refreshFailed
                  ? apiErrorText(context, outcome.refreshError ?? '')
                  : null;
              _commandHint = null;
            });
          } else {
            announce(l10n.installStillUnavailable(package));
          }
          return;
        }
        if (mounted) setState(() => _busy = false);
        announce(l10n.installDone(package), type: AdaptiveSnackBarType.success);
        return;
      }
      if (result.needsManual) {
        if (mounted) setState(() => _busy = false);
        // A known manager whose helper is missing (`unsupported`) gets its
        // manager command; a permission denial keeps the ACL helper.
        final command = result.kind == PackageInstallOutcomeKind.unsupported
            ? manualCommand
            : helperCommand;
        await _showManual(
          command: command,
          reason: l10n.installPermissionHint,
          detail: result.message,
        );
        return;
      }
      if (mounted) {
        setState(() {
          _busy = false;
          _commandHint = result.command.display;
          _error = l10n.installFailed(package);
          _detail = result.message ?? result.stderr;
          _stillUnavailable = false;
        });
      }
    } on InvalidPackageNameException {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = l10n.installInvalidPackage;
          _detail = null;
          _commandHint = null;
          _stillUnavailable = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = l10n.installFailed(package);
          _detail = apiErrorText(context, e);
          _commandHint = command;
          _stillUnavailable = false;
        });
      }
    }
  }

  /// Re-probes capabilities after a successful-but-still-unavailable install.
  Future<void> _checkAgain() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await ref.read(capabilitiesProvider.notifier).refresh();
      if (!mounted) return;
      widget.onCheckAgain?.call();
      final caps = ref.read(capabilitiesProvider).value;
      final stillMissing =
          caps != null && _packageStillMissing(caps, widget.package);
      setState(() {
        _busy = false;
        _stillUnavailable = stillMissing;
        if (!stillMissing) {
          _error = null;
          _detail = null;
          _commandHint = null;
        }
      });
      if (!stillMissing) {
        AdaptiveSnackBar.show(
          context,
          message: context.l10n.installDone(widget.package),
          type: AdaptiveSnackBarType.success,
        );
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _detail = apiErrorText(context, e);
      });
    }
  }

  /// Mirrors [PackageInstallController.installAndRefresh]'s check: whether
  /// any gate naming [package] still reports it missing.
  static bool _packageStillMissing(RouterCapabilities caps, String package) {
    if (caps.probeFailed) return true;
    for (final feature in RouterFeature.values) {
      final availability = caps.of(feature);
      if (!availability.available &&
          availability.reason == UnavailableReason.missingPackage &&
          availability.requiredPackage == package) {
        return true;
      }
    }
    if (package == wireguardPackage &&
        caps.wireguardModule == WireGuardModuleState.missing) {
      return true;
    }
    return false;
  }

  /// Shows the exact install command. Inline under a gated screen; in a
  /// dialog when the action is a compact tile trailing that has no room for
  /// a paragraph.
  Future<void> _showManual({
    required String command,
    required String? reason,
    String? detail,
  }) async {
    if (!widget.compact) {
      setState(() {
        _commandHint = command;
        _error = reason;
        _detail = detail;
        _stillUnavailable = false;
        _copyConfirmed = false;
      });
      return;
    }
    if (!mounted) return;
    final l10n = context.l10n;
    // Captured before the dialog so the copied confirmation is announced
    // through the page (not the modal barrier) once the dialog closes.
    final pageContext = context;
    await AdaptiveAlertDialog.show(
      context: context,
      title: l10n.installPackage(widget.package),
      message: [
        reason ?? l10n.installCommandHint(command),
        command,
      ].where((part) => part.trim().isNotEmpty).join('\n\n'),
      actions: [
        AlertAction(
          title: l10n.copyCommand,
          style: AlertActionStyle.primary,
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: command));
            if (!pageContext.mounted) return;
            AdaptiveSnackBar.show(
              pageContext,
              message: pageContext.l10n.copiedToClipboard(
                pageContext.l10n.installCommandLabel,
              ),
            );
          },
        ),
        AlertAction(
          title: l10n.close,
          style: AlertActionStyle.cancel,
          onPressed: () {},
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final command = _commandHint;
    final showCommand =
        command != null &&
        (ref.read(packageManagerProvider) != null ||
            command.contains('package-manager-call'));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        AdaptiveButton(
          onPressed: _busy ? null : _install,
          label: _busy ? l10n.installingPackage : l10n.install,
          busy: _busy,
          sfSymbol: const SFSymbol('square.and.arrow.down'),
          materialIcon: Icons.download_outlined,
          style: AdaptiveButtonStyle.tinted,
          size: AdaptiveButtonSize.small,
          minSize: const Size(48, 48),
          semanticLabel: l10n.installPackage(widget.package),
        ),
        if (_error case final error?) ...[
          const SizedBox(height: 8),
          Semantics(
            container: true,
            liveRegion: true,
            child: Text(
              error,
              style: LuciTextStyles.cardSubtitle(context)
                  .copyWith(color: theme.colorScheme.error),
            ),
          ),
          if (_stillUnavailable) ...[
            const SizedBox(height: 4),
            Text(
              l10n.restartRpcdHint,
              style: LuciTextStyles.cardSubtitle(context),
            ),
            const SizedBox(height: 4),
            AdaptiveButton(
              onPressed: _busy ? null : _checkAgain,
              label: l10n.checkAgain,
              sfSymbol: const SFSymbol('arrow.clockwise'),
              materialIcon: Icons.refresh,
              style: AdaptiveButtonStyle.plain,
              size: AdaptiveButtonSize.small,
              minSize: const Size(48, 48),
            ),
          ],
        ],
        if (_detail case final detail?) ...[
          const SizedBox(height: 4),
          _TechnicalDetails(detail: detail),
        ],
        if (showCommand) ...[
          const SizedBox(height: 8),
          AdaptiveSelectableText(
            l10n.installCommandHint(command),
            style: LuciTextStyles.cardSubtitle(context),
          ),
          const SizedBox(height: 4),
          AdaptiveSelectableText(
            command,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
          ),
          AdaptiveButton(
            onPressed: () => _copyCommand(command),
            label: l10n.copyCommand,
            style: AdaptiveButtonStyle.plain,
            size: AdaptiveButtonSize.small,
            minSize: const Size(48, 48),
            sfSymbol: const SFSymbol('doc.on.doc'),
            materialIcon: Icons.copy,
            semanticLabel: l10n.copyCommand,
          ),
          if (_copyConfirmed)
            Semantics(
              liveRegion: true,
              child: Text(
                l10n.copiedToClipboard(l10n.installCommandLabel),
                style: LuciTextStyles.cardSubtitle(context),
              ),
            ),
        ],
      ],
    );
  }
}

/// Technical error output, collapsed behind a disclosure so raw stderr/API
/// text is never the primary message but is still available when needed.
class _TechnicalDetails extends StatefulWidget {
  const _TechnicalDetails({required this.detail});

  final String detail;

  @override
  State<_TechnicalDetails> createState() => _TechnicalDetailsState();
}

class _TechnicalDetailsState extends State<_TechnicalDetails> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final trimmed = widget.detail.trim();
    if (trimmed.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        AdaptiveButton(
          onPressed: () => setState(() => _open = !_open),
          label: l10n.technicalDetails,
          style: AdaptiveButtonStyle.plain,
          size: AdaptiveButtonSize.small,
          minSize: const Size(48, 48),
          sfSymbol: SFSymbol(_open ? 'chevron.up' : 'chevron.down'),
          materialIcon: _open ? Icons.expand_less : Icons.expand_more,
          semanticLabel: l10n.technicalDetails,
        ),
        if (_open)
          AdaptiveSelectableText(
            trimmed,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
          ),
      ],
    );
  }
}

/// Selectable text for copyable details: [SelectableText] on Android, [Text]
/// inside a [SelectionArea] on iOS (a bare selectable field has no context
/// menu there).
class AdaptiveSelectableText extends StatelessWidget {
  const AdaptiveSelectableText(
    this.data, {
    super.key,
    this.style,
    this.maxLines,
    this.overflow,
  });

  final String data;
  final TextStyle? style;
  final int? maxLines;
  final TextOverflow? overflow;

  @override
  Widget build(BuildContext context) {
    if (!PlatformUiCapabilities.isIOS) {
      return SelectableText(data, style: style, maxLines: maxLines);
    }
    return SelectionArea(
      child: Text(data, style: style, maxLines: maxLines, overflow: overflow),
    );
  }
}
