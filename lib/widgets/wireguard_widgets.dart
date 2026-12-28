import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'package:luci_mobile/design/luci_design_system.dart';
import 'package:luci_mobile/l10n/luci_localizations.dart';
import 'package:luci_mobile/state/wireguard_ui.dart';
import 'package:luci_mobile/utils/format_bytes.dart';
import 'package:luci_mobile/widgets/platform_ui/platform_ui.dart';
import 'package:luci_mobile/widgets/platform_ui/vocabulary.dart';

/// "3m ago", "Never", from a handshake timestamp.
String formatHandshake(
  BuildContext context,
  DateTime? handshake, {
  DateTime? now,
}) {
  final l10n = context.l10n;
  if (handshake == null) return l10n.never;
  final difference = (now ?? DateTime.now()).difference(handshake);
  if (difference.isNegative) return l10n.never;
  if (difference.inDays > 0) return l10n.daysAgo(difference.inDays);
  if (difference.inHours > 0) return l10n.hoursAgo(difference.inHours);
  if (difference.inMinutes > 0) return l10n.minutesAgo(difference.inMinutes);
  return l10n.secondsAgo(difference.inSeconds);
}

/// Persistent keepalive in seconds, or "Off" when unset/zero.
String formatKeepalive(BuildContext context, int? seconds) {
  final l10n = context.l10n;
  if (seconds == null || seconds <= 0) return l10n.off;
  return l10n.secondsShort(seconds);
}

/// A copyable key/value row. Tapping the copy icon copies [value] and
/// announces it with a snackbar.
///
/// When [copyable] is false the value is plain, non-selectable text without
/// a copy control: a status or a relative timestamp should not be offered as
/// a copy target.
class WireGuardCopyRow extends StatelessWidget {
  const WireGuardCopyRow({
    super.key,
    required this.label,
    required this.value,
    required this.copyLabel,
    this.monospace = true,
    this.copyable = true,
  });

  final String label;
  final String value;

  /// The label shown in the copied confirmation, e.g. "Public key".
  final String copyLabel;
  final bool monospace;
  final bool copyable;

  Future<void> _copy(BuildContext context) async {
    final messengerContext = context;
    await Clipboard.setData(ClipboardData(text: value));
    if (!messengerContext.mounted) return;
    AdaptiveSnackBar.show(
      messengerContext,
      message: messengerContext.l10n.copiedToClipboard(copyLabel),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final secondary = Theme.of(context).colorScheme.onSurfaceVariant;
    if (!copyable) {
      return MergeSemantics(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style: LuciTextStyles.detailLabel(context)
                  .copyWith(color: secondary),
            ),
            const SizedBox(height: 2),
            Text(value, style: LuciTextStyles.detailValue(context)),
          ],
        ),
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style: LuciTextStyles.detailLabel(context)
                    .copyWith(color: secondary),
              ),
              const SizedBox(height: 2),
              AdaptiveSelectableText(
                value,
                style: monospace
                    ? const TextStyle(fontFamily: 'monospace', fontSize: 13)
                    : LuciTextStyles.detailValue(context),
              ),
            ],
          ),
        ),
        AdaptiveButton.sfSymbol(
          onPressed: () => _copy(context),
          sfSymbol: SFSymbol('doc.on.doc'),
          materialIcon: Icons.copy,
          style: AdaptiveButtonStyle.plain,
          size: AdaptiveButtonSize.small,
          minSize: const Size(48, 48),
          semanticLabel: l10n.copyValue(copyLabel),
        ),
      ],
    );
  }
}

/// A small coloured status pill, e.g. "Up" / "Down" / "Disabled".
///
/// The colour is only reinforcement: the label is always present and read
/// by assistive technology, and the foreground/background pair uses
/// scheme-paired containers so it stays readable on dark themes.
class WireGuardStatusPill extends StatelessWidget {
  const WireGuardStatusPill({
    super.key,
    required this.label,
    required this.active,
  });

  final String label;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final background = active
        ? scheme.primaryContainer
        : scheme.surfaceContainerHighest;
    final foreground = active
        ? scheme.onPrimaryContainer
        : scheme.onSurfaceVariant;
    return Semantics(
      container: true,
      label: label,
      excludeSemantics: true,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: background,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                color: foreground,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: LuciTextStyles.detailLabel(context)
                    .copyWith(color: foreground, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Builds a tunnel's derived live display bits once, for a row or header.
extension WireGuardTunnelDisplay on WireGuardTunnelView {
  String get statusLabelKey => disabled ? 'disabled' : (up ? 'up' : 'down');

  String statusText(BuildContext context) {
    final l10n = context.l10n;
    if (disabled) return l10n.disabled;
    if (!statusKnown) return l10n.statusUnavailable;
    return up ? l10n.interfaceUp : l10n.interfaceDown;
  }

  /// "1 peer" / "2 peers".
  String peerCountText(BuildContext context) {
    final l10n = context.l10n;
    return peerCount == 1 ? l10n.peerCountOne : l10n.peerCountMany(peerCount);
  }

  /// "3 of 5 connected" when live status is known.
  String connectedCountText(BuildContext context) {
    final l10n = context.l10n;
    return l10n.connectedPeersCount(connectedPeerCount, peerCount);
  }

  /// "2 peers · 1 of 2 connected" when live status is known, else the peer
  /// count alone. Kept separate from [peerCountText] so the connected count
  /// reads as a clause rather than repeating the total awkwardly.
  String peerSummaryText(BuildContext context) {
    if (!liveStatusAvailable) return peerCountText(context);
    return '${peerCountText(context)} · ${connectedCountText(context)}';
  }
}

String peerTrafficText(int? rx, int? tx) {
  if (rx == null && tx == null) return '—';
  return '↓ ${formatBytes(rx ?? 0)}  ↑ ${formatBytes(tx ?? 0)}';
}

/// Shared read-only notice banner used by the list and detail screens when
/// the login cannot change WireGuard configuration.
class WireGuardReadOnlyBanner extends StatelessWidget {
  const WireGuardReadOnlyBanner({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      container: true,
      child: Container(
        margin: const EdgeInsets.fromLTRB(
          LuciSpacing.md,
          LuciSpacing.sm,
          LuciSpacing.md,
          0,
        ),
        padding: const EdgeInsets.all(LuciSpacing.sm + 4),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.lock_outline, size: 20, color: scheme.onSurfaceVariant),
            const SizedBox(width: LuciSpacing.sm),
            Expanded(
              child: Text(
                l10n.wireGuardReadOnlyHint,
                style: LuciTextStyles.cardSubtitle(context)
                    .copyWith(color: scheme.onSurfaceVariant),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Shown when live kernel status failed but saved configuration is shown.
///
/// The banner carries a short localised sentence; the raw error (if any) is
/// available behind a "Show details" dialog rather than as the banner title.
class WireGuardLiveStatusBanner extends StatelessWidget {
  const WireGuardLiveStatusBanner({
    super.key,
    required this.onRetry,
    this.detail,
  });

  final VoidCallback onRetry;

  /// Localised secondary detail for the "Show details" dialog, if known.
  final String? detail;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final scheme = Theme.of(context).colorScheme;
    final detailText = detail?.trim();
    final hasDetail = detailText != null && detailText.isNotEmpty;
    return Semantics(
      container: true,
      child: Container(
        margin: const EdgeInsets.fromLTRB(
          LuciSpacing.md,
          LuciSpacing.sm,
          LuciSpacing.md,
          0,
        ),
        padding: const EdgeInsets.all(LuciSpacing.sm + 4),
        decoration: BoxDecoration(
          color: scheme.errorContainer.withValues(alpha: 0.5),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.info_outline,
                  size: 20,
                  color: scheme.onErrorContainer,
                ),
                const SizedBox(width: LuciSpacing.sm),
                Expanded(
                  child: Text(
                    l10n.wireGuardStatusUnavailableHint,
                    style: LuciTextStyles.cardSubtitle(context)
                        .copyWith(color: scheme.onErrorContainer),
                  ),
                ),
              ],
            ),
            const SizedBox(height: LuciSpacing.xs),
            Wrap(
              spacing: LuciSpacing.xs,
              runSpacing: LuciSpacing.xs,
              children: [
                AdaptiveButton(
                  onPressed: onRetry,
                  label: l10n.retry,
                  style: AdaptiveButtonStyle.plain,
                  size: AdaptiveButtonSize.small,
                  minSize: const Size(48, 48),
                ),
                if (hasDetail)
                  AdaptiveButton(
                    onPressed: () => _showDetails(context, detailText),
                    label: l10n.technicalDetails,
                    style: AdaptiveButtonStyle.plain,
                    size: AdaptiveButtonSize.small,
                    minSize: const Size(48, 48),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showDetails(BuildContext context, String detail) async {
    final l10n = context.l10n;
    await AdaptiveAlertDialog.show(
      context: context,
      title: l10n.wireGuardLoadFailed,
      message: detail,
      actions: [
        AlertAction(
          title: l10n.close,
          style: AlertActionStyle.cancel,
          onPressed: () {},
        ),
      ],
    );
  }
}
