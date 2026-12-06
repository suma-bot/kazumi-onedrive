import 'package:kazumi/utils/async_serial_queue.dart';

/// WebDAV and OneDrive merge into the same local data. A pass must finish
/// applying and publishing its changes before the other provider takes stock.
abstract final class CloudSyncQueue {
  static final instance = AsyncSerialQueue();
}
