import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'onedrive_oauth.dart';
export 'onedrive_oauth.dart' show OneDriveException;

abstract interface class OneDriveCredentialStorage {
  Future<String?> read();
  Future<void> write(String value);
  Future<void> delete();
}

class _SystemCredentialStorage implements OneDriveCredentialStorage {
  static const _key = 'kazumi.onedrive.oauth.v1';
  final _storage = const FlutterSecureStorage();
  @override
  Future<String?> read() => _storage.read(key: _key);
  @override
  Future<void> write(String value) => _storage.write(key: _key, value: value);
  @override
  Future<void> delete() => _storage.delete(key: _key);
}

/// A local, opaque login identity; never an access token or server identifier.
class OneDriveSession {
  OneDriveSession._(this._owner, this.identity, this.version);
  final OneDriveConnection _owner;
  final String identity;
  final int version;
}

class OneDriveConnection extends ChangeNotifier {
  factory OneDriveConnection() => _singleton;
  OneDriveConnection._()
    : _storage = _SystemCredentialStorage(),
      _oauth = OneDriveOAuth(),
      supported = Platform.isWindows || Platform.isAndroid;
  static final _singleton = OneDriveConnection._();

  @visibleForTesting
  OneDriveConnection.testing({
    required OneDriveCredentialStorage storage,
    required OneDriveAuthenticator oauth,
    this.supported = true,
  }) : _storage = storage,
       _oauth = oauth;

  final OneDriveCredentialStorage _storage;
  final OneDriveAuthenticator _oauth;
  final bool supported;
  bool _initialized = false;
  bool _connecting = false;
  int _version = 0;
  String? _identity;
  String? _refreshToken;
  OAuthTokens? _tokens;
  Future<void>? _initializing;
  Future<String>? _refreshing;
  Future<void> _storageQueue = Future<void>.value();

  bool get connected => _refreshToken != null && _identity != null;
  bool get isConnecting => _connecting;

  /// Stable across restarts; deliberately renewed for every account selection.
  /// Partition pending local work by this ID, never carry it into another login.
  String? get accountId => _identity;

  Future<void> initialize() {
    if (_initialized) return Future<void>.value();
    return _initializing ??= _load();
  }

  Future<void> _load() async {
    final version = _version;
    try {
      if (!supported) return;
      final raw = await _storage.read();
      if (version != _version || raw == null) return;
      try {
        final data = jsonDecode(raw) as Map<String, dynamic>;
        if (data['version'] != 1 ||
            data['refreshToken'] is! String ||
            (data['refreshToken'] as String).isEmpty ||
            data['identity'] is! String ||
            (data['identity'] as String).isEmpty) {
          throw const FormatException();
        }
        _refreshToken = data['refreshToken'] as String;
        _identity = data['identity'] as String;
      } catch (_) {
        await _queueStorage(() => _storage.delete());
      }
    } catch (_) {
      throw const OneDriveException('无法读取系统安全存储');
    } finally {
      _initialized = true;
      notifyListeners();
    }
  }

  OneDriveSession freezeSession() {
    if (!connected) throw const OneDriveException('请先连接 OneDrive');
    return OneDriveSession._(this, _identity!, _version);
  }

  void assertSession(OneDriveSession session) {
    if (!identical(session._owner, this) ||
        !connected ||
        session.version != _version ||
        session.identity != _identity) {
      throw const OneDriveException('OneDrive 账号已改变，请重新同步');
    }
  }

  void _assertVersion(int version) {
    if (_version != version) {
      throw const OneDriveException('OneDrive 账号已改变，请重新同步');
    }
  }

  void _invalidate() {
    _version++;
    _identity = null;
    _refreshToken = null;
    _tokens = null;
    _refreshing = null;
    _oauth.cancel();
  }

  Future<void> connect() async {
    final startingVersion = _version;
    await initialize();
    _assertVersion(startingVersion);
    if (!supported) throw const OneDriveException('当前平台暂不支持 OneDrive 登录');
    if (_connecting) throw const OneDriveException('微软登录正在进行中');
    _invalidate();
    final version = _version;
    _connecting = true;
    notifyListeners();
    try {
      // Clear the old account before showing account selection.
      await _queueStorage(() => _storage.delete());
      _assertVersion(version);
      final tokens = await _oauth.authorize();
      _assertVersion(version);
      final random = Random.secure();
      final identity = base64UrlEncode(
        List<int>.generate(32, (_) => random.nextInt(256)),
      );
      await _persist(tokens.refreshToken, identity, version);
      _assertVersion(version);
      _identity = identity;
      _refreshToken = tokens.refreshToken;
      _tokens = tokens;
    } on OneDriveException {
      rethrow;
    } catch (_) {
      throw const OneDriveException('无法连接 OneDrive 或保存授权');
    } finally {
      // A cancelled older login must not mutate a newer login's progress.
      if (_version == version) {
        _connecting = false;
        notifyListeners();
      }
    }
  }

  Future<void> disconnect() async {
    _invalidate();
    _connecting = false;
    notifyListeners();
    try {
      await _queueStorage(() => _storage.delete());
    } catch (_) {
      throw const OneDriveException('无法清除系统安全存储，请重试断开连接');
    }
  }

  Future<String> getAccessToken({bool forceRefresh = false}) async {
    await initialize();
    final session = freezeSession();
    final tokens = _tokens;
    if (!forceRefresh &&
        tokens != null &&
        tokens.expiresAt.isAfter(
          DateTime.now().add(const Duration(minutes: 1)),
        )) {
      return tokens.accessToken;
    }
    final running = _refreshing;
    if (running != null) {
      final token = await running;
      assertSession(session);
      return token;
    }
    final future = _refresh(session);
    _refreshing = future;
    try {
      return await future;
    } finally {
      if (identical(_refreshing, future)) _refreshing = null;
    }
  }

  Future<String> _refresh(OneDriveSession session) async {
    try {
      final tokens = await _oauth.refresh(_refreshToken!);
      assertSession(session);
      await _persist(tokens.refreshToken, session.identity, session.version);
      assertSession(session);
      _refreshToken = tokens.refreshToken;
      _tokens = tokens;
      return tokens.accessToken;
    } on OneDriveException catch (error) {
      if ((error.statusCode == 400 || error.statusCode == 401) &&
          session.version == _version) {
        await disconnect();
      }
      rethrow;
    } catch (_) {
      throw const OneDriveException('无法刷新 OneDrive 授权');
    }
  }

  Future<void> _persist(String refresh, String identity, int version) =>
      _queueStorage(() async {
        _assertVersion(version);
        await _storage.write(
          jsonEncode({
            'version': 1,
            'refreshToken': refresh,
            'identity': identity,
          }),
        );
        _assertVersion(version);
      });

  /// Serializing writes/deletes prevents a late refresh resurrecting credentials.
  Future<void> _queueStorage(Future<void> Function() action) {
    final next = _storageQueue.then((_) => action());
    _storageQueue = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }
}
