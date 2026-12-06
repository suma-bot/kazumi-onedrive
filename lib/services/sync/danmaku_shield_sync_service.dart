import 'dart:async';

import 'package:kazumi/repositories/danmaku_shield_repository.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/sync/cloud_sync_triggers.dart';
import 'package:kazumi/services/sync/onedrive_sync_service.dart';
import 'package:kazumi/services/sync/webdav.dart';

class DanmakuShieldSyncService {
  DanmakuShieldSyncService(this._repository, this._webDav);

  final IDanmakuShieldRepository _repository;
  final WebDav _webDav;
  StreamSubscription<DanmakuShieldChange>? _subscription;
  Timer? _timer;

  void start() {
    _subscription ??= _repository.changes
        .where((change) => change == DanmakuShieldChange.localEdit)
        .listen((_) => _schedule());
  }

  static const _oneDriveCategory = OneDriveSyncCategory.danmakuShield;

  void _schedule() {
    _timer?.cancel();
    if (!_webDav.isDanmakuShieldSyncEnabled &&
        !canAutoSyncOneDrive(_oneDriveCategory)) {
      return;
    }
    _timer = Timer(const Duration(milliseconds: 500), () {
      _timer = null;
      unawaited(syncIfEnabled());
    });
  }

  Future<void> sync() async {
    // A manual WebDAV sync must not cancel an independently queued OneDrive pass.
    if (!canAutoSyncOneDrive(_oneDriveCategory)) _timer?.cancel();
    if (!_webDav.isDanmakuShieldSyncEnabled) return;
    await _webDav.syncDanmakuShield(
      deviceId: await _repository.getDeviceId(),
      merge: _repository.mergeSyncState,
    );
  }

  Future<void> syncIfEnabled({bool includeOneDrive = true}) async {
    try {
      await sync();
    } catch (e, stackTrace) {
      KazumiLogger().w(
        'WebDav: automatic danmaku shield sync failed; keeping local changes',
        error: e,
        stackTrace: stackTrace,
      );
    }
    if (includeOneDrive) await syncOneDriveInBackground(_oneDriveCategory);
  }

  Future<void> dispose() async {
    _timer?.cancel();
    await _subscription?.cancel();
    _subscription = null;
  }
}
