import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_modular/flutter_modular.dart';
import 'package:kazumi/modules/history/history_sync.dart';
import 'package:kazumi/repositories/danmaku_shield_repository.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/sync/cloud_sync_queue.dart';
import 'package:kazumi/services/sync/history_sync_service.dart';
import 'package:kazumi/services/sync/onedrive/onedrive_connection.dart';
import 'package:kazumi/services/sync/onedrive/onedrive_file_store.dart';
import 'package:kazumi/services/sync/onedrive_data/onedrive_data_adapter.dart';
import 'package:kazumi/services/sync/onedrive_data/onedrive_local_adapters.dart';

enum OneDriveSyncCategory { history, collectibles, danmakuShield }

class OneDriveSyncException implements Exception {
  const OneDriveSyncException(this.message);
  final String message;
  @override
  String toString() => message;
}

class OneDriveSyncService extends ChangeNotifier {
  OneDriveSyncService._() : _connection = OneDriveConnection();
  static final OneDriveSyncService _instance = OneDriveSyncService._();
  factory OneDriveSyncService() => _instance;

  @visibleForTesting
  OneDriveSyncService.forTesting({
    required OneDriveConnection connection,
    required OneDriveStore Function() storeFactory,
    required Future<OneDriveDataAdapter> Function(OneDriveSyncCategory)
    adapterFactory,
    required T Function<T>(SettingKey<T>) readSetting,
    required Future<void> Function<T>(SettingKey<T>, T) writeSetting,
  }) : _connection = connection,
       _storeFactoryOverride = storeFactory,
       _adapterFactoryOverride = adapterFactory,
       _readSettingOverride = readSetting,
       _writeSettingOverride = writeSetting;

  final OneDriveConnection _connection;
  OneDriveStore Function()? _storeFactoryOverride;
  Future<OneDriveDataAdapter> Function(OneDriveSyncCategory)?
  _adapterFactoryOverride;
  T Function<T>(SettingKey<T>)? _readSettingOverride;
  Future<void> Function<T>(SettingKey<T>, T)? _writeSettingOverride;
  Future<void>? _initializing;
  StreamSubscription<dynamic>? _collectSubscription;
  OneDriveCollectAdapter? _collectAdapter;
  String? _collectScope;
  bool _enabled = false;
  bool _isSyncing = false;
  String? _lastError;
  int _configurationVersion = 0;
  bool _disposed = false;
  final Map<OneDriveSyncCategory, bool> _categories = {};

  bool get supported => _connection.supported;
  bool get connected => _connection.connected;
  bool get isConnecting => _connection.isConnecting;
  bool get enabled => _enabled;
  bool get isSyncing => _isSyncing;
  String? get lastError => _lastError;
  bool isCategoryEnabled(OneDriveSyncCategory category) =>
      _categories[category] ?? false;

  T _read<T>(SettingKey<T> key) =>
      _readSettingOverride?.call(key) ?? GStorage.getSetting(key);
  Future<void> _write<T>(SettingKey<T> key, T value) =>
      _writeSettingOverride?.call(key, value) ??
      GStorage.putSetting(key, value);
  SettingKey<bool> _key(OneDriveSyncCategory category) => switch (category) {
    OneDriveSyncCategory.history => SettingsKeys.oneDriveEnableHistory,
    OneDriveSyncCategory.collectibles => SettingsKeys.oneDriveEnableCollect,
    OneDriveSyncCategory.danmakuShield =>
      SettingsKeys.oneDriveEnableDanmakuShield,
  };

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  void _connectionChanged() {
    // Invalidate queued/in-flight passes immediately, including disconnects.
    _configurationVersion++;
    notifyListeners();
  }

  Future<void> initialize() => _initializing ??= _initialize();
  Future<void> _initialize() async {
    _connection.addListener(_connectionChanged);
    await _connection.initialize(); // Local credential read only.
    _enabled = _read(SettingsKeys.oneDriveEnable);
    for (final category in OneDriveSyncCategory.values) {
      _categories[category] = _read(_key(category));
    }
    final identity = _connection.accountId;
    if (identity != null && identity != _read(SettingsKeys.oneDriveDataScope)) {
      await _disableAll();
      await _write(SettingsKeys.oneDriveDataScope, identity);
    }
    if (_adapterFactoryOverride == null) {
      // Observe the settled table only after an entire cloud pass releases its
      // lock. WebDAV clear/put and log cleanup are never interpreted mid-pass.
      _collectSubscription = GStorage.collectibles.watch().listen((_) {
        final scope = _read(SettingsKeys.oneDriveDataScope);
        if (!isCategoryEnabled(OneDriveSyncCategory.collectibles) ||
            scope.isEmpty)
          return;
        unawaited(
          CloudSyncQueue.instance.run(() async {
            if (scope != _read(SettingsKeys.oneDriveDataScope) ||
                !isCategoryEnabled(OneDriveSyncCategory.collectibles))
              return;
            try {
              await (await _adapter(OneDriveSyncCategory.collectibles))
                  .capture();
            } catch (_) {
              _lastError = 'OneDrive 收藏本地状态保存失败，请重试同步';
              notifyListeners();
            }
          }),
        );
      });
      if (isCategoryEnabled(OneDriveSyncCategory.collectibles)) {
        try {
          await CloudSyncQueue.instance.run(() async {
            await (await _adapter(OneDriveSyncCategory.collectibles)).capture();
          });
        } catch (_) {
          // Corrupt collection metadata must not block other categories.
          _lastError = 'OneDrive 收藏本地状态保存失败，请重试同步';
        }
      }
    }
    notifyListeners();
  }

  Future<void> _disableAll() async {
    _configurationVersion++;
    _enabled = false;
    for (final category in OneDriveSyncCategory.values)
      _categories[category] = false;
    notifyListeners();
    await _write(SettingsKeys.oneDriveEnable, false);
    for (final category in OneDriveSyncCategory.values)
      await _write(_key(category), false);
  }

  Future<void> connect() async {
    await initialize();
    _lastError = null;
    try {
      // A fresh authorization is a fresh namespace. Old pending data is kept
      // on disk but never replayed into the new authorization automatically.
      await _disableAll();
      await _connection.connect();
      final identity = _connection.accountId;
      if (identity != null)
        await _write(SettingsKeys.oneDriveDataScope, identity);
      _collectAdapter = null;
      _collectScope = null;
    } catch (_) {
      _lastError = 'OneDrive 连接失败，请重试';
      throw OneDriveSyncException(_lastError!);
    } finally {
      notifyListeners();
    }
  }

  Future<void> disconnect() async {
    await initialize();
    await _disableAll();
    _lastError = null;
    try {
      await _connection.disconnect();
    } catch (_) {
      _lastError = 'OneDrive 断开失败，请重试';
      throw OneDriveSyncException(_lastError!);
    } finally {
      notifyListeners();
    }
  }

  Future<void> setEnabled(bool value) async {
    await initialize();
    _configurationVersion++;
    _enabled = value;
    notifyListeners();
    await _write(SettingsKeys.oneDriveEnable, value);
  }

  Future<void> setCategoryEnabled(
    OneDriveSyncCategory category,
    bool value,
  ) async {
    await initialize();
    _configurationVersion++;
    _categories[category] = value;
    notifyListeners();
    await _write(_key(category), value);
    if (value && _read(SettingsKeys.oneDriveDataScope).isNotEmpty) {
      // Establish a durable baseline without any OneDrive request.
      try {
        await CloudSyncQueue.instance.run(() async {
          if (!isCategoryEnabled(category)) return;
          await (await _adapter(category)).capture();
        });
      } catch (_) {
        _lastError = 'OneDrive 本地同步状态保存失败，请重试';
        notifyListeners();
        throw OneDriveSyncException(_lastError!);
      }
    }
  }

  Future<String> _deviceId() async {
    var id = _read(SettingsKeys.oneDriveDeviceId);
    if (id.isEmpty) {
      id = HistorySyncDevice.generateDeviceId();
      await _write(SettingsKeys.oneDriveDeviceId, id);
    }
    return id;
  }

  Future<OneDriveDataAdapter> _adapter(OneDriveSyncCategory category) async {
    if (_adapterFactoryOverride != null)
      return _adapterFactoryOverride!(category);
    final scope = _read(SettingsKeys.oneDriveDataScope);
    switch (category) {
      case OneDriveSyncCategory.history:
        return OneDriveHistoryAdapter(scope, HistorySyncService());
      case OneDriveSyncCategory.collectibles:
        if (_collectScope != scope || _collectAdapter == null) {
          _collectScope = scope;
          _collectAdapter = OneDriveCollectAdapter(scope, await _deviceId());
        }
        return _collectAdapter!;
      case OneDriveSyncCategory.danmakuShield:
        return OneDriveShieldAdapter(inject<IDanmakuShieldRepository>());
    }
  }

  Future<void> sync([OneDriveSyncCategory? category]) async {
    await initialize();
    if (!supported ||
        !connected ||
        !enabled ||
        (category != null && !isCategoryEnabled(category)))
      return;
    final version = _configurationVersion;
    final identity = _connection.accountId;
    return CloudSyncQueue.instance.run(() async {
      // Recheck after waiting; a queued request may now belong to an old login.
      if (!enabled ||
          !connected ||
          identity != _connection.accountId ||
          version != _configurationVersion)
        return;
      final selected = category == null
          ? OneDriveSyncCategory.values
          : [category];
      if (!selected.any(isCategoryEnabled)) return;
      _isSyncing = true;
      _lastError = null;
      notifyListeners();
      OneDriveStore? store;
      var failed = false;
      try {
        store =
            _storeFactoryOverride?.call() ?? GraphOneDriveStore(_connection);
        final deviceId = await _deviceId();
        for (final item in selected) {
          if (!isCategoryEnabled(item)) continue;
          void guard() {
            if (!enabled ||
                !connected ||
                !isCategoryEnabled(item) ||
                version != _configurationVersion ||
                identity != _connection.accountId ||
                identity != _read(SettingsKeys.oneDriveDataScope)) {
              throw const OneDriveSyncException('OneDrive 同步配置已改变');
            }
          }

          try {
            guard();
            await syncOneDriveData(
              store: store,
              adapter: await _adapter(item),
              category: item.name,
              deviceId: deviceId,
              guard: guard,
            );
          } catch (_) {
            // One corrupt category must not block the remaining categories.
            failed = true;
          }
        }
        if (failed)
          throw const OneDriveSyncException('OneDrive 部分项目同步失败，本地待同步数据已保留');
      } catch (_) {
        _lastError = 'OneDrive 同步失败，本地待同步数据已保留，请重试';
        throw OneDriveSyncException(_lastError!);
      } finally {
        if (store is GraphOneDriveStore) store.close();
        _isSyncing = false;
        notifyListeners();
      }
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _connection.removeListener(_connectionChanged);
    unawaited(_collectSubscription?.cancel());
    super.dispose();
  }
}
