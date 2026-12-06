import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kazumi/services/sync/onedrive/oauth_callback.dart';
import 'package:kazumi/services/sync/onedrive/onedrive_connection.dart';
import 'package:kazumi/services/sync/onedrive/onedrive_file_store.dart';
import 'package:kazumi/services/sync/onedrive/onedrive_oauth.dart';

class MemoryCredentials implements OneDriveCredentialStorage {
  String? value;
  Completer<void>? writeStarted;
  Completer<void>? writeGate;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String data) async {
    writeStarted?.complete();
    await writeGate?.future;
    value = data;
  }

  @override
  Future<void> delete() async => value = null;
}

OAuthTokens tokens([String account = 'one']) => OAuthTokens(
  'access-$account',
  'refresh-$account',
  DateTime.now().add(const Duration(hours: 1)),
);

class TrackingClient extends http.BaseClient {
  bool closed = false;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      throw StateError('unexpected HTTP request');
  @override
  void close() => closed = true;
}

class FakeOAuth implements OneDriveAuthenticator {
  OAuthTokens next = tokens();
  Completer<OAuthTokens>? authorization;
  Completer<OAuthTokens>? refreshing;
  int refreshCount = 0;
  @override
  Future<OAuthTokens> authorize() async {
    if (authorization != null) return await authorization!.future;
    return next;
  }

  @override
  Future<OAuthTokens> refresh(String refreshToken) async {
    refreshCount++;
    if (refreshing != null) return await refreshing!.future;
    return next;
  }

  @override
  void cancel() {}
}

Future<(OneDriveConnection, MemoryCredentials, FakeOAuth)> connected() async {
  final storage = MemoryCredentials();
  final oauth = FakeOAuth();
  final connection = OneDriveConnection.testing(storage: storage, oauth: oauth);
  await connection.connect();
  return (connection, storage, oauth);
}

http.Response root() =>
    http.Response(jsonEncode({'id': 'root-id', 'folder': {}}), 200);
http.Response folder() => http.Response('{"folder":{}}', 200);
http.Response page(List<Map<String, dynamic>> values, [String? next]) =>
    http.Response(
      jsonEncode({'value': values, if (next != null) '@odata.nextLink': next}),
      200,
    );

void main() {
  group('public client OAuth', () {
    test('PKCE uses S256 and independently generated high-entropy state', () {
      final pkce = PkceChallenge(random: Random(42));
      expect(pkce.verifier.length, 43);
      expect(pkce.state.length, 43);
      expect(pkce.verifier, isNot(pkce.state));
      expect(
        pkce.challenge,
        base64UrlEncode(sha256.convert(ascii.encode(pkce.verifier)).bytes)
            .replaceAll('=', ''),
      );
      final uri = OneDriveOAuth().authorizationUri(
        Uri.parse('http://localhost:54321/'),
        pkce,
      );
      expect(uri.host, 'login.microsoftonline.com');
      expect(uri.path, '/consumers/oauth2/v2.0/authorize');
      expect(uri.queryParameters['code_challenge_method'], 'S256');
      expect(
        uri.queryParameters['scope'],
        'Files.ReadWrite.AppFolder offline_access',
      );
      expect(uri.queryParameters['prompt'], 'select_account');
      expect(uri.queryParameters.containsKey('client_secret'), isFalse);
      expect(uri.queryParameters['client_id'], OneDriveOAuth.defaultClientId);
    });

    test('token endpoint receives only public client fields and never follows redirects', () async {
      final oauth = OneDriveOAuth(
        clientId: 'override',
        client: MockClient((request) async {
          expect(request.url, OneDriveOAuth.tokenEndpoint);
          expect(request.followRedirects, isFalse);
          final fields = Uri.splitQueryString(request.body);
          expect(fields['client_id'], 'override');
          expect(fields['refresh_token'], 'old-refresh');
          expect(fields['scope'], OneDriveOAuth.scope);
          expect(fields.containsKey('client_secret'), isFalse);
          return http.Response(
            jsonEncode({
              'access_token': 'new-access',
              'refresh_token': 'new-refresh',
              'token_type': 'Bearer',
              'expires_in': 3600,
            }),
            200,
          );
        }),
      );
      final result = await oauth.refresh('old-refresh');
      expect(result.accessToken, 'new-access');
      expect(result.refreshToken, 'new-refresh');
    });

    test(
      'token rotation may omit refresh token; error bodies never escape',
      () async {
        final oauth = OneDriveOAuth(
          client: MockClient(
            (_) async => http.Response(
              '{"access_token":"a","token_type":"Bearer","expires_in":3600}',
              200,
            ),
          ),
        );
        expect((await oauth.refresh('original')).refreshToken, 'original');
        final failing = OneDriveOAuth(
          client: MockClient(
            (_) async =>
                http.Response('sensitive-token https://private.example/', 400),
          ),
        );
        await expectLater(
          failing.refresh('secret'),
          throwsA(
            isA<OneDriveException>().having(
              (e) => e.toString(),
              'safe message',
              isNot(contains('sensitive-token')),
            ),
          ),
        );
      },
    );
  });

  group('callback validation', () {
    test('Android accepts Microsoft’s normalized root with matching state', () {
      final redirect = OAuthCallback.androidRedirect;
      expect(redirect.toString(), 'com.sumabot.kazumi.onedrive://auth');
      bool accepts(String uri) =>
          OAuthCallback.accepts(redirect, Uri.parse(uri), 'random-state');
      expect(accepts('$redirect?state=random-state&code=code'), isTrue);
      expect(accepts('$redirect/?state=random-state&code=code'), isTrue);
      expect(accepts('$redirect/?state=random-state&error=access_denied'), isTrue);
      expect(accepts('$redirect/?state=old-state&code=code'), isFalse);
      expect(accepts('$redirect/other?state=random-state&code=code'), isFalse);
      expect(accepts('kazumi://bangumi?state=random-state&code=code'), isFalse);
      expect(
        accepts('$redirect?state=random-state&state=random-state&code=code'),
        isFalse,
      );
      expect(accepts('$redirect?state=random-state&code=a&code=b'), isFalse);
      expect(
        accepts('$redirect?state=random-state&code=a&error=denied'),
        isFalse,
      );
      expect(
        accepts('$redirect?state=random-state&error=access_denied'),
        isTrue,
      );
      expect(
        accepts('$redirect?state=random-state&code=code#fragment'),
        isFalse,
      );
    });

    test('loopback callback must use the reserved root path', () {
      final expected = Uri.parse('http://localhost:54321/');
      expect(
        OAuthCallback.accepts(
          expected,
          Uri.parse('/?state=s&code=c'),
          's',
          relative: true,
        ),
        isTrue,
      );
      expect(
        OAuthCallback.accepts(
          expected,
          Uri.parse('/other?state=s&code=c'),
          's',
          relative: true,
        ),
        isFalse,
      );
      expect(
        OAuthCallback.accepts(
          expected,
          Uri.parse('https://evil.test/?state=s&code=c'),
          's',
          relative: true,
        ),
        isFalse,
      );
      expect(
        OAuthCallback.accepts(
          expected,
          Uri.parse('http://localhost:54322/?state=s&code=c'),
          's',
        ),
        isFalse,
      );
    });
  });

  group('connection and frozen account', () {
    test('only refresh credential is persisted; authorization identity survives restart', () async {
      final (connection, storage, oauth) = await connected();
      final stored = jsonDecode(storage.value!) as Map<String, dynamic>;
      expect(stored.containsKey('accessToken'), isFalse);
      expect(storage.value, isNot(contains('access-one')));
      final restored = OneDriveConnection.testing(
        storage: storage,
        oauth: oauth,
      );
      await restored.initialize();
      expect(restored.connected, isTrue);
      expect(restored.accountId, connection.accountId);
      await restored.getAccessToken();
      expect(oauth.refreshCount, 1);
    });

    test('parallel refreshes share one request', () async {
      final (connection, _, oauth) = await connected();
      oauth.refreshing = Completer<OAuthTokens>();
      final first = connection.getAccessToken(forceRefresh: true);
      final second = connection.getAccessToken(forceRefresh: true);
      await Future<void>.delayed(Duration.zero);
      expect(oauth.refreshCount, 1);
      oauth.refreshing!.complete(tokens('rotated'));
      expect(await first, 'access-rotated');
      expect(await second, 'access-rotated');
    });

    test(
      'disconnect invalidates a late login and removes persisted tokens',
      () async {
        final storage = MemoryCredentials();
        final oauth = FakeOAuth()..authorization = Completer<OAuthTokens>();
        final connection = OneDriveConnection.testing(
          storage: storage,
          oauth: oauth,
        );
        final login = connection.connect();
        final failed = expectLater(login, throwsA(isA<OneDriveException>()));
        await Future<void>.delayed(Duration.zero);
        expect(connection.isConnecting, isTrue);
        await expectLater(
          connection.connect(),
          throwsA(isA<OneDriveException>()),
        );
        await connection.disconnect();
        oauth.authorization!.complete(tokens('stale'));
        await failed;
        expect(connection.connected, isFalse);
        expect(connection.isConnecting, isFalse);
        expect(storage.value, isNull);
      },
    );

    test(
      'late refresh cannot resurrect credentials after disconnect',
      () async {
        final (connection, storage, oauth) = await connected();
        oauth.refreshing = Completer<OAuthTokens>();
        final refresh = connection.getAccessToken(forceRefresh: true);
        final failed = expectLater(refresh, throwsA(isA<OneDriveException>()));
        await Future<void>.delayed(Duration.zero);
        await connection.disconnect();
        oauth.refreshing!.complete(tokens('stale'));
        await failed;
        expect(storage.value, isNull);
        expect(connection.connected, isFalse);
      },
    );

    test(
      'disconnect queued during secure write wins against that write',
      () async {
        final (connection, storage, oauth) = await connected();
        storage.writeStarted = Completer<void>();
        storage.writeGate = Completer<void>();
        oauth.next = tokens('rotate');
        final refreshing = connection.getAccessToken(forceRefresh: true);
        final failed = expectLater(
          refreshing,
          throwsA(isA<OneDriveException>()),
        );
        await storage.writeStarted!.future;
        final disconnecting = connection.disconnect();
        storage.writeGate!.complete();
        await disconnecting;
        await failed;
        expect(storage.value, isNull);
      },
    );

    test(
      'account selection replaces identity and rejects old frozen sessions',
      () async {
        final (connection, _, oauth) = await connected();
        final previous = connection.freezeSession();
        oauth.next = tokens('two');
        await connection.connect();
        expect(connection.accountId, isNot(previous.identity));
        expect(
          () => connection.assertSession(previous),
          throwsA(isA<OneDriveException>()),
        );
        expect(await connection.getAccessToken(), 'access-two');
      },
    );
  });

  group('Graph app-folder store', () {
    test(
      'closing a store preserves injected client ownership and rejects use',
      () async {
        final (connection, _, _) = await connected();
        final client = TrackingClient();
        final store = GraphOneDriveStore(connection, client: client);
        store.close();
        store.close();
        expect(client.closed, isFalse);
        await expectLater(
          store.list('kazumiSync'),
          throwsA(isA<OneDriveException>()),
        );
      },
    );

    test(
      'oversized response is rejected without exposing response content',
      () async {
        final (connection, _, _) = await connected();
        final store = GraphOneDriveStore(
          connection,
          client: MockClient((request) async {
            if (request.url.path.endsWith('/approot')) return root();
            return http.Response.bytes(Uint8List(16 * 1024 * 1024 + 1), 200);
          }),
        );
        await expectLater(
          store.read('file.json'),
          throwsA(isA<OneDriveException>()),
        );
      },
    );

    test('paths reject traversal and reserved separators', () {
      for (final path in [
        '/root',
        'a//b',
        '../x',
        'a/../b',
        r'a\b',
        'a:b',
        'x/',
        'x.',
      ]) {
        expect(
          () => GraphOneDriveStore.pathSegments(path),
          throwsA(isA<OneDriveException>()),
        );
      }
      expect(GraphOneDriveStore.pathSegments('kazumiSync/设备/metadata.json'), [
        'kazumiSync',
        '设备',
        'metadata.json',
      ]);
    });

    test('credentials allowed only on exact HTTPS Graph origin', () {
      expect(
        GraphOneDriveStore.isGraphUri(
          Uri.parse('https://graph.microsoft.com/v1.0/me'),
        ),
        isTrue,
      );
      for (final url in [
        'http://graph.microsoft.com/v1.0/me',
        'https://graph.microsoft.com.evil.test/v1.0/me',
        'https://token@graph.microsoft.com/v1.0/me',
        'https://graph.microsoft.com:444/v1.0/me',
      ]) {
        expect(GraphOneDriveStore.isGraphUri(Uri.parse(url)), isFalse);
      }
      for (final url in [
        'http://public.files.1drv.com/ticket',
        'https://1drv.com.evil.test/ticket',
        'https://my.microsoftpersonalcontent.com.evil.test/ticket',
        'https://other.microsoftpersonalcontent.com/ticket',
        'https://127.0.0.1/ticket',
        'https://secret@public.files.1drv.com/ticket',
      ]) {
        expect(GraphOneDriveStore.isDownloadUri(Uri.parse(url)), isFalse);
      }
    });

    test(
      'nested directories tolerate creation races without renaming',
      () async {
        final (connection, _, _) = await connected();
        final seen = <String>[];
        var reads = 0;
        final store = GraphOneDriveStore(
          connection,
          client: MockClient((request) async {
            expect(request.headers['Authorization'], 'Bearer access-one');
            expect(request.followRedirects, isFalse);
            seen.add('${request.method} ${request.url.path}');
            if (request.url.path.endsWith('/approot')) return root();
            if (request.method == 'POST') {
              expect(
                jsonDecode(request.body)['@microsoft.graph.conflictBehavior'],
                'fail',
              );
              return http.Response('{}', 409);
            }
            return reads++ % 2 == 0 ? http.Response('{}', 404) : folder();
          }),
        );
        await store.ensureDirectory('kazumiSync/devices');
        expect(seen.where((s) => s.startsWith('POST')).length, 2);
        expect(seen.first, 'GET /v1.0/me/drive/special/approot');
        expect(
          seen.last,
          'GET /v1.0/me/drive/items/root-id:/kazumiSync/devices',
        );
      },
    );

    test('same-name file cannot be used as a directory', () async {
      final (connection, _, _) = await connected();
      final store = GraphOneDriveStore(
        connection,
        client: MockClient(
          (request) async => request.url.path.endsWith('/approot')
              ? root()
              : http.Response('{"file":{}}', 200),
        ),
      );
      await expectLater(
        store.ensureDirectory('kazumiSync'),
        throwsA(isA<OneDriveException>()),
      );
    });

    test(
      'list follows every page inside the same app-folder children endpoint',
      () async {
        final (connection, _, _) = await connected();
        var pages = 0;
        final store = GraphOneDriveStore(
          connection,
          client: MockClient((request) async {
            if (request.url.path.endsWith('/approot')) return root();
            pages++;
            return request.url.query.isEmpty
                ? page([
                    {'name': 'device-one.json', 'file': {}},
                  ], '${request.url}?%24skiptoken=next')
                : page([
                    {'name': 'devices', 'folder': {}},
                  ]);
          }),
        );
        final entries = await store.list('kazumiSync');
        expect(pages, 2);
        expect(entries.map((e) => e.name), ['device-one.json', 'devices']);
        expect(entries.map((e) => e.isDirectory), [false, true]);
      },
    );

    test('malicious pagination never receives credentials', () async {
      final (connection, _, _) = await connected();
      var requests = 0;
      final store = GraphOneDriveStore(
        connection,
        client: MockClient((request) async {
          requests++;
          if (request.url.path.endsWith('/approot')) return root();
          return page([], 'https://evil.test/steal');
        }),
      );
      await expectLater(
        store.list('kazumiSync'),
        throwsA(isA<OneDriveException>()),
      );
      expect(requests, 2);
    });

    test(
      'read handles missing and binary content; put and delete use app root',
      () async {
        final (connection, _, _) = await connected();
        final methods = <String>[];
        final content = Uint8List.fromList([0, 255, 65]);
        final store = GraphOneDriveStore(
          connection,
          client: MockClient((request) async {
            if (request.url.path.endsWith('/approot')) return root();
            methods.add(request.method);
            if (request.url.path.contains('missing'))
              return http.Response('', 404);
            if (request.method == 'PUT') {
              expect(request.bodyBytes, content);
              expect(
                request.headers['Content-Type'],
                'application/octet-stream',
              );
              return http.Response('{}', 201);
            }
            if (request.method == 'DELETE') return http.Response('', 204);
            if (request.url.path.endsWith('/content'))
              return http.Response.bytes(content, 200);
            return folder();
          }),
        );
        expect(await store.read('missing.json'), isNull);
        expect(await store.read('kazumiSync/file.json'), content);
        await store.write('kazumiSync/file.json', content);
        await store.remove('kazumiSync/file.json');
        expect(methods, containsAll(['PUT', 'DELETE']));
      },
    );

    test(
      '429 retry honors bounded Retry-After; 401 refresh happens once',
      () async {
        final (connection, _, oauth) = await connected();
        oauth.next = tokens('rotated');
        final delays = <Duration>[];
        var attempts = 0;
        final store = GraphOneDriveStore(
          connection,
          wait: (delay) async => delays.add(delay),
          client: MockClient((request) async {
            if (request.url.path.endsWith('/approot')) return root();
            switch (attempts++) {
              case 0:
                return http.Response('', 401);
              case 1:
                expect(
                  request.headers['Authorization'],
                  'Bearer access-rotated',
                );
                return http.Response(
                  '',
                  429,
                  headers: {'retry-after': '999999'},
                );
              default:
                return http.Response.bytes([1, 2], 200);
            }
          }),
        );
        expect(await store.read('file.json'), [1, 2]);
        expect(delays, [const Duration(seconds: 30)]);
        expect(oauth.refreshCount, 1);
      },
    );

    test(
      'preauthenticated download and subsequent redirect carry no bearer',
      () async {
        final (connection, _, _) = await connected();
        var downloads = 0;
        final store = GraphOneDriveStore(
          connection,
          lookup: (_) async => [InternetAddress('13.107.42.12')],
          client: MockClient((request) async {
            if (request.url.path.endsWith('/approot')) return root();
            if (request.url.host == 'graph.microsoft.com') {
              expect(request.headers['Authorization'], 'Bearer access-one');
              return http.Response(
                '',
                302,
                headers: {
                  'location':
                      'https://my.microsoftpersonalcontent.com/ticket?download=opaque',
                },
              );
            }
            if (downloads == 0) {
              expect(request.url.host, 'my.microsoftpersonalcontent.com');
              expect(request.url.queryParameters['download'], 'opaque');
            } else {
              expect(request.url.host, 'public.files.1drv.com');
            }
            expect(request.followRedirects, isFalse);
            expect(request.headers.containsKey('Authorization'), isFalse);
            expect(request.headers.containsKey('Cookie'), isFalse);
            return downloads++ == 0
                ? http.Response(
                    '',
                    302,
                    headers: {
                      'location': 'https://public.files.1drv.com/second',
                    },
                  )
                : http.Response.bytes([7, 8], 200);
          }),
        );
        expect(await store.read('file.json'), [7, 8]);
        expect(downloads, 2);
      },
    );

    test(
      'download throttling retries without forwarding the Graph token',
      () async {
        final (connection, _, _) = await connected();
        var attempts = 0;
        final delays = <Duration>[];
        final store = GraphOneDriveStore(
          connection,
          lookup: (_) async => [InternetAddress('13.107.42.12')],
          wait: (delay) async => delays.add(delay),
          client: MockClient((request) async {
            if (request.url.path.endsWith('/approot')) return root();
            if (request.url.host == 'graph.microsoft.com') {
              return http.Response(
                '',
                302,
                headers: {'location': 'https://public.files.1drv.com/ticket'},
              );
            }
            expect(request.headers.containsKey('Authorization'), isFalse);
            return attempts++ == 0
                ? http.Response('', 503, headers: {'retry-after': '2'})
                : http.Response.bytes([9], 200);
          }),
        );
        expect(await store.read('file.json'), [9]);
        expect(delays, [const Duration(seconds: 2)]);
      },
    );

    test(
      'unsafe download redirects and private DNS are rejected before sending',
      () async {
        final (connection, _, _) = await connected();
        var calls = 0;
        final store = GraphOneDriveStore(
          connection,
          lookup: (_) async => [InternetAddress.loopbackIPv4],
          client: MockClient((request) async {
            calls++;
            if (request.url.path.endsWith('/approot')) return root();
            return http.Response(
              '',
              302,
              headers: {'location': 'https://public.files.1drv.com/ticket'},
            );
          }),
        );
        await expectLater(
          store.read('file.json'),
          throwsA(isA<OneDriveException>()),
        );
        expect(calls, 2);
      },
    );

    test(
      'account switch after HTTP starts rejects result and later store access',
      () async {
        final (connection, _, oauth) = await connected();
        final started = Completer<void>();
        final response = Completer<http.Response>();
        var calls = 0;
        final store = GraphOneDriveStore(
          connection,
          client: MockClient((request) async {
            calls++;
            if (request.url.path.endsWith('/approot')) return root();
            started.complete();
            return response.future;
          }),
        );
        final reading = store.read('file.json');
        final failed = expectLater(reading, throwsA(isA<OneDriveException>()));
        await started.future;
        oauth.next = tokens('other');
        await connection.connect();
        response.complete(http.Response('old account data', 200));
        await failed;
        await expectLater(
          store.list('kazumiSync'),
          throwsA(isA<OneDriveException>()),
        );
        expect(calls, 2);
      },
    );
  });
}
