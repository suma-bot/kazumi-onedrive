import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/services/sync/cloud_sync_queue.dart';

void main() {
  test(
    'a WebDAV pass finishes before OneDrive reads the local state',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final order = <String>[];
      final webDav = CloudSyncQueue.instance.run(() async {
        order.add('webdav start');
        entered.complete();
        await release.future;
        order.add('webdav committed');
      });
      final oneDrive = CloudSyncQueue.instance.run(() async {
        order.add('onedrive reads');
      });
      await entered.future;
      expect(order, ['webdav start']);
      release.complete();
      await Future.wait([webDav, oneDrive]);
      expect(order, ['webdav start', 'webdav committed', 'onedrive reads']);
    },
  );

  test('a provider failure does not stop the other provider', () async {
    final failed = CloudSyncQueue.instance.run<void>(
      () async => throw StateError('offline'),
    );
    final next = CloudSyncQueue.instance.run(() async => 'ok');
    await expectLater(failed, throwsStateError);
    expect(await next, 'ok');
  });
}
