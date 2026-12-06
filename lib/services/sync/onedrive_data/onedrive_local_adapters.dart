import 'dart:convert';
import 'dart:io';

import 'package:hive_ce/hive.dart';
import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/modules/danmaku/danmaku_shield_sync.dart';
import 'package:kazumi/modules/history/history_sync.dart';
import 'package:kazumi/repositories/danmaku_shield_repository.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/sync/history_sync_service.dart';
import 'package:kazumi/services/sync/onedrive_data/onedrive_collect_state.dart';
import 'package:kazumi/services/sync/onedrive_data/onedrive_data_adapter.dart';
import 'package:kazumi/services/sync/onedrive_data/onedrive_history_state.dart';
import 'package:kazumi/utils/async_serial_queue.dart';
import 'package:path_provider/path_provider.dart';

class OneDriveHistoryAdapter implements OneDriveDataAdapter {
  OneDriveHistoryAdapter(this.scope, this.service);
  final String scope;
  final HistorySyncService service;
  @override
  Future<String> capture() async => jsonEncode(
    (await service.mergeOneDriveSnapshot(
      scope,
      HistorySyncSnapshot.empty(),
      applyToLocal: false,
    )).toJson(),
  );
  @override
  String merge(Iterable<String> documents) => jsonEncode(
    mergeOneDriveHistorySnapshots(
      documents.map(
        (document) => HistorySyncSnapshot.fromJson(
          Map<String, dynamic>.from(jsonDecode(document) as Map),
        ),
      ),
    ).toJson(),
  );
  @override
  Future<String> apply(String merged) async => jsonEncode(
    (await service.mergeOneDriveSnapshot(
      scope,
      HistorySyncSnapshot.fromJson(
        Map<String, dynamic>.from(jsonDecode(merged) as Map),
      ),
    )).toJson(),
  );
}

class OneDriveCollectAdapter implements OneDriveDataAdapter {
  OneDriveCollectAdapter(
    this.scope,
    this.deviceId, {
    Future<Directory> Function()? directoryProvider,
    Box<CollectedBangumi>? box,
    Future<void> Function(
      Future<List<CollectedBangumi>> Function(List<CollectedBangumi>),
    )?
    reconcile,
  }) : _directoryProvider = directoryProvider ?? getApplicationSupportDirectory,
       _box = box ?? GStorage.collectibles,
       _reconcile = reconcile ?? GStorage.reconcileCloudCollectibles;
  final String scope;
  final String deviceId;
  final Future<Directory> Function() _directoryProvider;
  final Box<CollectedBangumi> _box;
  final Future<void> Function(
    Future<List<CollectedBangumi>> Function(List<CollectedBangumi>),
  )
  _reconcile;
  final _writes = AsyncSerialQueue();

  Future<File> _file() async {
    if (!RegExp(r'^[a-zA-Z0-9_=-]+$').hasMatch(scope)) {
      throw const FormatException('Invalid OneDrive state scope');
    }
    final directory = await _directoryProvider();
    return File('${directory.path}/onedriveSync/$scope/collectibles.json');
  }

  Future<OneDriveCollectState> _read() async {
    final file = await _file();
    return await file.exists()
        ? OneDriveCollectState.decode(await file.readAsString())
        : OneDriveCollectState();
  }

  Future<void> _save(OneDriveCollectState state) async {
    final file = await _file();
    await file.parent.create(recursive: true);
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(state.encode(), flush: true);
    await temporary.rename(file.path);
  }

  Future<OneDriveCollectState> _capture() async {
    final state = (await _read()).capture(
      _box.values,
      deviceId: deviceId,
      now: DateTime.now().millisecondsSinceEpoch,
    );
    await _save(state);
    return state;
  }

  @override
  Future<String> capture() =>
      _writes.run(() async => (await _capture()).encode());
  @override
  String merge(Iterable<String> documents) => documents
      .map(OneDriveCollectState.decode)
      .fold(OneDriveCollectState(), (state, other) => state.merge(other))
      .encode();
  @override
  Future<String> apply(String merged) => _writes.run(() async {
    final remote = OneDriveCollectState.decode(merged);
    late OneDriveCollectState state;
    await _reconcile((current) async {
      // The existing storage queue excludes local edits during capture+apply.
      state = (await _read())
          .capture(
            current,
            deviceId: deviceId,
            now: DateTime.now().millisecondsSinceEpoch,
          )
          .merge(remote);
      await _save(state);
      return state.collectibles;
    });
    return state.encode();
  });
}

class OneDriveShieldAdapter implements OneDriveDataAdapter {
  OneDriveShieldAdapter(this.repository);
  final IDanmakuShieldRepository repository;
  @override
  Future<String> capture() async =>
      (await repository.mergeSyncState(DanmakuShieldSyncState())).encode();
  @override
  String merge(Iterable<String> documents) => documents
      .map(DanmakuShieldSyncState.decode)
      .fold(DanmakuShieldSyncState(), (state, other) => state.merge(other))
      .encode();
  @override
  Future<String> apply(String merged) async =>
      (await repository.mergeSyncState(DanmakuShieldSyncState.decode(merged)))
          .encode();
}
