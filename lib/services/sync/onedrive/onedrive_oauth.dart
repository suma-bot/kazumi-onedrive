import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import 'oauth_callback.dart';

/// Deliberately contains neither server response bodies nor credential URLs.
class OneDriveException implements Exception {
  const OneDriveException(this.message, {this.statusCode});
  final String message;
  final int? statusCode;
  @override
  String toString() => message;
}

class OAuthTokens {
  const OAuthTokens(this.accessToken, this.refreshToken, this.expiresAt);
  final String accessToken;
  final String refreshToken;
  final DateTime expiresAt;
}

class PkceChallenge {
  PkceChallenge({Random? random}) {
    final source = random ?? Random.secure();
    String generate() =>
        base64UrlEncode(List<int>.generate(32, (_) => source.nextInt(256)))
            .replaceAll('=', '');
    verifier = generate();
    state = generate();
    challenge = base64UrlEncode(sha256.convert(ascii.encode(verifier)).bytes)
        .replaceAll('=', '');
  }
  late final String verifier;
  late final String state;
  late final String challenge;
}

abstract interface class OneDriveAuthenticator {
  Future<OAuthTokens> authorize();
  Future<OAuthTokens> refresh(String refreshToken);
  void cancel();
}

class OneDriveOAuth implements OneDriveAuthenticator {
  OneDriveOAuth({http.Client? client, this.clientId = defaultClientId})
    : _client = client ?? http.Client();

  static const defaultClientId = String.fromEnvironment(
    'ONEDRIVE_CLIENT_ID',
    defaultValue: '2dcd9630-83c2-46ed-b7eb-16cab7217e3a',
  );
  static const scope = 'Files.ReadWrite.AppFolder offline_access';
  static final tokenEndpoint = Uri.https(
    'login.microsoftonline.com',
    '/consumers/oauth2/v2.0/token',
  );
  final String clientId;
  final http.Client _client;
  OAuthCallback? _pending;

  Uri authorizationUri(Uri redirect, PkceChallenge pkce) => Uri.https(
    'login.microsoftonline.com',
    '/consumers/oauth2/v2.0/authorize',
    {
      'client_id': clientId,
      'response_type': 'code',
      'redirect_uri': redirect.toString(),
      'response_mode': 'query',
      'scope': scope,
      'code_challenge': pkce.challenge,
      'code_challenge_method': 'S256',
      'state': pkce.state,
      'prompt': 'select_account',
    },
  );

  @override
  Future<OAuthTokens> authorize() async {
    if (clientId.isEmpty) throw const OneDriveException('未配置微软客户端 ID');
    final pkce = PkceChallenge();
    final callback = OAuthCallback();
    _pending = callback;
    try {
      final redirect = await callback.prepare(pkce.state);
      final code = await callback.open(authorizationUri(redirect, pkce));
      return await _exchange({
        'grant_type': 'authorization_code',
        'code': code,
        'redirect_uri': redirect.toString(),
        'code_verifier': pkce.verifier,
      });
    } finally {
      callback.cancel();
      if (identical(_pending, callback)) _pending = null;
    }
  }

  @override
  Future<OAuthTokens> refresh(String refreshToken) => _exchange({
    'grant_type': 'refresh_token',
    'refresh_token': refreshToken,
  }, previousRefreshToken: refreshToken);

  Future<OAuthTokens> _exchange(
    Map<String, String> fields, {
    String? previousRefreshToken,
  }) async {
    try {
      // Disable redirects: even a compromised response must not forward secrets.
      final request = http.Request('POST', tokenEndpoint)
        ..followRedirects = false
        ..bodyFields = {'client_id': clientId, 'scope': scope, ...fields};
      final response = await http.Response.fromStream(
        await _client.send(request).timeout(const Duration(seconds: 30)),
      ).timeout(const Duration(seconds: 30));
      if (response.statusCode != 200) {
        throw OneDriveException(
          response.statusCode == 400 || response.statusCode == 401
              ? '微软授权已失效，请重新连接'
              : '微软登录服务暂时不可用',
          statusCode: response.statusCode,
        );
      }
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final access = data['access_token'];
      final refresh = data['refresh_token'] ?? previousRefreshToken;
      final seconds = data['expires_in'];
      if (access is! String ||
          access.isEmpty ||
          refresh is! String ||
          refresh.isEmpty ||
          seconds is! num ||
          !seconds.isFinite ||
          seconds <= 0 ||
          data['token_type']?.toString().toLowerCase() != 'bearer') {
        throw const OneDriveException('微软返回的授权信息不完整');
      }
      return OAuthTokens(
        access,
        refresh,
        DateTime.now().add(Duration(seconds: seconds.toInt())),
      );
    } on OneDriveException {
      rethrow;
    } catch (_) {
      throw const OneDriveException('无法完成微软授权，请检查网络后重试');
    }
  }

  @override
  void cancel() => _pending?.cancel();
}
