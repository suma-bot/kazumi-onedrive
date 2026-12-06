import 'dart:async';

import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/sync/onedrive_sync_service.dart';

bool canAutoSyncOneDrive(OneDriveSyncCategory category) {
  final sync = OneDriveSyncService();
  return sync.supported &&
      sync.connected &&
      sync.enabled &&
      sync.isCategoryEnabled(category);
}

/// Network or authorization failures must never interrupt playback or startup.
Future<void> syncOneDriveInBackground([OneDriveSyncCategory? category]) async {
  final sync = OneDriveSyncService();
  if (!sync.supported) return;
  try {
    await sync.initialize();
    if (!sync.connected || !sync.enabled) return;
    if (category != null && !sync.isCategoryEnabled(category)) return;
    await sync.sync(category);
  } catch (_) {
    // The service exposes a safe error message on the sync page. Do not log
    // request or redirect details here (they may contain private data).
    KazumiLogger().w('OneDrive: background sync deferred; keeping local data');
  }
}

Timer? _historySyncTimer;

/// Playback saves every second. Publish after a quiet period or when leaving
/// the player; the local journal remains authoritative if the process exits.
void scheduleOneDriveHistorySync() {
  if (!canAutoSyncOneDrive(OneDriveSyncCategory.history)) return;
  _historySyncTimer?.cancel();
  _historySyncTimer = Timer(const Duration(seconds: 8), () {
    unawaited(flushOneDriveHistorySync());
  });
}

Future<void> flushOneDriveHistorySync() async {
  final timer = _historySyncTimer;
  if (timer == null) return;
  timer.cancel();
  _historySyncTimer = null;
  await syncOneDriveInBackground(OneDriveSyncCategory.history);
}
