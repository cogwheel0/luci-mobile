import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:luci_mobile/services/api_service.dart';

void main() {
  final options = RequestOptions(path: '/cgi-bin/luci/admin/ubus');

  // The classification is what makes the message translatable: the screens
  // no longer read an English sentence out of the exception.
  test('a missing module names the package to install', () {
    const error = RpcException(
      object: 'luci-rpc',
      method: 'getHostHints',
      status: 4,
    );
    final info = describeApiError(error);

    expect(info.kind, ApiErrorKind.missingPackage);
    expect(info.call, 'luci-rpc.getHostHints');
    expect(info.package, 'rpcd-mod-luci');
    expect(
      describeApiError(
        const RpcException(object: 'iwinfo', method: 'assoclist', status: 3),
      ).package,
      'rpcd-mod-iwinfo',
    );
    // luci.wireguard absent (status 4 on 25.12 before the package is
    // installed, 3 for a missing method) points at luci-proto-wireguard.
    for (final status in [3, 4]) {
      final info = describeApiError(
        RpcException(
          object: 'luci.wireguard',
          method: 'getWgInstances',
          status: status,
        ),
      );
      expect(info.kind, ApiErrorKind.missingPackage, reason: '$status');
      expect(info.package, 'luci-proto-wireguard', reason: '$status');
      expect(info.call, 'luci.wireguard.getWgInstances');
    }
  });

  test('status 8 and text-only matches are not a missing package', () {
    final unsupported = const RpcException(
      object: 'luci.wireguard',
      method: 'getWgInstances',
      status: 8,
    );
    expect(unsupported.isUnavailable, isFalse);
    expect(unsupported.isMissingModule, isFalse);
    expect(unsupported.requiredPackage, isNull);
    expect(describeApiError(unsupported).kind, ApiErrorKind.rpcFailed);

    final textOnly = const RpcException(
      object: 'luci.wireguard',
      method: 'getWgInstances',
      detail: 'Command failed: Not found',
    );
    expect(textOnly.isUnavailable, isFalse);
    expect(textOnly.isMissingModule, isFalse);
    expect(textOnly.requiredPackage, isNull);
    expect(describeApiError(textOnly).kind, ApiErrorKind.rpcFailed);
  });

  test('a refusal is told apart from a module that is absent', () {
    expect(
      describeApiError(
        const RpcException(object: 'uci', method: 'set', status: 6),
      ).kind,
      ApiErrorKind.noPermission,
    );
    // An object the app has no package name for is just a failed call.
    final other = describeApiError(
      const RpcException(object: 'rc', method: 'init', status: 4),
    );
    expect(other.kind, ApiErrorKind.rpcFailed);
    expect(other.package, isNull);
  });

  // #89: "the router returned HTTP 500" said nothing about which call.
  test('an HTTP error names the ubus call it answered', () {
    final request = RequestOptions(
      path: '/cgi-bin/luci/admin/ubus',
      extra: {rpcCallExtra: 'luci-rpc.getNetworkDevices'},
    );
    final error = DioException(
      requestOptions: request,
      response: Response<void>(requestOptions: request, statusCode: 500),
    );

    final info = describeApiError(error);
    expect(info.kind, ApiErrorKind.httpStatus);
    expect(info.status, 500);
    expect(info.call, 'luci-rpc.getNetworkDevices');
    expect(
      userFacingApiError(error),
      'The router returned HTTP 500 for luci-rpc.getNetworkDevices.',
    );

    // A request that was not a ubus call has no call to name.
    final plain = DioException(
      requestOptions: options,
      response: Response<void>(requestOptions: options, statusCode: 502),
    );
    expect(describeApiError(plain).call, isNull);
    expect(userFacingApiError(plain), 'The router returned HTTP 502.');
  });

  // The same, through the real transport: the request must carry the call
  // name itself, or an HTTP failure is back to naming nothing.
  test('a real ubus call answered with HTTP 500 names itself', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      await request.drain<void>();
      request.response.statusCode = HttpStatus.internalServerError;
      await request.response.close();
    });

    Object? thrown;
    try {
      await RealApiService().call(
        '127.0.0.1:${server.port}',
        'token',
        false,
        object: 'luci-rpc',
        method: 'getNetworkDevices',
      );
    } catch (e) {
      thrown = e;
    }

    expect(thrown, isA<DioException>());
    final info = describeApiError(thrown!);
    expect(info.kind, ApiErrorKind.httpStatus);
    expect(info.status, 500);
    expect(info.call, 'luci-rpc.getNetworkDevices');
  });

  test('a rejected session is told apart from an unreachable router', () {
    expect(
      describeApiError(
        DioException(
          requestOptions: options,
          response: Response<void>(requestOptions: options, statusCode: 403),
        ),
      ).kind,
      ApiErrorKind.sessionRejected,
    );
    final http = describeApiError(
      DioException(
        requestOptions: options,
        response: Response<void>(requestOptions: options, statusCode: 500),
      ),
    );
    expect(http.kind, ApiErrorKind.httpStatus);
    expect(http.status, 500);
    expect(
      describeApiError(
        DioException(
          requestOptions: options,
          type: DioExceptionType.connectionError,
        ),
      ).kind,
      ApiErrorKind.unreachable,
    );
    expect(
      describeApiError(const SocketException('refused')).kind,
      ApiErrorKind.unreachable,
    );
  });

  test('Dio exception copies redact UCI private and preshared keys', () {
    final body = jsonEncode({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'call',
      'params': [
        'sid',
        'uci',
        'set',
        {
          'config': 'network',
          'section': 'wg0',
          'values': {
            'private_key': 'SERVERprivatekeyAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
            'preshared_key': 'PEERpresharedkeyAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
            'listen_port': 51820,
          },
        },
      ],
    });
    final request = RequestOptions(
      path: '/cgi-bin/luci/admin/ubus',
      data: body,
      extra: {rpcCallExtra: 'uci.set'},
    );
    final error = DioException(
      requestOptions: request,
      response: Response<void>(requestOptions: request, statusCode: 500),
    );
    final redacted = RealApiService.redactDioException(error);
    final text = '${redacted.requestOptions.data}';
    expect(text, isNot(contains('SERVERprivatekey')));
    expect(text, isNot(contains('PEERpresharedkey')));
    expect(text, contains('<redacted>'));
    expect(text, contains('51820'));
    // The thrown exception is untouched; only the log copy is scrubbed.
    expect('${error.requestOptions.data}', contains('SERVERprivatekey'));
  });

  test('non-JSON request bodies are fully redacted', () {
    final request = RequestOptions(
      path: '/cgi-bin/luci/admin/ubus',
      data: 'private_key=SECRET',
    );
    final error = DioException(requestOptions: request);
    final redacted = RealApiService.redactDioException(error);
    expect('${redacted.requestOptions.data}', isNot(contains('SECRET')));
    expect('${redacted.requestOptions.data}', contains('redacted'));
  });

  test('anything else keeps its own words', () {
    final info = describeApiError(Exception('something specific'));
    expect(info.kind, ApiErrorKind.other);
    expect(info.detail, 'something specific');
  });

  // The router's own explanation cannot be translated, so it is carried
  // through rather than replaced.
  test('the router\'s explanation is carried through', () {
    final info = describeApiError(
      const RpcException(
        object: 'uci',
        method: 'apply',
        status: 9,
        detail: 'commit failed',
      ),
    );
    expect(info.kind, ApiErrorKind.rpcFailed);
    expect(info.detail, 'commit failed');
  });
}
