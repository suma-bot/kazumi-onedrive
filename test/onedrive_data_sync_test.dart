import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/bangumi/bangumi_tag.dart';
import 'package:kazumi/modules/collect/collect_change_module.dart';
import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/modules/danmaku/danmaku_shield_sync.dart';
import 'package:kazumi/modules/history/history_module.dart';
import 'package:kazumi/modules/history/history_sync.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/sync/cloud_sync_queue.dart';
import 'package:kazumi/services/sync/history_sync_service.dart';
import 'package:kazumi/services/sync/onedrive/onedrive_connection.dart';
import 'package:kazumi/services/sync/onedrive/onedrive_file_store.dart';
import 'package:kazumi/services/sync/onedrive/onedrive_oauth.dart';
import 'package:kazumi/services/sync/onedrive_data/onedrive_collect_state.dart';
import 'package:kazumi/services/sync/onedrive_data/onedrive_data_adapter.dart';
import 'package:kazumi/services/sync/onedrive_data/onedrive_history_state.dart';
import 'package:kazumi/services/sync/onedrive_data/onedrive_local_adapters.dart';
import 'package:kazumi/services/sync/onedrive_sync_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  var sequence = 0;
  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('kazumi_onedrive_data_');
    Hive.init(directory.path);
    Hive.registerAdapter(BangumiItemAdapter());
    Hive.registerAdapter(BangumiTagAdapter());
    Hive.registerAdapter(CollectedBangumiAdapter());
    Hive.registerAdapter(CollectedBangumiChangeAdapter());
    Hive.registerAdapter(HistoryAdapter());
    Hive.registerAdapter(ProgressAdapter());
    GStorage.collectibles = await Hive.openBox<CollectedBangumi>(
      'collectibles',
    );
    GStorage.collectChanges = await Hive.openBox<CollectedBangumiChange>(
      'collectchanges',
    );
    GStorage.histories = await Hive.openBox<History>('histories');
  });
  setUp(() async {
    await GStorage.collectibles.clear();
    await GStorage.collectChanges.clear();
    await GStorage.histories.clear();
  });
  tearDownAll(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });
  Directory localDirectory() =>
      Directory('${directory.path}/run-${sequence++}');

  test(
    'history combines all sources and episode slots without stale watch state',
    () {
      final online = _history('source-a', 100);
      online.progresses[1] = Progress(1, 0, 10000, updatedAtMs: 100);
      online.progresses[2] = Progress(2, 1, 20000, updatedAtMs: 90);
      final newer = _history('source-a', 200)..lastWatchEpisode = 3;
      newer.progresses[3] = Progress(3, 2, 30000, updatedAtMs: 200);
      final offline = _history('source-a', 120, offline: true);
      offline.progresses[1] = Progress(1, 0, 9000, updatedAtMs: 120);
      final otherSource = _history('source-b', 110);
      final merged = mergeOneDriveHistorySnapshots([
        HistorySyncSnapshot.fromHistories([newer, offline, otherSource]),
        HistorySyncSnapshot.fromHistories([online]),
      ]);
      expect(merged.histories, hasLength(3));
      final actual = merged.histories.firstWhere(
        (history) => history.key == online.key,
      );
      expect(actual.lastWatchEpisode, 3);
      expect(actual.lastWatchTime.millisecondsSinceEpoch, 200);
      expect(actual.progresses.keys, containsAll([1, 2, 3]));
      expect(actual.progresses[2]!.road, 1);
      expect(actual.progresses[3]!.progress.inMilliseconds, 30000);
    },
  );

  test('history deletes and global clear converge independently of device file order', () {
    final history = _history('source-a', 100);
    final old = HistorySyncSnapshot.fromHistories([history]);
    final cleared = HistorySyncMerger.merge(
      snapshot: old,
      events: [
        HistorySyncEvent.clearAll(deviceId: 'a', seq: 1, updatedAt: 150),
      ],
    );
    final newer = HistorySyncSnapshot.fromHistories([
      _history('source-b', 200),
    ]);
    for (final snapshots in [
      [old, cleared, newer],
      [newer, cleared, old],
    ]) {
      final result = mergeOneDriveHistorySnapshots(snapshots);
      expect(result.histories.single.adapterName, 'source-b');
      expect(result.clearVersion, cleared.clearVersion);
    }
    final deleted = HistorySyncMerger.merge(
      snapshot: old,
      events: [
        HistorySyncEvent.deleteHistory(
          deviceId: 'a',
          seq: 2,
          entityKey: history.key,
          updatedAt: 160,
        ),
      ],
    );
    expect(mergeOneDriveHistorySnapshots([old, deleted]).histories, isEmpty);
    expect(
      mergeOneDriveHistorySnapshots([deleted, old]).deletedVersions,
      contains(history.key),
    );
  });

  test('WebDAV checkpoint cleanup cannot discard OneDrive pending history deletion', () async {
    final service = HistorySyncService.forTesting(localDirectory());
    final history = _history('source', 100);
    await service.appendEvent(
      HistorySyncEvent.deleteHistory(
        deviceId: 'a',
        seq: 1,
        entityKey: history.key,
        updatedAt: 200,
      ),
    );
    final batch = await service.prepareLocalLogs(
      runDirectory: localDirectory(),
      forceCheckpoint: true,
    );
    await service.completeCheckpoint(batch);
    final restored = HistorySyncService.forTesting(
      (await service.oneDriveSnapshotFile('test')).parent.parent.parent,
    );
    expect(
      (await restored.readOneDriveSnapshot('test')).deletedVersions,
      contains(history.key),
    );
    expect(await (await service.localChangeLogFile()).exists(), isFalse);
  });

  test(
    'one backend append failure does not stop the other durable history log',
    () async {
      final root = localDirectory();
      await root.create(recursive: true);
      await File('${root.path}/webdavTemp').writeAsString('blocked directory');
      final service = HistorySyncService.forTesting(root);
      await expectLater(
        service.appendEvent(
          HistorySyncEvent.clearAll(deviceId: 'a', seq: 1, updatedAt: 200),
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        (await service.readOneDriveSnapshot('test')).clearVersion,
        isNotNull,
      );

      final reverse = localDirectory();
      await reverse.create(recursive: true);
      await File('${reverse.path}/onedriveSync')
          .writeAsString('blocked directory');
      final other = HistorySyncService.forTesting(reverse);
      await expectLater(
        other.appendEvent(
          HistorySyncEvent.clearAll(deviceId: 'b', seq: 1, updatedAt: 201),
        ),
        throwsA(isA<FileSystemException>()),
      );
      final events = HistorySyncCodec.eventsFromJsonLines(
        await (await other.localChangeLogFile()).readAsString(),
      );
      expect(events.single.op, HistorySyncOp.clearAll);
    },
  );

  test('history remote deletion projects to Hive and preserves WebDAV tombstone version', () async {
    final history = _history('source', 100);
    await GStorage.histories.put(history.key, history);
    final service = HistorySyncService.forTesting(localDirectory());
    await service.mergeOneDriveSnapshot(
      'test',
      HistorySyncSnapshot.empty(),
      applyToLocal: false,
    );
    final deleted = HistorySyncMerger.merge(
      snapshot: HistorySyncSnapshot.empty(),
      events: [
        HistorySyncEvent.deleteHistory(
          deviceId: 'remote',
          seq: 1,
          entityKey: history.key,
          updatedAt: 200,
        ),
      ],
    );
    await service.mergeOneDriveSnapshot('test', deleted);
    expect(GStorage.histories.values, isEmpty);
    final bridge = HistorySyncCodec.eventsFromJsonLines(
      await (await service.localChangeLogFile()).readAsString(),
    ).single;
    expect(bridge.op, HistorySyncOp.deleteHistory);
    expect(bridge.version, deleted.deletedVersions[history.key]);
  });

  test(
    'collection types 1 through 5 round trip with cancellation tombstones',
    () {
      final values = [
        for (var i = 1; i <= 5; i++)
          CollectedBangumi(
            _item(i),
            DateTime.fromMillisecondsSinceEpoch(100),
            i,
          ),
      ];
      final initial = OneDriveCollectState().capture(
        values,
        deviceId: 'a',
        now: 100,
      );
      final changed = initial.edit(id: 2, deviceId: 'b', now: 200);
      final restored = OneDriveCollectState.decode(changed.encode())
          .merge(initial);
      expect(restored.entries[2]!.deleted, isTrue);
      expect(
        restored.collectibles.map((item) => item.type),
        containsAll([1, 3, 4, 5]),
      );
      expect(initial.merge(changed).encode(), changed.merge(initial).encode());
    },
  );

  test(
    'real Hive collection projection deletes and adds WebDAV-compatible change',
    () async {
      final item = CollectedBangumi(
        _item(1),
        DateTime.fromMillisecondsSinceEpoch(100),
        1,
      );
      await GStorage.putCollectible(item);
      final oldChange = await GStorage.appendCollectChange(
        bangumiId: 1,
        action: 1,
        type: 1,
      );
      final adapter = OneDriveCollectAdapter(
        'account-a=',
        'device-a',
        directoryProvider: () async => directory,
      );
      final initial = OneDriveCollectState.decode(await adapter.capture());
      final remote = initial.edit(id: 1, deviceId: 'remote', now: 200);
      final saved = OneDriveCollectState.decode(
        await adapter.apply(remote.encode()),
      );
      expect(GStorage.collectibles.values, isEmpty);
      expect(saved.entries[1]!.deleted, isTrue);
      expect(GStorage.collectChanges.containsKey(oldChange.id), isTrue);
      expect(GStorage.collectChanges.values.last.action, 3);
      expect(GStorage.collectChanges.values.last.bangumiID, 1);
      await GStorage.collectChanges
          .clear(); // A successful WebDAV may clean its log.
      final restarted = OneDriveCollectAdapter(
        'account-a=',
        'device-a',
        directoryProvider: () async => directory,
      );
      expect(
        OneDriveCollectState.decode(await restarted.capture())
            .entries[1]!
            .deleted,
        isTrue,
      );
    },
  );

  test(
    'collection pending cancellation survives failed upload and later retry',
    () async {
      final local = _CollectMemoryAdapter(
        OneDriveCollectState().capture(
          [
            CollectedBangumi(
              _item(1),
              DateTime.fromMillisecondsSinceEpoch(100),
              1,
            ),
          ],
          deviceId: 'a',
          now: 100,
        ),
      );
      final store = _MemoryStore();
      store.files['kazumiSync/v1/collectibles/b.json'] = _bytes(
        local.state.encode(),
      );
      local.state = local.state.edit(id: 1, deviceId: 'a', now: 200);
      store.failWrites = true;
      await expectLater(
        syncOneDriveData(
          store: store,
          adapter: local,
          category: 'collectibles',
          deviceId: 'a',
          guard: () {},
        ),
        throwsStateError,
      );
      expect(local.state.entries[1]!.deleted, isTrue);
      store.failWrites = false;
      await syncOneDriveData(
        store: store,
        adapter: local,
        category: 'collectibles',
        deviceId: 'a',
        guard: () {},
      );
      expect(
        OneDriveCollectState.decode(
          utf8.decode(store.files['kazumiSync/v1/collectibles/a.json']!),
        ).entries[1]!.deleted,
        isTrue,
      );
      expect(store.writtenPaths, everyElement(endsWith('/a.json')));
    },
  );

  test(
    'two device objects merge concurrent independent collection edits',
    () async {
      final store = _MemoryStore();
      final a = _CollectMemoryAdapter(
        OneDriveCollectState().capture(
          [
            CollectedBangumi(
              _item(1),
              DateTime.fromMillisecondsSinceEpoch(100),
              1,
            ),
          ],
          deviceId: 'a',
          now: 100,
        ),
      );
      final b = _CollectMemoryAdapter(
        OneDriveCollectState().capture(
          [
            CollectedBangumi(
              _item(2),
              DateTime.fromMillisecondsSinceEpoch(110),
              5,
            ),
          ],
          deviceId: 'b',
          now: 110,
        ),
      );
      await Future.wait([
        syncOneDriveData(
          store: store,
          adapter: a,
          category: 'collectibles',
          deviceId: 'a',
          guard: () {},
        ),
        syncOneDriveData(
          store: store,
          adapter: b,
          category: 'collectibles',
          deviceId: 'b',
          guard: () {},
        ),
      ]);
      await syncOneDriveData(
        store: store,
        adapter: a,
        category: 'collectibles',
        deviceId: 'a',
        guard: () {},
      );
      await syncOneDriveData(
        store: store,
        adapter: b,
        category: 'collectibles',
        deviceId: 'b',
        guard: () {},
      );
      expect(
        a.state.collectibles.map((item) => item.bangumiItem.id),
        containsAll([1, 2]),
      );
      expect(a.state.encode(), b.state.encode());
      expect(
        store.files.keys,
        containsAll([
          'kazumiSync/v1/collectibles/a.json',
          'kazumiSync/v1/collectibles/b.json',
        ]),
      );
    },
  );

  test('shield keyword and regexp removal stays deleted after merging stale device', () {
    final old = DanmakuShieldSyncState([
      for (final rule in ['keyword', 're:spam.*'])
        DanmakuShieldSyncEntry(
          rule: rule,
          updatedAt: 100,
          deviceId: 'a',
          deleted: false,
        ),
    ]);
    final removed = DanmakuShieldSyncState([
      for (final rule in old.rules)
        DanmakuShieldSyncEntry(
          rule: rule,
          updatedAt: 200,
          deviceId: 'b',
          deleted: true,
        ),
    ]);
    expect(
      DanmakuShieldSyncState.decode(old.merge(removed).encode()).rules,
      isEmpty,
    );
  });

  test(
    'service initialization and disabled category never touch store',
    () async {
      final fixture = _ServiceFixture();
      await fixture.service.initialize();
      expect(fixture.oauth.requests, 0);
      await fixture.service.sync(OneDriveSyncCategory.history);
      expect(fixture.store.operations, 0);
      await fixture.service.setEnabled(true);
      await fixture.service.sync(OneDriveSyncCategory.history);
      expect(fixture.store.operations, 0);
      fixture.service.dispose();
    },
  );

  test('one broken category does not block other category uploads or expose errors', () async {
    final fixture = _ServiceFixture();
    await fixture.service.initialize();
    await fixture.service.setEnabled(true);
    for (final category in OneDriveSyncCategory.values) {
      await fixture.service.setCategoryEnabled(category, true);
    }
    fixture.adapters[OneDriveSyncCategory.history]!.fail = true;
    await expectLater(
      fixture.service.sync(),
      throwsA(isA<OneDriveSyncException>()),
    );
    expect(
      fixture.store.writtenPaths,
      containsAll([
        'kazumiSync/v1/collectibles/device-a.json',
        'kazumiSync/v1/danmakuShield/device-a.json',
      ]),
    );
    expect(fixture.service.lastError, isNot(contains('credential-secret')));
    expect(fixture.service.isSyncing, isFalse);
    fixture.service.dispose();
  });

  test('queued sync rechecks enablement and authorization before constructing store', () async {
    final fixture = _ServiceFixture();
    await fixture.service.initialize();
    await fixture.service.setEnabled(true);
    await fixture.service.setCategoryEnabled(
      OneDriveSyncCategory.history,
      true,
    );
    final entered = Completer<void>();
    final release = Completer<void>();
    final blocker = CloudSyncQueue.instance.run(() async {
      entered.complete();
      await release.future;
    });
    await entered.future;
    final queued = fixture.service.sync(OneDriveSyncCategory.history);
    await Future<void>.delayed(Duration.zero);
    await fixture.connection.disconnect();
    release.complete();
    await blocker;
    await queued;
    expect(fixture.store.operations, 0);
    fixture.service.dispose();
  });

  test(
    'fresh authorization disables all categories and requires explicit import',
    () async {
      final fixture = _ServiceFixture();
      await fixture.service.initialize();
      await fixture.service.setEnabled(true);
      await fixture.service.setCategoryEnabled(
        OneDriveSyncCategory.history,
        true,
      );
      await fixture.service.connect();
      expect(fixture.service.enabled, isFalse);
      expect(
        OneDriveSyncCategory.values.any(fixture.service.isCategoryEnabled),
        isFalse,
      );
      expect(
        fixture.settings.read(SettingsKeys.oneDriveDataScope),
        isNot('account-a'),
      );
      await fixture.service.sync();
      expect(fixture.store.operations, 0);
      fixture.service.dispose();
    },
  );
}

BangumiItem _item(int id) => BangumiItem(
  id: id,
  type: 2,
  name: 'item-$id',
  nameCn: '',
  summary: '',
  airDate: '',
  airWeekday: 0,
  rank: 0,
  images: {},
  tags: [],
  alias: [],
  ratingScore: 0,
  votes: 0,
  votesCount: [],
  info: '',
);
History _history(String source, int time, {bool offline = false}) => History(
  _item(1),
  1,
  source,
  DateTime.fromMillisecondsSinceEpoch(time),
  offline ? '' : 'https://example.test/$source',
  'episode',
  entryKind: offline ? HistoryEntryKind.offline : HistoryEntryKind.online,
  episodePageUrl: '/episode/1',
);
Uint8List _bytes(String value) => Uint8List.fromList(utf8.encode(value));

class _MemoryStore implements OneDriveStore {
  final Map<String, Uint8List> files = {};
  final List<String> writtenPaths = [];
  bool failWrites = false;
  int operations = 0;
  @override
  Future<void> ensureDirectory(String path) async {
    operations++;
  }

  @override
  Future<List<OneDriveEntry>> list(String path) async {
    operations++;
    return [
      for (final name in files.keys.where((name) => name.startsWith('$path/')))
        OneDriveEntry(
          name: name.substring(path.length + 1),
          isDirectory: false,
        ),
    ];
  }

  @override
  Future<Uint8List?> read(String path) async {
    operations++;
    return files[path];
  }

  @override
  Future<void> write(String path, Uint8List bytes) async {
    operations++;
    if (failWrites) throw StateError('offline');
    files[path] = Uint8List.fromList(bytes);
    writtenPaths.add(path);
  }

  @override
  Future<void> remove(String path) async {
    operations++;
    files.remove(path);
  }
}

class _CollectMemoryAdapter implements OneDriveDataAdapter {
  _CollectMemoryAdapter(this.state);
  OneDriveCollectState state;
  @override
  Future<String> capture() async => state.encode();
  @override
  String merge(Iterable<String> values) => values
      .map(OneDriveCollectState.decode)
      .fold(OneDriveCollectState(), (a, b) => a.merge(b))
      .encode();
  @override
  Future<String> apply(String value) async {
    state = state.merge(OneDriveCollectState.decode(value));
    return state.encode();
  }
}

class _NoopAdapter implements OneDriveDataAdapter {
  bool fail = false;
  @override
  Future<String> capture() async {
    if (fail) throw StateError('credential-secret');
    return '{}';
  }

  @override
  String merge(Iterable<String> values) => '{}';
  @override
  Future<String> apply(String value) async => '{}';
}

class _MemorySettings {
  final Map<String, dynamic> values = {
    SettingsKeys.oneDriveDataScope.name: 'account-a',
    SettingsKeys.oneDriveDeviceId.name: 'device-a',
  };
  T read<T>(SettingKey<T> key) => values[key.name] as T? ?? key.defaultValue;
  Future<void> write<T>(SettingKey<T> key, T value) async {
    values[key.name] = value;
  }
}

class _Credentials implements OneDriveCredentialStorage {
  String? value = jsonEncode({
    'version': 1,
    'refreshToken': 'fake-refresh-token',
    'identity': 'account-a',
  });
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String data) async {
    value = data;
  }

  @override
  Future<void> delete() async {
    value = null;
  }
}

class _Authenticator implements OneDriveAuthenticator {
  int requests = 0;
  @override
  Future<OAuthTokens> authorize() async {
    requests++;
    return OAuthTokens(
      'fake-access-token',
      'fake-refresh-token',
      DateTime.now().add(const Duration(hours: 1)),
    );
  }

  @override
  Future<OAuthTokens> refresh(String value) => authorize();
  @override
  void cancel() {}
}

class _ServiceFixture {
  _ServiceFixture() {
    connection = OneDriveConnection.testing(
      storage: _Credentials(),
      oauth: oauth,
    );
    service = OneDriveSyncService.forTesting(
      connection: connection,
      storeFactory: () => store,
      adapterFactory: (category) async => adapters[category]!,
      readSetting: settings.read,
      writeSetting: settings.write,
    );
  }
  final settings = _MemorySettings();
  final oauth = _Authenticator();
  final store = _MemoryStore();
  final adapters = {
    for (final category in OneDriveSyncCategory.values)
      category: _NoopAdapter(),
  };
  late OneDriveConnection connection;
  late OneDriveSyncService service;
}
