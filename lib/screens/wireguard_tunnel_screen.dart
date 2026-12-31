import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:luci_mobile/design/luci_design_system.dart';
import 'package:luci_mobile/l10n/failure_text.dart';
import 'package:luci_mobile/l10n/luci_localizations.dart';
import 'package:luci_mobile/state/wireguard_notifier.dart';
import 'package:luci_mobile/state/wireguard_ui.dart';
import 'package:luci_mobile/utils/format_bytes.dart';
import 'package:luci_mobile/widgets/luci_app_bar.dart';
import 'package:luci_mobile/widgets/luci_loading_states.dart';
import 'package:luci_mobile/widgets/platform_ui/platform_ui.dart';
import 'package:luci_mobile/widgets/platform_ui/vocabulary.dart';
import 'package:luci_mobile/widgets/wireguard_widgets.dart';

/// One resolved detail field: its label, display value, and whether the
/// value should be selectable/copyable (keys and addresses).
typedef _Field = ({String label, String value, bool selectable});

/// Read-only detail for one WireGuard tunnel: server settings and every peer
/// with its configured and live fields.
class WireGuardTunnelScreen extends ConsumerStatefulWidget {
  const WireGuardTunnelScreen({super.key, required this.tunnelName});

  final String tunnelName;

  @override
  ConsumerState<WireGuardTunnelScreen> createState() =>
      _WireGuardTunnelScreenState();
}

class _WireGuardTunnelScreenState extends ConsumerState<WireGuardTunnelScreen> {
  Future<void> _refresh() async {
    invalidateWireGuard(ref);
    try {
      await ref.read(wireguardTunnelsProvider.future);
    } catch (_) {
      // Rendered by the provider's AsyncValue; a refresh gesture should
      // finish without an unhandled future error.
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final manage = ref.watch(wireGuardManageProvider);
    final async = ref.watch(wireGuardTunnelProvider(widget.tunnelName));
    final overview = ref.watch(wireGuardOverviewProvider).value;

    final grouped = PlatformUiCapabilities.isIOS
        ? CupertinoColors.systemGroupedBackground.resolveFrom(context)
        : null;

    return AdaptiveLuciScaffold(
      backgroundColor: grouped,
      appBar: LuciAppBar(
        title: widget.tunnelName,
        showBack: true,
        backgroundColor: grouped?.withValues(alpha: 0.94),
      ),
      body: AdaptiveRefreshIndicator(
        onRefresh: _refresh,
        child: async.when(
          loading: () => ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.all(LuciSpacing.md),
            children: const [LuciCardSkeleton(contentLines: 6)],
          ),
          error: (error, _) => LuciMessageState(
            icon: Icons.error_outline,
            title: l10n.wireGuardLoadFailed,
            message: apiErrorText(context, error),
            action: l10n.retry,
            onAction: () => invalidateWireGuard(ref),
          ),
          data: (tunnel) {
            if (tunnel == null) {
              return LuciMessageState(
                icon: Icons.vpn_lock_outlined,
                title: l10n.wireGuardTunnelNotFound(widget.tunnelName),
                message: l10n.wireGuardNoTunnels,
                action: l10n.retry,
                onAction: () => invalidateWireGuard(ref),
              );
            }
            return _detail(
              context,
              tunnel,
              readOnly: !manage.available,
              liveUnavailable: overview?.liveStatusUnavailable ?? false,
            );
          },
        ),
      ),
    );
  }

  Widget _detail(
    BuildContext context,
    WireGuardTunnelView tunnel, {
    required bool readOnly,
    required bool liveUnavailable,
  }) {
    final l10n = context.l10n;
    final notices = <Widget>[
      if (readOnly) const WireGuardReadOnlyBanner(),
      if (liveUnavailable && !tunnel.liveStatusAvailable)
        Padding(
          padding: const EdgeInsets.fromLTRB(
            LuciSpacing.md,
            LuciSpacing.sm,
            LuciSpacing.md,
            0,
          ),
          child: Text(
            l10n.wireGuardStatusUnavailableHint,
            style: LuciTextStyles.cardSubtitle(context),
          ),
        ),
    ];
    if (PlatformUiCapabilities.isIOS) {
      return ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.only(
          top: LuciSpacing.sm,
          bottom: LuciSpacing.xl,
        ),
        children: [
          ...notices,
          AdaptiveFormSection(
            header: l10n.wireGuardServer,
            children: [
              for (final field in _serverFields(context, tunnel))
                AdaptiveFormValueRow(
                  label: field.label,
                  value: field.value,
                  selectable: field.selectable,
                ),
            ],
          ),
          for (final peer in tunnel.peers)
            AdaptiveFormSection(
              header: peer.displayName,
              children: [
                for (final field in _peerFields(context, peer))
                  AdaptiveFormValueRow(
                    label: field.label,
                    value: field.value,
                    selectable: field.selectable,
                  ),
              ],
            ),
          if (tunnel.peers.isEmpty)
            Padding(
              padding: const EdgeInsets.all(LuciSpacing.md),
              child: Text(
                l10n.wireGuardNoPeers,
                style: LuciTextStyles.cardSubtitle(context),
              ),
            ),
        ],
      );
    }
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.only(bottom: LuciSpacing.xl),
      children: [
        ...notices,
        _androidCard(
          context,
          header: l10n.wireGuardServer,
          fields: _serverFields(context, tunnel),
        ),
        if (tunnel.peers.isEmpty)
          Padding(
            padding: const EdgeInsets.all(LuciSpacing.md),
            child: Text(
              l10n.wireGuardNoPeers,
              style: LuciTextStyles.cardSubtitle(context),
            ),
          )
        else
          for (final peer in tunnel.peers)
            _androidCard(
              context,
              header: peer.displayName,
              fields: _peerFields(context, peer),
              trailing: WireGuardStatusPill(
                label: _peerStatusText(context, peer),
                active: peer.connected && !peer.disabled,
              ),
            ),
      ],
    );
  }

  List<_Field> _serverFields(BuildContext context, WireGuardTunnelView tunnel) {
    final l10n = context.l10n;
    return [
      (
        label: l10n.statusLabel,
        value: tunnel.statusText(context),
        selectable: false,
      ),
      if (tunnel.publicKey != null)
        (label: l10n.publicKey, value: tunnel.publicKey!, selectable: true),
      if (tunnel.listenPort != null)
        (
          label: l10n.listenPort,
          value: '${tunnel.listenPort}',
          selectable: false,
        ),
      if (tunnel.addresses.isNotEmpty)
        (
          label: l10n.addresses,
          value: tunnel.addresses.join(', '),
          selectable: true,
        ),
      if (tunnel.mtu != null)
        (label: l10n.mtu, value: '${tunnel.mtu}', selectable: false),
      if (tunnel.fwmark != null && tunnel.fwmark!.isNotEmpty)
        (label: l10n.fwmark, value: tunnel.fwmark!, selectable: true),
      (
        label: l10n.peers,
        value: tunnel.peerSummaryText(context),
        selectable: false,
      ),
    ];
  }

  static String _peerStatusText(BuildContext context, WireGuardPeerView peer) {
    final l10n = context.l10n;
    if (peer.disabled) return l10n.disabled;
    if (!peer.statusKnown) return l10n.statusUnavailable;
    return peer.connected ? l10n.connected : l10n.disconnected;
  }

  List<_Field> _peerFields(BuildContext context, WireGuardPeerView peer) {
    final l10n = context.l10n;
    return [
      (
        label: l10n.statusLabel,
        value: _peerStatusText(context, peer),
        selectable: false,
      ),
      (label: l10n.publicKey, value: peer.publicKey, selectable: true),
      if (peer.allowedIps.isNotEmpty)
        (
          label: l10n.allowedIps,
          value: peer.allowedIps.join(', '),
          selectable: true,
        ),
      (
        label: l10n.endpoint,
        value: peer.endpoint ?? l10n.none,
        selectable: peer.endpoint != null && peer.endpoint!.isNotEmpty,
      ),
      (
        label: l10n.lastHandshake,
        value: peer.statusKnown
            ? formatHandshake(context, peer.lastHandshake)
            : l10n.statusUnavailable,
        selectable: false,
      ),
      (
        label: l10n.received,
        value: peer.rxBytes == null
            ? l10n.statusUnavailable
            : formatBytes(peer.rxBytes!, decimals: 2),
        selectable: false,
      ),
      (
        label: l10n.transmitted,
        value: peer.txBytes == null
            ? l10n.statusUnavailable
            : formatBytes(peer.txBytes!, decimals: 2),
        selectable: false,
      ),
      (
        label: l10n.persistentKeepalive,
        value: formatKeepalive(context, peer.persistentKeepalive),
        selectable: false,
      ),
    ];
  }

  Widget _androidCard(
    BuildContext context, {
    required String header,
    required List<_Field> fields,
    Widget? trailing,
  }) {
    return AdaptiveCard(
      margin: const EdgeInsets.fromLTRB(
        LuciSpacing.md,
        LuciSpacing.sm,
        LuciSpacing.md,
        LuciSpacing.xs,
      ),
      child: Padding(
        padding: const EdgeInsets.all(LuciSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(header, style: LuciTextStyles.cardTitle(context)),
                ),
                ?trailing,
              ],
            ),
            const SizedBox(height: LuciSpacing.sm),
            for (final field in fields)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: WireGuardCopyRow(
                  label: field.label,
                  value: field.value,
                  copyLabel: field.label,
                  monospace: field.selectable,
                  copyable: field.selectable,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
