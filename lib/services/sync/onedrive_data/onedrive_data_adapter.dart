import 'dart:convert';
import 'dart:typed_data';

import 'package:kazumi/services/sync/onedrive/onedrive_file_store.dart';

abstract class OneDriveDataAdapter {
  /// Capture and persist before touching the network.
  Future<String> capture();
  String merge(Iterable<String> documents);

  /// Recheck concurrent edits, persist, then apply the local projection.
  Future<String> apply(String merged);
}

/// Each device only publishes its own object. No shared checkpoint is replaced.
Future<void> syncOneDriveData({
  required OneDriveStore store,
  required OneDriveDataAdapter adapter,
  required String category,
  required String deviceId,
  required void Function() guard,
}) async {
  if (!RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(deviceId) ||
      !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(category)) {
    throw const FormatException('Invalid OneDrive data identity');
  }
  guard();
  final local = await adapter.capture();
  guard();
  final directory = 'kazumiSync/v1/$category';
  await store.ensureDirectory(directory);
  guard();
  final entries = await store.list(directory);
  final documents = <String>[local];
  for (final entry in entries) {
    if (entry.isDirectory ||
        !RegExp(r'^[a-zA-Z0-9_-]+\.json$').hasMatch(entry.name))
      continue;
    guard();
    final bytes = await store.read('$directory/${entry.name}');
    guard();
    if (bytes != null) documents.add(utf8.decode(bytes));
  }
  final merged = adapter.merge(documents);
  guard();
  final finalDocument = await adapter.apply(merged);
  guard();
  await store.write(
    '$directory/$deviceId.json',
    Uint8List.fromList(utf8.encode(finalDocument)),
  );
  guard();
}
