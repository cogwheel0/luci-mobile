import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:luci_mobile/design/luci_design_system.dart';
import 'package:luci_mobile/l10n/failure_text.dart';
import 'package:luci_mobile/l10n/luci_localizations.dart';
import 'package:luci_mobile/state/wireguard_notifier.dart';
import 'package:luci_mobile/models/wireguard_config.dart';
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
    final nowSeconds = ref.watch(wireGuardNowSecondsProvider)();

    final grouped = PlatformUiCapabilities.isIOS
        ? CupertinoColors.systemGroupedBackground.resolveFrom(context)
        : null;

    return WireGuardPageScaffold(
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
              nowSeconds: nowSeconds,
            );
          },
        ),
      ),
    );
  }

  Widget _detail(
    BuildContext context,
    WireGuardTunnel tunnel, {
    required bool readOnly,
    required bool liveUnavailable,
    required int nowSeconds,
  }) {
    final l10n = context.l10n;
    final notices = <Widget>[
      if (readOnly) const WireGuardReadOnlyBanner(),
      if (liveUnavailable && !tunnel.statusKnown)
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
              for (final field in _serverFields(context, tunnel, nowSeconds))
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
                for (final field in _peerFields(
                  context,
                  peer,
                  tunnel.statusKnown,
                  nowSeconds,
                ))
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
          fields: _serverFields(context, tunnel, nowSeconds),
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
              fields: _peerFields(
                context,
                peer,
                tunnel.statusKnown,
                nowSeconds,
              ),
              trailing: WireGuardStatusPill(
                label: _peerStatusText(
                  context,
                  peer,
                  tunnel.statusKnown,
                  nowSeconds,
                ),
                active:
                    tunnel.statusKnown &&
                    peer.isConnectedAt(nowSeconds) &&
                    !peer.disabled,
              ),
            ),
      ],
    );
  }

  List<_Field> _serverFields(
    BuildContext context,
    WireGuardTunnel tunnel,
    int nowSeconds,
  ) {
    final l10n = context.l10n;
    return [
      (
        label: l10n.statusLabel,
        value: tunnel.statusText(context),
        selectable: false,
      ),
      if (tunnel.effectivePublicKey != null)
        (
          label: l10n.publicKey,
          value: tunnel.effectivePublicKey!,
          selectable: true,
        ),
      if (tunnel.listenPortKnown)
        (
          label: l10n.listenPort,
          value: '${tunnel.effectiveListenPort}',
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
      if (tunnel.displayedFwmark != null && tunnel.displayedFwmark!.isNotEmpty)
        (label: l10n.fwmark, value: tunnel.displayedFwmark!, selectable: true),
      (
        label: l10n.peers,
        value: tunnel.peerSummaryText(context, nowSeconds),
        selectable: false,
      ),
    ];
  }

  static String _peerStatusText(
    BuildContext context,
    WireGuardPeerStatus peer,
    bool tunnelStatusKnown,
    int nowSeconds,
  ) {
    final l10n = context.l10n;
    if (peer.disabled) return l10n.disabled;
    if (!tunnelStatusKnown) return l10n.statusUnavailable;
    return peer.isConnectedAt(nowSeconds) ? l10n.connected : l10n.disconnected;
  }

  List<_Field> _peerFields(
    BuildContext context,
    WireGuardPeerStatus peer,
    bool tunnelStatusKnown,
    int nowSeconds,
  ) {
    final l10n = context.l10n;
    final endpoint = peer.effectiveEndpoint;
    final status = _peerStatusText(
      context,
      peer,
      tunnelStatusKnown,
      nowSeconds,
    );
    return [
      (label: l10n.statusLabel, value: status, selectable: false),
      (label: l10n.publicKey, value: peer.publicKey, selectable: true),
      if (peer.allowedIps.isNotEmpty)
        (
          label: l10n.allowedIps,
          value: peer.allowedIps.join(', '),
          selectable: true,
        ),
      (
        label: l10n.endpoint,
        value: endpoint ?? l10n.none,
        selectable: endpoint != null && endpoint.isNotEmpty,
      ),
      (
        label: l10n.lastHandshake,
        value: tunnelStatusKnown
            ? formatHandshake(context, peer.lastHandshakeTime)
            : l10n.statusUnavailable,
        selectable: false,
      ),
      (
        label: l10n.received,
        value: peer.transferRx == null
            ? l10n.statusUnavailable
            : formatBytes(peer.transferRx!, decimals: 2),
        selectable: false,
      ),
      (
        label: l10n.transmitted,
        value: peer.transferTx == null
            ? l10n.statusUnavailable
            : formatBytes(peer.transferTx!, decimals: 2),
        selectable: false,
      ),
      (
        label: l10n.persistentKeepalive,
        value: formatKeepalive(context, peer.effectivePersistentKeepalive),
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
