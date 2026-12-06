import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'onedrive_connection.dart';

class OneDriveEntry {
  const OneDriveEntry({required this.name, required this.isDirectory});
  final String name;
  final bool isDirectory;
}

abstract interface class OneDriveStore {
  Future<void> ensureDirectory(String path);
  Future<List<OneDriveEntry>> list(String path);
  Future<Uint8List?> read(String path);
  Future<void> write(String path, Uint8List bytes);
  Future<void> remove(String path);
}

/// One instance belongs to one frozen authorization for its entire lifetime.
/// Construct a fresh store at the start of each sync, after connecting.
class GraphOneDriveStore implements OneDriveStore {
  GraphOneDriveStore(
    this.connection, {
    http.Client? client,
    Future<void> Function(Duration)? wait,
    Future<List<InternetAddress>> Function(String)? lookup,
  }) : _client = client ?? http.Client(),
       _ownsClient = client == null,
       _session = connection.freezeSession(),
       _wait = wait ?? Future<void>.delayed,
       _lookup = lookup ?? InternetAddress.lookup;

  final OneDriveConnection connection;
  final http.Client _client;
  final bool _ownsClient;
  bool _closed = false;
  final OneDriveSession _session;
  final Future<void> Function(Duration) _wait;
  final Future<List<InternetAddress>> Function(String) _lookup;
  Future<String>? _root;
  static const _maxBytes = 16 * 1024 * 1024;
  static final _graph = Uri.https('graph.microsoft.com', '/v1.0/');

  void _check() {
    if (_closed) throw const OneDriveException('OneDrive 文件会话已关闭');
    connection.assertSession(_session);
  }

  /// Release each sync's sockets without taking ownership of injected clients.
  void close() {
    if (_closed) return;
    _closed = true;
    if (_ownsClient) _client.close();
  }

  /// Paths are relative to approot; reject traversal, ambiguous separators and
  /// OneDrive's reserved characters rather than silently changing filenames.
  static List<String> pathSegments(String path) {
    if (path.isEmpty) return const [];
    final parts = path.split('/');
    if (parts.any(
      (part) =>
          part.isEmpty ||
          part == '.' ||
          part == '..' ||
          part.endsWith('.') ||
          part.endsWith(' ') ||
          RegExp(r'[\x00-\x1f\x7f\\:*?"<>|]').hasMatch(part),
    )) {
      throw const OneDriveException('OneDrive 文件路径无效');
    }
    return parts;
  }

  static bool isGraphUri(Uri uri) =>
      uri.scheme == 'https' &&
      uri.host == 'graph.microsoft.com' &&
      uri.port == 443 &&
      uri.userInfo.isEmpty &&
      uri.fragment.isEmpty &&
      uri.path.startsWith('/v1.0/');

  /// Graph content returns a preauthenticated URL. Only known Microsoft
  /// personal-drive download hosts are accepted, always without credentials.
  static bool isDownloadUri(Uri uri) {
    if (uri.scheme != 'https' ||
        uri.port != 443 ||
        uri.userInfo.isNotEmpty ||
        uri.fragment.isNotEmpty)
      return false;
    final host = uri.host.toLowerCase();
    return host == 'graph.microsoft.com' ||
        host == 'my.microsoftpersonalcontent.com' ||
        [
          '1drv.com',
          'storage.live.com',
          'onedrive.com',
          'onedrive.live.com',
        ].any((suffix) => host == suffix || host.endsWith('.$suffix'));
  }

  Future<String> _rootId() async {
    _check();
    final root = await (_root ??= _loadRoot());
    _check();
    return root;
  }

  Future<String> _loadRoot() async {
    final response = await _request(
      'GET',
      _graph.resolve('me/drive/special/approot'),
    );
    _expect(response, {200});
    final data = _json(response);
    final id = data['id'];
    if (id is! String || id.isEmpty || data['folder'] == null) {
      throw const OneDriveException('无法访问 OneDrive 应用专用目录');
    }
    return id;
  }

  Future<Uri> _item(List<String> parts, {String? operation}) async {
    final id = Uri.encodeComponent(await _rootId());
    final suffix = parts.isEmpty
        ? ''
        : ':/${parts.map(Uri.encodeComponent).join('/')}${operation == null ? '' : ':'}';
    return _graph.resolve(
      'me/drive/items/$id$suffix${operation == null ? '' : '/$operation'}',
    );
  }

  @override
  Future<void> ensureDirectory(String path) async {
    final parts = pathSegments(path);
    await _rootId();
    for (var i = 0; i < parts.length; i++) {
      _check();
      final item = await _item(parts.take(i + 1).toList());
      var found = await _request('GET', item);
      if (found.statusCode == 404) {
        final parent = await _item(
          parts.take(i).toList(),
          operation: 'children',
        );
        final created = await _request(
          'POST',
          parent,
          jsonBody: {
            'name': parts[i],
            'folder': <String, dynamic>{},
            '@microsoft.graph.conflictBehavior': 'fail',
          },
        );
        // Concurrent clients (or a lost create response) may have won the race.
        _expect(created, {200, 201, 409});
        found = await _request('GET', item);
      }
      _expect(found, {200});
      if (_json(found)['folder'] == null) {
        throw const OneDriveException('OneDrive 同名文件阻挡了目录创建');
      }
    }
    _check();
  }

  @override
  Future<List<OneDriveEntry>> list(String path) async {
    final parts = pathSegments(path);
    final first = await _item(parts, operation: 'children');
    var next = first;
    final visited = <String>{};
    final entries = <OneDriveEntry>[];
    while (true) {
      _check();
      if (!visited.add(next.toString()) || visited.length > 1000) {
        throw const OneDriveException('OneDrive 分页结果无效');
      }
      final response = await _request('GET', next);
      if (response.statusCode == 404 && visited.length == 1) return [];
      _expect(response, {200});
      final data = _json(response);
      final values = data['value'];
      if (values is! List) throw const OneDriveException('OneDrive 文件列表无效');
      for (final value in values) {
        if (value is! Map || value['name'] is! String) {
          throw const OneDriveException('OneDrive 文件列表无效');
        }
        final name = value['name'] as String;
        if (pathSegments(name).length != 1) {
          throw const OneDriveException('OneDrive 文件名无效');
        }
        entries.add(
          OneDriveEntry(name: name, isDirectory: value['folder'] != null),
        );
      }
      final link = data['@odata.nextLink'];
      if (link == null) break;
      if (link is! String) throw const OneDriveException('OneDrive 分页结果无效');
      next =
          Uri.tryParse(link) ??
          (throw const OneDriveException('OneDrive 分页结果无效'));
      if (!isGraphUri(next) || next.path != first.path) {
        throw const OneDriveException('OneDrive 分页地址不安全');
      }
    }
    _check();
    return entries;
  }

  @override
  Future<Uint8List?> read(String path) async {
    final parts = pathSegments(path);
    if (parts.isEmpty) throw const OneDriveException('请指定 OneDrive 文件');
    var response = await _request(
      'GET',
      await _item(parts, operation: 'content'),
    );
    if (response.statusCode == 404) return null;
    var hops = 0;
    while ({301, 302, 303, 307, 308}.contains(response.statusCode)) {
      if (++hops > 5) throw const OneDriveException('OneDrive 下载跳转过多');
      final location = response.headers['location'];
      if (location == null) throw const OneDriveException('OneDrive 下载地址无效');
      final uri = Uri.tryParse(location);
      if (uri == null || !isDownloadUri(uri)) {
        throw const OneDriveException('OneDrive 下载地址不安全');
      }
      // No Authorization, cookies or token query parameters are copied from the
      // Graph request. Download URL query parameters are Microsoft's own ticket.
      response = await _download(uri);
    }
    _expect(response, {200});
    _check();
    return response.bodyBytes;
  }

  @override
  Future<void> write(String path, Uint8List bytes) async {
    final parts = pathSegments(path);
    if (parts.isEmpty || bytes.length > _maxBytes) {
      throw const OneDriveException('OneDrive 文件为空路径或超过大小限制');
    }
    await ensureDirectory(parts.take(parts.length - 1).join('/'));
    final response = await _request(
      'PUT',
      await _item(parts, operation: 'content'),
      bytes: bytes,
    );
    _expect(response, {200, 201});
    _check();
  }

  @override
  Future<void> remove(String path) async {
    final parts = pathSegments(path);
    if (parts.isEmpty) throw const OneDriveException('不能删除 OneDrive 应用根目录');
    _expect(await _request('DELETE', await _item(parts)), {200, 204, 404});
    _check();
  }

  Future<http.Response> _request(
    String method,
    Uri uri, {
    Map<String, dynamic>? jsonBody,
    Uint8List? bytes,
  }) async {
    if (!isGraphUri(uri)) throw const OneDriveException('OneDrive 请求地址不安全');
    var refreshed = false;
    var forceRefresh = false;
    for (var attempt = 0; attempt < 4; attempt++) {
      _check();
      final token = await connection.getAccessToken(forceRefresh: forceRefresh);
      forceRefresh = false;
      _check();
      final request = http.Request(method, uri)
        ..followRedirects = false
        ..headers['Authorization'] = 'Bearer $token'
        ..headers['Accept'] = 'application/json';
      if (jsonBody != null) {
        request.headers['Content-Type'] = 'application/json';
        request.body = jsonEncode(jsonBody);
      } else if (bytes != null) {
        request.headers['Content-Type'] = 'application/octet-stream';
        request.bodyBytes = bytes;
      }
      http.Response response;
      try {
        response = await _send(request);
      } on OneDriveException {
        rethrow;
      } catch (_) {
        _check();
        if (attempt == 3) throw const OneDriveException('无法连接 OneDrive，请检查网络');
        await _wait(Duration(seconds: 1 << attempt));
        continue;
      }
      _check();
      if (response.statusCode == 401 && !refreshed) {
        refreshed = true;
        forceRefresh = true;
        continue;
      }
      if (_transient(response.statusCode) && attempt < 3) {
        await _wait(_retryDelay(response, attempt));
        continue;
      }
      return response;
    }
    throw const OneDriveException('OneDrive 授权已失效，请重新连接');
  }

  Future<http.Response> _download(Uri uri) async {
    _check();
    // Restrict DNS as well as hostnames, rejecting loopback/private targets.
    try {
      final addresses = await _lookup(uri.host)
          .timeout(const Duration(seconds: 10));
      if (addresses.isEmpty || addresses.any(_privateAddress)) {
        throw const OneDriveException('OneDrive 下载地址不安全');
      }
      for (var attempt = 0; attempt < 4; attempt++) {
        _check();
        http.Response response;
        try {
          response = await _send(
            http.Request('GET', uri)..followRedirects = false,
          );
        } on OneDriveException {
          rethrow;
        } catch (_) {
          _check();
          if (attempt == 3) {
            throw const OneDriveException('无法下载 OneDrive 文件，请重试');
          }
          await _wait(Duration(seconds: 1 << attempt));
          continue;
        }
        _check();
        if (_transient(response.statusCode) && attempt < 3) {
          await _wait(_retryDelay(response, attempt));
          continue;
        }
        return response;
      }
      throw const OneDriveException('无法下载 OneDrive 文件，请重试');
    } on OneDriveException {
      rethrow;
    } catch (_) {
      throw const OneDriveException('无法下载 OneDrive 文件，请重试');
    }
  }

  static bool _privateAddress(InternetAddress address) {
    final bytes = address.rawAddress;
    if (address.isLoopback || address.isLinkLocal || address.isMulticast)
      return true;
    if (bytes.length == 4) {
      return bytes[0] == 0 ||
          bytes[0] == 10 ||
          bytes[0] == 127 ||
          bytes[0] >= 224 ||
          (bytes[0] == 169 && bytes[1] == 254) ||
          (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
          (bytes[0] == 192 && bytes[1] == 168) ||
          (bytes[0] == 100 && bytes[1] >= 64 && bytes[1] <= 127);
    }
    return bytes.every((byte) => byte == 0) ||
        (bytes[0] & 0xfe) == 0xfc ||
        (bytes.take(10).every((byte) => byte == 0) &&
            bytes[10] == 255 &&
            bytes[11] == 255);
  }

  Future<http.Response> _send(http.Request request) async {
    final streamed = await _client
        .send(request)
        .timeout(const Duration(seconds: 30));
    return http.Response.bytes(
      await _readBody(streamed.stream),
      streamed.statusCode,
      headers: streamed.headers,
    );
  }

  Future<Uint8List> _readBody(Stream<List<int>> stream) async {
    final builder = BytesBuilder(copy: false);
    final result = Completer<Uint8List>();
    StreamSubscription<List<int>>? subscription;
    void fail(Object error) {
      if (!result.isCompleted) result.completeError(error);
      final active = subscription;
      if (active != null) unawaited(active.cancel());
    }

    final deadline = Timer(
      const Duration(seconds: 30),
      () => fail(TimeoutException('OneDrive response timeout')),
    );
    subscription = stream.listen(
      (chunk) {
        if (result.isCompleted) return;
        if (builder.length + chunk.length > _maxBytes) {
          fail(const OneDriveException('OneDrive 响应超过大小限制'));
        } else {
          builder.add(chunk);
        }
      },
      onError: fail,
      onDone: () {
        if (!result.isCompleted) result.complete(builder.takeBytes());
      },
      cancelOnError: true,
    );
    try {
      return await result.future;
    } finally {
      deadline.cancel();
      await subscription.cancel();
    }
  }

  static bool _transient(int status) =>
      {408, 429, 500, 502, 503, 504}.contains(status);
  static Duration _retryDelay(http.Response response, int attempt) {
    final raw = response.headers['retry-after'];
    var seconds = int.tryParse(raw ?? '');
    if (seconds == null && raw != null) {
      try {
        seconds = HttpDate.parse(raw).difference(DateTime.now()).inSeconds;
      } catch (_) {
        /* use bounded exponential backoff */
      }
    }
    return Duration(seconds: (seconds ?? (1 << attempt)).clamp(0, 30));
  }

  static Map<String, dynamic> _json(http.Response response) {
    try {
      return jsonDecode(utf8.decode(response.bodyBytes))
          as Map<String, dynamic>;
    } catch (_) {
      throw const OneDriveException('OneDrive 返回的数据格式无效');
    }
  }

  static void _expect(http.Response response, Set<int> accepted) {
    if (accepted.contains(response.statusCode)) return;
    final status = response.statusCode;
    throw OneDriveException(switch (status) {
      401 => 'OneDrive 授权已失效，请重新连接',
      403 => 'OneDrive 应用目录访问被拒绝，请检查授权',
      404 => 'OneDrive 文件或目录不存在',
      409 => 'OneDrive 文件发生冲突，请重试',
      412 => 'OneDrive 文件已改变，请重新同步',
      507 => 'OneDrive 空间不足',
      _ => _transient(status) ? 'OneDrive 服务繁忙，请稍后重试' : 'OneDrive 文件操作失败',
    }, statusCode: status);
  }
}
