import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import 'package:luci_mobile/models/router_capabilities.dart';
import 'package:luci_mobile/services/api_service.dart';
import 'package:luci_mobile/services/interfaces/api_service_interface.dart';
import 'package:luci_mobile/state/router_session.dart';

/// The package manager flavour reported by `luci.getFeatures`.
enum PackageManager {
  /// apk-tools 3 (OpenWrt 25.12+): `apk add <package>`.
  apk,

  /// opkg (OpenWrt 24.10 and earlier): `opkg install <package>`.
  opkg;

  /// Command line the user can run over SSH or in LuCI's terminal.
  String commandFor(String package) => switch (this) {
    PackageManager.apk => 'apk add $package',
    PackageManager.opkg => 'opkg install $package',
  };

  /// The absolute binary path a direct manual install would call.
  ///
  /// Not the default in-app route: the `luci-app-package-manager` ACL grants
  /// `file.exec` for `/usr/libexec/package-manager-call`, not for the manager
  /// binaries themselves. Kept for callers that deliberately run the binary
  /// directly (root sessions, tests).
  String get defaultBinaryPath => switch (this) {
    PackageManager.apk => '/usr/bin/apk',
    PackageManager.opkg => '/bin/opkg',
  };

  /// Arguments passed to [defaultBinaryPath] (without the package).
  List<String> get subcommandArgs => switch (this) {
    PackageManager.apk => const ['add'],
    PackageManager.opkg => const ['install'],
  };
}

/// The stock OpenWrt helper LuCI's package-manager ACL grants `file.exec`
/// for. It detects apk vs opkg on the router and returns a JSON envelope in
/// `stdout` (`{code, pkmcmd, stdout, stderr}`).
///
/// Verified on OpenWrt 25.12: `package-manager-call install PACKAGE` wraps
/// the manager call in a lock and reports the real exit code in its JSON
/// output (the ubus call itself succeeds with ubus status 0 even when the
/// package install fails).
const String packageManagerCallPath = '/usr/libexec/package-manager-call';

/// Whether a package name is safe to pass to the package manager.
///
/// One token, no shell metacharacters, no option prefix (starts with a letter
/// or digit), lower-case like real OpenWrt package names. Never shell-joined:
/// the API is called with [PackageInstallCommand.command] and
/// [PackageInstallCommand.args] separately, so even this validation is
/// defence in depth rather than the only guard.
final RegExp packageNamePattern = RegExp(r'^[a-z0-9][a-z0-9._+-]*$');

bool isValidPackageName(String package) => packageNamePattern.hasMatch(package);

/// Thrown when a caller asks to install a package name that fails
/// [isValidPackageName]. Never carries a shell-escaped form, just the rule.
class InvalidPackageNameException implements Exception {
  const InvalidPackageNameException(this.package);

  final String package;

  @override
  String toString() => 'Invalid package name: "$package"';
}

/// The exact `file.exec` invocation for an install.
@immutable
class PackageInstallCommand {
  const PackageInstallCommand({
    required this.command,
    required this.args,
    required this.display,
  });

  /// Absolute binary path, passed as `command` to `systemExec`.
  final String command;

  /// Arguments, passed as `params` to `systemExec` (not shell-joined).
  final List<String> args;

  /// Human-readable command for the copy hint (`apk add <package>` when the
  /// manager is known, otherwise `package-manager-call install <package>`).
  final String display;

  /// Builds the invocation for [package] using [manager].
  ///
  /// [binaryPath] overrides [packageManagerCallPath] for builds where the
  /// helper lives elsewhere (mostly tests). Throws
  /// [InvalidPackageNameException] for an unsafe name.
  ///
  /// The in-app route is always `package-manager-call install PACKAGE`
  /// (`/usr/libexec/package-manager-call` + `install` + `package`), which
  /// is what the stock `luci-app-package-manager` ACL
  /// grants. Direct `/usr/bin/apk` / `/bin/opkg` calls are not ACL-granted on
  /// stock builds; [manager] only selects the display hint and lets the mock
  /// router record what was "installed".
  factory PackageInstallCommand.forPackage(
    String package, {
    required PackageManager manager,
    String? binaryPath,
  }) {
    if (!isValidPackageName(package)) {
      throw InvalidPackageNameException(package);
    }
    final path = binaryPath ?? packageManagerCallPath;
    return PackageInstallCommand(
      command: path,
      args: List.unmodifiable(['install', package]),
      display: manager.commandFor(package),
    );
  }

  /// Builds a command/hint when the router's package manager is unknown
  /// (features missing, loading or failed).
  ///
  /// The helper still works on apk and opkg builds alike, so it can be
  /// offered as a hint; [display] is the generic helper invocation and never
  /// guesses `opkg` for an apk router.
  factory PackageInstallCommand.forUnknownManager(
    String package, {
    String? binaryPath,
  }) {
    if (!isValidPackageName(package)) {
      throw InvalidPackageNameException(package);
    }
    return PackageInstallCommand(
      command: binaryPath ?? packageManagerCallPath,
      args: List.unmodifiable(['install', package]),
      display: '$packageManagerCallPath install $package',
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PackageInstallCommand &&
          other.command == command &&
          listEquals(other.args, args) &&
          other.display == display;

  @override
  int get hashCode => Object.hash(command, Object.hashAll(args), display);

  @override
  String toString() => '$command ${args.join(' ')}';
}

/// What happened when installing a package.
enum PackageInstallOutcomeKind {
  /// The package manager reported success (exit code 0).
  installed,

  /// The package was already installed (`apk`/`opkg` says so with a non-zero
  /// exit on some versions, or the install succeeds as a no-op).
  alreadyInstalled,

  /// This login may not run the package manager (`file.exec` denied / no
  /// permission). The caller should show [PackageInstallResult.command] so
  /// the user can install from LuCI or SSH.
  needsManualInstall,

  /// The router cannot install in-app at all (no usable package manager
  /// feature detected, or `file.exec` is missing). Show the command.
  unsupported,

  /// The package manager ran and failed; [PackageInstallResult.message]
  /// carries its stderr/output.
  failed,

  /// The install did not finish within the client's receive timeout (or the
  /// connection dropped mid-call). The router-side operation may still be
  /// running, so the outcome is unknown: re-probe capabilities before
  /// offering another install rather than claiming a failure.
  uncertain,
}

/// The result of [PackageInstallService.install].
@immutable
class PackageInstallResult {
  const PackageInstallResult({
    required this.kind,
    required this.command,
    this.message,
    this.stdout,
    this.stderr,
    this.exitCode,
    this.managerKnown = true,
  });

  final PackageInstallOutcomeKind kind;

  /// The invocation that was (or would have been) run, including its display
  /// form for the manual-install hint.
  final PackageInstallCommand command;

  /// Diagnostics for the user: stderr for [PackageInstallOutcomeKind.failed],
  /// a short reason for the others.
  final String? message;
  final String? stdout;
  final String? stderr;
  final int? exitCode;

  /// False when the router's package manager was not identified (the generic
  /// helper hint is the fallback). True when [command] names the manager
  /// (`apk add` / `opkg install`).
  final bool managerKnown;

  bool get succeeded =>
      kind == PackageInstallOutcomeKind.installed ||
      kind == PackageInstallOutcomeKind.alreadyInstalled;

  /// True when the user has to run [command] themselves.
  bool get needsManual =>
      kind == PackageInstallOutcomeKind.needsManualInstall ||
      kind == PackageInstallOutcomeKind.unsupported;

  @override
  String toString() =>
      'PackageInstallResult(${kind.name}, ${command.display}'
      '${exitCode == null ? '' : ', exit $exitCode'}'
      '${message == null ? '' : ', $message'})';
}

/// The result of [PackageInstallController.installAndRefresh].
///
/// [result] is null when there was no active session or API service. When
/// [result] succeeded, the controller refreshed capabilities; [refreshFailed]
/// / [refreshError] say whether that re-probe worked, and
/// [packageStillMissing] is true when the refreshed feature state still
/// reports the installed package missing (and [capabilities] is the new
/// snapshot). A caller should then tell the user to restart `rpcd` (or
/// disconnect and reconnect) and retry rather than claiming the feature is
/// ready.
@immutable
class PackageInstallRefreshOutcome {
  const PackageInstallRefreshOutcome({
    required this.result,
    this.capabilities,
    this.refreshFailed = false,
    this.refreshError,
    this.packageStillMissing = false,
  });

  /// The install itself, or null when no session/API was available.
  final PackageInstallResult? result;

  /// Capabilities after the refresh; null when the install failed or the
  /// refresh did not produce a value.
  final RouterCapabilities? capabilities;

  /// True when the post-install capability refresh threw.
  final bool refreshFailed;

  /// The error the refresh threw, when [refreshFailed].
  final Object? refreshError;

  /// True when [result] succeeded and the refreshed capabilities still report
  /// the installed package as missing. The module usually appears only after
  /// rpcd reloads its object list.
  final bool packageStillMissing;
}

/// Detects the router's package manager and runs a single privileged
/// package-manager call through the existing `systemExec` (`file.exec`) path.
///
/// This service is stateless and reusable by every missing-package gate
/// (WireGuard, add-ons). It never shell-interpolates user text: the binary
/// path and each argument are sent separately in `file.exec`'s
/// `command`/`params`.
class PackageInstallService {
  const PackageInstallService(this._api);

  final IApiService _api;

  /// Whether the router reports a package manager at all.
  ///
  /// `luci.getFeatures` reports `apk` (25.12+) or `opkg` (≤24.10). Null when
  /// the router could not answer or the feature map is unknown — callers must
  /// NOT assume opkg: the helper path works for both managers, and a guessed
  /// `opkg install` would be wrong on an apk router.
  static PackageManager? managerFromFeatures(Map<String, dynamic>? features) {
    if (features == null) return null;
    final apk = features['apk'];
    final opkg = features['opkg'];
    if (apk == true || apk == 1) return PackageManager.apk;
    if (opkg == true || opkg == 1) return PackageManager.opkg;
    return null;
  }

  /// Whether this login is likely allowed to run the package manager in-app.
  ///
  /// Best-effort: stock ACLs grant `file.exec` for the package-manager
  /// helper. The caller should still let the user try when the ACL is unknown.
  ///
  /// Uses the same fnmatch-style glob matching as
  /// [RouterCapabilities.allows], so a full-access `{'*': {'*'}}` grant or a
  /// wildcard object covering `file.exec` counts, not only a literal `'file'`
  /// entry. [unprobedFunctions] are `object.function` pairs the fallback ACL
  /// probe could not answer for; an unprobed `file.exec` is treated as allowed
  /// rather than denied.
  static bool likelyAllowed({
    required Map<String, Set<String>>? acl,
    Set<String> unprobedFunctions = const {},
  }) {
    // If the router would not report its ACL, do not block the attempt:
    // the actual call will surface a permission error and the service maps
    // it to a manual-install hint.
    if (acl == null) return true;
    if (unprobedFunctions.contains('file.exec')) return true;
    bool matches(String pattern, String value) =>
        RouterCapabilities.aclPatternMatches(pattern, value);
    for (final entry in acl.entries) {
      if (!matches(entry.key, 'file')) continue;
      if (entry.value.any((fn) => matches(fn, 'exec'))) return true;
    }
    return false;
  }

  /// The display command/hint for [package].
  ///
  /// Known manager -> `apk add <pkg>` / `opkg install <pkg>`; unknown manager
  /// -> the manager-agnostic helper invocation. Never guesses opkg.
  static String displayCommandFor(String package, {PackageManager? manager}) {
    if (!isValidPackageName(package)) return package;
    if (manager != null) return manager.commandFor(package);
    return PackageInstallCommand.forUnknownManager(package).display;
  }

  /// The manager-agnostic ACL helper command for [package]:
  /// `/usr/libexec/package-manager-call install <pkg>`.
  ///
  /// Used for manual-install hints when this login cannot run the package
  /// manager in-app (restricted ACL or unknown manager). Unlike the direct
  /// `apk`/`opkg` commands, the helper works for both managers, is the path
  /// the stock ACL grants `file.exec` for, and needs no root/manager guess.
  /// Returns [package] unchanged when the name is unsafe.
  static String helperCommandFor(String package) {
    if (!isValidPackageName(package)) return package;
    return '$packageManagerCallPath install $package';
  }

  /// How long an install (and its package-list refresh) may take before the
  /// client gives up. The default 15s receive timeout is far too short for
  /// `apk`/`opkg` on a slow router; on a timeout the outcome is reported as
  /// [PackageInstallOutcomeKind.uncertain], never as a definite failure.
  static const Duration installReceiveTimeout = Duration(seconds: 120);

  /// Runs the install for [package].
  ///
  /// [manager] comes from [managerFromFeatures]; when null (features loading,
  /// failed or absent) the call is `unsupported` with the manual hint — never
  /// a guessed opkg call. [binaryPath] overrides the helper path.
  ///
  /// [ubusAcl] is the session's ACL map when known. The same policy as
  /// [canOfferInAppInstall] / [likelyAllowed] applies: when the ACL explicitly
  /// denies `file.exec`, the call is reported `needsManualInstall` without
  /// touching the router (the caller's Install button is already hidden in
  /// that case; direct service callers get the same answer instead of an RPC
  /// round-trip). An unknown (null) ACL still lets the call through, matching
  /// the UI policy. [unprobedFunctions] are `object.function` pairs the
  /// fallback ACL probe could not answer for; an unprobed `file.exec` is
  /// treated as allowed rather than denied.
  ///
  /// Never throws for router-side failures: permission, missing exec and
  /// non-zero exits all come back as a [PackageInstallResult] the UI can act
  /// on. Throws [InvalidPackageNameException] only for an unsafe name.
  Future<PackageInstallResult> install(
    RouterSession session,
    String package, {
    PackageManager? manager,
    Map<String, Set<String>>? ubusAcl,
    Set<String> unprobedFunctions = const {},
    String? binaryPath,
    Duration receiveTimeout = installReceiveTimeout,
  }) async {
    if (manager == null) {
      final hint = PackageInstallCommand.forUnknownManager(
        package,
        binaryPath: binaryPath,
      );
      return PackageInstallResult(
        kind: PackageInstallOutcomeKind.unsupported,
        command: hint,
        managerKnown: false,
        message:
            'Package manager is unknown; run ${hint.display} on the router '
            'or install from LuCI, then restart rpcd.',
      );
    }
    final command = PackageInstallCommand.forPackage(
      package,
      manager: manager,
      binaryPath: binaryPath,
    );
    if (!likelyAllowed(acl: ubusAcl, unprobedFunctions: unprobedFunctions)) {
      return PackageInstallResult(
        kind: PackageInstallOutcomeKind.needsManualInstall,
        command: command,
        message: 'This account is not allowed to run the package manager.',
      );
    }

    // The OpenWrt 24.10/25.12 `package-manager-call` helper dispatches
    // `install` and `update` separately and does not refresh package lists
    // on its own: on an opkg router with empty lists, `install` fails even
    // when the package exists in the feeds. Update first; if that fails,
    // report it and stop rather than trying to install from stale/empty
    // lists.
    final updateDisplay = PackageInstallCommand(
      command: command.command,
      args: const ['update'],
      display: '${manager.commandFor(package).split(' ').first} update',
    );
    final updateFailure = await _runHelper(
      session,
      command: command.command,
      displayCommand: updateDisplay,
      params: const ['update'],
      timeout: receiveTimeout,
      isUpdate: true,
      managerKnown: true,
    );
    // A permission denial on `update` only (an ACL that grants `install` but
    // not `update`) should not block a best-effort install; the install call
    // then reports the denial itself. Any other update failure stops here.
    if (updateFailure != null &&
        updateFailure.kind != PackageInstallOutcomeKind.needsManualInstall) {
      return updateFailure;
    }

    final installResult = await _runHelper(
      session,
      command: command.command,
      displayCommand: command,
      params: command.args,
      timeout: receiveTimeout,
      isUpdate: false,
      managerKnown: true,
    );
    return installResult!;
  }

  /// Runs one `package-manager-call` invocation and classifies the result.
  ///
  /// Returns null for a successful `update` (which produces no install
  /// result), else a [PackageInstallResult]. A receive timeout or dropped
  /// connection mid-call is [PackageInstallOutcomeKind.uncertain]: the
  /// router may still be running the command.
  Future<PackageInstallResult?> _runHelper(
    RouterSession session, {
    required String command,
    required PackageInstallCommand displayCommand,
    required List<String> params,
    required Duration timeout,
    required bool isUpdate,
    required bool managerKnown,
  }) async {
    final display = displayCommand;
    dynamic result;
    try {
      result = await _api.systemExec(
        session.ipAddress,
        session.sysauth,
        session.useHttps,
        command: command,
        params: params,
        receiveTimeout: timeout,
      );
    } on RpcException catch (e) {
      // A dropped connection after the request was sent or an ubus request
      // timeout (status 7, rpcd gives up on the command) leaves the
      // router-side outcome unknown rather than failed.
      if (e.status == 7 || e.status == 5) {
        return PackageInstallResult(
          kind: PackageInstallOutcomeKind.uncertain,
          command: display,
          managerKnown: managerKnown,
          message: e.detail ?? e.toString(),
        );
      }
      return _fromRpcException(display, e, managerKnown: managerKnown);
    } on SocketException catch (e) {
      // The connection was reset/closed mid-call: the router may still be
      // running the command.
      return PackageInstallResult(
        kind: PackageInstallOutcomeKind.uncertain,
        command: display,
        managerKnown: managerKnown,
        message: userFacingApiError(e),
      );
    } on HttpException catch (e) {
      return PackageInstallResult(
        kind: PackageInstallOutcomeKind.uncertain,
        command: display,
        managerKnown: managerKnown,
        message: userFacingApiError(e),
      );
    } catch (e) {
      final info = describeApiError(e);
      final dropped = e is DioException && _isDroppedConnection(e);
      if (dropped) {
        return PackageInstallResult(
          kind: PackageInstallOutcomeKind.uncertain,
          command: display,
          managerKnown: managerKnown,
          message: userFacingApiError(e),
        );
      }
      switch (info.kind) {
        case ApiErrorKind.noPermission:
          return PackageInstallResult(
            kind: PackageInstallOutcomeKind.needsManualInstall,
            command: display,
            managerKnown: managerKnown,
            message: info.detail,
          );
        case ApiErrorKind.missingPackage:
          // `file.exec` itself is unavailable: exec is not installed.
          return PackageInstallResult(
            kind: PackageInstallOutcomeKind.unsupported,
            command: display,
            managerKnown: managerKnown,
            message: info.detail,
          );
        case ApiErrorKind.rpcFailed:
        case ApiErrorKind.other:
          if (_isTimeoutError(e)) {
            return PackageInstallResult(
              kind: PackageInstallOutcomeKind.uncertain,
              command: display,
              managerKnown: managerKnown,
              message: info.detail ?? userFacingApiError(e),
            );
          }
          // `systemExec` throws an Exception for a non-zero exit carrying
          // stderr; parse that rather than reporting a transport failure.
          final text = _extractFailureText(e);
          if (text != null) {
            final classified = _fromOutput(
              display,
              exitCode: 1,
              stdout: null,
              stderr: text,
              managerKnown: managerKnown,
            );
            if (isUpdate) {
              // "already up to date" / "already the newest version" means
              // the lists are current: a successful update.
              if (classified.kind ==
                  PackageInstallOutcomeKind.alreadyInstalled) {
                return null;
              }
              return _updateFailed(
                display,
                exitCode: 1,
                stderr: text,
                managerKnown: managerKnown,
              );
            }
            return classified;
          }
          return PackageInstallResult(
            kind: PackageInstallOutcomeKind.failed,
            command: display,
            managerKnown: managerKnown,
            message: info.detail ?? userFacingApiError(e),
          );
        case ApiErrorKind.sessionRejected:
        case ApiErrorKind.httpStatus:
        case ApiErrorKind.unreachable:
          if (_isTimeoutError(e)) {
            return PackageInstallResult(
              kind: PackageInstallOutcomeKind.uncertain,
              command: display,
              managerKnown: managerKnown,
              message: userFacingApiError(e),
            );
          }
          return PackageInstallResult(
            kind: PackageInstallOutcomeKind.failed,
            command: display,
            managerKnown: managerKnown,
            message: userFacingApiError(e),
          );
      }
    }

    final parsed = _parseExecEnvelope(
      display,
      result,
      managerKnown: managerKnown,
    );
    if (isUpdate) {
      if (parsed.kind == PackageInstallOutcomeKind.installed ||
          parsed.kind == PackageInstallOutcomeKind.alreadyInstalled) {
        return null;
      }
      if (parsed.kind == PackageInstallOutcomeKind.uncertain) return parsed;
      return _updateFailed(
        display,
        exitCode: parsed.exitCode,
        message: parsed.message,
        stdout: parsed.stdout,
        stderr: parsed.stderr,
        managerKnown: managerKnown,
      );
    }
    return parsed;
  }

  /// A connection that went away mid-request (reset, closed, IO error).
  /// Connection *refused* before sending is a definite failure, not this.
  static bool _isDroppedConnection(DioException error) {
    if (error.type != DioExceptionType.unknown) return false;
    final inner = error.error;
    return inner is SocketException ||
        inner is HttpException ||
        inner is OSError;
  }

  static bool _isTimeoutError(Object error) {
    if (error is RpcException) return error.status == 7;
    if (error is DioException) {
      return error.type == DioExceptionType.receiveTimeout ||
          error.type == DioExceptionType.connectionTimeout ||
          error.type == DioExceptionType.sendTimeout;
    }
    final text = error.toString().toLowerCase();
    return text.contains('timed out') || text.contains('timeout');
  }

  PackageInstallResult _updateFailed(
    PackageInstallCommand display, {
    int? exitCode,
    String? message,
    String? stdout,
    String? stderr,
    required bool managerKnown,
  }) {
    return PackageInstallResult(
      kind: PackageInstallOutcomeKind.failed,
      command: display,
      managerKnown: managerKnown,
      exitCode: exitCode,
      stdout: stdout,
      stderr: stderr,
      message:
          message ?? _cleanOutput(stderr) ?? 'Could not update package lists.',
    );
  }

  /// Validates the structured `file.exec` envelope:
  /// `[0, {'code': <exit>, 'stdout': ..., 'stderr': ...}]` (or with a
  /// `pkmcmd` field from `package-manager-call`).
  ///
  /// Only an explicit `code == 0` (or an empty map / legacy plain success
  /// value with known already-installed output) counts as success. Anything
  /// else — a string payload, a missing code, a non-numeric code — is
  /// `failed`, never silently "installed".
  PackageInstallResult _parseExecEnvelope(
    PackageInstallCommand command,
    dynamic result, {
    bool managerKnown = true,
  }) {
    final data = result is List && result.length > 1 ? result[1] : null;

    if (data is Map && data['code'] is num) {
      final code = (data['code'] as num).toInt();
      final rawStdout = data['stdout'];
      final rawStderr = data['stderr'];
      final stdout = rawStdout?.toString();
      final stderr = rawStderr?.toString();

      // `package-manager-call` wraps the manager in a JSON document in
      // stdout, and always exits 0 at the ubus layer.
      final inner = _parseHelperJson(stdout);
      final effectiveCode = inner?.code ?? code;
      final effectiveStdout = inner?.stdout ?? stdout;
      final effectiveStderr = inner?.stderr ?? stderr;
      return _fromOutput(
        command,
        exitCode: effectiveCode,
        stdout: effectiveStdout,
        stderr: effectiveStderr,
        managerKnown: managerKnown,
      );
    }

    // Empty map with no exit info: a real `file.exec` always returns
    // `{code, stdout, stderr}`; accept the empty map only when no failure
    // output is present (some older/mock replies), but never a legacy plain
    // string `[0, 'success']`, which does not carry an exit code.
    if (data is Map && data.isEmpty) {
      return PackageInstallResult(
        kind: PackageInstallOutcomeKind.installed,
        command: command,
        managerKnown: managerKnown,
        exitCode: 0,
      );
    }
    if (data is String) {
      final classified = _fromOutput(
        command,
        exitCode: 1,
        stdout: data,
        managerKnown: managerKnown,
      );
      if (classified.kind == PackageInstallOutcomeKind.alreadyInstalled) {
        return classified;
      }
    }
    return PackageInstallResult(
      kind: PackageInstallOutcomeKind.failed,
      command: command,
      managerKnown: managerKnown,
      message: 'Unexpected package manager response: $result',
    );
  }

  static ({int code, String? stdout, String? stderr})? _parseHelperJson(
    String? stdout,
  ) {
    final text = stdout?.trim();
    if (text == null || !text.startsWith('{')) return null;
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map || decoded['code'] is! num) return null;
      return (
        code: (decoded['code'] as num).toInt(),
        stdout: decoded['stdout']?.toString(),
        stderr: decoded['stderr']?.toString(),
      );
    } catch (_) {
      return null;
    }
  }

  /// Classifies `apk`/`opkg` output that came back with a non-zero exit.
  ///
  /// `apk` exits non-zero with `WARNING: ... already installed` when the
  /// package is present; opkg exits 0 or 255 with "is already installed" /
  /// "already the newest version". Both mean the user's goal is met.
  PackageInstallResult _fromOutput(
    PackageInstallCommand command, {
    int? exitCode,
    String? stdout,
    String? stderr,
    bool managerKnown = true,
  }) {
    final combined = '${stdout ?? ''}\n${stderr ?? ''}'.toLowerCase();
    final already =
        combined.contains('already installed') ||
        combined.contains('already the newest version') ||
        combined.contains('is already up to date');
    if (already) {
      return PackageInstallResult(
        kind: PackageInstallOutcomeKind.alreadyInstalled,
        command: command,
        managerKnown: managerKnown,
        stdout: stdout,
        stderr: stderr,
        exitCode: exitCode,
      );
    }
    final exit = exitCode ?? 0;
    if (exit == 0) {
      return PackageInstallResult(
        kind: PackageInstallOutcomeKind.installed,
        command: command,
        managerKnown: managerKnown,
        stdout: stdout,
        stderr: stderr,
        exitCode: exitCode,
      );
    }
    return PackageInstallResult(
      kind: PackageInstallOutcomeKind.failed,
      command: command,
      managerKnown: managerKnown,
      stdout: stdout,
      stderr: stderr,
      exitCode: exitCode,
      message: _cleanOutput(stderr) ?? _cleanOutput(stdout),
    );
  }

  PackageInstallResult _fromRpcException(
    PackageInstallCommand command,
    RpcException e, {
    bool managerKnown = true,
  }) {
    if (e.isAccessDenied) {
      return PackageInstallResult(
        kind: PackageInstallOutcomeKind.needsManualInstall,
        command: command,
        managerKnown: managerKnown,
        message: 'This account is not allowed to run the package manager.',
      );
    }
    if (e.isNotFound || e.isUnavailable) {
      // `file.exec` object missing (rpcd-mod-file absent) or the binary path
      // not found on this release.
      return PackageInstallResult(
        kind: PackageInstallOutcomeKind.unsupported,
        command: command,
        managerKnown: managerKnown,
        message: e.detail,
      );
    }
    return PackageInstallResult(
      kind: PackageInstallOutcomeKind.failed,
      command: command,
      managerKnown: managerKnown,
      message: e.toString(),
    );
  }

  /// Pulls the stderr text out of the Exception `systemExec` throws for a
  /// non-zero exit (`Exception: file.exec failed: <stderr>`).
  static String? _extractFailureText(Object error) {
    final text = error.toString();
    const marker = 'file.exec failed: ';
    final index = text.indexOf(marker);
    if (index < 0) return null;
    return text
        .substring(index + marker.length)
        .replaceFirst(RegExp(r'^Exception: '), '')
        .trim();
  }

  static String? _cleanOutput(String? text) {
    final trimmed = text?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  }
}
