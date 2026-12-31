import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:dio/dio.dart';
import 'package:luci_mobile/services/interfaces/api_service_interface.dart';
import 'package:luci_mobile/models/service_status.dart';
import 'package:luci_mobile/models/station_info.dart';
import 'package:luci_mobile/models/wireguard_config.dart';

import '../utils/http_client_manager.dart';
import '../utils/logger.dart';

class LoginResult {
  final String? token;
  final bool actualUseHttps;

  LoginResult({required this.token, required this.actualUseHttps});
}

class RpcException implements Exception {
  final int? status;
  final String object;
  final String method;
  final String? detail;

  const RpcException({
    required this.object,
    required this.method,
    this.status,
    this.detail,
  });

  /// True when the router has no such object, method or config: ubus
  /// status 4. The message text is not consulted - "not found" appears in
  /// too many unrelated errors to be an answer.
  bool get isNotFound => status == 4;

  /// The `object.method` this failure is about.
  String get call => '$object.$method';

  /// True when the router has no such object or method at all (ubus status
  /// 3 = method not found, 4 = object not found): the module that would
  /// provide it is not installed.
  ///
  /// Status 8 ("not supported") and text-only "not found"/"not supported"
  /// matches are deliberately NOT missing-package signals: ubus 8 means the
  /// router answered and refused to support the operation, and free text
  /// appears in unrelated errors (`Command failed: Not found` on a bad
  /// path). Treating those as a missing package would offer an install for a
  /// module that is present.
  bool get isUnavailable => status == 3 || status == 4;

  /// True when the router explicitly has no such object/method:
  /// exactly ubus 3 or 4. Used by capability probing to distinguish a
  /// missing package from status 8 / text-only failures, which are
  /// `probeFailed` instead.
  bool get isMissingModule => status == 3 || status == 4;

  /// The package that would provide this call, when it is one the app knows
  /// how to name. Null when the failure is not a missing module, or when
  /// the module has no obvious package.
  String? get requiredPackage {
    if (!isUnavailable) return null;
    return switch (object) {
      'luci-rpc' => 'rpcd-mod-luci',
      'iwinfo' => 'rpcd-mod-iwinfo',
      'luci.wireguard' => wireGuardLuCiPackage,
      _ => null,
    };
  }

  /// True when the router refused the call for lack of permission.
  ///
  /// rpcd reports this as ubus status 6, but LuCI's `/admin/ubus` proxy turns
  /// a dead session into a JSON-RPC error whose only trace is the message
  /// text, so both shapes have to count.
  bool get isAccessDenied =>
      status == 6 || detail?.toLowerCase().contains('access denied') == true;

  /// For logs. What the *user* is told goes through `apiErrorText`, which
  /// says the same things in their language.
  @override
  String toString() {
    final package = requiredPackage;
    if (package != null) {
      return '$call is unavailable. Install $package, restart rpcd, then '
          'reconnect.';
    }
    if (isAccessDenied) {
      return 'This account does not have permission for $call. Sign in with '
          'an administrator account or grant the required RPC access.';
    }

    return 'Router RPC call $call failed: '
        '${detail ?? ubusStatusText(status) ?? 'unknown error'}.';
  }

  /// What `ubus` itself says for [status] (libubus `ubus_strerror`), with
  /// the number, so a screenshot of the error says which failure it was.
  ///
  /// Not translated on purpose: these are the router's words, the same ones
  /// `ubus call` prints on the router's console.
  static String? ubusStatusText(int? status) {
    final text = switch (status) {
      1 => 'Invalid command',
      2 => 'Invalid argument',
      3 => 'Method not found',
      4 => 'Not found',
      5 => 'No response',
      6 => 'Permission denied',
      7 => 'Request timed out',
      8 => 'Operation not supported',
      9 => 'Unknown error',
      10 => 'Connection failed',
      11 => 'Out of memory',
      12 => 'Parsing message data failed',
      13 => 'System error',
      _ => null,
    };
    if (text == null) return status == null ? null : 'ubus status $status';
    return '$text (ubus status $status)';
  }
}

/// Validates the ubus `[status, data]` envelope while preserving it for
/// existing callers.
dynamic validateRpcResult(
  dynamic result, {
  required String object,
  required String method,
}) {
  if (result is! List ||
      result.isEmpty ||
      result.length > 2 ||
      result.first is! int) {
    throw RpcException(
      object: object,
      method: method,
      detail: 'invalid response',
    );
  }

  final status = result.first as int;
  if (status != 0) {
    throw RpcException(
      object: object,
      method: method,
      status: status,
      detail: result.length > 1 ? result[1]?.toString() : null,
    );
  }
  return result;
}

bool? rpcAccessAllowed(dynamic result) {
  if (result is List &&
      result.length == 2 &&
      result[0] is int &&
      result[0] == 0) {
    final data = result[1];
    if (data is Map && data['access'] is bool) return data['access'] as bool;
  }
  return null;
}

/// True when [error] says the router could not be reached at all, as opposed
/// to reaching it and being refused. Only the former is evidence for the
/// activity feed that the router went away.
bool isRouterUnreachable(Object error) {
  if (error is SocketException || error is TimeoutException) return true;
  if (error is! DioException) return false;
  return switch (error.type) {
    DioExceptionType.connectionError ||
    DioExceptionType.connectionTimeout ||
    DioExceptionType.sendTimeout ||
    DioExceptionType.receiveTimeout => true,
    // A certificate the router did present, a cancelled request, or a body
    // that would not parse all mean it answered.
    DioExceptionType.badCertificate ||
    DioExceptionType.badResponse ||
    DioExceptionType.transformTimeout ||
    DioExceptionType.cancel => false,
    // Dio wraps a dropped connection - reset, refused, closed mid-header
    // while the router reboots - as `unknown` with the IO error inside.
    DioExceptionType.unknown =>
      error.error is SocketException ||
          error.error is HttpException ||
          error.error is OSError,
  };
}

/// What went wrong with a router call, in terms a user can act on.
enum ApiErrorKind {
  /// The router rejected the session; reconnecting is the next step.
  sessionRejected,

  /// This account may not make the call.
  noPermission,

  /// The module that provides the call is not installed.
  missingPackage,

  /// The router answered, with an HTTP status that is not a session
  /// problem.
  httpStatus,

  /// The router could not be reached at all.
  unreachable,

  /// The router refused the call and said why, in its own words.
  rpcFailed,

  /// Anything else; [ApiErrorInfo.detail] is all there is to say.
  other,
}

/// A router failure, classified so the message can be translated.
///
/// The classification is here, with the wire protocol it describes; the
/// wording lives with the other user-facing strings.
@immutable
class ApiErrorInfo {
  const ApiErrorInfo(
    this.kind, {
    this.call,
    this.package,
    this.status,
    this.detail,
  });

  final ApiErrorKind kind;

  /// The `object.method` that failed, when the failure names one.
  final String? call;

  /// What to install, for [ApiErrorKind.missingPackage].
  final String? package;

  /// The HTTP status, for [ApiErrorKind.httpStatus].
  final int? status;

  /// The router's own words, which cannot be translated.
  final String? detail;
}

/// The request option that carries the `object.method` a ubus request
/// was for, so a failure at the HTTP level can still name it.
const rpcCallExtra = 'luciRpcCall';

/// The `object.method` [error]'s request was for, if it was a ubus call.
String? rpcCallOf(DioException error) {
  final call = error.requestOptions.extra[rpcCallExtra];
  return call is String && call.isNotEmpty ? call : null;
}

/// Classifies [error] without putting it into words.
ApiErrorInfo describeApiError(Object error) {
  if (error is RpcException) {
    final package = error.requiredPackage;
    if (package != null) {
      return ApiErrorInfo(
        ApiErrorKind.missingPackage,
        call: error.call,
        package: package,
      );
    }
    if (error.isAccessDenied) {
      return ApiErrorInfo(ApiErrorKind.noPermission, call: error.call);
    }
    return ApiErrorInfo(
      ApiErrorKind.rpcFailed,
      call: error.call,
      // A bare status is all LuCI's proxy passes on for most failures;
      // without it "the router refused file.exec" cannot be told apart
      // between a missing binary and a timeout.
      detail: (error.detail?.isNotEmpty ?? false)
          ? error.detail
          : RpcException.ubusStatusText(error.status),
    );
  }
  if (error is DioException) {
    final status = error.response?.statusCode;
    if (status == 401 || status == 403) {
      return const ApiErrorInfo(ApiErrorKind.sessionRejected);
    }
    if (status != null) {
      return ApiErrorInfo(
        ApiErrorKind.httpStatus,
        status: status,
        call: rpcCallOf(error),
      );
    }
    return const ApiErrorInfo(ApiErrorKind.unreachable);
  }
  if (isRouterUnreachable(error)) {
    return const ApiErrorInfo(ApiErrorKind.unreachable);
  }
  return ApiErrorInfo(
    ApiErrorKind.other,
    detail: error.toString().replaceFirst('Exception: ', ''),
  );
}

/// The English form, for logs and for the places that have no
/// `BuildContext`. Screens use `apiErrorText` instead.
String userFacingApiError(Object error) {
  if (error is RpcException) return error.toString();
  if (error is DioException) {
    final status = error.response?.statusCode;
    if (status == 401 || status == 403) {
      return 'The router rejected this session. Reconnect and check the '
          'account\'s RPC permissions.';
    }
    if (status != null) {
      final call = rpcCallOf(error);
      return call == null
          ? 'The router returned HTTP $status.'
          : 'The router returned HTTP $status for $call.';
    }
    return 'Could not connect to the router. Check its address and your '
        'network connection, then try again.';
  }
  return error.toString().replaceFirst('Exception: ', '');
}

Uri _buildUrl(String ipAddress, bool useHttps, String path) {
  final scheme = useHttps ? 'https' : 'http';
  // Handle cases where ipAddress might already include a scheme
  String host = ipAddress;
  if (host.startsWith('http://') || host.startsWith('https://')) {
    return Uri.parse('$host$path');
  }
  // Bracket bare IPv6 literals (2+ colons) - string interpolation into
  // Uri.parse produces an invalid authority otherwise.
  if (!host.startsWith('[') && ':'.allMatches(host).length > 1) {
    host = '[$host]';
  }
  return Uri.parse('$scheme://$host$path');
}

/// Matches the LuCI session cookie (`sysauth`, or `sysauth_https` on some
/// HTTPS setups) and captures its value up to the first `;`, `,` or
/// whitespace so tokens containing `=` survive.
final RegExp _sysauthCookiePattern = RegExp(r'\bsysauth\w*=([^;,\s]+)');

String? _extractSysauthToken(Headers headers) {
  for (final header in headers['set-cookie'] ?? const <String>[]) {
    final match = _sysauthCookiePattern.firstMatch(header);
    if (match != null) return match.group(1);
  }
  return null;
}

class RealApiService implements IApiService {
  final HttpClientManager _httpClientManager = HttpClientManager();

  List<dynamic> _requireRpcSuccess(dynamic result, String operation) {
    if (result is List && result.isNotEmpty && result[0] == 0) return result;
    final detail = result is List && result.length > 1 ? result[1] : result;
    throw Exception('$operation failed: $detail');
  }

  Dio _createHttpClient(
    bool useHttps,
    String hostWithPort, {
    BuildContext? context,
  }) {
    return _httpClientManager.getClient(
      hostWithPort,
      useHttps,
      context: context,
    );
  }

  @override
  Future<String> login(
    String ipAddress,
    String username,
    String password,
    bool useHttps, {
    BuildContext? context,
  }) async {
    final result = await loginWithProtocolDetection(
      ipAddress,
      username,
      password,
      useHttps,
      context: context,
    );
    if (result.token == null) {
      throw Exception('Login failed');
    }
    return result.token!;
  }

  /// Login with automatic HTTPS redirect detection
  /// Returns both the auth token and the actual protocol used
  Future<LoginResult> loginWithProtocolDetection(
    String ipAddress,
    String username,
    String password,
    bool initialUseHttps, {
    BuildContext? context,
  }) async {
    // First try with the initial protocol
    var result = await _login(
      ipAddress,
      username,
      password,
      initialUseHttps,
      context: context,
      checkRedirect: true,
    );

    // Check if we got a redirect marker
    if (result != null && result.startsWith('HTTPS_REDIRECT:')) {
      final token = result.substring('HTTPS_REDIRECT:'.length);
      Logger.info('Login successful via HTTP to HTTPS redirect');
      return LoginResult(token: token, actualUseHttps: true);
    }

    if (result != null) {
      return LoginResult(token: result, actualUseHttps: initialUseHttps);
    }

    // If login failed and we were using HTTP, try HTTPS in case of redirect
    if (!initialUseHttps) {
      Logger.info('HTTP login failed or redirected, attempting HTTPS');
      final safeContext = context?.mounted == true ? context : null;
      result = await _login(
        ipAddress,
        username,
        password,
        true, // Try with HTTPS
        context: safeContext, // ignore: use_build_context_synchronously
        checkRedirect: false,
      );

      if (result != null) {
        Logger.info('Login successful with HTTPS after redirect detection');
        return LoginResult(token: result, actualUseHttps: true);
      }
    }

    return LoginResult(token: null, actualUseHttps: initialUseHttps);
  }

  /// POSTs the login form. Returns the raw response so callers can inspect
  /// redirect targets; any status accepted by [Options.validateStatus]
  /// (2xx-3xx) may carry the session cookie.
  Future<Response<dynamic>> _sendLogin(Dio client, Uri uri, String params) {
    return client.post(
      uri.toString(),
      data: params,
      options: Options(
        contentType: Headers.formUrlEncodedContentType,
        followRedirects: true,
        validateStatus: (code) => code != null && code >= 200 && code < 400,
      ),
    );
  }

  /// POSTs the login form and extracts the session token from the
  /// `sysauth` cookie, if present.
  Future<String?> _postLogin(Dio client, Uri uri, String params) async {
    final response = await _sendLogin(client, uri, params);
    return _extractSysauthToken(response.headers);
  }

  Future<String?> _login(
    String ipAddress,
    String username,
    String password,
    bool useHttps, {
    BuildContext? context,
    bool checkRedirect = false,
  }) async {
    final client = _createHttpClient(useHttps, ipAddress, context: context);
    final uri = _buildUrl(ipAddress, useHttps, '/cgi-bin/luci/');
    final params =
        'luci_username=${Uri.encodeComponent(username)}&luci_password=${Uri.encodeComponent(password)}';

    try {
      // Normal POST request - Dio will follow redirects by default
      final response = await _sendLogin(client, uri, params);

      // Check if we were redirected to HTTPS (only relevant for initial HTTP attempts)
      if (checkRedirect && !useHttps) {
        final finalUrl = response.realUri;
        if (finalUrl.scheme == 'https') {
          Logger.info('Detected HTTP to HTTPS redirect: $uri -> $finalUrl');
          // If we got a successful login after redirect, extract the token.
          // Any status accepted by _sendLogin may carry the session cookie
          // (e.g. 301/303/307 when Dio stops following redirects).
          final token = _extractSysauthToken(response.headers);
          if (token != null) {
            // Signal that HTTPS should be used by returning a special marker
            // We'll handle this in loginWithProtocolDetection
            return 'HTTPS_REDIRECT:$token';
          }
          // No token found, trigger HTTPS retry
          return null;
        }
      }

      return _extractSysauthToken(response.headers);
    } on DioException catch (e, stack) {
      Logger.exception('Login failed', e, stack);

      final isCertError =
          e.error is HandshakeException ||
          e.message?.contains('CERTIFICATE_VERIFY_FAILED') == true;

      if (!useHttps && checkRedirect && isCertError) {
        Logger.info(
          'Detected HTTPS certificate issue during redirect; retrying with HTTPS',
        );
        final retryContext = context != null && context.mounted
            ? context
            : null;
        try {
          return await _login(
            ipAddress,
            username,
            password,
            true,
            context: retryContext, // ignore: use_build_context_synchronously
            checkRedirect: false,
          );
        } on DioException catch (httpsError, httpsStack) {
          Logger.exception(
            'HTTPS retry after redirect failed',
            httpsError,
            httpsStack,
          );
        }
      }

      if (useHttps && context != null && context.mounted && isCertError) {
        // Try to prompt for certificate acceptance
        final accepted = await _httpClientManager
            .promptForCertificateAcceptance(
              context: context,
              hostWithPort: ipAddress,
              useHttps: useHttps,
            );

        if (accepted && context.mounted) {
          // Create a new client and retry the login
          final retryClient = _createHttpClient(
            useHttps,
            ipAddress,
            context: context,
          );
          try {
            return await _postLogin(retryClient, uri, params);
          } on DioException catch (retryError, retryStack) {
            Logger.exception('Login retry failed', retryError, retryStack);
          }
        }
      }

      if (isCertError) {
        return null;
      }

      rethrow;
    }
  }

  @override
  Future<dynamic> call(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String object,
    required String method,
    Map<String, dynamic>? params,
    BuildContext? context,
    // Not on IApiService: for reads that may give up early, such as the
    // client list's optional presence reads. Dio aborts the request at the
    // deadline, so nothing is left running into the next one.
    Duration? receiveTimeout,
  }) async {
    return await callWithContext(
      ipAddress,
      sysauth,
      useHttps,
      object: object,
      method: method,
      params: params,
      context: context,
      receiveTimeout: receiveTimeout,
    );
  }

  // Simplified call method for reviewer mode
  @override
  Future<dynamic> callSimple(
    String object,
    String method,
    Map<String, dynamic> params,
  ) async {
    // Use default values for ipAddress, sysauth, and useHttps
    // This is primarily for mock/testing scenarios
    return await call(
      'localhost', // Default IP address
      '', // Default sysauth (empty for mock scenarios)
      false, // Default to HTTP
      object: object,
      method: method,
      params: params,
    );
  }

  Future<dynamic> callWithContext(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String object,
    required String method,
    Map<String, dynamic>? params,
    BuildContext? context,
    Duration? receiveTimeout,
  }) {
    return _callWithTransport(
      ipAddress,
      sysauth,
      useHttps,
      object: object,
      method: method,
      params: params,
      context: context,
      receiveTimeout: receiveTimeout,
    );
  }

  Future<dynamic> _callWithTransport(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String object,
    required String method,
    Map<String, dynamic>? params,
    BuildContext? context,
    Duration? receiveTimeout,
    CancelToken? cancelToken,
  }) async {
    final url = _buildUrl(ipAddress, useHttps, '/cgi-bin/luci/admin/ubus');
    final client = _createHttpClient(useHttps, ipAddress, context: context);

    final rpcPayload = {
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'call',
      'params': [sysauth, object, method, params ?? {}],
    };

    try {
      final response = await client.post(
        url.toString(),
        data: jsonEncode(rpcPayload),
        cancelToken: cancelToken,
        options: Options(
          headers: {'Content-Type': 'application/json'},
          receiveTimeout: receiveTimeout,
          // Carried on the request so an HTTP failure can say which call
          // it was: "the router returned HTTP 500" alone gives a bug
          // report nothing to go on (#89).
          extra: {rpcCallExtra: '$object.$method'},
        ),
      );

      if (response.statusCode == 200) {
        final decoded = response.data is String
            ? jsonDecode(response.data as String)
            : response.data;
        if (decoded is! Map) {
          throw RpcException(
            object: object,
            method: method,
            detail: 'invalid response',
          );
        }
        if (decoded['error'] != null) {
          final error = decoded['error'];
          throw RpcException(
            object: object,
            method: method,
            detail: error is Map ? error['message']?.toString() : '$error',
          );
        }
        return validateRpcResult(
          decoded['result'],
          object: object,
          method: method,
        );
      } else {
        throw Exception(
          'Failed to call $object.$method: HTTP ${response.statusCode}',
        );
      }
    } on DioException catch (e, stack) {
      // Never let an error log carry the request body: `uci.set`/`uci.add`
      // payloads contain WireGuard private/preshared keys. Log a copy whose
      // request data is redacted, then rethrow the original for callers.
      Logger.exception(
        'API call to $object.$method failed',
        redactDioException(e),
        stack,
      );
      rethrow;
    }
  }

  /// Convenience for logging sites that catch `Object`: returns the redacted
  /// copy when [error] is a [DioException], otherwise [error] unchanged.
  static Object redactDioExceptionIfDio(Object error) =>
      error is DioException ? redactDioException(error) : error;

  /// Returns a copy of [error] safe to log, with [RequestOptions.data]
  /// scrubbed of private/preshared key material.
  ///
  /// The DioException's `requestOptions.data` is the JSON string of the
  /// JSON-RPC payload, so the keys live inside a serialized string rather
  /// than a map. Both shapes are handled: a map is deep-copied with secret
  /// values replaced, and a string is JSON-decoded, scrubbed and re-encoded;
  /// if it cannot be decoded, the whole body is replaced with a placeholder
  /// rather than risking leaking it.
  static DioException redactDioException(DioException error) {
    final options = error.requestOptions;
    final sanitized = sanitizeRequestData(options.data);
    final copyOptions = options.copyWith(data: sanitized);
    return DioException(
      requestOptions: copyOptions,
      response: error.response == null
          ? null
          : Response<dynamic>(
              requestOptions: copyOptions,
              data: error.response!.data,
              headers: error.response!.headers,
              statusCode: error.response!.statusCode,
              statusMessage: error.response!.statusMessage,
              isRedirect: error.response!.isRedirect,
              redirects: error.response!.redirects,
              extra: error.response!.extra,
            ),
      type: error.type,
      error: error.error,
      stackTrace: error.stackTrace,
      message: error.message,
    );
  }

  /// Scrubs secret key fields from a request data value.
  ///
  /// Secret field names: `private_key`, `preshared_key` (and any key whose
  /// name ends with `_key` that is not a public/stored non-secret marker).
  static dynamic sanitizeRequestData(dynamic data) {
    if (data is String) {
      if (data.isEmpty) return data;
      try {
        final decoded = jsonDecode(data);
        final scrubbed = _scrubJsonValue(decoded);
        if (identical(scrubbed, decoded)) return data;
        return jsonEncode(scrubbed);
      } catch (_) {
        // Not JSON: it may be a form body containing a secret. Redact
        // anything that looks like a key/value pair entirely.
        return '<redacted request body: ${data.length} chars>';
      }
    }
    if (data is Map) {
      return _scrubJsonValue(data);
    }
    if (data is List) {
      return _scrubJsonValue(data);
    }
    return data;
  }

  static bool _isSecretField(String field) {
    final lower = field.toLowerCase();
    return lower == 'private_key' ||
        lower == 'preshared_key' ||
        lower.endsWith('private_key') ||
        lower.endsWith('preshared_key');
  }

  static dynamic _scrubJsonValue(dynamic value) {
    if (value is Map) {
      var changed = false;
      final out = <dynamic, dynamic>{};
      for (final entry in value.entries) {
        final key = entry.key;
        if (key is String && _isSecretField(key)) {
          changed = true;
          out[key] = '<redacted>';
          continue;
        }
        final scrubbed = _scrubJsonValue(entry.value);
        if (!identical(scrubbed, entry.value)) changed = true;
        out[key] = scrubbed;
      }
      return changed ? out : value;
    }
    if (value is List) {
      var changed = false;
      final out = <dynamic>[];
      for (final item in value) {
        final scrubbed = _scrubJsonValue(item);
        if (!identical(scrubbed, item)) changed = true;
        out.add(scrubbed);
      }
      return changed ? out : value;
    }
    return value;
  }

  @override
  Future<bool> reboot(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async {
    return await rebootWithContext(
      ipAddress,
      sysauth,
      useHttps,
      context: context,
    );
  }

  Future<bool> rebootWithContext(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async {
    try {
      final result = await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'system',
        method: 'reboot',
        context: context,
      );
      // Handle LuCI RPC format: [status, data] - successful reboot returns [0, ...]
      if (result is List && result.isNotEmpty && result[0] == 0) {
        Logger.info('Router reboot initiated successfully');
        return true;
      }
      Logger.warning('Router reboot call returned unexpected result: $result');
      return false;
    } catch (e, stack) {
      Logger.exception('Router reboot failed', e, stack);
      return false;
    }
  }

  @override
  Future<Map<String, Set<String>>> fetchAssociatedStations() async {
    // This method is mainly used by the mock service
    // For real implementation, individual interface queries via fetchAssociatedStationsWithContext should be used
    // The app_state.dart should call fetchAllAssociatedWirelessMacsWithContext instead
    throw UnimplementedError(
      'Use fetchAllAssociatedWirelessMacsWithContext for real implementation',
    );
  }

  /// Fetches all associated wireless MAC addresses from all wireless interfaces for real API
  @override
  Future<Map<String, Set<String>>> fetchAllAssociatedWirelessMacsWithContext({
    required String ipAddress,
    required String sysauth,
    required bool useHttps,
    BuildContext? context,
  }) async {
    const invalidResponse = RpcException(
      object: 'luci-rpc',
      method: 'getWirelessDevices',
      detail: 'invalid response',
    );
    try {
      // First, get wireless device information to find all wireless interfaces
      final wirelessResult = await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'luci-rpc',
        method: 'getWirelessDevices',
        context: context,
      );

      if (wirelessResult is List &&
          wirelessResult.length > 1 &&
          wirelessResult[0] == 0) {
        final data = wirelessResult[1];
        if (data is! Map<String, dynamic>) {
          throw invalidResponse;
        }
        final wirelessData = data;

        final result = <String, Set<String>>{};
        Object? firstError;
        StackTrace? firstStack;
        var attempted = 0;
        var succeeded = 0;

        // For each wireless radio, get the associated stations
        for (final entry in wirelessData.entries) {
          final radioData = entry.value;
          if (radioData is! Map<String, dynamic>) throw invalidResponse;
          final rawInterfaces = radioData['interfaces'];
          if (rawInterfaces == null) continue;
          if (rawInterfaces is! List) throw invalidResponse;

          for (final iface in rawInterfaces) {
            if (iface is! Map<String, dynamic>) throw invalidResponse;
            final config = iface['config'];
            if (config != null && config is! Map) throw invalidResponse;
            if (config is Map && config['mode'] == 'sta') continue;
            final ifname = iface['ifname'];
            if (ifname == null) continue;
            if (ifname is! String) throw invalidResponse;
            attempted++;
            try {
              final stations = await fetchAssociatedStationsWithContext(
                ipAddress: ipAddress,
                sysauth: sysauth,
                useHttps: useHttps,
                interface: ifname,
                context: context?.mounted == true ? context : null,
              );
              succeeded++;
              if (stations.isNotEmpty) {
                result[ifname] = stations.toSet();
              }
            } catch (e, stack) {
              firstError ??= e;
              firstStack ??= stack;
            }
          }
        }
        if (attempted > 0 && succeeded == 0 && firstError != null) {
          Error.throwWithStackTrace(firstError, firstStack!);
        }
        return result;
      }
      throw invalidResponse;
    } catch (e, stack) {
      Logger.exception('Failed to fetch all associated stations', e, stack);
      rethrow;
    }
  }

  /// Fetches associated stations (wireless clients) for a given wireless interface (e.g., wlan0)
  @override
  Future<List<String>> fetchAssociatedStationsWithContext({
    required String ipAddress,
    required String sysauth,
    required bool useHttps,
    required String interface,
    BuildContext? context,
  }) async {
    const invalidResponse = RpcException(
      object: 'iwinfo',
      method: 'assoclist',
      detail: 'invalid response',
    );
    try {
      final result = await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'iwinfo',
        method: 'assoclist',
        params: {'device': interface},
        context: context,
      );
      // Handle LuCI RPC format: [status, data]
      if (result is List && result.length > 1 && result[0] == 0) {
        final data = result[1];
        if (data is Map && data['results'] is List) {
          final resultsList = data['results'] as List;
          final macs = <String>[];
          for (final entry in resultsList) {
            if (entry is! Map<String, dynamic>) throw invalidResponse;
            final mac = entry['mac'];
            if (mac != null) macs.add(mac.toString());
          }
          return macs;
        }
      }
      throw invalidResponse;
    } catch (e, stack) {
      Logger.exception('Failed to fetch associated stations', e, stack);
      rethrow;
    }
  }

  /// Typed live WireGuard state from `luci.wireguard.getWgInstances`.
  ///
  /// Unlike the legacy [fetchWireGuardPeers], this preserves failures: a
  /// missing module (ubus 3/4), a denied account (6) or a transport error
  /// escapes as a [RpcException] / [DioException] so capability detection and
  /// the WireGuard screen can tell "not installed", "no permission" and
  /// "couldn't check" apart. An empty `{}` is a successful answer meaning
  /// "no active WireGuard interfaces", not missing state.
  ///
  /// Both response shapes are normalized (real ucode list-of-peers with
  /// `latest_handshake`, and the older map-of-peers with `last_handshake`);
  /// zero-peer interfaces are kept with their metadata.
  @override
  Future<Map<String, WireGuardLiveInstance>> fetchWireGuardInstances({
    required String ipAddress,
    required String sysauth,
    required bool useHttps,
    BuildContext? context,
  }) async {
    final result = await callWithContext(
      ipAddress,
      sysauth,
      useHttps,
      object: 'luci.wireguard',
      method: 'getWgInstances',
      params: {},
      context: context,
    );
    if (result is List && result.length > 1 && result[0] == 0) {
      try {
        return parseWireGuardInstances(result[1]);
      } on FormatException catch (e) {
        throw RpcException(
          object: 'luci.wireguard',
          method: 'getWgInstances',
          detail: e.message,
        );
      }
    }
    throw const RpcException(
      object: 'luci.wireguard',
      method: 'getWgInstances',
      detail: 'invalid response',
    );
  }

  @override
  Future<Map<String, dynamic>?> fetchWireGuardPeers({
    required String ipAddress,
    required String sysauth,
    required bool useHttps,
    required String interface,
    BuildContext? context,
  }) async {
    return await fetchWireGuardPeersWithContext(
      ipAddress: ipAddress,
      sysauth: sysauth,
      useHttps: useHttps,
      interface: interface,
      context: context,
    );
  }

  /// Fetches WireGuard peer information for a given interface
  /// If interface is empty, returns data for all WireGuard interfaces
  Future<Map<String, dynamic>?> fetchWireGuardPeersWithContext({
    required String ipAddress,
    required String sysauth,
    required bool useHttps,
    required String interface,
    BuildContext? context,
  }) async {
    try {
      final live = await fetchWireGuardInstances(
        ipAddress: ipAddress,
        sysauth: sysauth,
        useHttps: useHttps,
        context: context,
      );
      return wireGuardPeersPayload(live, interface: interface);
    } catch (e, stack) {
      Logger.exception('Failed to fetch WireGuard peers', e, stack);
      return null;
    }
  }

  /// The legacy, Interfaces/dashboard-shaped payload built from live
  /// instances: `interface -> {interface, peers: {public_key -> {...}}}`.
  ///
  /// Kept on top of [fetchWireGuardInstances] so the legacy method and the
  /// new typed read share one parser, one error treatment and one peer
  /// normalizer. Unlike the typed read this keeps the old behaviour of
  /// omitting an interface with no live peers, because the Interfaces page
  /// renders peer groups only when there are peers to show.
  static Map<String, dynamic>? wireGuardPeersPayload(
    Map<String, WireGuardLiveInstance> instances, {
    required String interface,
  }) {
    final wireguardData = <String, dynamic>{};
    for (final entry in instances.entries) {
      final peers = <String, dynamic>{};
      for (final peer in entry.value.peers) {
        peers[peer.publicKey] = wireGuardPeer(peer.publicKey, {
          'name': ?peer.name,
          'endpoint': peer.endpoint,
          'latest_handshake': peer.lastHandshake,
          'allowed_ips': peer.allowedIps,
          'transfer_rx': ?peer.transferRx,
          'transfer_tx': ?peer.transferTx,
          'persistent_keepalive': ?peer.persistentKeepalive,
        });
      }
      if (peers.isEmpty) continue;
      wireguardData[entry.key] = {'interface': entry.key, 'peers': peers};
    }
    if (interface.isEmpty) return wireguardData;
    final target = wireguardData[interface];
    return target is Map<String, dynamic> ? target : null;
  }

  /// One peer from `luci.wireguard getWgInstances`, as the Interfaces page
  /// reads it.
  ///
  /// `name` is the peer section's `description` - the name LuCI shows -
  /// and `allowed_ips`, `transfer_rx`/`transfer_tx` are what tell peers
  /// apart and say whether one is in use (#10). Optional: an older LuCI
  /// that omits them just shows less.
  @visibleForTesting
  static Map<String, dynamic> wireGuardPeer(
    String publicKey,
    Map<String, dynamic> raw,
  ) {
    int? count(Object? v) => v is num ? v.toInt() : int.tryParse('$v');
    final name = raw['name']?.toString().trim();
    final allowed = raw['allowed_ips'];
    final endpoint = raw['endpoint']?.toString();
    return {
      'public_key': publicKey,
      'endpoint': endpoint != null && endpoint.isNotEmpty ? endpoint : 'N/A',
      'last_handshake':
          count(raw['latest_handshake']) ?? count(raw['last_handshake']) ?? 0,
      if (name != null && name.isNotEmpty) 'name': name,
      'allowed_ips': normalizeAllowedIps(allowed),
      'transfer_rx': ?count(raw['transfer_rx']),
      'transfer_tx': ?count(raw['transfer_tx']),
    };
  }

  /// Normalizes the two response shapes of `luci.wireguard.getWgInstances`
  /// into `name -> live instance`.
  ///
  /// Real LuCI (ucode): a map keyed by interface name, `peers` is a **list**
  /// of maps carrying `public_key`, and the handshake field is
  /// `latest_handshake`. Older mock/repo shape: a map of public key ->
  /// peer with `last_handshake`. Both are accepted, peer keys fall back to
  /// the map key, zero-peer interfaces are kept (with metadata), and
  /// `(none)` / empty entries are dropped from `allowed_ips` and
  /// `endpoint`.
  static Map<String, WireGuardLiveInstance> parseWireGuardInstances(
    dynamic data,
  ) {
    // A successful `getWgInstances` is always a JSON object keyed by
    // interface name (an empty `{}` means "no interfaces"). Any other shape
    // is a parse failure, not a valid empty answer: the capability probe
    // must surface it as probeFailed rather than marking the module present.
    if (data is! Map) {
      throw const FormatException('getWgInstances: expected an object');
    }
    final out = <String, WireGuardLiveInstance>{};

    for (final entry in data.entries) {
      final name = entry.key.toString();
      final raw = entry.value;
      if (raw is! Map) {
        throw FormatException(
          'getWgInstances: interface "$name" is not an object',
        );
      }
      final map = Map<String, dynamic>.from(raw);

      final rawPeers = map['peers'];
      final peers = <String, WireGuardLivePeer>{};
      if (rawPeers is List) {
        for (final peer in rawPeers) {
          if (peer is! Map) {
            throw const FormatException(
              'getWgInstances: peer is not an object',
            );
          }
          final peerMap = Map<String, dynamic>.from(peer);
          final key = _nonEmptyString(peerMap['public_key']);
          if (key == null) {
            // Malformed peer entry: skip it rather than failing the whole
            // instance. Callers see fewer peers; the section stays usable.
            continue;
          }
          if (peers.containsKey(key)) continue;
          peers[key] = _parseLivePeer(key, peerMap);
        }
      } else if (rawPeers is Map) {
        for (final peerEntry in rawPeers.entries) {
          final peer = peerEntry.value;
          if (peer is! Map) {
            throw const FormatException(
              'getWgInstances: legacy peer entry is not an object',
            );
          }
          final peerMap = Map<String, dynamic>.from(peer);
          final key =
              _nonEmptyString(peerMap['public_key']) ??
              _nonEmptyString(peerEntry.key.toString());
          if (key == null || peers.containsKey(key)) continue;
          peers[key] = _parseLivePeer(key, peerMap);
        }
      } else if (rawPeers != null) {
        throw const FormatException(
          'getWgInstances: peers is not a list or object',
        );
      }

      final instanceName =
          _nonEmptyString(map['interface']) ??
          _nonEmptyString(map['name']) ??
          name;
      out[instanceName] = WireGuardLiveInstance(
        name: instanceName,
        publicKey: _nonEmptyString(map['public_key']),
        listenPort: _parseInt(map['listen_port']),
        fwmark: _normalizeFwmark(map['fwmark']),
        peers: List.unmodifiable(peers.values),
      );
    }
    return out;
  }

  /// Normalizes `fwmark` values: `off`, `(none)`, `""` and `0`/`0x0` mean
  /// "unset" (null).
  static String? _normalizeFwmark(Object? value) {
    final text = _nonEmptyString(value)?.toLowerCase();
    if (text == null ||
        text == 'off' ||
        text == '(none)' ||
        text == '0' ||
        text == '0x0') {
      return null;
    }
    return _nonEmptyString(value);
  }

  /// Normalizes an `allowed_ips` value: accepts a list of CIDRs or a single
  /// scalar string (possibly space-separated, as UCI stores list options).
  static List<String> normalizeAllowedIps(Object? allowed) {
    final out = <String>[];
    Iterable<String> tokens;
    if (allowed is List) {
      tokens = [
        for (final item in allowed)
          if (item != null) item.toString(),
      ];
    } else if (allowed is String) {
      tokens = allowed.split(RegExp(r'\s+'));
    } else {
      tokens = const [];
    }
    for (final token in tokens) {
      for (final part in token.trim().split(RegExp(r'\s+'))) {
        final s = part.trim();
        if (s.isEmpty || s == '(none)' || s == 'N/A') continue;
        out.add(s);
      }
    }
    return out;
  }

  static WireGuardLivePeer _parseLivePeer(
    String publicKey,
    Map<String, dynamic> raw,
  ) {
    final allowed = raw['allowed_ips'];
    final endpoint = raw['endpoint']?.toString().trim();
    return WireGuardLivePeer(
      publicKey: publicKey,
      name: _nonEmptyString(raw['name']),
      endpoint:
          endpoint == null ||
              endpoint.isEmpty ||
              endpoint == '(none)' ||
              endpoint == 'N/A'
          ? null
          : endpoint,
      allowedIps: List.unmodifiable(normalizeAllowedIps(allowed)),
      lastHandshake:
          _parseInt(raw['latest_handshake']) ??
          _parseInt(raw['last_handshake']) ??
          0,
      transferRx: _parseInt(raw['transfer_rx']),
      transferTx: _parseInt(raw['transfer_tx']),
      persistentKeepalive: _parseKeepalive(raw['persistent_keepalive']),
    );
  }

  static String? _nonEmptyString(Object? value) {
    if (value == null) return null;
    final text = value.toString().trim();
    return text.isEmpty ? null : text;
  }

  static int? _parseInt(Object? value) {
    if (value == null) return null;
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value.toString().trim());
  }

  /// Parses a live `persistent_keepalive`: `off` (and `0`) normalize to `0`
  /// so an explicit off is distinguishable from a missing/unparseable value
  /// (null), which falls back to the configured keepalive.
  static int? _parseKeepalive(Object? value) {
    if (value == null) return null;
    if (value is num) return value.toInt();
    final text = value.toString().trim().toLowerCase();
    if (text.isEmpty) return null;
    if (text == 'off') return 0;
    return int.tryParse(text);
  }

  @override
  Future<dynamic> uciSet(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String config,
    required String section,
    required Map<String, Object> values,
    BuildContext? context,
  }) async {
    return _requireRpcSuccess(
      await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'uci',
        method: 'set',
        params: {'config': config, 'section': section, 'values': values},
        context: context,
      ),
      'uci.set',
    );
  }

  @override
  Future<dynamic> uciCommit(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String config,
    BuildContext? context,
  }) async {
    return _requireRpcSuccess(
      await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'uci',
        method: 'commit',
        params: {'config': config},
        context: context,
      ),
      'uci.commit',
    );
  }

  /// Executes a command on the router via the rpcd `file.exec` ubus method.
  ///
  /// Note: rpcd's `system` object has no `exec` method - command execution
  /// lives in the `file` object (rpcd-mod-file), which LuCI admin sessions
  /// are ACL-granted to use.
  @override
  Future<dynamic> systemExec(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String command,
    List<String> params = const [],
    BuildContext? context,
    Duration? receiveTimeout,
  }) async {
    final result = _requireRpcSuccess(
      await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'file',
        method: 'exec',
        params: {'command': command, 'params': params},
        context: context,
        receiveTimeout: receiveTimeout,
      ),
      'file.exec',
    );
    final data = result.length > 1 ? result[1] : null;
    if (data is Map && data['code'] is num && data['code'] != 0) {
      throw Exception(
        'file.exec failed: ${data['stderr'] ?? 'exit ${data['code']}'}',
      );
    }
    return result;
  }

  CancelToken? _scanCancelToken;

  @override
  void cancelScan() {
    _scanCancelToken?.cancel('Scan cancelled by user');
    _scanCancelToken = null;
  }

  @override
  Future<List<Map<String, dynamic>>> scanWirelessNetworks({
    required String ipAddress,
    required String sysauth,
    required bool useHttps,
    required String device,
    BuildContext? context,
  }) async {
    cancelScan();
    final scanToken = CancelToken();
    _scanCancelToken = scanToken;

    Logger.info('WiFi scan starting on device: $device');

    try {
      final result = await _callWithTransport(
        ipAddress,
        sysauth,
        useHttps,
        object: 'iwinfo',
        method: 'scan',
        params: {'device': device},
        context: context,
        receiveTimeout: const Duration(seconds: 120),
        cancelToken: scanToken,
      );

      Logger.info('WiFi scan raw result type: ${result.runtimeType}');

      if (result is List) {
        final statusCode = result.isNotEmpty ? result[0] : null;
        if (statusCode != null && statusCode != 0) {
          const ubusErrors = {
            1: 'Invalid command',
            2: 'Invalid argument',
            3: 'Method not found',
            4: 'Not found',
            5: 'No data',
            6: 'Permission denied',
            7: 'Request timed out',
          };
          final errMsg = ubusErrors[statusCode] ?? 'Unknown error';
          throw Exception(
            'iwinfo scan failed: $errMsg (code $statusCode) on device "$device"',
          );
        }

        if (result.length < 2 || result[1] == null) return [];

        final data = result[1];
        if (data is Map) {
          if (data['results'] is List) {
            return (data['results'] as List)
                .whereType<Map<String, dynamic>>()
                .toList();
          }
          for (final value in data.values) {
            if (value is List && value.isNotEmpty && value.first is Map) {
              return value.whereType<Map<String, dynamic>>().toList();
            }
          }
          Logger.warning(
            'WiFi scan: response is Map but no results. Keys: ${data.keys.toList()}',
          );
          return [];
        }

        if (data is List) {
          return data.whereType<Map<String, dynamic>>().toList();
        }

        Logger.warning('WiFi scan: unexpected data type: ${data.runtimeType}');
        return [];
      }

      Logger.warning('WiFi scan: result is not List: ${result.runtimeType}');
      return [];
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) return [];
      if (e.type == DioExceptionType.receiveTimeout) {
        throw Exception('Scan timed out on "$device". The radio may be busy.');
      }
      Logger.exception('WiFi scan DioException', e, e.stackTrace);
      rethrow;
    } finally {
      if (identical(_scanCancelToken, scanToken)) {
        _scanCancelToken = null;
      }
    }
  }

  @override
  Future<dynamic> uciAdd(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String config,
    required String type,
    required Map<String, dynamic> values,
    String? name,
    BuildContext? context,
  }) async {
    return _requireRpcSuccess(
      await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'uci',
        method: 'add',
        params: {
          'config': config,
          'type': type,
          'values': values,
          'name': ?name,
        },
        context: context,
      ),
      'uci.add',
    );
  }

  @override
  Future<dynamic> uciDelete(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String config,
    required String section,
    String? option,
    BuildContext? context,
  }) async {
    return _requireRpcSuccess(
      await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'uci',
        method: 'delete',
        params: {'config': config, 'section': section, 'option': ?option},
        context: context,
      ),
      'uci.delete',
    );
  }

  @override
  Future<dynamic> uciGetAll(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String config,
    BuildContext? context,
  }) async {
    return _requireRpcSuccess(
      await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'uci',
        method: 'get',
        params: {'config': config},
        context: context,
      ),
      'uci.get',
    );
  }

  @override
  Future<List<String>> uciConfigs(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async {
    final result = _requireRpcSuccess(
      await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'uci',
        method: 'configs',
        context: context,
      ),
      'uci.configs',
    );
    final data = result.length > 1 ? result[1] : null;
    if (data is Map && data['configs'] is List) {
      return (data['configs'] as List).map((e) => e.toString()).toList();
    }
    return const <String>[];
  }

  @override
  Future<Map<String, List<List<String>>>> uciChanges(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    String? config,
    BuildContext? context,
  }) async {
    final result = _requireRpcSuccess(
      await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'uci',
        method: 'changes',
        params: config == null ? null : {'config': config},
        context: context,
      ),
      'uci.changes',
    );
    final data = result.length > 1 ? result[1] : null;
    if (data is! Map) return const <String, List<List<String>>>{};
    final changes = data['changes'];

    // uci.changes returns one of two shapes: with a config filter it is a flat
    // list of change rows; without one it is a map of config name -> rows.
    if (config != null) {
      final rows = _parseChangeRows(changes);
      return rows.isEmpty
          ? const <String, List<List<String>>>{}
          : {config: rows};
    }
    if (changes is! Map) return const <String, List<List<String>>>{};
    final out = <String, List<List<String>>>{};
    for (final entry in changes.entries) {
      final rows = _parseChangeRows(entry.value);
      if (rows.isNotEmpty) out[entry.key.toString()] = rows;
    }
    return out;
  }

  /// Normalizes one config's worth of `uci.changes` rows into
  /// `[op, section, option?, value?]` string lists.
  static List<List<String>> _parseChangeRows(dynamic raw) {
    if (raw is! List) return const <List<String>>[];
    final rows = <List<String>>[];
    for (final row in raw) {
      if (row is! List || row.isEmpty) continue;
      rows.add(row.map((e) => e?.toString() ?? '').toList());
    }
    return rows;
  }

  @override
  Future<dynamic> uciRevert(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String config,
    BuildContext? context,
  }) async {
    return _requireRpcSuccess(
      await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'uci',
        method: 'revert',
        params: {'config': config},
        context: context,
      ),
      'uci.revert',
    );
  }

  @override
  Future<dynamic> uciApply(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required bool rollback,
    required int timeoutSeconds,
    BuildContext? context,
  }) async {
    return _requireRpcSuccess(
      await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'uci',
        method: 'apply',
        params: {'rollback': rollback, 'timeout': timeoutSeconds},
        context: context,
      ),
      'uci.apply',
    );
  }

  @override
  Future<dynamic> uciConfirm(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async {
    return _requireRpcSuccess(
      await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'uci',
        method: 'confirm',
        context: context,
      ),
      'uci.confirm',
    );
  }

  @override
  Future<dynamic> uciRollback(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async {
    return _requireRpcSuccess(
      await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'uci',
        method: 'rollback',
        context: context,
      ),
      'uci.rollback',
    );
  }

  @override
  Future<Map<String, dynamic>> luciGetFeatures(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async {
    final result = _requireRpcSuccess(
      await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'luci',
        method: 'getFeatures',
        context: context,
      ),
      'luci.getFeatures',
    );
    final data = result.length > 1 ? result[1] : null;
    if (data is Map) return Map<String, dynamic>.from(data);
    return const <String, dynamic>{};
  }

  @override
  Future<Map<String, Set<String>>?> fetchSessionAcl(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async {
    final result = _requireRpcSuccess(
      await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'session',
        method: 'list',
        params: {'ubus_rpc_session': sysauth},
        context: context,
      ),
      'session.list',
    );
    final data = result.length > 1 ? result[1] : null;
    return _extractUbusAcl(data, sysauth);
  }

  /// Pulls the `acls.ubus` map out of a `session.list` response.
  ///
  /// rpcd answers either with the session object directly or with a map of
  /// session id -> session object depending on version, so handle both.
  static Map<String, Set<String>>? _extractUbusAcl(dynamic data, String sid) {
    if (data is! Map) return null;

    Map<dynamic, dynamic>? session;
    if (data['acls'] is Map) {
      session = data;
    } else if (data[sid] is Map) {
      session = data[sid] as Map;
    } else {
      // A map of sessions keyed by id: take the only one that has acls.
      for (final value in data.values) {
        if (value is Map && value['acls'] is Map) {
          session = value;
          break;
        }
      }
    }
    if (session == null) return null;

    final acls = session['acls'];
    if (acls is! Map) return null;
    final ubus = acls['ubus'];
    if (ubus is! Map) return null;

    final out = <String, Set<String>>{};
    for (final entry in ubus.entries) {
      final value = entry.value;
      if (value is List) {
        out[entry.key.toString()] = value.map((e) => e.toString()).toSet();
      } else if (value is String) {
        out[entry.key.toString()] = {value};
      }
    }
    return out;
  }

  @override
  Future<Map<String, StationInfo>> fetchStationDetails(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String device,
    BuildContext? context,
  }) async {
    final result = _requireRpcSuccess(
      await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'iwinfo',
        method: 'assoclist',
        params: {'device': device},
        context: context,
      ),
      'iwinfo.assoclist',
    );
    final data = result.length > 1 ? result[1] : null;
    if (data is! Map || data['results'] is! List) {
      return const <String, StationInfo>{};
    }
    final out = <String, StationInfo>{};
    for (final row in data['results'] as List) {
      if (row is! Map) continue;
      final station = StationInfo.fromJson(
        Map<String, dynamic>.from(row),
        interface: device,
      );
      if (station != null) out[station.macAddress] = station;
    }
    return out;
  }

  @override
  Future<Map<String, dynamic>> fetchHostHints(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
    // As on [call]: not on IApiService.
    Duration? receiveTimeout,
  }) async {
    final result = _requireRpcSuccess(
      await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'luci-rpc',
        method: 'getHostHints',
        context: context,
        receiveTimeout: receiveTimeout,
      ),
      'luci-rpc.getHostHints',
    );
    final data = result.length > 1 ? result[1] : null;
    if (data is! Map) return const <String, dynamic>{};
    return {
      for (final entry in data.entries)
        StationInfo.normalizeMac(entry.key.toString()): entry.value,
    };
  }

  @override
  Future<List<List<num>>> luciRealtimeStats(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String mode,
    String? device,
    BuildContext? context,
  }) async {
    final result = _requireRpcSuccess(
      await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'luci',
        method: 'getRealtimeStats',
        params: {'mode': mode, 'device': ?device},
        context: context,
      ),
      'luci.getRealtimeStats',
    );
    final data = result.length > 1 ? result[1] : null;
    final rows = data is Map ? data['result'] : null;
    if (rows is! List) return const <List<num>>[];
    return [
      for (final row in rows)
        if (row is List)
          [
            for (final v in row)
              if (v is num) v else num.tryParse(v.toString()) ?? 0,
          ],
    ];
  }

  @override
  Future<Map<String, ServiceStatus>> rcList(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async {
    final result = _requireRpcSuccess(
      await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'rc',
        method: 'list',
        context: context,
      ),
      'rc.list',
    );
    final data = result.length > 1 ? result[1] : null;
    if (data is! Map) return const <String, ServiceStatus>{};
    return {
      for (final entry in data.entries)
        if (entry.value is Map)
          entry.key.toString(): ServiceStatus.fromJson(
            entry.key.toString(),
            Map<String, dynamic>.from(entry.value as Map),
          ),
    };
  }

  @override
  Future<bool> rcInit(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String name,
    required String action,
    BuildContext? context,
  }) async {
    final result = _requireRpcSuccess(
      await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'rc',
        method: 'init',
        params: {'name': name, 'action': action},
        context: context,
      ),
      'rc.init',
    );
    // rpcd answers `{"result": <bool>}`: an init script that exits non-zero
    // comes back with ubus status 0 and `result: false`, which reporting as
    // success would tell the user a service started when it did not.
    final data = result.length > 1 ? result[1] : null;
    if (data is Map) return data['result'] != false;
    return true;
  }

  @override
  Future<bool> luciSetPassword(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String username,
    required String password,
    BuildContext? context,
  }) async {
    final result = _requireRpcSuccess(
      await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'luci',
        method: 'setPassword',
        params: {'username': username, 'password': password},
        context: context,
      ),
      'luci.setPassword',
    );
    final data = result.length > 1 ? result[1] : null;
    // rpcd answers `{"result": true}`; a bare success envelope with no body
    // means it ran, so both count.
    if (data is Map) return data['result'] != false;
    return true;
  }

  @override
  Future<Map<String, String>> luciTimezones(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async {
    final result = _requireRpcSuccess(
      await callWithContext(
        ipAddress,
        sysauth,
        useHttps,
        object: 'luci',
        method: 'getTimezones',
        context: context,
      ),
      'luci.getTimezones',
    );
    final data = result.length > 1 ? result[1] : null;
    if (data is! Map) return const <String, String>{};
    return {
      for (final entry in data.entries)
        if (entry.value is Map && (entry.value as Map)['tzstring'] != null)
          entry.key.toString(): (entry.value as Map)['tzstring'].toString(),
    };
  }

  @override
  Future<bool?> checkUbusAccess(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String object,
    required String function,
    BuildContext? context,
  }) async {
    final result = await callWithContext(
      ipAddress,
      sysauth,
      useHttps,
      object: 'session',
      method: 'access',
      params: {'scope': 'ubus', 'object': object, 'function': function},
      context: context,
    );
    return rpcAccessAllowed(result);
  }
}
