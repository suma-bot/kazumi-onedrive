import 'dart:async';
import 'dart:io';

import 'package:app_links/app_links.dart';
import 'package:url_launcher/url_launcher.dart';

import 'onedrive_oauth.dart';

/// Browser callback listener. No embedded webview, wildcard bind or app secret.
class OAuthCallback {
  static final androidRedirect = Uri.parse(
    'com.sumabot.kazumi.onedrive://auth',
  );
  HttpServer? _server;
  StreamSubscription<Uri>? _links;
  final _result = Completer<String>();
  Uri? _redirect;
  String? _state;
  bool _cancelled = false;

  Future<Uri> prepare(String state) async {
    // Cancellation can happen before open() starts awaiting this future.
    unawaited(_result.future.then<void>((_) {}, onError: (Object _) {}));
    _state = state;
    if (Platform.isWindows) {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      _server = server;
      _redirect = Uri.parse('http://localhost:${server.port}/');
      if (_cancelled) {
        await server.close(force: true);
        throw const OneDriveException('登录已取消');
      }
      server.listen((request) async {
        final host = request.headers.value(HttpHeaders.hostHeader);
        final local = request.connectionInfo?.remoteAddress.isLoopback ?? false;
        final valid =
            request.method == 'GET' &&
            local &&
            host == 'localhost:${server.port}' &&
            accepts(_redirect!, request.uri, state, relative: true);
        try {
          request.response
            ..statusCode = valid ? HttpStatus.ok : HttpStatus.badRequest
            ..headers.contentType = ContentType.html
            ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
            ..headers.set('Content-Security-Policy', "default-src 'none'")
            ..write(
              valid
                  ? '<!doctype html><meta charset="utf-8"><p>Login received. You may close this window.</p>'
                  : '<!doctype html><p>Invalid callback.</p>',
            );
          await request.response.close();
        } catch (_) {
          // Closing a browser tab must not leak a callback URL through logging.
        }
        if (valid) _receive(request.uri);
      }, onError: (Object _) => cancel());
    } else if (Platform.isAndroid) {
      _redirect = androidRedirect;
      _links = AppLinks().uriLinkStream.listen((uri) {
        if (accepts(androidRedirect, uri, state)) _receive(uri);
      }, onError: (Object _) => cancel());
    } else {
      throw const OneDriveException('当前平台暂不支持 OneDrive 登录');
    }
    if (_cancelled) throw const OneDriveException('登录已取消');
    return _redirect!;
  }

  /// Reject unrelated links, duplicate parameters and stale/mismatched states.
  static bool accepts(
    Uri expected,
    Uri actual,
    String state, {
    bool relative = false,
  }) {
    if (actual.fragment.isNotEmpty || actual.userInfo.isNotEmpty) return false;
    if (relative && (actual.scheme.isNotEmpty || actual.hasAuthority))
      return false;
    if (!relative &&
        (actual.scheme != expected.scheme ||
            actual.host != expected.host ||
            actual.port != expected.port))
      return false;
    // Microsoft adds a trailing slash to the Android callback's root path.
    // Keep the exact registered URI for the authorization and token requests.
    final androidRootWithSlash =
        !relative && expected == androidRedirect && actual.path == '/';
    if (actual.path != expected.path && !androidRootWithSlash) return false;
    final params = actual.queryParametersAll;
    if (params['state']?.length != 1 ||
        !_constantTimeEqual(params['state']!.single, state))
      return false;
    final code = params['code'];
    final error = params['error'];
    return (code?.length == 1 && code!.single.isNotEmpty && error == null) ||
        (error?.length == 1 && error!.single.isNotEmpty && code == null);
  }

  static bool _constantTimeEqual(String a, String b) {
    if (a.length != b.length) return false;
    var difference = 0;
    for (var i = 0; i < a.length; i++) {
      difference |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return difference == 0;
  }

  void _receive(Uri uri) {
    if (_cancelled || _result.isCompleted) return;
    if (uri.queryParameters.containsKey('error')) {
      _result.completeError(const OneDriveException('微软登录未获授权'));
    } else {
      _result.complete(uri.queryParameters['code']!);
    }
  }

  Future<String> open(Uri authorization) async {
    try {
      if (_cancelled || _state == null) {
        throw const OneDriveException('登录已取消');
      }
      if (!await launchUrl(
        authorization,
        mode: LaunchMode.externalApplication,
      )) {
        throw const OneDriveException('无法打开系统浏览器');
      }
      return await _result.future.timeout(
        const Duration(minutes: 3),
        onTimeout: () => throw const OneDriveException('登录等待超时，请重试'),
      );
    } on OneDriveException {
      rethrow;
    } catch (_) {
      throw const OneDriveException('无法接收微软登录结果');
    } finally {
      cancel();
    }
  }

  void cancel() {
    _cancelled = true;
    if (!_result.isCompleted) {
      _result.completeError(const OneDriveException('登录已取消'));
    }
    final links = _links;
    if (links != null) unawaited(links.cancel());
    final server = _server;
    if (server != null) unawaited(server.close(force: true));
    _links = null;
    _server = null;
  }
}
