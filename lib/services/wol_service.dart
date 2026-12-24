import 'package:luci_mobile/utils/uci_values.dart';
import 'package:luci_mobile/services/api_service.dart';
import 'package:luci_mobile/services/interfaces/api_service_interface.dart';
import 'package:luci_mobile/utils/logger.dart';
import 'package:luci_mobile/state/router_session.dart';

/// Sends a wake-on-LAN packet from the router.
///
/// From the router, not the phone: a magic packet has to reach the target's
/// broadcast domain, and the phone is often on a different one — or asleep.
///
/// `luci-app-wol` changed shape in OpenWrt 25.12. Current builds expose a
/// `luci.wol` RPC object and store targets in the `luci-wol` UCI config.
/// Older builds store the interface in `etherwake` and grant rpcd
/// `file.exec` access to `/usr/bin/etherwake`. Support both so upgrading
/// OpenWrt does not silently disable waking from the app.
class WolService {
  WolService(this._api);

  final IApiService _api;

  static const etherwake = '/usr/bin/etherwake';
  static const wakeonlan = '/usr/bin/wakeonlan';

  /// A MAC the tool will accept: lower case, colon separated.
  static String? normaliseMac(String raw) {
    final cleaned = raw.trim().toLowerCase().replaceAll('-', ':');
    final ok = RegExp(r'^([0-9a-f]{2}:){5}[0-9a-f]{2}$').hasMatch(cleaned);
    return ok ? cleaned : null;
  }

  /// Arguments for waking [mac] with etherwake.
  ///
  /// `-D` makes etherwake print what it sent, which is the only feedback
  /// there is: nothing acknowledges a magic packet.
  static List<String> argsFor(
    String mac, {
    String? device,
    bool broadcast = false,
    String? password,
  }) => [
    '-D',
    if (device != null && device.isNotEmpty) ...['-i', device],
    if (broadcast) '-b',
    if (password != null && password.isNotEmpty) ...['-p', password],
    mac,
  ];

  /// The legacy interface `luci-app-wol` sends on:
  /// `etherwake.setup.interface`.
  ///
  /// Without `-i`, etherwake uses its compiled-in default, `eth0` — which on
  /// a DSA or swconfig router is the switch conduit, not the LAN bridge, so
  /// the frame never reaches a port. Null when the config cannot be read.
  ///
  /// Read once per router and kept: the config does not change between
  /// wakes, and a router without the legacy package has no config to read
  /// at all, which is not worth a failed round trip on every tap.
  ///
  /// Only an answer is kept. A read that failed - a timeout, a session that
  /// had just expired - is forgotten, so the next wake asks again rather
  /// than sending on the wrong interface for the rest of the session.
  Future<String?> configuredInterface(RouterSession session) async {
    final cached = _interfaceByRouter[session.routerId];
    if (cached != null) return cached.value;
    try {
      final values = await uciConfigValues(_api, session, 'etherwake');
      final found = uciSections(values, 'etherwake')
          .map((e) => uciText(e.value['interface']))
          .firstWhere((iface) => iface != null, orElse: () => null);
      _interfaceByRouter[session.routerId] = (value: found);
      return found;
    } on RpcException catch (e) {
      // No config at all is an answer - the legacy package layout is not
      // installed - and is kept; only a failure to ask is forgotten.
      if (e.isNotFound) {
        _interfaceByRouter[session.routerId] = (value: null);
      } else {
        Logger.info('Could not read the etherwake config: $e');
      }
      return null;
    } catch (e) {
      Logger.info('Could not read the etherwake config: $e');
      return null;
    }
  }

  final Map<String, ({String? value})> _interfaceByRouter = {};
  final Map<String, ({bool etherwake, bool wakeonlan})?> _statByRouter = {};

  /// Which wake utilities the current `luci.wol` RPC reports, or null when
  /// that RPC object is not available and the legacy path should be used.
  ///
  /// A definitive unavailable answer is cached. A transient failure is not,
  /// so the next wake can discover the current backend again.
  Future<({bool etherwake, bool wakeonlan})?> _currentStat(
    RouterSession session,
  ) async {
    if (_statByRouter.containsKey(session.routerId)) {
      return _statByRouter[session.routerId];
    }

    try {
      final result = await _api.call(
        session.ipAddress,
        session.sysauth,
        session.useHttps,
        object: 'luci.wol',
        method: 'stat',
      );
      final data = _resultData(result);
      if (data is! Map) return null;

      final stat = (
        etherwake: data['etherwake'] == true,
        wakeonlan: data['wakeonlan'] == true,
      );
      _statByRouter[session.routerId] = stat;
      return stat;
    } on RpcException catch (e) {
      if (e.isUnavailable) {
        _statByRouter[session.routerId] = null;
      } else {
        Logger.info('Could not read luci.wol stat: $e');
      }
      return null;
    } catch (e) {
      Logger.info('Could not read luci.wol stat: $e');
      return null;
    }
  }

  /// The saved current-layout target for [mac], plus the configured default
  /// executable. Reading the config is best-effort: the package depends on
  /// etherwake, and `br-lan` is the useful default for a LAN client even
  /// when no target has been saved in web LuCI.
  Future<({Map<String, dynamic>? target, String? executable})> _currentConfig(
    RouterSession session,
    String mac,
  ) async {
    try {
      final values = await uciConfigValues(_api, session, 'luci-wol');
      Map<String, dynamic>? target;
      for (final section in uciSections(values, 'target')) {
        final targetMac = uciText(section.value['mac']);
        if (targetMac != null && normaliseMac(targetMac) == mac) {
          target = section.value;
          break;
        }
      }

      final defaults = values['defaults'];
      final executable = defaults is Map
          ? uciText(defaults['executable'])
          : null;
      return (target: target, executable: executable);
    } catch (e) {
      Logger.info('Could not read the luci-wol config: $e');
      return (target: null, executable: null);
    }
  }

  Future<bool> _wakeCurrent(
    RouterSession session,
    String mac, {
    required ({bool etherwake, bool wakeonlan}) stat,
    String? device,
  }) async {
    if (!stat.etherwake && !stat.wakeonlan) return false;

    final config = await _currentConfig(session, mac);
    var binary = config.executable;
    if (binary != etherwake && binary != wakeonlan) binary = null;
    if (binary == etherwake && !stat.etherwake) binary = wakeonlan;
    if (binary == wakeonlan && !stat.wakeonlan) binary = etherwake;
    binary ??= stat.etherwake ? etherwake : wakeonlan;

    final target = config.target;
    final args = binary == etherwake
        ? argsFor(
            mac,
            device: device ?? uciText(target?['iface']) ?? 'br-lan',
            // A saved target's explicit setting wins. For a device that
            // has not been saved as a target, broadcast is the reliable
            // default once the sleeping host no longer answers ARP.
            broadcast: target == null || uciBool(target['broadcast']),
            password: uciText(target?['password']),
          )
        : [mac];

    try {
      final result = await _api.call(
        session.ipAddress,
        session.sysauth,
        session.useHttps,
        object: 'luci.wol',
        method: 'exec',
        params: {'name': binary, 'args': args},
      );
      return _execSucceeded(result);
    } on RpcException catch (e, stack) {
      Logger.exception('luci.wol exec was refused', e, stack);
      return false;
    }
  }

  Future<bool> _wakeLegacy(
    RouterSession session,
    String mac, {
    String? device,
  }) async {
    device ??= await configuredInterface(session);

    // `call` throws RpcException for an RPC-level refusal — most often the
    // ACL not granting exec on this path — so catching it here is what makes
    // the documented `false` reachable instead of an exception escaping past
    // it.
    try {
      final result = await _api.call(
        session.ipAddress,
        session.sysauth,
        session.useHttps,
        object: 'file',
        method: 'exec',
        params: {
          'command': etherwake,
          'params': argsFor(mac, device: device),
        },
      );
      return _execSucceeded(result);
    } on RpcException catch (e, stack) {
      Logger.exception('etherwake was refused', e, stack);
      return false;
    }
  }

  static dynamic _resultData(dynamic result) {
    if (result is! List || result.isEmpty || result.first != 0) return null;
    return result.length > 1 ? result[1] : null;
  }

  static bool _execSucceeded(dynamic result) {
    final data = _resultData(result);
    // A reply with no exit status at all means nothing ran that we can
    // vouch for, and this return value is the only signal the user gets -
    // nothing acknowledges a magic packet.
    return data is Map && data['code'] == 0;
  }

  /// Returns false when the router refused or the MAC is unusable.
  ///
  /// [device] overrides the interface from the saved target or legacy
  /// config when the caller knows which LAN segment the device is on.
  Future<bool> wake(RouterSession session, String mac, {String? device}) async {
    final normalised = normaliseMac(mac);
    if (normalised == null) return false;

    final stat = await _currentStat(session);
    if (stat != null) {
      return _wakeCurrent(session, normalised, stat: stat, device: device);
    }
    return _wakeLegacy(session, normalised, device: device);
  }
}
