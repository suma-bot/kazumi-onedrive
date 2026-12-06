import 'dart:convert';
import 'dart:math';

import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/modules/history/history_sync.dart';

/// A device-scoped LWW collection map, with permanent cancellation tombstones.
/// WebDAV's change IDs cannot be used here: they can collide between devices.
class OneDriveCollectEntry {
  const OneDriveCollectEntry({
    required this.id,
    required this.updatedAt,
    required this.deviceId,
    this.collectible,
  });
  final int id;
  final int updatedAt;
  final String deviceId;
  final CollectedBangumi? collectible;
  bool get deleted => collectible == null;

  int compareTo(OneDriveCollectEntry other) {
    final time = updatedAt.compareTo(other.updatedAt);
    if (time != 0) return time;
    final device = deviceId.compareTo(other.deviceId);
    if (device != 0) return device;
    return (deleted ? 1 : 0).compareTo(other.deleted ? 1 : 0);
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'updatedAt': updatedAt,
    'deviceId': deviceId,
    'deleted': deleted,
    if (collectible != null)
      'collectible': {
        'bangumiItem': HistorySyncCodec.bangumiItemToJson(
          collectible!.bangumiItem,
        ),
        'time': collectible!.time.millisecondsSinceEpoch,
        'type': collectible!.type,
      },
  };

  factory OneDriveCollectEntry.fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final time = json['updatedAt'];
    final device = json['deviceId'];
    final deleted = json['deleted'];
    if (id is! int ||
        id < 0 ||
        time is! int ||
        time < 0 ||
        device is! String ||
        device.isEmpty ||
        deleted is! bool) {
      throw const FormatException('Invalid OneDrive collectible');
    }
    CollectedBangumi? item;
    if (!deleted) {
      final value = Map<String, dynamic>.from(json['collectible'] as Map);
      final type = value['type'];
      if (type is! int || type < 1 || type > 5) {
        throw const FormatException('Invalid OneDrive collection category');
      }
      item = CollectedBangumi(
        HistorySyncCodec.bangumiItemFromJson(
          Map<String, dynamic>.from(value['bangumiItem'] as Map),
        ),
        DateTime.fromMillisecondsSinceEpoch(value['time'] as int),
        type,
      );
      if (item.bangumiItem.id != id) {
        throw const FormatException('Invalid OneDrive collection identity');
      }
    }
    return OneDriveCollectEntry(
      id: id,
      updatedAt: time,
      deviceId: device,
      collectible: item,
    );
  }
}

class OneDriveCollectState {
  OneDriveCollectState([Iterable<OneDriveCollectEntry> values = const []]) {
    for (final entry in values) {
      final old = entries[entry.id];
      if (old == null || entry.compareTo(old) > 0) entries[entry.id] = entry;
    }
  }
  final Map<int, OneDriveCollectEntry> entries = {};
  List<CollectedBangumi> get collectibles => [
    for (final entry in entries.values)
      if (!entry.deleted) entry.collectible!,
  ];
  int get latestTimestamp =>
      entries.values.fold(0, (value, entry) => max(value, entry.updatedAt));

  OneDriveCollectState merge(OneDriveCollectState other) =>
      OneDriveCollectState([...entries.values, ...other.entries.values]);

  OneDriveCollectState edit({
    required int id,
    CollectedBangumi? collectible,
    required String deviceId,
    required int now,
  }) => merge(
    OneDriveCollectState([
      OneDriveCollectEntry(
        id: id,
        collectible: collectible,
        deviceId: deviceId,
        updatedAt: max(now, latestTimestamp + 1),
      ),
    ]),
  );

  /// Detect edits missed while the app was closed, without restamping imports.
  OneDriveCollectState capture(
    Iterable<CollectedBangumi> local, {
    required String deviceId,
    required int now,
  }) {
    var result = this;
    final current = {for (final item in local) item.bangumiItem.id: item};
    for (final id in {...entries.keys, ...current.keys}) {
      final before = entries[id];
      final after = current[id];
      if (before == null && after != null) {
        result = result.merge(
          OneDriveCollectState([
            OneDriveCollectEntry(
              id: id,
              collectible: _copy(after),
              updatedAt: max(0, after.time.millisecondsSinceEpoch),
              deviceId: deviceId,
            ),
          ]),
        );
      } else if (!_same(before?.collectible, after)) {
        result = result.edit(
          id: id,
          collectible: after == null ? null : _copy(after),
          deviceId: deviceId,
          now: now,
        );
      }
    }
    return result;
  }

  static bool _same(CollectedBangumi? a, CollectedBangumi? b) {
    if (a == null || b == null) return a == null && b == null;
    return a.type == b.type &&
        a.time == b.time &&
        jsonEncode(HistorySyncCodec.bangumiItemToJson(a.bangumiItem)) ==
            jsonEncode(HistorySyncCodec.bangumiItemToJson(b.bangumiItem));
  }

  static CollectedBangumi _copy(CollectedBangumi item) => CollectedBangumi(
    HistorySyncCodec.bangumiItemFromJson(
      HistorySyncCodec.bangumiItemToJson(item.bangumiItem),
    ),
    item.time,
    item.type,
  );

  String encode() {
    final sorted = entries.values.toList()
      ..sort((a, b) => a.id.compareTo(b.id));
    return jsonEncode({
      'version': 1,
      'entries': sorted.map((entry) => entry.toJson()).toList(),
    });
  }

  factory OneDriveCollectState.decode(String content) {
    final json = jsonDecode(content);
    if (json is! Map<String, dynamic> ||
        json['version'] != 1 ||
        json['entries'] is! List) {
      throw const FormatException('Invalid OneDrive collection document');
    }
    return OneDriveCollectState(
      (json['entries'] as List).map(
        (entry) => OneDriveCollectEntry.fromJson(
          Map<String, dynamic>.from(entry as Map),
        ),
      ),
    );
  }
}
