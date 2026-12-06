import 'package:kazumi/modules/history/history_module.dart';
import 'package:kazumi/modules/history/history_sync.dart';

/// Replays snapshot versions verbatim through Kazumi's existing event merger.
/// Starting empty matters: an older clear must not erase a newer device's data.
HistorySyncSnapshot mergeOneDriveHistorySnapshots(
  Iterable<HistorySyncSnapshot> snapshots,
) {
  return HistorySyncMerger.merge(
    snapshot: HistorySyncSnapshot.empty(),
    events: snapshots.expand(oneDriveHistoryEvents),
  );
}

Iterable<HistorySyncEvent> oneDriveHistoryEvents(
  HistorySyncSnapshot snapshot,
) sync* {
  HistorySyncEvent event(
    String version,
    HistorySyncOp op, {
    String? key,
    History? history,
    int? episode,
    int? road,
    int? progressMs,
  }) {
    final separator = version.indexOf('|');
    if (separator < 1) {
      throw const FormatException('Invalid history version');
    }
    return HistorySyncEvent(
      eventId: version.substring(separator + 1),
      deviceId: 'snapshot',
      seq: 0,
      op: op,
      updatedAt: int.parse(version.substring(0, separator)),
      entityKey: key,
      bangumiItem: history?.bangumiItem,
      adapterName: history?.adapterName,
      episode: episode,
      road: road,
      progressMs: progressMs,
      lastSrc: op == HistorySyncOp.upsertWatchState ? history?.lastSrc : null,
      lastWatchEpisodeName: op == HistorySyncOp.upsertWatchState
          ? history?.lastWatchEpisodeName
          : null,
      entryKind: history?.entryKind,
      episodePageUrl: history?.episodePageUrl,
      carriesWatchState: op == HistorySyncOp.upsertWatchState,
    );
  }

  if (snapshot.clearVersion != null) {
    yield event(snapshot.clearVersion!, HistorySyncOp.clearAll);
  }
  for (final deletion in snapshot.deletedVersions.entries) {
    yield event(deletion.value, HistorySyncOp.deleteHistory, key: deletion.key);
  }
  for (final history in snapshot.histories) {
    for (final progress in history.progresses.values) {
      final version = snapshot.progressVersions[history.key]?[progress.episode];
      if (version == null) {
        throw const FormatException('Missing history progress version');
      }
      yield event(
        version,
        HistorySyncOp.upsertProgress,
        key: history.key,
        history: history,
        episode: progress.episode,
        road: progress.road,
        progressMs: progress.progress.inMilliseconds,
      );
    }
    final version = snapshot.itemVersions[history.key];
    if (version != null) {
      yield event(
        version,
        HistorySyncOp.upsertWatchState,
        key: history.key,
        history: history,
        episode: history.lastWatchEpisode,
      );
    }
  }
}
