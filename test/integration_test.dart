@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart'
    show CancelToken, Dio, DioException, DioExceptionType;
import 'package:gql/language.dart';
import 'package:gql_exec/gql_exec.dart';
import 'package:gql_http_link/gql_http_link.dart';
import 'package:gql_link/gql_link.dart';
import 'package:hive/hive.dart';
import 'package:request_interceptors/dio.dart';
import 'package:request_interceptors/graphql.dart';
import 'package:test/test.dart';

import 'auth_test.dart' show FakeTokens;
import 'support.dart' show chainClient, standardClient;

void main() {
  late HttpServer server;
  late Uri url;
  late Future<void> Function(HttpRequest request, String body) handle;
  var hits = 0;

  setUp(() async {
    hits = 0;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    url = Uri.parse('http://${server.address.host}:${server.port}/graphql');
    server.listen((request) async {
      hits++;
      final body = await utf8.decodeStream(request);
      try {
        await handle(request, body);
        await request.response.close();
      } catch (_) {
        // The client disconnected.
      }
    });
  });

  tearDown(() => server.close(force: true));

  test('works with a GraphQL client', () async {
    handle = (request, body) async {
      final isNew = request.headers.value('authorization') == 'Bearer new';
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(isNew
          ? {
              'data': {'hits': hits}
            }
          : {
              'errors': [
                {
                  'message': 'expired',
                  'extensions': {'code': 'UNAUTHENTICATED'},
                }
              ],
            }));
    };
    final tokens = FakeTokens('old');
    final client = standardClient(
      auth: AuthInterceptor(tokenSource: tokens, hosts: {url.host}),
      cache: CacheInterceptor(
        store: MemoryCacheStore(),
        policy: const CachePolicy.cacheFirst(),
      ),
      deduplication: DeduplicationInterceptor(),
      circuitBreaker: CircuitBreakerInterceptor(),
      retry: const RetryInterceptor(),
      timeout: const TimeoutInterceptor(),
    );
    addTearDown(client.close);
    final link = HttpLink('$url', httpClient: client);
    Future<Object?> run(String document) async {
      final response = await link
          .request(
              Request(operation: Operation(document: parseString(document))))
          .first;
      return response.data?['hits'];
    }

    expect(await run('query Hits { hits }'), 2);
    expect(tokens.refreshes, 1);
    expect(await run('query Hits { hits }'), 2, reason: 'cached');
    expect(await run('mutation Hit { hits }'), 3);
    expect(await run('mutation Hit { hits }'), 4);
  });

  test('retries a connection that breaks during the body', () async {
    handle = (request, _) async {
      if (hits == 1) {
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.write('HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\npartial');
        await socket.flush();
        socket.destroy();
        return;
      }
      request.response.write('complete');
    };
    final client = standardClient(retry: const RetryInterceptor());
    addTearDown(client.close);
    expect(await client.read(url), 'complete');
    expect(hits, 2);
  });

  test('cancels a request that takes too long', () async {
    handle = (_, __) => Future.delayed(const Duration(seconds: 3));
    final client = standardClient(
      timeout: const TimeoutInterceptor(timeout: Duration(milliseconds: 100)),
    );
    addTearDown(client.close);
    await expectLater(client.get(url), throwsA(isA<TimeoutException>()));
  });

  test('releases connections of retried responses', () async {
    final ports = <int>{};
    handle = (request, _) async {
      ports.add(request.connectionInfo!.remotePort);
      request.response.statusCode = hits < 3 ? 503 : 200;
      request.response.contentLength = 4;
      request.response.write('body');
    };
    final client = chainClient(interceptors: const [
      RetryInterceptor(
          policy: RetryPolicy(
              baseDelay: Duration(milliseconds: 50), useJitter: false)),
    ]);
    addTearDown(client.close);
    expect(await client.read(url), 'body');
    expect(hits, 3);
    expect(ports, hasLength(1), reason: 'the connection is reused');
  });

  group('Dio', () {
    Dio build({TimeoutInterceptor? timeout}) {
      final dio = Dio()
        ..addInterceptors([
          const RetryInterceptor(
            policy: RetryPolicy(baseDelay: Duration(milliseconds: 1)),
          ),
          if (timeout != null) timeout,
        ]);
      addTearDown(() => dio.close(force: true));
      return dio;
    }

    test('retries a connection that breaks during the body', () async {
      handle = (request, _) async {
        if (hits == 1) {
          final socket =
              await request.response.detachSocket(writeHeaders: false);
          socket.write('HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\npart');
          await socket.flush();
          socket.destroy();
          return;
        }
        request.response.write('complete');
      };
      expect((await build().getUri<String>(url)).data, 'complete');
      expect(hits, 2);
    });

    test('retries a refused connection, and reports it as usual', () async {
      await server.close(force: true);
      await expectLater(
        build().getUri<String>(url),
        throwsA(isA<DioException>()
            .having((e) => e.type, 'type', DioExceptionType.connectionError)),
      );
    });

    test('can be cancelled, and limits the time of a request', () async {
      handle = (_, __) => Future.delayed(const Duration(seconds: 3));
      final token = CancelToken();
      final cancelled = build().getUri<String>(url, cancelToken: token);
      Timer(const Duration(milliseconds: 50), token.cancel);
      await expectLater(
        cancelled,
        throwsA(isA<DioException>()
            .having((e) => e.type, 'type', DioExceptionType.cancel)),
      );
      expect(hits, 1, reason: 'a cancelled request is not retried');
      await expectLater(
        build(
          timeout:
              const TimeoutInterceptor(timeout: Duration(milliseconds: 50)),
        ).getUri<String>(url),
        throwsA(isA<DioException>()
            .having((e) => e.type, 'type', DioExceptionType.receiveTimeout)),
      );
    });

    test('downloads a file', () async {
      handle = (request, _) async => request.response.add(List.filled(5000, 7));
      final directory = await Directory.systemTemp.createTemp('download');
      addTearDown(() => directory.delete(recursive: true));
      final path = '${directory.path}/file';
      await build().download('$url', path);
      expect(File(path).lengthSync(), 5000);
    });
  });

  test('Dio and InterceptorLink read persisted Hive entries offline', () async {
    final directory =
        await Directory.systemTemp.createTemp('cache_integration');
    addTearDown(() async {
      await Hive.close();
      await directory.delete(recursive: true);
    });
    handle = (request, _) async {
      request.response.headers.contentType = ContentType.json;
      if (request.method == 'POST') {
        request.response.headers
            .set(HttpHeaders.cacheControlHeader, 'no-store');
        request.response.write(jsonEncode({
          'data': {'a': 2},
        }));
      } else {
        request.response.write(jsonEncode({'a': 1}));
      }
    };
    final request =
        Request(operation: Operation(document: parseString('{ a }')));

    Future<void> readBoth({required bool fromCache}) async {
      final cache = CacheInterceptor(
        store: HiveCacheStore(path: directory.path),
        policy: const CachePolicy.cacheFirst(),
      );
      final dio = Dio()..addInterceptor(cache);
      final link = Link.from([
        InterceptorLink('$url', interceptors: [cache]),
        HttpLink('$url', httpClient: InterceptorLinkHttpClient()),
      ]);
      try {
        final rest = await dio.getUri<Map<String, Object?>>(url);
        final graph = await link.request(request).first;
        final expectedStatus = fromCache ? 'fresh' : null;
        expect(rest.data, {'a': 1});
        expect(graph.data, {'a': 2});
        expect(
            rest.headers.value(CacheInterceptor.statusHeader), expectedStatus);
        expect(
          graph.context
              .entry<HttpLinkResponseContext>()
              ?.headers?[CacheInterceptor.statusHeader],
          expectedStatus,
        );
      } finally {
        dio.close();
        await link.dispose();
      }
    }

    await readBoth(fromCache: false);
    expect(hits, 2);
    await Hive.close();
    await server.close(force: true);
    await readBoth(fromCache: true);
    expect(hits, 2);
  });

  test('InterceptorLink works with HttpLink', () async {
    handle = (request, _) async {
      final token = request.headers.value('authorization');
      request.response.headers.contentType = ContentType.json;
      if (token != 'Bearer new') {
        request.response.statusCode = 401;
      } else if (hits < 4) {
        request.response.statusCode = 503;
        request.response.headers.set('retry-after', '0');
      }
      request.response.write(jsonEncode(hits < 4
          ? <String, Object?>{}
          : {
              'data': {'a': hits}
            }));
    };
    final link = Link.from([
      InterceptorLink('$url', interceptors: [
        const RetryInterceptor(),
        AuthInterceptor(tokenSource: FakeTokens('old'), hosts: {url.host}),
      ]),
      HttpLink('$url'),
    ]);
    addTearDown(link.dispose);
    final request =
        Request(operation: Operation(document: parseString('{ a }')));
    expect((await link.request(request).first).data, {'a': 4});

    await server.close(force: true);
    await expectLater(
        link.request(request), emitsError(isA<ServerException>()));
  });
}
