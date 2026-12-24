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
  /// Read once per session and kept: the config does not change between
  /// wakes, and a router without the legacy package has no config to read
  /// at all, which is not worth a failed round trip on every tap. The cache
  /// is keyed by the session, not just the router, so reconnecting after a
  /// router upgrade or rollback asks again instead of trusting what an
  /// earlier session learned.
  ///
  /// Only an answer is kept. A read that failed - a timeout, a session that
  /// had just expired - is forgotten, so the next wake asks again rather
  /// than sending on the wrong interface for the rest of the session.
  Future<String?> configuredInterface(RouterSession session) async {
    final key = _sessionKey(session);
    final cached = _interfaceBySession[key];
    if (cached != null) return cached.value;
    try {
      final values = await uciConfigValues(_api, session, 'etherwake');
      final found = uciSections(values, 'etherwake')
          .map((e) => uciText(e.value['interface']))
          .firstWhere((iface) => iface != null, orElse: () => null);
      _interfaceBySession[key] = (value: found);
      return found;
    } on RpcException catch (e) {
      // No config at all is an answer - the legacy package layout is not
      // installed - and is kept for this session; only a failure to ask is
      // forgotten.
      if (e.isNotFound) {
        _interfaceBySession[key] = (value: null);
      } else {
        Logger.info('Could not read the etherwake config: $e');
      }
      return null;
    } catch (e) {
      Logger.info('Could not read the etherwake config: $e');
      return null;
    }
  }

  /// What identifies one login session for caching: reconnecting, switching
  /// address or scheme, or re-authenticating all produce a different key,
  /// so nothing learned from an earlier session is trusted after the router
  /// may have changed underneath it.
  static ({
    String routerId,
    String ipAddress,
    String sysauth,
    bool useHttps,
    int token,
  })
  _sessionKey(RouterSession session) => (
    routerId: session.routerId,
    ipAddress: session.ipAddress,
    sysauth: session.sysauth,
    useHttps: session.useHttps,
    token: session.token,
  );

  final Map<
    ({
      String routerId,
      String ipAddress,
      String sysauth,
      bool useHttps,
      int token,
    }),
    ({String? value})
  >
  _interfaceBySession = {};

  /// Which backend a wake should use, from probing `luci.wol stat`.
  ///
  /// Asked on every wake rather than cached - including the "object
  /// absent" answer: utilities and the package itself can be installed or
  /// removed between taps, even within one login session, and a stale
  /// answer would keep overriding the router's current state until the
  /// app restarted or the user re-authenticated. The cost is one extra
  /// RPC per wake on routers without the current backend.
  ///
  /// Three outcomes, because they need different handling:
  /// - [backend] current: `stat` answered; etherwake/wakeonlan say which
  ///   utilities are installed.
  /// - [backend] legacy: the `luci.wol` object does not exist, or the
  ///   probe was denied. Denial has to count as legacy: the LuCI proxy
  ///   checks session permissions before it looks up the requested
  ///   object, and the legacy ACL grants no `luci.wol.stat`, so on an
  ///   older build the probe is denied precisely because the current
  ///   backend is not there. Treating that as unknown would block the
  ///   permitted legacy execution entirely. On a current build the stock
  ///   ACL grants `stat` and `exec` together and does not grant legacy
  ///   `file.exec`, so a denied probe there leads to a legacy attempt
  ///   that is refused and reported as failure - it cannot send without
  ///   the saved target's settings. Only a hand-written ACL granting
  ///   legacy exec while denying `stat` on a current build could blur
  ///   that, and no stock layout does.
  /// - [backend] unknown: the probe failed transiently (timeout,
  ///   malformed reply). That says nothing about which backend the router
  ///   has, so the wake must fail rather than guess. The next tap probes
  ///   again.
  Future<({_WolBackend backend, bool etherwake, bool wakeonlan})> _currentStat(
    RouterSession session,
  ) async {
    try {
      final result = await _api.call(
        session.ipAddress,
        session.sysauth,
        session.useHttps,
        object: 'luci.wol',
        method: 'stat',
      );
      final data = _resultData(result);
      if (data is! Map) {
        Logger.info('luci.wol stat returned no usable answer');
        return (
          backend: _WolBackend.unknown,
          etherwake: false,
          wakeonlan: false,
        );
      }

      return (
        backend: _WolBackend.current,
        etherwake: data['etherwake'] == true,
        wakeonlan: data['wakeonlan'] == true,
      );
    } on RpcException catch (e) {
      if (e.isUnavailable || e.isAccessDenied) {
        return (
          backend: _WolBackend.legacy,
          etherwake: false,
          wakeonlan: false,
        );
      }
      Logger.info('Could not read luci.wol stat: $e');
      return (backend: _WolBackend.unknown, etherwake: false, wakeonlan: false);
    } catch (e) {
      Logger.info('Could not read luci.wol stat: $e');
      return (backend: _WolBackend.unknown, etherwake: false, wakeonlan: false);
    }
  }

  /// The saved current-layout target for [mac], plus the configured default
  /// executable.
  ///
  /// Null when the config could not be read: that is not proof that no
  /// target is saved, and waking with the unsaved-target defaults instead
  /// could send on the wrong interface, broadcast when the saved target
  /// says not to, or omit its SecureOn password - then report success for
  /// a host that never woke. The caller fails the wake instead, and the
  /// next tap re-reads the config.
  ///
  /// A config that does not exist at all is different: no target can be
  /// saved in it, so the defaults are the honest answer and are returned.
  Future<({Map<String, dynamic>? target, String? executable})?> _currentConfig(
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
    } on RpcException catch (e) {
      if (e.isNotFound) return (target: null, executable: null);
      Logger.info('Could not read the luci-wol config: $e');
      return null;
    } catch (e) {
      Logger.info('Could not read the luci-wol config: $e');
      return null;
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
    // An unreadable config fails the wake rather than substituting the
    // unsaved-target defaults for a target that may be saved with its own
    // interface, broadcast setting or SecureOn password.
    if (config == null) return false;
    var binary = config.executable;
    if (binary != etherwake && binary != wakeonlan) binary = null;
    if (binary == etherwake && !stat.etherwake) binary = wakeonlan;
    if (binary == wakeonlan && !stat.wakeonlan) binary = etherwake;
    binary ??= stat.etherwake ? etherwake : wakeonlan;

    final target = config.target;
    // wakeonlan takes only the MAC here: unlike etherwake it has no
    // interface, broadcast or SecureOn password options to convey, so a
    // caller-supplied [device], the saved target's broadcast flag and its
    // password are all dropped on that path. That matches web LuCI, which
    // likewise sends wakeonlan the MAC alone and notes the other options
    // do not apply to it. A target that needs any of them must use
    // etherwake as the configured executable.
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
  /// config when the caller knows which LAN segment the device is on. It
  /// only takes effect on the etherwake paths: when the router's configured
  /// executable is wakeonlan, the MAC is sent alone and [device] - like the
  /// saved broadcast flag and SecureOn password - is not conveyed, matching
  /// web LuCI's handling of that utility.
  Future<bool> wake(RouterSession session, String mac, {String? device}) async {
    final normalised = normaliseMac(mac);
    if (normalised == null) return false;

    final stat = await _currentStat(session);
    return switch (stat.backend) {
      _WolBackend.current => _wakeCurrent(
        session,
        normalised,
        stat: (etherwake: stat.etherwake, wakeonlan: stat.wakeonlan),
        device: device,
      ),
      _WolBackend.legacy => _wakeLegacy(session, normalised, device: device),
      // The probe could not tell which backend this router has. Failing
      // is honest; guessing legacy could send without the saved target's
      // settings or report a refusal as the whole story.
      _WolBackend.unknown => false,
    };
  }
}

/// Which Wake-on-LAN backend a router has, as far as one probe could tell.
enum _WolBackend { current, legacy, unknown }
